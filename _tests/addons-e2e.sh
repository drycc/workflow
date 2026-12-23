#!/usr/bin/env bash
# Addon acceptance helpers sourced by platform-e2e.sh. The platform harness
# owns the kind cluster, temporary directory, and single port-forward slot.

ADDONS_E2E_APP=${ADDONS_E2E_APP:-e2eaddons}
ADDONS_E2E_ADDON=${ADDONS_E2E_ADDON:-generic-e2e}
ADDONS_E2E_REGISTRY_NAMESPACE=${ADDONS_E2E_REGISTRY_NAMESPACE:-addons-e2e}
ADDONS_E2E_REGISTRY_IMAGE=${ADDONS_E2E_REGISTRY_IMAGE:-docker.io/library/registry:2}
ADDONS_E2E_REGISTRY_LOCAL_PORT=${ADDONS_E2E_REGISTRY_LOCAL_PORT:-15000}
ADDONS_E2E_CHANNEL=${ADDONS_E2E_CHANNEL:-drycc-addons/charts-testing}
ADDONS_E2E_VERSIONS_FILE=${ADDONS_E2E_VERSIONS_FILE:-$E2E_REPO_ROOT/addons/versions.env}
ADDON_API_ROOT=${ADDON_API_ROOT:-$E2E_REPO_ROOT/../api}
ADDON_RUNTIME_ROOT=${ADDON_RUNTIME_ROOT:-$E2E_REPO_ROOT/../runtime}
ADDON_PROVIDER_HELM_ROOT=${ADDON_PROVIDER_HELM_ROOT:-$E2E_REPO_ROOT/../provider-helm}
ADDONS_E2E_RUNTIME_DEPENDENCIES=${ADDONS_E2E_RUNTIME_DEPENDENCIES:-$E2E_REPO_ROOT/_tests/fixtures/runtime-dependencies}
ADDONS_E2E_REGISTRY_CREATED=0
ADDONS_E2E_CROSSPLANE_REPOSITORY_PID=
ADDONS_E2E_CROSSPLANE_REPOSITORY_URL=
ADDONS_E2E_RUNTIME_PACKAGE=

addons_e2e_load_versions() {
  [ -r "$ADDONS_E2E_VERSIONS_FILE" ] \
    || fail "Addon versions file is not readable: $ADDONS_E2E_VERSIONS_FILE"
  unset RUNTIME_VERSION API_VERSION PROVIDER_HELM_VERSION
  # shellcheck source=/dev/null
  source "$ADDONS_E2E_VERSIONS_FILE"
  local variable value exact_version
  exact_version='^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$'
  for variable in RUNTIME_VERSION API_VERSION PROVIDER_HELM_VERSION; do
    value=${!variable:-}
    [[ "$value" =~ $exact_version ]] \
      || fail "$variable must contain an exact chart version in $ADDONS_E2E_VERSIONS_FILE"
  done
  ADDONS_E2E_RUNTIME_VERSION=$RUNTIME_VERSION
  ADDONS_E2E_API_VERSION=$API_VERSION
  ADDONS_E2E_PROVIDER_HELM_VERSION=$PROVIDER_HELM_VERSION
}

addons_e2e_stage_runtime_dependencies() {
  local destination=$1
  require_cmd tar make helm python3 sha256sum
  local source=${ADDONS_E2E_RUNTIME_DEPENDENCIES%/}
  [ -r "$source/SHA256SUMS" ] \
    || fail "runtime dependency checksums are not readable: $source/SHA256SUMS"
  local relative
  for relative in \
    crossplane-2.5.0.tgz \
    crds/pkg.crossplane.io_providers.yaml \
    crds/pkg.crossplane.io_deploymentruntimeconfigs.yaml \
    crds/pkg.crossplane.io_functions.yaml; do
    [ -s "$source/$relative" ] \
      || fail "tracked runtime dependency is missing: $source/$relative"
  done
  (
    cd "$source"
    sha256sum -c SHA256SUMS
  ) || fail "tracked runtime dependencies failed SHA-256 validation"
  mkdir -p "$destination/crds"
  for relative in \
    crossplane-2.5.0.tgz \
    crds/pkg.crossplane.io_providers.yaml \
    crds/pkg.crossplane.io_deploymentruntimeconfigs.yaml \
    crds/pkg.crossplane.io_functions.yaml; do
    cp "$source/$relative" "$destination/$relative"
  done
}

addons_e2e_start_crossplane_repository() {
  local repository=$1
  local port_file="$E2E_TMP/crossplane-repository.port"
  rm -f "$port_file"
  python3 - "$repository" "$port_file" \
    > "$E2E_TMP/crossplane-repository.log" 2>&1 << 'PY' &
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys

repository, port_file = sys.argv[1:]
handler = partial(SimpleHTTPRequestHandler, directory=repository)
with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
    Path(port_file).write_text(str(server.server_port), encoding="utf-8")
    server.serve_forever()
PY
  ADDONS_E2E_CROSSPLANE_REPOSITORY_PID=$!
  wait_for 30 test -s "$port_file" \
    || fail "temporary Crossplane Helm repository did not start within 30s"
  ADDONS_E2E_CROSSPLANE_REPOSITORY_URL="http://127.0.0.1:$(< "$port_file")"
}

addons_e2e_stop_crossplane_repository() {
  if [ -n "${ADDONS_E2E_CROSSPLANE_REPOSITORY_PID:-}" ]; then
    kill "$ADDONS_E2E_CROSSPLANE_REPOSITORY_PID" 2> /dev/null || true
    wait "$ADDONS_E2E_CROSSPLANE_REPOSITORY_PID" 2> /dev/null || true
    ADDONS_E2E_CROSSPLANE_REPOSITORY_PID=
  fi
  ADDONS_E2E_CROSSPLANE_REPOSITORY_URL=
}

addons_e2e_prepare_runtime_source() {
  local destination=$1 repository=$2
  mkdir -p "$destination"
  cp -a "$ADDON_RUNTIME_ROOT/Makefile" "$ADDON_RUNTIME_ROOT/_scripts" \
    "$ADDON_RUNTIME_ROOT/charts" "$destination/"
  rm -rf "$destination/charts/runtime/charts" "$destination/charts/runtime/crds"
  python3 - "$destination" "$repository" << 'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
repository = sys.argv[2]
upstream = "https://charts.crossplane.io/stable"
discovery = (
    "https://raw.githubusercontent.com/crossplane/crossplane/"
    "v2.5.0/cluster/crds"
)
replacements = {
    "charts/runtime/Chart.yaml": ((upstream, repository),),
    "charts/runtime/Chart.lock": ((upstream, repository),),
    "_scripts/dependencies.sh": (
        (upstream, repository),
        (discovery, repository + "/crds"),
    ),
}
for relative, rules in replacements.items():
    path = root / relative
    text = path.read_text(encoding="utf-8")
    for old, new in rules:
        if text.count(old) != 1:
            raise SystemExit(f"expected one {old} reference in {path}")
        text = text.replace(old, new)
    path.write_text(text, encoding="utf-8")
PY
}

addons_e2e_build_runtime_chart() {
  local version=$1
  local repository="$E2E_TMP/crossplane-repository"
  local build_root="$E2E_TMP/runtime-offline"
  rm -rf "$repository" "$build_root"
  ADDONS_E2E_RUNTIME_PACKAGE=
  addons_e2e_stage_runtime_dependencies "$repository"
  addons_e2e_start_crossplane_repository "$repository"
  local status=0
  (
    addons_e2e_prepare_runtime_source "$build_root" \
      "$ADDONS_E2E_CROSSPLANE_REPOSITORY_URL"
    helm repo index "$repository" --url "$ADDONS_E2E_CROSSPLANE_REPOSITORY_URL"
    export HELM_CACHE_HOME="$E2E_TMP/runtime-offline-helm/cache"
    export HELM_CONFIG_HOME="$E2E_TMP/runtime-offline-helm/config"
    export HELM_DATA_HOME="$E2E_TMP/runtime-offline-helm/data"
    helm repo add crossplane "$ADDONS_E2E_CROSSPLANE_REPOSITORY_URL" --force-update
    # Only the disposable copy gets a lock matching the local repository URL.
    # The normal build below re-resolves that exact lock and checks every input.
    helm dependency update "$build_root/charts/runtime"
    make -C "$build_root" build CHART_VERSION="$version"
  ) || status=$?
  addons_e2e_stop_crossplane_repository
  [ "$status" -eq 0 ] || return "$status"
  ADDONS_E2E_RUNTIME_PACKAGE="$build_root/_dist/runtime-$version.tgz"
  [ -f "$ADDONS_E2E_RUNTIME_PACKAGE" ] \
    || fail "runtime build did not produce $ADDONS_E2E_RUNTIME_PACKAGE"
}

addons_e2e_build_and_push_charts() {
  local oci_root=${1%/}
  addons_e2e_load_versions
  require_cmd make helm
  [ -d "$ADDON_RUNTIME_ROOT" ] || fail "local runtime checkout is required at $ADDON_RUNTIME_ROOT"
  [ -d "$ADDON_API_ROOT" ] || fail "local api checkout is required at $ADDON_API_ROOT"
  [ -d "$ADDON_PROVIDER_HELM_ROOT" ] \
    || fail "local provider-helm checkout is required at $ADDON_PROVIDER_HELM_ROOT"

  addons_e2e_build_runtime_chart "$ADDONS_E2E_RUNTIME_VERSION"
  make -C "$ADDON_API_ROOT" build CHART_VERSION="$ADDONS_E2E_API_VERSION"
  make -C "$ADDON_PROVIDER_HELM_ROOT" build \
    CHART_VERSION="$ADDONS_E2E_PROVIDER_HELM_VERSION"
  local packages=(
    "$ADDONS_E2E_RUNTIME_PACKAGE"
    "$ADDON_API_ROOT/_dist/api-$ADDONS_E2E_API_VERSION.tgz"
    "$ADDON_PROVIDER_HELM_ROOT/_dist/provider-helm-$ADDONS_E2E_PROVIDER_HELM_VERSION.tgz"
  )
  local package
  for package in "${packages[@]}"; do
    [ -f "$package" ] || fail "Addon chart build did not produce $package"
    helm push "$package" "$oci_root" --plain-http
  done
}

addons_e2e_install_chart_stack() {
  local pull_root=${1%/}
  local provider_repository=${2%/}
  ADDONS_CHARTS_URL="$pull_root" \
    ADDONS_PLAIN_HTTP=1 \
    ADDONS_PROVIDER_HELM_REPOSITORY="$provider_repository" \
    ADDONS_VERSIONS_FILE="$ADDONS_E2E_VERSIONS_FILE" \
    bash "$E2E_REPO_ROOT/install-addons.sh" \
      --providers helm --values "$E2E_REPO_ROOT/addons/values/quickstart.yaml"
}

addons_e2e_registry_http_ready() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 \
    "http://127.0.0.1:$ADDONS_E2E_REGISTRY_LOCAL_PORT/v2/") || return 1
  [ "$code" = 200 ]
}

addons_e2e_start_registry() {
  require_cmd kubectl curl
  kind_load_image "$ADDONS_E2E_REGISTRY_IMAGE"
  ADDONS_E2E_REGISTRY_CREATED=1
  kubectl apply -f - << EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $ADDONS_E2E_REGISTRY_NAMESPACE
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: chart-registry
  namespace: $ADDONS_E2E_REGISTRY_NAMESPACE
spec:
  replicas: 1
  selector:
    matchLabels:
      app: chart-registry
  template:
    metadata:
      labels:
        app: chart-registry
    spec:
      containers:
        - name: registry
          image: $ADDONS_E2E_REGISTRY_IMAGE
          imagePullPolicy: IfNotPresent
          ports:
            - containerPort: 5000
---
apiVersion: v1
kind: Service
metadata:
  name: chart-registry
  namespace: $ADDONS_E2E_REGISTRY_NAMESPACE
spec:
  selector:
    app: chart-registry
  ports:
    - port: 5000
      targetPort: 5000
EOF
  kubectl -n "$ADDONS_E2E_REGISTRY_NAMESPACE" wait \
    --for=condition=Available deployment/chart-registry --timeout=5m
  start_tcp_port_forward "$ADDONS_E2E_REGISTRY_NAMESPACE" \
    service/chart-registry "$ADDONS_E2E_REGISTRY_LOCAL_PORT" 5000
  wait_for 60 addons_e2e_registry_http_ready \
    || fail "isolated OCI registry did not answer HTTP /v2/ within 60s"
}

addons_e2e_cleanup() {
  set +e
  addons_e2e_stop_crossplane_repository
  if [ "${E2E_KEEP:-0}" != 1 ] && [ "${ADDONS_E2E_REGISTRY_CREATED:-0}" = 1 ] \
    && command -v kubectl > /dev/null 2>&1; then
    kubectl delete namespace "$ADDONS_E2E_REGISTRY_NAMESPACE" \
      --ignore-not-found --wait=true --timeout=120s > /dev/null 2>&1
  fi
  ADDONS_E2E_REGISTRY_CREATED=0
}

scenario_addons() {
  addons_e2e_scenario
}

addons_e2e_scenario() {
  cli_env
  addons_e2e_start_registry
  local pull_root="oci://127.0.0.1:$ADDONS_E2E_REGISTRY_LOCAL_PORT/$ADDONS_E2E_CHANNEL"
  local provider_repository="oci://chart-registry.$ADDONS_E2E_REGISTRY_NAMESPACE.svc:5000/$ADDONS_E2E_CHANNEL"
  addons_e2e_build_and_push_charts "$pull_root"
  addons_e2e_install_chart_stack "$pull_root" "$provider_repository"

  platform_cli_endpoint
  BUSYBOX_IMAGE="$BUSYBOX_IMAGE" \
    python3 "$E2E_REPO_ROOT/_tests/addons_e2e_client.py" \
      --app "$ADDONS_E2E_APP" --addon "$ADDONS_E2E_ADDON" \
      --workdir "$E2E_TMP/addons-client" \
      --provider-repository "$provider_repository"
  stop_port_forward
  log "Addon CLI journey passed for $ADDONS_E2E_APP/$ADDONS_E2E_ADDON"
}
