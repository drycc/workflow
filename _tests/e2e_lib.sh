#!/usr/bin/env bash
# Shared helpers for the Workflow platform E2E suite.
#
# This file is sourced by platform-e2e.sh. It intentionally does not enable
# `set -e`; the orchestrator owns shell options.

if [ -z "${E2E_TMP:-}" ]; then
  E2E_TMP=$(mktemp -d "${TMPDIR:-/tmp}/drycc-platform-e2e.XXXXXX")
  # shellcheck disable=SC2034  # read by platform-e2e.sh --list
  E2E_TMP_OWNED=1
fi
mkdir -p "$E2E_TMP/bin"
# cli.sh runs as a child process and needs the same run directory.
export E2E_TMP

# Repository root derived from this file's location, so the library never
# depends on the caller exporting REPO_ROOT (the unit tests source it too).
E2E_REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

log() { printf '\033[32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARN: %s\033[0m\n' "$*" >&2; }
# die: report and stop without collecting diagnostics (used when there is no
# cluster to inspect yet). fail additionally dumps diagnostics.
die() {
  printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2
  exit 1
}
fail() {
  printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2
  dump_diagnostics
  exit 1
}

require_cmd() {
  local name
  for name in "$@"; do
    if ! command -v "$name" > /dev/null 2>&1; then
      fail "required command not found: $name"
    fi
  done
}

# wait_for <timeout-seconds> <command...>
wait_for() {
  local timeout=$1
  shift
  local deadline=$((SECONDS + timeout))
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      return 1
    fi
    sleep 2
  done
}

# e2e_cluster_name: fixed name for reuse runs, unique per-invocation otherwise.
# When the agent-cleanup journal is active the unique name embeds the run UUID:
# the host-side reaper reclaims exactly the kind clusters whose names carry
# the owning run's UUID, so a CI SIGKILL cannot leave the cluster orphaned.
# The prefix is short because the node container name (<cluster>-control-plane)
# is also the node hostname and must stay within the kernel's 64-char limit.
e2e_cluster_name() {
  if [ "${E2E_REUSE:-0}" = "1" ]; then
    printf 'drycc-platform-e2e-dev\n'
  elif [ -n "${AGENT_CLEANUP_RUN_UUID:-}" ]; then
    printf 'drycc-e2e-%s\n' "$AGENT_CLEANUP_RUN_UUID"
  else
    printf 'drycc-platform-e2e-%s-%s\n' "$$" "$(date +%s)"
  fi
}

# Fixed release namespace the umbrella chart installs into (Task 2+). It is
# not configurable: install_drycc and the charts' namespace-local references
# hardcode it.
PLATFORM_NAMESPACE=drycc

# Envoy Gateway is installed outside the umbrella, mirroring install_gateway:
# CRDs, controller in GatewayNamespace mode, GatewayClass/eg and EnvoyProxy/eg.
# EG_CHARTS_URL makes the OCI chart registry configurable (point it at a
# mirror when docker.io is unreachable; helm has no registry-mirror mechanism).
ENVOY_GATEWAY_VERSION=${ENVOY_GATEWAY_VERSION:-v1.10.0}
EG_CHARTS_URL=${EG_CHARTS_URL:-oci://docker.io/envoyproxy}
EG_NAMESPACE=envoy-gateway-system

# Images for the EG control plane and the managed Envoy data plane. They are
# preloaded into kind because cluster-node registry egress can differ from the
# host's. EG_ENVOY_IMAGE pins the data plane by tag (podman save rewrites the
# manifest, so a digest-pinned reference cannot resolve from a preloaded
# archive); the EnvoyProxy below sets it explicitly. Override it together with
# ENVOY_GATEWAY_VERSION.
EG_CONTROLLER_IMAGE=${EG_CONTROLLER_IMAGE:-docker.io/envoyproxy/gateway:$ENVOY_GATEWAY_VERSION}
EG_ENVOY_IMAGE=${EG_ENVOY_IMAGE:-docker.io/envoyproxy/envoy:distroless-v1.40.2}

# App creation reconciles an Issuer even with the self-signed issuer, so both
# profiles need the complete cert-manager chart before the umbrella install.
# The chart is the upstream OCI release, matching install.sh's pin.
CERT_MANAGER_CHART_URL=${CERT_MANAGER_CHART_URL:-oci://quay.io/jetstack/charts/cert-manager}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.22.0}

# Throwaway Gateway the preflight scenario applies to prove EG programs a data
# plane in the platform namespace. The umbrella chart owns the real
# Gateway/drycc-gateway from Task 2; preflight removes this one again.
PREFLIGHT_GATEWAY_NAME=drycc-platform-e2e-preflight

# ------------------------------------------------------- install helpers

# kind_load_retry <archive>: kind load image-archive with bounded retries
# (Gateway/Registry/Passport harness convention).
kind_load_retry() {
  local archive=$1
  local attempt
  for attempt in 1 2 3; do
    if kind load image-archive "$archive" --name "$CLUSTER"; then
      return 0
    fi
    warn "kind load failed, retry $attempt/3"
    sleep 3
  done
  return 1
}

# kind_load_image <image>: refresh non-digest mutable :canary, :latest, and
# :latest-* tags on every run, but pull normal versioned tags and every
# digest-pinned reference only when absent, regardless of its tag. Chart and
# image versions must agree because a
# stale mutable image can lack behavior required by the published chart.
# Load into this run's kind cluster so pods never depend on in-cluster registry
# egress. `kind load docker-image` shells out to the docker CLI for the host-side
# inspect/save even under the podman provider, so save a docker-archive with
# podman and load that instead.
kind_load_image() {
  local image=$1
  log "preload image $image into kind cluster $CLUSTER"
  case "$image" in
    *@sha256:*)
      podman image exists "$image" || podman pull "$image"
      ;;
    *:canary|*:latest|*:latest-*)
      podman pull "$image"
      ;;
    *)
      podman image exists "$image" || podman pull "$image"
      ;;
  esac
  local archive
  archive="$E2E_TMP/$(printf '%s' "$image" | tr '/:@' '___').tar"
  podman save --format docker-archive -o "$archive" "$image" > /dev/null
  kind_load_retry "$archive"
  rm -f "$archive"
}

install_gateway_crds() {
  log "render Gateway API standard-channel + Envoy Gateway CRDs (EG $ENVOY_GATEWAY_VERSION)"
  helm template envoy-gateway-crds "$EG_CHARTS_URL/gateway-crds-helm" \
    --version "$ENVOY_GATEWAY_VERSION" \
    --set crds.gatewayAPI.enabled=true \
    --set crds.gatewayAPI.channel=standard \
    --set crds.envoyGateway.enabled=true \
    > "$E2E_TMP/gateway-crds.yaml"
  # Rendered CRDs exceed the 1MB helm release Secret limit, so they are
  # applied with server-side apply, not helm-installed (Workflow install.sh
  # pattern).
  kubectl apply --server-side --force-conflicts -f "$E2E_TMP/gateway-crds.yaml"
  # The platform Gateway uses a ListenerSet (Workflow gateway chart); a
  # standard channel without that CRD is a product gap, not a harness skip.
  if ! kubectl get crd listenersets.gateway.networking.k8s.io > /dev/null 2>&1; then
    warn "Gateway API CRDs present after apply:"
    kubectl get crd -o name | grep 'gateway.networking.k8s.io' >&2 || true
    fail "ListenerSet CRD missing from the standard channel bundled by EG $ENVOY_GATEWAY_VERSION"
  fi
  log "ListenerSet CRD present"
}

install_envoy_gateway() {
  log "install Envoy Gateway $ENVOY_GATEWAY_VERSION (GatewayNamespace mode)"
  # The certgen hook Job and the controller run this image; preload it so the
  # install never waits on in-cluster docker.io egress.
  kind_load_image "$EG_CONTROLLER_IMAGE"
  # The chart's bundled crds/ subchart is install-only and never upgrades
  # CRDs; install_gateway_crds owns the CRDs, so it stays disabled.
  helm upgrade --install envoy-gateway "$EG_CHARTS_URL/gateway-helm" \
    --version "$ENVOY_GATEWAY_VERSION" \
    -n "$EG_NAMESPACE" --create-namespace \
    --set crds.enabled=false \
    --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
    --wait --timeout 300s
}

install_gateway_class() {
  log "apply EnvoyProxy/eg and GatewayClass/eg (ClusterIP data-plane Service)"
  # Every Gateway that uses this class (the platform Gateway and the
  # Controller-created per-app Gateways) gets its own data-plane Deployment in
  # its namespace. Preload the data-plane image so none needs node egress.
  kind_load_image "$EG_ENVOY_IMAGE"
  # No MetalLB in kind: the data-plane Service is ClusterIP and the suite
  # reaches it through port-forward. EnvoyProxy is applied BEFORE the
  # GatewayClass: EG v1.10 evaluates parametersRef only on GatewayClass
  # events, so a GatewayClass created first can stick at Accepted=False
  # (InvalidParameters) until it is touched again (install.sh 294a2e8c).
  # container.image pins the data plane by tag (see EG_ENVOY_IMAGE) so the
  # preloaded archive resolves without in-cluster registry egress.
  kubectl apply --server-side -f - << EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: eg
  namespace: $EG_NAMESPACE
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 1
        container:
          image: $EG_ENVOY_IMAGE
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {cpu: 500m, memory: 512Mi}
        # App ResourceQuotas require limits on every container. The EG
        # shutdown-manager sidecar has requests but no defaults for limits.
        patch:
          type: StrategicMerge
          value:
            spec:
              template:
                spec:
                  containers:
                  - name: shutdown-manager
                    resources:
                      limits: {cpu: 100m, memory: 64Mi}
      # In GatewayNamespace mode EG otherwise names the Service after the
      # Gateway, which is also the app id and the Controller backend Service.
      envoyService:
        name: drycc-envoy
        type: ClusterIP
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: eg
    namespace: $EG_NAMESPACE
EOF
}

# install_cert_manager mirrors install.sh: CRDs, controller, webhook, cainjector,
# and Gateway API support are all required before an app can be created. Render
# and preload every image first because the kind node may lack registry egress.
install_cert_manager() {
  log "install cert-manager with Gateway API support"
  helm template cert-manager "$CERT_MANAGER_CHART_URL" \
    --version "$CERT_MANAGER_VERSION" \
    --namespace cert-manager \
    --set clusterResourceNamespace=drycc \
    --set config.gatewayAPI.enabled=true \
    --set crds.enabled=true \
    > "$E2E_TMP/cert-manager-rendered.yaml" \
    || fail "helm template failed for cert-manager"
  local images
  images=$(umbrella_image_list "$E2E_TMP/cert-manager-rendered.yaml")
  printf '%s\n' "$images" > "$E2E_TMP/cert-manager-images.txt"
  if [ "${E2E_PRELOAD:-1}" = "0" ]; then
    warn "E2E_PRELOAD=0: not preloading cert-manager images; the kind node needs registry egress"
  else
    local image
    while IFS= read -r image; do
      [ -n "$image" ] || continue
      kind_load_image "$image"
    done <<< "$images"
  fi
  helm upgrade --install cert-manager "$CERT_MANAGER_CHART_URL" \
    --version "$CERT_MANAGER_VERSION" \
    --namespace cert-manager \
    --create-namespace \
    --set clusterResourceNamespace=drycc \
    --set config.gatewayAPI.enabled=true \
    --set crds.enabled=true \
    --wait \
    || fail "helm upgrade --install of cert-manager failed"
}

# apply_preflight_gateway: a minimal Gateway in the fixed platform namespace,
# proving EG can program a data plane where the umbrella chart will run. It is
# throwaway: the scenario deletes it again and Task 2's umbrella owns the real
# Gateway/drycc-gateway.
apply_preflight_gateway() {
  log "apply preflight Gateway/$PREFLIGHT_GATEWAY_NAME in $PLATFORM_NAMESPACE"
  # Creating the Gateway spawns the Envoy data plane; preload its image for
  # the same egress reason as the controller (observed live: node DNS for
  # registry-1.docker.io times out while host pulls work).
  kind_load_image "$EG_ENVOY_IMAGE"
  kubectl create namespace "$PLATFORM_NAMESPACE" --dry-run=client -o yaml \
    | kubectl apply -f -
  kubectl apply --server-side -f - << EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: $PREFLIGHT_GATEWAY_NAME
  namespace: $PLATFORM_NAMESPACE
spec:
  gatewayClassName: eg
  listeners:
  - name: http-80
    protocol: HTTP
    port: 80
EOF
}

# remove_preflight_gateway: delete the throwaway Gateway so a reused cluster
# never carries it into Task 2's umbrella install.
remove_preflight_gateway() {
  log "delete preflight Gateway/$PREFLIGHT_GATEWAY_NAME"
  kubectl -n "$PLATFORM_NAMESPACE" delete gateway "$PREFLIGHT_GATEWAY_NAME" \
    --ignore-not-found > /dev/null
}

# ------------------------------------------- Gateway API status check steps
# Each helper is one bounded poll step for wait_for: silent, non-zero until
# the condition holds. There are no fixed sleeps.

gatewayclass_accepted() {
  [ "$(kubectl get gatewayclass eg \
    -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2> /dev/null)" = "True" ]
}

preflight_gateway_accepted_programmed() {
  local accepted programmed
  accepted=$(kubectl -n "$PLATFORM_NAMESPACE" get gateway "$PREFLIGHT_GATEWAY_NAME" \
    -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2> /dev/null)
  programmed=$(kubectl -n "$PLATFORM_NAMESPACE" get gateway "$PREFLIGHT_GATEWAY_NAME" \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2> /dev/null)
  [ "$accepted" = "True" ] && [ "$programmed" = "True" ]
}

# preflight_envoy_dataplane_ready: the Envoy data plane is discovered by the
# owning-gateway label, never by a guessed name. Ready means: Deployment
# Available and the Service has at least one ready endpoint address.
preflight_envoy_dataplane_ready() {
  local selector="gateway.envoyproxy.io/owning-gateway-name=$PREFLIGHT_GATEWAY_NAME"
  local deploy svc
  deploy=$(kubectl -n "$PLATFORM_NAMESPACE" get deployment -l "$selector" -o name 2> /dev/null)
  [ -n "$deploy" ] || return 1
  svc=$(kubectl -n "$PLATFORM_NAMESPACE" get service -l "$selector" -o name 2> /dev/null)
  [ -n "$svc" ] || return 1
  kubectl -n "$PLATFORM_NAMESPACE" wait --for=condition=Available "$deploy" --timeout=5s \
    > /dev/null 2>&1 || return 1
  kubectl -n "$PLATFORM_NAMESPACE" get endpoints -l "$selector" -o json 2> /dev/null \
    | python3 -c '
import json, sys
for ep in json.load(sys.stdin).get("items", []):
    for subset in ep.get("subsets", []):
        if subset.get("addresses"):
            sys.exit(0)
sys.exit(1)
'
}

# -------------------------------------------------- platform install helpers

# Test domain the umbrella is installed with. It must match
# global.platformDomain in _tests/values-core.yaml and values-extended.yaml
# (the unit tests assert the files stay in sync). Nothing outside the cluster
# resolves it, so the harness maps the public platform hostname to its local
# port-forward in the hosts file the CLI resolver reads.
PLATFORM_DOMAIN=${PLATFORM_DOMAIN:-example.test}

# Local ports the harness forwards the platform data-plane Service to: the TLS
# listener and the plaintext listener that only redirects.
PLATFORM_TLS_LOCAL_PORT=${PLATFORM_TLS_LOCAL_PORT:-18443}
PLATFORM_HTTP_LOCAL_PORT=${PLATFORM_HTTP_LOCAL_PORT:-18081}

# Hosts file the CLI resolves the platform hostname through; override it so the
# harness unit tests never touch the developer's /etc/hosts.
PLATFORM_HOSTS_FILE=${PLATFORM_HOSTS_FILE:-/etc/hosts}

# Hostnames this run appended to PLATFORM_HOSTS_FILE, removed again by cleanup.
PLATFORM_HOSTNAME_ADDED=

# Component charts come from the publish pipeline's testing channel, exactly
# as install.sh resolves them. DRYCC_CHARTS_URL points at a mirror when
# registry.drycc.dev is unreachable.
DRYCC_CHARTS_URL=${DRYCC_CHARTS_URL:-oci://registry.drycc.dev/drycc/charts-testing}

# Core drops only the optional observability charts from the generated umbrella.
# Quickwit stays: the Controller release pipeline writes application logs to its
# indexer. Remove both Chart.yaml entries and downloaded .tgz files because Helm
# renders every chart present in charts/ whether or not Chart.yaml lists it.
OBSERVABILITY_CHARTS="fluentbit grafana victoriametrics"

# Images the harness installs outside the umbrella charts. The umbrella image
# list also records the on-demand filer; busybox serves the DNS and RWX probes.
BUSYBOX_IMAGE=${BUSYBOX_IMAGE:-docker.io/library/busybox:1.37}
FILER_IMAGE=${FILER_IMAGE:-registry.drycc.dev/drycc/filer:canary}
IMAGEBUILDER_IMAGE=${IMAGEBUILDER_IMAGE:-registry.drycc.dev/drycc/imagebuilder:canary}
# Optional local Controller image used by acceptance against a sibling source
# checkout. generate_install_values translates it into a separate values file.
CONTROLLER_IMAGE=${CONTROLLER_IMAGE:-}
CONTROLLER_VALUE_ARGS=()

# The ReadWriteMany StorageClass the Controller's csi volume type requests
# (controller.appStorageClass in the values files). The upstream csi-s3 chart
# dynamically provisions buckets/prefixes in the platform's RustFS and mounts
# them with GeeseFS over FUSE, which works in rootless kind's user namespace.
RWX_STORAGE_CLASS=s3-rwx
CSI_S3_CHART_VERSION=${CSI_S3_CHART_VERSION:-0.43.7}
CSI_S3_REPO_NAME=csi-s3
CSI_S3_REPO_URL=${CSI_S3_REPO_URL:-https://yandex-cloud.github.io/k8s-csi-s3/charts}
CSI_S3_RELEASE=csi-s3
CSI_S3_NAMESPACE=kube-system
CSI_S3_PROVISIONER=ru.yandex.s3.csi
CSI_S3_SECRET_NAME=csi-s3-secret
CSI_S3_MOUNT_OPTIONS="--memory-limit 512 --dir-mode 0777 --file-mode 0666 --no-systemd"
RWX_PROBE_POD=drycc-platform-e2e-rwx-probe

# Throwaway pod that proves the Passport name resolves from inside the
# cluster. It runs the preloaded busybox image because the umbrella is not
# installed yet when the rewrite is added.
DNS_PROBE_POD=drycc-platform-e2e-dns-probe

# strip_observability_dependencies <Chart.yaml>: print the manifest without
# the observability dependency entries. Pure (stdout only) so the unit tests
# can pin the generated core chart's dependency set.
strip_observability_dependencies() {
  awk -v names="$OBSERVABILITY_CHARTS" '
    BEGIN { n = split(names, list, " "); for (i = 1; i <= n; i++) drop[list[i]] = 1 }
    /^- name: / { dropping = ($3 in drop); if (!dropping) print; next }
    dropping && /^[[:space:]]/ { next }
    { dropping = 0; print }
  ' "$1"
}

# umbrella_image_list <rendered-manifest>: unique container images referenced
# by a helm template render, one per line, sorted.
umbrella_image_list() {
  grep -E '^[[:space:]]+image:[[:space:]]*[^[:space:]]' "$1" \
    | sed -E 's/^[[:space:]]*image:[[:space:]]*//' \
    | tr -d "\"'" \
    | sed -E 's/[[:space:]]+$//' \
    | sort -u
}

# generate_umbrella: build the installable chart under $E2E_TMP/umbrella from
# the working tree, exactly as the publish pipeline does: substitute the OCI
# chart repository, drop the observability dependencies for core, and resolve
# the wildcard dependency versions with helm.
generate_umbrella() {
  local profile=${E2E_UMBRELLA_DEPENDENCY_PROFILE:-$PROFILE}
  local dst="$E2E_TMP/umbrella"
  log "generate umbrella chart from charts/workflow (dependency profile $profile, charts $DRYCC_CHARTS_URL)"
  rm -rf "$dst"
  mkdir -p "$dst"
  cp -R "$E2E_REPO_ROOT/charts/workflow/." "$dst/"
  sed -i "s#{{repository}}#$DRYCC_CHARTS_URL#g" "$dst/Chart.yaml"
  if grep -q '{{repository}}' "$dst/Chart.yaml"; then
    fail "charts/workflow/Chart.yaml still carries the {{repository}} placeholder after substitution"
  fi
  if [ "$profile" = "core" ]; then
    strip_observability_dependencies "$dst/Chart.yaml" > "$dst/Chart.yaml.tmp"
    mv "$dst/Chart.yaml.tmp" "$dst/Chart.yaml"
  fi
  # A charts/ directory left over from an earlier generation would make Helm
  # render charts this profile excludes.
  rm -rf "$dst/charts"
  if ! helm dependency update "$dst" > "$E2E_TMP/dependency-update.log" 2>&1; then
    cat "$E2E_TMP/dependency-update.log" >&2
    fail "helm dependency update failed for the generated umbrella chart"
  fi
  local chart
  if [ "$profile" = "core" ]; then
    for chart in $OBSERVABILITY_CHARTS; do
      rm -f "$dst/charts/$chart"-*.tgz
      if grep -qx -- "- name: $chart" "$dst/Chart.yaml"; then
        fail "the generated core Chart.yaml still lists $chart"
      fi
    done
  fi
  # Record what the wildcard versions resolved to; dependency drift is a
  # known risk, so every run reports the exact chart versions it installed.
  helm dependency list "$dst" > "$E2E_TMP/dependency-list.txt" 2>&1 || true
  (cd "$dst/charts" && ls -1 ./*.tgz 2> /dev/null) | sed 's#^\./##' \
    > "$E2E_TMP/resolved-charts.txt" || true
  log "resolved charts: $(tr '\n' ' ' < "$E2E_TMP/resolved-charts.txt")"
}

# generate_full_umbrella: explicitly regenerate the complete dependency set for
# the extended full-umbrella scenario. The initial install in PROFILE=extended
# deliberately uses the core dependency set, so this helper must not rely on the
# scenario profile to decide whether observability is stripped.
generate_full_umbrella() {
  E2E_UMBRELLA_DEPENDENCY_PROFILE=extended generate_umbrella
  local chart
  local charts="builder imagebuilder controller fluentbit gateway quickwit valkey storage grafana database registry passport victoriametrics"
  for chart in $charts; do
    grep -qx -- "- name: $chart" "$E2E_TMP/umbrella/Chart.yaml" \
      || fail "the generated full umbrella does not list dependency $chart"
    ls "$E2E_TMP/umbrella/charts/$chart"-*.tgz > /dev/null 2>&1 \
      || fail "the generated full umbrella has no downloaded chart for $chart"
  done
  cp "$E2E_TMP/dependency-list.txt" "$E2E_TMP/full-umbrella-dependency-list.txt" \
    || fail "could not record the full umbrella dependency versions"
  cp "$E2E_TMP/resolved-charts.txt" "$E2E_TMP/full-umbrella-resolved-charts.txt" \
    || fail "could not record the full umbrella chart archives"
  log "full umbrella contains the complete dependency set, including $OBSERVABILITY_CHARTS"
}

# generate_install_values: write $E2E_TMP/values.yaml from the tracked profile
# values, replacing the empty adminPassword placeholder with a runtime
# password. No real credential is ever committed; E2E_PASSPORT_ADMIN_PASSWORD
# makes it explicit (and reusable) across runs.
generate_install_values() {
  local src="$E2E_REPO_ROOT/_tests/values-$PROFILE.yaml"
  local admin_password=${E2E_PASSPORT_ADMIN_PASSWORD:-}
  [ -f "$src" ] || fail "missing values file: $src"
  if [ -z "$admin_password" ]; then
    admin_password=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))') \
      || fail "could not generate the Passport admin password"
  fi
  python3 - "$src" "$E2E_TMP/values.yaml" "$admin_password" << 'PY' \
    || fail "could not inject the runtime Passport admin password into $src"
import sys

src, dst, password = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(src).read().splitlines(True)
out, replaced = [], 0
for line in lines:
    if line.rstrip("\n") == '  adminPassword: ""':
        out.append('  adminPassword: "%s"\n' % password.replace("\\", "\\\\").replace('"', '\\"'))
        replaced += 1
    else:
        out.append(line)
if replaced != 1:
    sys.exit("expected exactly one adminPassword placeholder, found %d" % replaced)
open(dst, "w").writelines(out)
PY
  chmod 600 "$E2E_TMP/values.yaml"
  CONTROLLER_VALUE_ARGS=()
  if [ -n "$CONTROLLER_IMAGE" ]; then
    python3 - "$CONTROLLER_IMAGE" "$E2E_TMP/controller-image-values.yaml" << 'PY' \
      || fail "CONTROLLER_IMAGE must be <registry>/<org>/controller:<tag>"
import sys

image, dst = sys.argv[1:]
slash = image.rfind("/")
colon = image.rfind(":")
if colon <= slash:
    sys.exit("Controller image must include an explicit tag")
repository = image[:colon]
parts = repository.split("/")
if len(parts) < 3 or parts[-1] != "controller":
    sys.exit("Controller image must end in /controller:<tag>")
registry = parts[0]
org = "/".join(parts[1:-1])
tag = image[colon + 1:]
if not registry or not org or not tag:
    sys.exit("Controller image registry, org, and tag must not be empty")
with open(dst, "w", encoding="utf-8") as stream:
    stream.write("controller:\n")
    stream.write(f"  imageRegistry: {registry}\n")
    stream.write(f"  imageOrg: {org}\n")
    stream.write(f"  imageTag: {tag}\n")
PY
    CONTROLLER_VALUE_ARGS=(--values "$E2E_TMP/controller-image-values.yaml")
  fi
  log "generated install values for profile $PROFILE"
}

# preload_umbrella_images: render the umbrella and load every image it
# references into kind, so no pod depends on node registry egress. E2E_PRELOAD=0
# skips the load (the node then needs registry.drycc.dev/docker.io egress).
preload_umbrella_images() {
  helm template drycc "$E2E_TMP/umbrella" -n "$PLATFORM_NAMESPACE" \
    --values "$E2E_TMP/values.yaml" "${CONTROLLER_VALUE_ARGS[@]}" \
    > "$E2E_TMP/umbrella-rendered.yaml" \
    || fail "helm template failed for the generated umbrella chart"
  local images
  # On-demand workload images are not rendered container image fields: the
  # Controller starts a filer Deployment and the Builder starts imagebuilder
  # Jobs. Preload both so those workloads never depend on node registry egress.
  images=$(umbrella_image_list "$E2E_TMP/umbrella-rendered.yaml")
  images=$(printf '%s\n%s\n%s\n' "$images" "$FILER_IMAGE" "$IMAGEBUILDER_IMAGE" | sed '/^$/d' | sort -u)
  printf '%s\n' "$images" > "$E2E_TMP/images.txt"
  log "umbrella renders $(grep -c '^kind:' "$E2E_TMP/umbrella-rendered.yaml") objects and $(printf '%s\n' "$images" | wc -l) images"
  if [ "${E2E_PRELOAD:-1}" = "0" ]; then
    warn "E2E_PRELOAD=0: not preloading images; the kind node needs registry egress"
    return 0
  fi
  local image
  while IFS= read -r image; do
    [ -n "$image" ] || continue
    kind_load_image "$image"
  done <<< "$images"
}

# install_umbrella: install the generated chart into the fixed platform
# namespace with the runtime values and a long --wait (Patroni and RustFS take
# minutes to form on one node).
install_umbrella() {
  generate_install_values
  preload_umbrella_images
  # Record the wildcard dependency versions the chart resolved to: umbrella
  # drift is a known risk, so every run reports them.
  helm dependency list "$E2E_TMP/umbrella" > "$E2E_TMP/dependency-list.txt" 2>&1 || true
  log "helm upgrade --install drycc $E2E_TMP/umbrella -n $PLATFORM_NAMESPACE --wait --timeout 30m"
  local start=$SECONDS
  helm upgrade --install drycc "$E2E_TMP/umbrella" \
    -n "$PLATFORM_NAMESPACE" --create-namespace \
    --values "$E2E_TMP/values.yaml" "${CONTROLLER_VALUE_ARGS[@]}" \
    --wait --timeout 30m \
    || fail "helm upgrade --install of the umbrella chart failed"
  log "umbrella install took $((SECONDS - start))s"
  helm list -n "$PLATFORM_NAMESPACE" > "$E2E_TMP/helm-list.txt" 2>&1 || true
  cat "$E2E_TMP/helm-list.txt"
}

# upgrade_umbrella: run the documented in-place upgrade against the chart and
# runtime values already generated for this run. In particular, do not regenerate
# values here: an empty adminPassword placeholder must not produce a new password
# between the full-umbrella and upgrade scenarios.
upgrade_umbrella() {
  [ -f "$E2E_TMP/umbrella/Chart.yaml" ] \
    || fail "the generated umbrella chart is missing; generate it before upgrading"
  [ -f "$E2E_TMP/values.yaml" ] \
    || fail "the runtime umbrella values are missing; install before upgrading"
  local -a wait_args=(--wait)
  if [ "${1:-}" = "--no-resource-wait" ]; then
    wait_args=()
  fi
  log "helm upgrade drycc $E2E_TMP/umbrella -n $PLATFORM_NAMESPACE with the existing runtime values"
  local start=$SECONDS
  helm upgrade drycc "$E2E_TMP/umbrella" \
    -n "$PLATFORM_NAMESPACE" \
    --values "$E2E_TMP/values.yaml" "${CONTROLLER_VALUE_ARGS[@]}" \
    "${wait_args[@]}" --timeout 30m \
    || fail "helm upgrade of the umbrella chart failed"
  log "umbrella upgrade took $((SECONDS - start))s"
  helm list -n "$PLATFORM_NAMESPACE" > "$E2E_TMP/upgrade-helm-list.txt" 2>&1 || true
  cat "$E2E_TMP/upgrade-helm-list.txt"
}

# use_test_issuer: kind has no public ingress, so the chart's ACME HTTP01 Issuer
# cannot complete. Preserve the chart-owned Certificate and its issuerRef, but
# replace Issuer/drycc-issuer with a same-name selfSigned Issuer for this test.
# Any ACME CertificateRequest/Order is removed so issuance restarts cleanly.
use_test_issuer() {
  log "replace ACME Issuer/drycc-issuer with a test-only selfSigned Issuer"
  kubectl -n "$PLATFORM_NAMESPACE" delete issuer drycc-issuer --ignore-not-found \
    || fail "could not remove the chart's ACME Issuer/drycc-issuer"
  kubectl -n "$PLATFORM_NAMESPACE" delete certificaterequest,order \
    -l cert-manager.io/certificate-name=drycc-tls --ignore-not-found \
    || fail "could not remove stale ACME requests for Certificate/drycc-tls"
  kubectl apply -f - << EOF
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: drycc-issuer
  namespace: $PLATFORM_NAMESPACE
spec:
  selfSigned: {}
EOF
}

# enable_tls: preserve the run's generated credentials, switch the issuer from
# the default selfSigned to acme, and let the gateway chart render its own
# Certificate and Issuer. The test issuer is substituted only after Helm has
# created that chart wiring.
enable_tls() {
  local values="$E2E_TMP/values.yaml"
  [ -f "$values" ] || fail "runtime values are missing; install before enabling TLS"
  python3 - "$values" << 'PY' || fail "could not switch global.certificateIssuer to acme in $values"
import sys

path = sys.argv[1]
lines = open(path).read().splitlines(True)
out, replaced = [], 0
for line in lines:
    if line.rstrip("\n") == "  certificateIssuer: selfSigned":
        out.append("  certificateIssuer: acme\n")
        replaced += 1
    else:
        out.append(line)
if replaced != 1:
    sys.exit("expected exactly one certificateIssuer: selfSigned entry, found %d" % replaced)
open(path, "w").writelines(out)
PY
  # Waiting for all resources here would wait forever for public ACME on kind.
  # Omit Helm's resource wait so the chart-created ACME Issuer can be replaced;
  # scenario_tls then bounds the Certificate, Secret, and Gateway assertions.
  upgrade_umbrella --no-resource-wait
  use_test_issuer
}

# ensure_rwx_storage_class: the chart's storageClass.create path must have
# produced the class; if it did not (a chart values rename, a mirror chart),
# apply the same StorageClass directly instead of silently losing the RWX
# path. The provisioner is immutable, so a wrong class is deleted first.
ensure_rwx_storage_class() {
  if [ "$(kubectl get storageclass "$RWX_STORAGE_CLASS" \
    -o jsonpath='{.provisioner}' 2> /dev/null)" = "$CSI_S3_PROVISIONER" ]; then
    return 0
  fi
  warn "the csi-s3 chart did not create StorageClass/$RWX_STORAGE_CLASS; applying it directly"
  kubectl delete storageclass "$RWX_STORAGE_CLASS" --ignore-not-found > /dev/null
  kubectl apply -f - << EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: $RWX_STORAGE_CLASS
provisioner: $CSI_S3_PROVISIONER
parameters:
  mounter: geesefs
  options: "$CSI_S3_MOUNT_OPTIONS"
  csi.storage.k8s.io/provisioner-secret-name: $CSI_S3_SECRET_NAME
  csi.storage.k8s.io/provisioner-secret-namespace: $CSI_S3_NAMESPACE
  csi.storage.k8s.io/controller-publish-secret-name: $CSI_S3_SECRET_NAME
  csi.storage.k8s.io/controller-publish-secret-namespace: $CSI_S3_NAMESPACE
  csi.storage.k8s.io/node-stage-secret-name: $CSI_S3_SECRET_NAME
  csi.storage.k8s.io/node-stage-secret-namespace: $CSI_S3_NAMESPACE
  csi.storage.k8s.io/node-publish-secret-name: $CSI_S3_SECRET_NAME
  csi.storage.k8s.io/node-publish-secret-namespace: $CSI_S3_NAMESPACE
reclaimPolicy: Delete
EOF
  [ "$(kubectl get storageclass "$RWX_STORAGE_CLASS" \
    -o jsonpath='{.provisioner}' 2> /dev/null)" = "$CSI_S3_PROVISIONER" ] \
    || fail "StorageClass/$RWX_STORAGE_CLASS does not use the $CSI_S3_PROVISIONER provisioner"
}

# install_csi_s3_driver: install the upstream csi-s3 chart, preloading its
# images first. The provisioner creates a bucket/prefix per claim and the node
# DaemonSet mounts it with GeeseFS. The pinned chart names the provisioner
# StatefulSet csi-s3-provisioner and sets its serviceName to csi-provisioner-s3.
install_csi_s3_driver() {
  log "install csi-s3 $CSI_S3_CHART_VERSION in $CSI_S3_NAMESPACE (StorageClass/$RWX_STORAGE_CLASS)"
  helm repo add "$CSI_S3_REPO_NAME" "$CSI_S3_REPO_URL" --force-update > /dev/null \
    || fail "could not add the $CSI_S3_REPO_NAME Helm repository"
  helm repo update "$CSI_S3_REPO_NAME" > /dev/null \
    || fail "could not update the $CSI_S3_REPO_NAME Helm repository"

  # RustFS was installed and made Ready by the umbrella. Read its credentials
  # without logging them; only the helm upgrade receives the runtime values.
  require_cmd base64
  local access_key secret_key
  access_key=$(kubectl -n "$PLATFORM_NAMESPACE" get secret storage-creds \
    -o jsonpath='{.data.accesskey}' | base64 --decode) \
    || fail "could not read storage-creds accesskey"
  secret_key=$(kubectl -n "$PLATFORM_NAMESPACE" get secret storage-creds \
    -o jsonpath='{.data.secretkey}' | base64 --decode) \
    || fail "could not read storage-creds secretkey"
  [ -n "$access_key" ] && [ -n "$secret_key" ] \
    || fail "secret/storage-creds must contain non-empty accesskey and secretkey fields"

  # Render once to extract the exact image set. Credentials are deliberately
  # absent from this render and from the tracked values file.
  helm template "$CSI_S3_RELEASE" "$CSI_S3_REPO_NAME/csi-s3" \
    --version "$CSI_S3_CHART_VERSION" -n "$CSI_S3_NAMESPACE" \
    --values "$E2E_REPO_ROOT/_tests/csi-s3.yaml" \
    > "$E2E_TMP/csi-s3-rendered.yaml" \
    || fail "helm template failed for csi-s3 $CSI_S3_CHART_VERSION"
  local images image
  images=$(umbrella_image_list "$E2E_TMP/csi-s3-rendered.yaml")
  printf '%s\n' "$images" > "$E2E_TMP/csi-s3-images.txt"
  log "csi-s3 images: $(printf '%s\n' "$images" | tr '\n' ' ')"
  if [ "${E2E_PRELOAD:-1}" = "0" ]; then
    warn "E2E_PRELOAD=0: not preloading the csi-s3 images"
  else
    while IFS= read -r image; do
      [ -n "$image" ] || continue
      kind_load_image "$image"
    done <<< "$images"
  fi
  helm upgrade --install "$CSI_S3_RELEASE" "$CSI_S3_REPO_NAME/csi-s3" \
    --version "$CSI_S3_CHART_VERSION" -n "$CSI_S3_NAMESPACE" \
    --values "$E2E_REPO_ROOT/_tests/csi-s3.yaml" \
    --set-string "secret.accessKey=$access_key" \
    --set-string "secret.secretKey=$secret_key" \
    --wait --timeout 300s \
    || fail "csi-s3 $CSI_S3_CHART_VERSION install failed"
  kubectl -n "$CSI_S3_NAMESPACE" rollout status statefulset/csi-s3-provisioner --timeout=300s \
    || fail "csi-s3-provisioner did not become Ready within 300s"
  kubectl -n "$CSI_S3_NAMESPACE" rollout status daemonset/csi-s3 --timeout=300s \
    || fail "csi-s3 node plugin did not become Ready within 300s"
  ensure_rwx_storage_class
  log "csi-s3 provisioner and node plugin are Ready; StorageClass/$RWX_STORAGE_CLASS provisioner is $CSI_S3_PROVISIONER"
}

# install_rwx_storage: after the umbrella is Ready, install csi-s3 against its
# RustFS and prove the FUSE path with real Pod I/O, not merely a bound claim.
# Delete the probe Pod before its claim and verify provisioner PV cleanup.
install_rwx_storage() {
  install_csi_s3_driver
  kind_load_image "$BUSYBOX_IMAGE"

  local pvc=drycc-platform-e2e-rwx-probe pv
  local marker=drycc-platform-e2e-rwx-ok actual
  kubectl -n "$PLATFORM_NAMESPACE" delete pod "$RWX_PROBE_POD" \
    --ignore-not-found --wait=true --timeout=180s > /dev/null 2>&1
  kubectl -n "$PLATFORM_NAMESPACE" delete pvc "$pvc" \
    --ignore-not-found --wait=true --timeout=180s > /dev/null 2>&1
  kubectl apply -f - << EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $pvc
  namespace: $PLATFORM_NAMESPACE
spec:
  accessModes:
  - ReadWriteMany
  storageClassName: $RWX_STORAGE_CLASS
  resources:
    requests:
      storage: 1Mi
EOF
  wait_for 180 pvc_phase_bound "$PLATFORM_NAMESPACE" "$pvc" \
    || fail "the ReadWriteMany test claim did not bind to $RWX_STORAGE_CLASS within 180s"
  pv=$(kubectl -n "$PLATFORM_NAMESPACE" get pvc "$pvc" -o jsonpath='{.spec.volumeName}')
  log "ReadWriteMany test claim bound to PV ${pv:-unknown}"

  kubectl apply -f - << EOF
apiVersion: v1
kind: Pod
metadata:
  name: $RWX_PROBE_POD
  namespace: $PLATFORM_NAMESPACE
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  containers:
  - name: probe
    image: $BUSYBOX_IMAGE
    imagePullPolicy: IfNotPresent
    command: ["sh", "-c", "sleep 3600"]
    volumeMounts:
    - name: data
      mountPath: /data
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: $pvc
EOF
  wait_for 180 pod_ready "$PLATFORM_NAMESPACE" "$RWX_PROBE_POD" \
    || fail "the GeeseFS RWX probe Pod did not become Ready within 180s"
  kubectl -n "$PLATFORM_NAMESPACE" exec "$RWX_PROBE_POD" -- \
    sh -c "printf '%s\\n' '$marker' > /data/rwx-probe" \
    || fail "the GeeseFS RWX probe could not write its marker"
  actual=$(kubectl -n "$PLATFORM_NAMESPACE" exec "$RWX_PROBE_POD" -- \
    cat /data/rwx-probe) || fail "the GeeseFS RWX probe could not read its marker"
  [ "$actual" = "$marker" ] \
    || fail "the GeeseFS RWX probe read back an unexpected marker"
  log "GeeseFS RWX probe wrote and read back $actual from the mounted claim"

  kubectl -n "$PLATFORM_NAMESPACE" delete pod "$RWX_PROBE_POD" \
    --ignore-not-found --wait=true --timeout=180s > /dev/null \
    || fail "could not delete the GeeseFS RWX probe Pod"
  kubectl -n "$PLATFORM_NAMESPACE" delete pvc "$pvc" --wait=true --timeout=180s > /dev/null \
    || fail "could not delete the ReadWriteMany test claim"
  if [ -n "$pv" ]; then
    wait_for 180 persistentvolume_gone "$pv" \
      || fail "the CSI driver did not clean up PV $pv after the claim was deleted"
    log "CSI driver cleaned up PV $pv"
  fi
}

# assert_platform_https_endpoints: prove the platform data plane (the
# drycc-envoy Service pinned by the harness EnvoyProxy) terminates TLS with the
# platform certificate, redirects plaintext component hosts to HTTPS, and
# publishes an https OIDC issuer. Uses one port-forward at a time.
assert_platform_https_endpoints() {
  local domain="drycc.$PLATFORM_DOMAIN"
  local passport="drycc-passport.$PLATFORM_DOMAIN"
  local tls_port=$PLATFORM_TLS_LOCAL_PORT
  local http_port=$PLATFORM_HTTP_LOCAL_PORT
  local code location issuer
  # A TLS listener cannot answer the plaintext HTTP readiness probe
  # start_port_forward uses; wait for the TCP port, then speak TLS.
  start_tcp_port_forward "$PLATFORM_NAMESPACE" service/drycc-envoy "$tls_port" 443
  code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 \
    --resolve "$domain:$tls_port:127.0.0.1" "https://$domain:$tls_port/v2/") || code=000
  case "$code" in
    200 | 401 | 403) ;;
    *) fail "https://$domain/ expected HTTP 200/401/403 through the platform data plane, got $code" ;;
  esac
  log "https://$domain/ answered $code through the platform data plane"
  issuer=$(curl -sk --max-time 10 \
    --resolve "$passport:$tls_port:127.0.0.1" \
    "https://$passport:$tls_port/oauth/.well-known/openid-configuration") \
    || fail "Passport OIDC discovery did not answer over HTTPS"
  python3 -c '
import json
import sys
from urllib.parse import urlsplit

document = json.loads(sys.argv[1])
issuer = urlsplit(document.get("issuer", ""))
if issuer.scheme != "https" or issuer.hostname != sys.argv[2]:
    sys.exit("issuer is not https for the requested host")
' "$issuer" "$passport" \
    || fail "Passport OIDC discovery did not publish an https issuer for $passport: $issuer"
  log "Passport OIDC discovery publishes an https issuer"
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-envoy "$http_port" 80 \
    || fail "could not forward the platform data plane HTTP port"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
    -H "Host: $domain" "http://127.0.0.1:$http_port/") || code=000
  [ "$code" = "301" ] || fail "plaintext $domain expected HTTP 301, got $code"
  location=$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 10 \
    -H "Host: $domain" "http://127.0.0.1:$http_port/") || location=
  case "$location" in
    "https://$domain" | "https://$domain/"*) ;;
    *) fail "plaintext $domain expected a redirect to https://$domain/, got '$location'" ;;
  esac
  log "plaintext $domain redirects to $location"
  stop_port_forward
}

# add_passport_dns: rewrite drycc-passport.<platformDomain> to the in-cluster
# Service in the CoreDNS Corefile, restart CoreDNS, and prove the name resolves
# from a pod. The umbrella wires the Controller and Builder to the public name,
# which has no DNS on kind; this keeps the production wiring instead of
# overriding the service URLs.
add_passport_dns() {
  local fqdn="drycc-passport.$PLATFORM_DOMAIN"
  # Components call the public name over HTTPS, so the name must resolve to the
  # platform Gateway's data-plane Service (the harness EnvoyProxy pins the name
  # drycc-envoy), which terminates the platform TLS. Pointing it at the
  # Passport Service would send TLS to a plaintext port.
  local rewrite="rewrite name exact $fqdn drycc-envoy.$PLATFORM_NAMESPACE.svc.cluster.local"
  local state
  log "add the CoreDNS rewrite for $fqdn"
  kubectl -n kube-system get configmap coredns -o json > "$E2E_TMP/coredns.json" \
    || fail "could not read the CoreDNS ConfigMap"
  state=$(python3 - "$E2E_TMP/coredns.json" "$rewrite" << 'PY'
import json
import sys

path, rewrite = sys.argv[1], sys.argv[2]
with open(path) as handle:
    config = json.load(handle)
corefile = config["data"]["Corefile"]
lines = corefile.splitlines()
if any(line.strip() == rewrite for line in lines):
    print("present")
    sys.exit(0)
out, inserted = [], False
for line in lines:
    if not inserted and line.split() and line.split()[0] == "kubernetes":
        indent = line[: len(line) - len(line.lstrip())]
        out.append(indent + rewrite)
        inserted = True
    out.append(line)
if not inserted:
    sys.exit("Corefile has no kubernetes plugin line")
config["data"]["Corefile"] = "\n".join(out) + "\n"
config.pop("status", None)
config.get("metadata", {}).pop("managedFields", None)
with open(path, "w") as handle:
    json.dump(config, handle)
print("changed")
PY
  ) || fail "could not insert the CoreDNS rewrite (no kubernetes plugin line?)"
  if [ "$state" = "changed" ]; then
    kubectl apply -f "$E2E_TMP/coredns.json" > /dev/null \
      || fail "could not apply the CoreDNS ConfigMap rewrite"
    kubectl -n kube-system rollout restart deployment/coredns > /dev/null \
      || fail "could not restart CoreDNS"
    log "CoreDNS rewrite added; restarting CoreDNS"
  else
    log "CoreDNS rewrite already present"
  fi
  kubectl -n kube-system rollout status deployment/coredns --timeout=180s \
    || fail "CoreDNS did not roll out after the rewrite"
  # The rewrite target is the Passport Service the umbrella creates; before the
  # umbrella install there is nothing to resolve, so the probe runs from
  # scenario_install once the Service exists.
  if kubectl -n "$PLATFORM_NAMESPACE" get service drycc-passport > /dev/null 2>&1; then
    assert_passport_name_resolves
  else
    log "drycc-passport Service does not exist yet; $fqdn is asserted after the umbrella install"
  fi
}

# probe_pod_phase: phase of the DNS probe pod ("" when it does not exist).
probe_pod_phase() {
  kubectl -n "$PLATFORM_NAMESPACE" get pod "$DNS_PROBE_POD" \
    -o jsonpath='{.status.phase}' 2> /dev/null
}

# probe_pod_finished: the probe either resolved (Succeeded) or failed.
probe_pod_finished() {
  local phase
  phase=$(probe_pod_phase)
  [ "$phase" = "Succeeded" ] || [ "$phase" = "Failed" ]
}

# assert_passport_name_resolves: run nslookup for the Passport name in a
# throwaway pod. Busybox nslookup exits non-zero when the name does not
# resolve, so the pod phase is the assertion.
assert_passport_name_resolves() {
  local fqdn="drycc-passport.$PLATFORM_DOMAIN"
  log "assert $fqdn resolves from a pod"
  kubectl -n "$PLATFORM_NAMESPACE" delete pod "$DNS_PROBE_POD" \
    --ignore-not-found --wait=true > /dev/null 2>&1
  kubectl -n "$PLATFORM_NAMESPACE" run "$DNS_PROBE_POD" \
    --image="$BUSYBOX_IMAGE" --restart=Never --command -- nslookup "$fqdn" > /dev/null \
    || fail "could not create the DNS probe pod"
  if ! wait_for 120 probe_pod_finished; then
    kubectl -n "$PLATFORM_NAMESPACE" describe pod "$DNS_PROBE_POD" >&2 || true
    fail "$fqdn did not resolve from a pod within 120s"
  fi
  if [ "$(probe_pod_phase)" != "Succeeded" ]; then
    kubectl -n "$PLATFORM_NAMESPACE" logs "$DNS_PROBE_POD" >&2 || true
    kubectl -n "$PLATFORM_NAMESPACE" delete pod "$DNS_PROBE_POD" \
      --ignore-not-found --wait=true > /dev/null 2>&1
    fail "$fqdn did not resolve from a pod"
  fi
  kubectl -n "$PLATFORM_NAMESPACE" logs "$DNS_PROBE_POD" | tail -n 3
  kubectl -n "$PLATFORM_NAMESPACE" delete pod "$DNS_PROBE_POD" \
    --ignore-not-found --wait=true > /dev/null 2>&1
  log "$fqdn resolves from a pod"
}

# assert_passport_name_resolves_in_controller: the Controller pod resolves the
# Passport name with its own resolver (libc via getent, the same path the
# Controller's HTTP client takes). The venv python needs an explicit
# LD_LIBRARY_PATH, so getent is the dependency-free probe.
assert_passport_name_resolves_in_controller() {
  local fqdn="drycc-passport.$PLATFORM_DOMAIN" address
  address=$(kubectl -n "$PLATFORM_NAMESPACE" exec deployment/drycc-controller-api -- \
    getent hosts "$fqdn" 2> /dev/null | awk 'NR == 1 { print $1 }')
  [ -n "$address" ] || fail "$fqdn did not resolve from the Controller pod"
  log "$fqdn resolves to $address inside the Controller"
}

# ----------------------------------------------- platform status assertions

# platform_workloads_ready: every Deployment/StatefulSet in the platform
# namespace has all desired replicas available/ready. Silent poll step.
platform_workloads_ready() {
  kubectl -n "$PLATFORM_NAMESPACE" get deployment,statefulset -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
if not items:
    sys.exit(1)
for item in items:
    kind = item.get("kind")
    spec = item.get("spec", {})
    status = item.get("status", {})
    desired = spec.get("replicas", 1)
    if kind == "Deployment":
        if status.get("availableReplicas", 0) < desired:
            sys.exit(1)
        if status.get("updatedReplicas", 0) < desired:
            sys.exit(1)
    elif kind == "StatefulSet":
        if status.get("readyReplicas", 0) < desired:
            sys.exit(1)
        if status.get("currentRevision") != status.get("updateRevision"):
            sys.exit(1)
'
}

# observability_components_ready: the full umbrella must actually add and
# converge Grafana, FluentBit, and VictoriaMetrics. Check the required object
# names as well as their readiness so wait_platform_ready cannot pass merely
# because an observability chart was omitted. The mixed query also covers the
# FluentBit/node-exporter DaemonSets, which platform_workloads_ready does not.
observability_components_ready() {
  kubectl -n "$PLATFORM_NAMESPACE" get deployment,statefulset,daemonset -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
required = {
    ("StatefulSet", "drycc-grafana"),
    ("DaemonSet", "drycc-fluentbit"),
    ("StatefulSet", "drycc-victoriametrics-vmagent"),
    ("Deployment", "drycc-victoriametrics-vminsert"),
    ("Deployment", "drycc-victoriametrics-vmselect"),
    ("StatefulSet", "drycc-victoriametrics-vmstorage"),
}
seen = set()
for item in items:
    kind = item.get("kind")
    name = item.get("metadata", {}).get("name", "")
    spec = item.get("spec", {})
    status = item.get("status", {})
    seen.add((kind, name))
    if kind == "Deployment":
        desired = spec.get("replicas", 1)
        if status.get("observedGeneration", 0) < item.get("metadata", {}).get("generation", 0):
            sys.exit(1)
        if status.get("updatedReplicas", 0) < desired or status.get("availableReplicas", 0) < desired:
            sys.exit(1)
    elif kind == "StatefulSet":
        desired = spec.get("replicas", 1)
        if status.get("readyReplicas", 0) < desired:
            sys.exit(1)
        if status.get("currentRevision") != status.get("updateRevision"):
            sys.exit(1)
    elif kind == "DaemonSet":
        desired = status.get("desiredNumberScheduled", 0)
        if desired < 1:
            sys.exit(1)
        for field in ("updatedNumberScheduled", "numberReady", "numberAvailable"):
            if status.get(field, 0) != desired:
                sys.exit(1)
if not required.issubset(seen):
    sys.exit(1)
'
}

# platform_jobs_complete: the Controller and Passport upgrade Jobs (one per
# release revision) are Complete. CronJob-spawned Jobs are ignored: one may be
# mid-flight on an hour boundary. After an upgrade, the Controller chart removes
# its successful post-upgrade hook Job; --allow-missing-controller-job accepts
# that evidence while still requiring every Job that remains to be Complete.
platform_jobs_complete() {
  local allow_missing_controller=0
  if [ "${1:-}" = "--allow-missing-controller-job" ]; then
    allow_missing_controller=1
  fi
  kubectl -n "$PLATFORM_NAMESPACE" get job -o json 2> /dev/null \
    | python3 -c '
import json
import sys

allow_missing_controller = sys.argv[1] == "1"
try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
controller = [i for i in items if i["metadata"]["name"] == "drycc-controller-job-upgrade"]
passport = [i for i in items if i["metadata"]["name"].startswith("drycc-passport-job-upgrade-")]
if not passport or (not controller and not allow_missing_controller):
    sys.exit(1)
for item in controller + passport:
    conditions = item.get("status", {}).get("conditions", [])
    if not any(c.get("type") == "Complete" and c.get("status") == "True" for c in conditions):
        sys.exit(1)
' "$allow_missing_controller"
}

# platform_gateway_programmed: Gateway/drycc-gateway is Accepted and Programmed.
platform_gateway_programmed() {
  local accepted programmed
  accepted=$(kubectl -n "$PLATFORM_NAMESPACE" get gateway drycc-gateway \
    -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2> /dev/null)
  programmed=$(kubectl -n "$PLATFORM_NAMESPACE" get gateway drycc-gateway \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2> /dev/null)
  [ "$accepted" = "True" ] && [ "$programmed" = "True" ]
}

# certificate_ready: the chart-owned Certificate has issued successfully.
certificate_ready() {
  [ "$(kubectl -n "$PLATFORM_NAMESPACE" get certificate drycc-tls \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2> /dev/null)" = "True" ]
}

# tls_secret_present: both PEM fields must resolve before Envoy can program the
# HTTPS listener. Only the presence of base64 values is checked, never logged.
tls_secret_present() {
  local crt key
  crt=$(kubectl -n "$PLATFORM_NAMESPACE" get secret drycc-tls \
    -o jsonpath='{.data.tls\.crt}' 2> /dev/null) || return 1
  key=$(kubectl -n "$PLATFORM_NAMESPACE" get secret drycc-tls \
    -o jsonpath='{.data.tls\.key}' 2> /dev/null) || return 1
  [ -n "$crt" ] && [ -n "$key" ]
}

# gateway_https_listener_programmed: require the chart's https-443 listener to
# be Programmed (and Accepted when that per-listener condition is exposed).
gateway_https_listener_programmed() {
  kubectl -n "$PLATFORM_NAMESPACE" get gateway drycc-gateway -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    gateway = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
for listener in gateway.get("status", {}).get("listeners", []):
    if listener.get("name") != "https-443":
        continue
    conditions = {c.get("type"): c.get("status") for c in listener.get("conditions", [])}
    if conditions.get("Programmed") != "True":
        sys.exit(1)
    if "Accepted" in conditions and conditions["Accepted"] != "True":
        sys.exit(1)
    sys.exit(0)
sys.exit(1)
'
}

# platform_passport_creds_ok: passport-creds carries the Builder OAuth client
# (key, secret, and the controller:hook scope the Builder needs).
platform_passport_creds_ok() {
  kubectl -n "$PLATFORM_NAMESPACE" get secret passport-creds -o json 2> /dev/null | python3 -c '
import base64
import json
import sys

try:
    data = json.load(sys.stdin).get("data", {})
except ValueError:
    sys.exit(1)
for key in ("drycc-passport-builder-key", "drycc-passport-builder-secret",
            "drycc-passport-builder-scopes"):
    if not data.get(key):
        sys.exit(1)
scopes = base64.b64decode(data["drycc-passport-builder-scopes"]).decode()
if "controller:hook" not in scopes.split():
    sys.exit(1)
'
}

# storageclass_s3_rwx_present: the harness's ReadWriteMany class exists.
storageclass_s3_rwx_present() {
  [ "$(kubectl get storageclass "$RWX_STORAGE_CLASS" \
    -o jsonpath='{.metadata.name}' 2> /dev/null)" = "$RWX_STORAGE_CLASS" ]
}

# pvc_phase_bound <namespace> <name>: poll step for PVC binding.
pvc_phase_bound() {
  [ "$(kubectl -n "$1" get pvc "$2" -o jsonpath='{.status.phase}' 2> /dev/null)" = "Bound" ]
}

# pod_ready <namespace> <name>: poll step for the RWX mount probe. A Pod is not
# Ready until kubelet has successfully mounted its volumes and started it.
pod_ready() {
  [ "$(kubectl -n "$1" get pod "$2" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2> /dev/null)" = "True" ]
}

# persistentvolume_gone <name>: poll step for provisioner cleanup.
persistentvolume_gone() {
  ! kubectl get persistentvolume "$1" > /dev/null 2>&1
}

# registry_requires_auth: an unauthenticated HTTPS GET /v2/ answers 401 through
# a local port-forward (the Registry Service is headless, so forward the
# Deployment). The kind-only probe skips verification of the generated Registry
# certificate while preserving the HTTPS and Basic Auth contract.
registry_requires_auth() {
  local code
  # Local 5002: host port 5000 is commonly occupied by development services,
  # and 5001 belongs to the registry push/tag forwards.
  start_port_forward "$PLATFORM_NAMESPACE" deployment/drycc-registry 5002 5000 \
    || return 1
  code=$(curl -k -s -o /dev/null -w '%{http_code}' --max-time 5 https://127.0.0.1:5002/v2/) \
    || code=
  stop_port_forward
  [ "$code" = "401" ]
}

# wait_platform_ready: bounded wait for every workload and for the
# Controller/Passport upgrade Jobs.
wait_platform_ready() {
  local timeout=${PLATFORM_READY_TIMEOUT:-900}
  local -a job_args=()
  if [ "${1:-}" = "--allow-missing-controller-job" ]; then
    job_args=("$1")
  fi
  log "wait up to ${timeout}s for every Deployment/StatefulSet in $PLATFORM_NAMESPACE"
  if ! wait_for "$timeout" platform_workloads_ready; then
    kubectl -n "$PLATFORM_NAMESPACE" get deployment,statefulset,job -o wide >&2 || true
    fail "platform workloads were not Ready within ${timeout}s"
  fi
  log "every Deployment and StatefulSet in $PLATFORM_NAMESPACE is Ready"
  wait_for 300 platform_jobs_complete "${job_args[@]}" \
    || fail "the Controller/Passport upgrade Jobs did not complete within 300s"
  log "the platform upgrade Job checks completed"
}

# --------------------------------------------------------------- CLI helpers

CLI_IMAGE=${CLI_IMAGE:-registry.drycc.dev/drycc/workflow-cli:latest-linux-amd64}
E2E_CLI_USER=e2e
E2E_CLI_EMAIL=e2e@example.test
E2E_CLI_WORKSPACE=e2e01

# acquire_cli: install the CLI under the run directory. An explicit CLI_BIN
# wins; otherwise use a sibling source checkout when Go is available, and fall
# back to the published image so CI needs no sibling repositories. The source
# and digest are run evidence; credentials are never included in the report.
acquire_cli() {
  local binary="$E2E_TMP/bin/drycc" source cid hash
  mkdir -p "$E2E_TMP/bin"
  if [ -n "${CLI_BIN:-}" ]; then
    [ -f "$CLI_BIN" ] && [ -x "$CLI_BIN" ] \
      || fail "CLI_BIN must point at an executable file: $CLI_BIN"
    require_cmd cp chmod sha256sum awk
    cp "$CLI_BIN" "$binary" || fail "could not copy CLI_BIN to $binary"
    source="CLI_BIN:$CLI_BIN"
  elif [ -d "$E2E_REPO_ROOT/../workflow-cli" ] && command -v go > /dev/null 2>&1; then
    local cli_dir="$E2E_REPO_ROOT/../workflow-cli"
    require_cmd go chmod sha256sum awk
    log "build workflow-cli from $cli_dir"
    (cd "$cli_dir" && CGO_ENABLED=0 go build -o "$binary" drycc.go) \
      || fail "could not build workflow-cli from $cli_dir"
    source="local:$cli_dir"
  else
    require_cmd podman chmod sha256sum awk
    log "extract workflow-cli from $CLI_IMAGE"
    cid=$(podman create "$CLI_IMAGE") || fail "could not create a container from $CLI_IMAGE"
    if ! podman cp "$cid:/usr/local/bin/drycc" "$binary"; then
      podman rm "$cid" > /dev/null 2>&1 || true
      fail "could not extract /usr/local/bin/drycc from $CLI_IMAGE"
    fi
    podman rm "$cid" > /dev/null || fail "could not remove temporary CLI container $cid"
    source="image:$CLI_IMAGE"
  fi
  chmod +x "$binary" || fail "could not make $binary executable"
  hash=$(sha256sum "$binary" | awk '{print $1}') \
    || fail "could not hash the acquired CLI binary"
  [ -n "$hash" ] || fail "could not hash the acquired CLI binary"
  printf 'source=%s\nsha256=%s\n' "$source" "$hash" > "$E2E_TMP/cli-report.txt"
  log "CLI source: $source"
  log "CLI sha256: $hash"
}

# cli_env: establish the common headless CLI environment after auth is seeded.
# The workspace is intentionally optional until create_workspace has run.
cli_env() {
  [ -n "${DRYCC_ENDPOINT:-}" ] || fail "DRYCC_ENDPOINT must be set before using the CLI"
  [ -n "${DRYCC_TOKEN:-}" ] || fail "DRYCC_TOKEN must be set before using the CLI"
  LANG=C
  LC_ALL=C
  DRYCC_PROFILE="$E2E_TMP/client.json"
  DRYCC_USER="$E2E_CLI_USER"
  export LANG LC_ALL DRYCC_PROFILE DRYCC_USER DRYCC_ENDPOINT DRYCC_TOKEN
  if [ -n "${DRYCC_WORKSPACE:-}" ]; then
    export DRYCC_WORKSPACE
  fi
}

# seed_admin_token: get or create the e2e Controller user and its stable Token.
# Only the command substitution receives token.key; logs and reports never do.
seed_admin_token() {
  local token
  token=$(kubectl -n "$PLATFORM_NAMESPACE" exec deployment/drycc-controller-api -- \
    env LD_LIBRARY_PATH=/opt/drycc/python/lib \
    /workspace/.venv/bin/python /workspace/manage.py shell -c '
from django.contrib.auth import get_user_model
from api.models.base import Token
User = get_user_model()
user = User.objects.filter(username="e2e").first()
if user is None:
    last_id = User.objects.order_by("-id").values_list("id", flat=True).first() or 0
    user = User.objects.create(
        id=last_id + 1, username="e2e", email="e2e@example.test", is_active=True)
if not user.is_active:
    user.is_active = True
    user.save(update_fields=["is_active"])
token = Token.objects.filter(owner=user).first()
if token is None:
    token = Token.objects.create(owner=user, oauth={
        "access_token": "e2e", "expires_in": 604800,
        "token_type": "Bearer", "scope": "openid", "refresh_token": "e2e"})
print(token.key)
' 2> /dev/null | tail -n 1) || fail "could not seed the e2e Controller API token"
  [ -n "$token" ] || fail "the Controller returned an empty e2e API token"
  DRYCC_TOKEN=$token
  export DRYCC_TOKEN
  log "seeded the Controller API token for $E2E_CLI_USER"
}

# create_workspace <workspace> [email]: create only when absent, then select it
# through the headless environment. workspaces info works before a default
# workspace exists; app commands cannot be used for this bootstrap check.
create_workspace() {
  local workspace=${1:-$E2E_CLI_WORKSPACE}
  local email=${2:-$E2E_CLI_EMAIL}
  local cli="$E2E_REPO_ROOT/_tests/cli.sh"
  # The port-forward can die between token seeding and workspace creation.
  # Re-establish it before the first mutating API call rather than failing the
  # whole platform run on a transient connection refusal.
  platform_cli_endpoint
  if "$cli" workspaces info "$workspace" > /dev/null 2>&1; then
    log "reuse workspace $workspace"
  else
    "$cli" workspaces create "$workspace" --email "$email" \
      || fail "could not create workspace $workspace through the CLI"
  fi
  DRYCC_WORKSPACE=$workspace
  export DRYCC_WORKSPACE
}

# ------------------------------------------------ CLI platform endpoint

# platform_hosts_write <hosts-file>: replace that file with stdin. CI pipeline
# steps run as root; a rootless host may only allow passwordless sudo for the
# hosts file, so both paths are tried before giving up.
platform_hosts_write() {
  local target=$1 tmp
  tmp=$(mktemp) || return 1
  cat > "$tmp" || { rm -f "$tmp"; return 1; }
  if ( cat "$tmp" > "$target" ) 2> /dev/null; then
    rm -f "$tmp"
    return 0
  fi
  # The input redirect reads a run-local temp file; only the write needs root.
  # shellcheck disable=SC2024
  if command -v sudo > /dev/null 2>&1 && sudo -n true 2> /dev/null \
    && ( sudo -n tee "$target" < "$tmp" > /dev/null ) 2> /dev/null; then
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# ensure_platform_hostname <hostname>: map the public platform hostname to the
# local port-forward. The Gateway routes by hostname and the CLI has no way to
# pin a Host header, while the Go resolver reads only the hosts file and DNS, so
# the name the Gateway routes on must resolve on the host that runs the CLI.
ensure_platform_hostname() {
  local hostname=$1
  case " $PLATFORM_HOSTNAME_ADDED " in
    *" $hostname "*) return 0 ;;
  esac
  if awk -v hostname="$hostname" '
    $1 == "127.0.0.1" {
      for (i = 2; i <= NF; i++) {
        if ($i ~ /^#/) break
        if ($i == hostname) found = 1
      }
    }
    END { exit found ? 0 : 1 }
  ' "$PLATFORM_HOSTS_FILE" 2> /dev/null; then
    log "$PLATFORM_HOSTS_FILE already maps $hostname to 127.0.0.1"
    return 0
  fi
  { cat "$PLATFORM_HOSTS_FILE" 2> /dev/null
    printf '127.0.0.1 %s # drycc-platform-e2e\n' "$hostname"
  } | platform_hosts_write "$PLATFORM_HOSTS_FILE" \
    || fail "could not map $hostname to 127.0.0.1 in $PLATFORM_HOSTS_FILE; allow writing that file (root or passwordless sudo) or add the mapping yourself"
  PLATFORM_HOSTNAME_ADDED=${PLATFORM_HOSTNAME_ADDED:+"$PLATFORM_HOSTNAME_ADDED "}$hostname
  log "mapped $hostname to 127.0.0.1 in $PLATFORM_HOSTS_FILE"
}

# remove_platform_hostnames: drop exactly the hosts lines this run appended, so
# a reused development machine is left as it was found. Cleanup runs it with
# errexit off, so it never fails a run.
remove_platform_hostnames() {
  local hostname
  for hostname in $PLATFORM_HOSTNAME_ADDED; do
    awk -v line="127.0.0.1 $hostname # drycc-platform-e2e" '$0 != line' \
      "$PLATFORM_HOSTS_FILE" 2> /dev/null \
      | platform_hosts_write "$PLATFORM_HOSTS_FILE"
  done
  PLATFORM_HOSTNAME_ADDED=
}

# trust_platform_ca: hand the CLI the platform certificate as its trust anchor
# (DRYCC_CA_CERT) instead of disabling verification. The Secret is re-read on
# every call because an umbrella upgrade can re-issue the Certificate.
trust_platform_ca() {
  require_cmd base64
  local dst="$E2E_TMP/platform-ca.crt"
  kubectl -n "$PLATFORM_NAMESPACE" get secret drycc-tls \
    -o jsonpath='{.data.tls\.crt}' 2> /dev/null | base64 -d > "$dst"
  [ -s "$dst" ] \
    || fail "secret/drycc-tls has no tls.crt to trust for the CLI"
  DRYCC_CA_CERT=$dst
  export DRYCC_CA_CERT
}

# platform_api_answering <hostname> <port>: the platform TLS listener answers
# the Controller API with a client-error status, proving the forwarded data
# plane is live, routed, and verified by the platform CA. Silent poll step.
platform_api_answering() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
    --cacert "${DRYCC_CA_CERT:?DRYCC_CA_CERT must be set for the CLI endpoint}" \
    "https://$1:$2/v2/") || code=000
  case "$code" in
    200 | 401 | 403) return 0 ;;
  esac
  return 1
}

# platform_cli_endpoint: point the CLI at the platform HTTPS data plane. The
# Gateway terminates the platform certificate and routes by hostname, so the CLI
# talks to https://drycc.<platformDomain> through one local port-forward of the
# data-plane Service, verifying Secret/drycc-tls. It owns the harness's single
# forward, so no scenario can inherit a stale one.
platform_cli_endpoint() {
  local domain="drycc.$PLATFORM_DOMAIN"
  ensure_platform_hostname "$domain"
  trust_platform_ca
  start_tcp_port_forward "$PLATFORM_NAMESPACE" service/drycc-envoy "$PLATFORM_TLS_LOCAL_PORT" 443
  DRYCC_ENDPOINT="https://$domain:$PLATFORM_TLS_LOCAL_PORT"
  export DRYCC_ENDPOINT
  wait_for 120 platform_api_answering "$domain" "$PLATFORM_TLS_LOCAL_PORT" \
    || fail "https://$domain:$PLATFORM_TLS_LOCAL_PORT did not answer the Controller API within 120s"
  log "CLI endpoint $DRYCC_ENDPOINT verifies Secret/drycc-tls"
}

# pvc_csi_rwx_bound <namespace> <name>: silent poll step requiring the complete
# Controller csi-volume contract, not merely a claim with phase Bound.
pvc_csi_rwx_bound() {
  kubectl -n "$1" get pvc "$2" -o json 2> /dev/null | python3 -c '
import json
import sys

try:
    pvc = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
spec = pvc.get("spec", {})
if pvc.get("status", {}).get("phase") != "Bound":
    sys.exit(1)
if "ReadWriteMany" not in spec.get("accessModes", []):
    sys.exit(1)
if spec.get("storageClassName") != sys.argv[1]:
    sys.exit(1)
' "$RWX_STORAGE_CLASS" 2> /dev/null
}

# app_web_pod_data_ready <app>: at least one current web Pod is Ready and has
# the data PVC mounted at /data. The CLI mount request is asynchronous, so this
# is a bounded-wait predicate rather than an immediate post-request assertion.
app_web_pod_data_ready() {
  local app=$1
  kubectl -n "$app" get pods -l "app=$app,type=web" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
for pod in items:
    if pod.get("metadata", {}).get("deletionTimestamp"):
        continue
    conditions = pod.get("status", {}).get("conditions", [])
    if not any(c.get("type") == "Ready" and c.get("status") == "True"
               for c in conditions):
        continue
    spec = pod.get("spec", {})
    claims = {
        volume.get("name"): volume.get("persistentVolumeClaim", {}).get("claimName")
        for volume in spec.get("volumes", [])
    }
    if claims.get("data") != "data":
        continue
    for container in spec.get("containers", []):
        for mount in container.get("volumeMounts", []):
            if mount.get("name") == "data" and mount.get("mountPath") == "/data":
                sys.exit(0)
sys.exit(1)
'
}

# app_domain_route_ready <app> <hostname>: the Controller puts hostnames on the
# HTTP ListenerSet and attaches HTTPRoute/<app> to the domain's section. Require
# both halves before sending traffic through Envoy.
app_domain_route_ready() {
  local app=$1 hostname=$2 section=${2//./-}
  kubectl -n "$app" get listenerset "$app-http-80" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

hostname = sys.argv[1]
try:
    listener_set = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
for listener in listener_set.get("spec", {}).get("listeners", []):
    if listener.get("hostname") == hostname:
        sys.exit(0)
sys.exit(1)
' "$hostname" || return 1
  kubectl -n "$app" get httproute "$app" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

listener_set, section = sys.argv[1], sys.argv[2]
try:
    route = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
for parent in route.get("spec", {}).get("parentRefs", []):
    if (parent.get("kind") == "ListenerSet"
            and parent.get("name") == listener_set
            and parent.get("sectionName") == section):
        sys.exit(0)
sys.exit(1)
' "$app-http-80" "$section"
}

# app_gateway_accepted_programmed <app>: silent bounded-wait predicate for the
# Controller-created per-app Gateway.
app_gateway_accepted_programmed() {
  local app=$1 accepted programmed
  accepted=$(kubectl -n "$app" get gateway "$app" \
    -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2> /dev/null)
  programmed=$(kubectl -n "$app" get gateway "$app" \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2> /dev/null)
  [ "$accepted" = "True" ] && [ "$programmed" = "True" ]
}

# app_envoy_dataplane_ready <app>: exactly one owned ClusterIP Service and one
# Available Deployment, with a ready endpoint and an HTTP Service port 80.
app_envoy_dataplane_ready() {
  local app=$1
  local selector="gateway.envoyproxy.io/owning-gateway-name=$app"
  kubectl -n "$app" get service -l "$selector" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
if len(items) != 1:
    sys.exit(1)
spec = items[0].get("spec", {})
if spec.get("type", "ClusterIP") != "ClusterIP":
    sys.exit(1)
if not any(port.get("port") == 80 for port in spec.get("ports", [])):
    sys.exit(1)
' || return 1
  kubectl -n "$app" get deployment -l "$selector" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
if len(items) != 1:
    sys.exit(1)
deploy = items[0]
spec = deploy.get("spec", {})
status = deploy.get("status", {})
desired = spec.get("replicas", 1)
if status.get("observedGeneration", 0) < deploy.get("metadata", {}).get("generation", 0):
    sys.exit(1)
if status.get("availableReplicas", 0) < desired:
    sys.exit(1)
if status.get("updatedReplicas", 0) < desired:
    sys.exit(1)
' || return 1
  kubectl -n "$app" get endpoints -l "$selector" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
for endpoint in items:
    for subset in endpoint.get("subsets", []):
        if subset.get("addresses"):
            sys.exit(0)
sys.exit(1)
'
}

# --------------------------------------------------------- routing helpers

# envoy_service_for_app <app>: print the one Envoy data-plane Service owned by
# Gateway/<app>. Never guess the generated name or silently select a duplicate.
envoy_service_for_app() {
  local app=$1
  local selector="gateway.envoyproxy.io/owning-gateway-name=$app"
  local names
  if ! names=$(kubectl -n "$app" get service -l "$selector" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' \
    2> "$E2E_TMP/envoy-service.err"); then
    fail "kubectl get service failed: $(cat "$E2E_TMP/envoy-service.err")"
  fi
  case "$names" in
    '')
      fail "no Envoy data-plane Service matches $selector in namespace $app"
      ;;
    *$'\n'*)
      fail "multiple Envoy data-plane Services match $selector in namespace $app: $(printf '%s' "$names" | tr '\n' ' ')"
      ;;
  esac
  printf '%s\n' "$names"
}

# start_port_forward <namespace> <target> <local-port> <remote-port>
# target is a resource reference ("service/drycc-gateway",
# "deployment/drycc-registry"); a bare name keeps the historical service
# lookup. Used from Task 2 on to reach ClusterIP Services (no MetalLB in kind).
PORT_FORWARD_PID=

start_port_forward() {
  local namespace=$1 target=$2 local_port=$3 remote_port=$4
  # The harness tracks one forward at a time; never orphan the previous one.
  stop_port_forward
  case "$target" in
    */*) ;;
    *) target="service/$target" ;;
  esac
  require_cmd curl
  log "port-forward $target $local_port:$remote_port in $namespace"
  kubectl -n "$namespace" port-forward "$target" \
    "$local_port:$remote_port" > "$E2E_TMP/port-forward.log" 2>&1 &
  PORT_FORWARD_PID=$!
  wait_for 60 curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$local_port/" \
    || fail "port-forward to $target did not answer on 127.0.0.1:$local_port within 60s"
}

# stop_port_forward: kill and reap the current forward (if any) and clear the
# PID slot.
stop_port_forward() {
  if [ -n "${PORT_FORWARD_PID:-}" ]; then
    kill "$PORT_FORWARD_PID" 2> /dev/null || true
    wait "$PORT_FORWARD_PID" 2> /dev/null || true
    PORT_FORWARD_PID=
  fi
}

# port_forward_envoy <app> [local-port]: discover and forward the app Gateway's
# ClusterIP data-plane Service. The common forward owns/reaps the previous PID.
port_forward_envoy() {
  local app=$1 local_port=${2:-18080} svc
  svc=$(envoy_service_for_app "$app") \
    || fail "could not identify the Envoy data-plane Service for $app"
  start_port_forward "$app" "service/$svc" "$local_port" 80
}

# app_http_marker_responding <hostname> <marker>: one silent poll step for the
# sample application's static response through the forwarded Envoy Service.
app_http_marker_responding() {
  local hostname=$1 marker=$2 body
  body=$(curl -fsS --max-time 5 -H "Host: $hostname" \
    http://127.0.0.1:18080/ 2> /dev/null) || return 1
  case "$body" in
    *"$marker"*) return 0 ;;
  esac
  return 1
}

# tcp_port_open <port>: a protocol-neutral readiness check for TCP Services.
# In particular, the Builder speaks SSH and cannot be probed with curl.
tcp_port_open() {
  local port=$1
  (exec 3<>"/dev/tcp/127.0.0.1/$port") > /dev/null 2>&1
}

# start_tcp_port_forward <namespace> <target> <local-port> <remote-port>
# Start the same single-owned forward as start_port_forward, but wait only for
# a TCP connection so an SSH endpoint is never mistaken for HTTP.
start_tcp_port_forward() {
  local namespace=$1 target=$2 local_port=$3 remote_port=$4
  case "$target" in
    */*) ;;
    *) target="service/$target" ;;
  esac
  stop_port_forward
  log "port-forward $target $local_port:$remote_port in $namespace (TCP probe)"
  kubectl -n "$namespace" port-forward "$target" \
    "$local_port:$remote_port" > "$E2E_TMP/port-forward.log" 2>&1 &
  PORT_FORWARD_PID=$!
  if ! wait_for 60 tcp_port_open "$local_port"; then
    cat "$E2E_TMP/port-forward.log" >&2 || true
    fail "TCP port-forward to $target did not open 127.0.0.1:$local_port within 60s"
  fi
}

# ------------------------------------------------------- build/release helpers

# push_base_image <app>: make the sample app's tiny BusyBox base available in
# the current app repository, which is the only repository the imagebuilder
# gateway may read. The dedicated base tag cannot collide with build output.
push_base_image() {
  require_cmd base64 podman
  local app=${1:-}
  [ -n "$app" ] || fail "push_base_image requires an app name"
  local push_image="127.0.0.1:5001/$app/$app:base"
  local build_image="127.0.0.1:5555/$app/$app:base"
  # The Registry Service is headless, so forward its Deployment on a separate port.
  start_port_forward "$PLATFORM_NAMESPACE" deployment/drycc-registry 5001 5000
  local status=0
  (
    local username password
    username=$(kubectl -n "$PLATFORM_NAMESPACE" get secret registry-secret \
      -o jsonpath='{.data.username}' | base64 --decode) &&
      password=$(kubectl -n "$PLATFORM_NAMESPACE" get secret registry-secret \
        -o jsonpath='{.data.password}' | base64 --decode) &&
      [ -n "$username" ] && [ -n "$password" ] &&
      podman pull "$BUSYBOX_IMAGE" &&
      podman tag "$BUSYBOX_IMAGE" "$push_image" &&
      printf '%s' "$password" | podman login --tls-verify=false \
        --username "$username" --password-stdin 127.0.0.1:5001 &&
      podman push --tls-verify=false "$push_image"
  ) || status=$?
  stop_port_forward
  [ "$status" -eq 0 ] || fail "could not push $BUSYBOX_IMAGE as $build_image"
  log "pushed the sample base image to $build_image"
}

# configure_git_remote: register a fresh SSH key through the real CLI and
# prepare a local container-mode source repository. The remote deliberately
# bypasses CLI hostname discovery and uses the local Builder forward.
configure_git_remote() {
  require_cmd ssh-keygen git
  local cli="$E2E_REPO_ROOT/_tests/cli.sh"
  local app=${E2E_CLI_APP:-e2eapp} app_dir="$E2E_TMP/app"
  if [ -s "$E2E_TMP/id_ed25519" ] && [ -s "$E2E_TMP/id_ed25519.pub" ]; then
    # The earlier build scenario already registered this exact key. Reuse it for
    # the failure app; creating the same Controller Key again would be a 400.
    log "reuse the registered E2E Builder SSH key for $app"
  else
    rm -f "$E2E_TMP/id_ed25519" "$E2E_TMP/id_ed25519.pub"
    ssh-keygen -t ed25519 -N "" -f "$E2E_TMP/id_ed25519" > /dev/null \
      || fail "could not generate the E2E Builder SSH key"
    "$cli" keys add e2e "$E2E_TMP/id_ed25519.pub" \
      || fail "drycc keys add could not register the E2E Builder SSH key"
  fi

  rm -rf "$app_dir"
  mkdir -p "$app_dir"
  cp -R "$E2E_REPO_ROOT/_tests/sample-app/." "$app_dir/" \
    || fail "could not copy the sample app into $app_dir"
  sed -i "s|^FROM .*|FROM 127.0.0.1:5555/$app/$app:base|" "$app_dir/Dockerfile" \
    || fail "could not set the app-scoped base image in $app_dir/Dockerfile"
  git -C "$app_dir" init -b master > /dev/null \
    || fail "could not initialize the sample app repository"
  git -C "$app_dir" config user.name "Drycc E2E"
  git -C "$app_dir" config user.email "$E2E_CLI_EMAIL"
  git -C "$app_dir" add Dockerfile index.html
  git -C "$app_dir" commit -m "Platform E2E sample app" > /dev/null \
    || fail "could not commit the sample app"
  git -C "$app_dir" remote add drycc "ssh://git@127.0.0.1:32222/$app.git" \
    || fail "could not configure the direct Builder git remote"
  log "registered the Builder SSH key and prepared $app_dir for $app"
}

# imagebuild_job_name <app> <shortsha>: print the new build's generated Job
# name. The Builder owns the random suffix; the harness must not guess it.
imagebuild_job_name() {
  local app=$1 shortsha=$2
  kubectl -n "$PLATFORM_NAMESPACE" get jobs -l heritage=drycc -o json 2> /dev/null \
    | python3 -c '
import json
import sys

app, shortsha = sys.argv[1], sys.argv[2]
prefix = "imagebuild-%s-%s-" % (app, shortsha)
try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
for item in items:
    if item.get("metadata", {}).get("name", "").startswith(prefix):
        print(item["metadata"]["name"])
        sys.exit(0)
sys.exit(1)
' "$app" "$shortsha"
}

# imagebuild_job_complete <app> <shortsha>: silent bounded-wait predicate.
imagebuild_job_complete() {
  local app=$1 shortsha=$2
  kubectl -n "$PLATFORM_NAMESPACE" get jobs -l heritage=drycc -o json 2> /dev/null \
    | python3 -c '
import json
import sys

app, shortsha = sys.argv[1], sys.argv[2]
prefix = "imagebuild-%s-%s-" % (app, shortsha)
try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
for item in items:
    if not item.get("metadata", {}).get("name", "").startswith(prefix):
        continue
    conditions = item.get("status", {}).get("conditions", [])
    if any(c.get("type") == "Complete" and c.get("status") == "True" for c in conditions):
        sys.exit(0)
sys.exit(1)
' "$app" "$shortsha"
}

# imagebuild_job_failed <app> <shortsha>: silent bounded-wait predicate for the
# intentional Dockerfile failure. A Pod failure alone is insufficient: require
# the matching Job's terminal Failed=True condition (its backoffLimit is zero).
imagebuild_job_failed() {
  local app=$1 shortsha=$2
  kubectl -n "$PLATFORM_NAMESPACE" get jobs -l heritage=drycc -o json 2> /dev/null \
    | python3 -c '
import json
import sys

app, shortsha = sys.argv[1], sys.argv[2]
prefix = "imagebuild-%s-%s-" % (app, shortsha)
try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
for item in items:
    if not item.get("metadata", {}).get("name", "").startswith(prefix):
        continue
    conditions = item.get("status", {}).get("conditions", [])
    if any(c.get("type") == "Failed" and c.get("status") == "True" for c in conditions):
        sys.exit(0)
sys.exit(1)
' "$app" "$shortsha"
}

# dump_imagebuild_pod_logs: preserve the exact nested-build error, not only
# the Builder's generic non-zero git push result.
dump_imagebuild_pod_logs() {
  local app=$1 shortsha=$2 job pods pod
  job=$(imagebuild_job_name "$app" "$shortsha" 2> /dev/null) || {
    warn "no imagebuilder Job found for $app commit $shortsha"
    return 0
  }
  # Do not describe the Job: its pod template contains registry and storage
  # credentials. The streamed pod log carries the actionable build error.
  pods=$(kubectl -n "$PLATFORM_NAMESPACE" get pods -l "job-name=$job" -o name 2> /dev/null) || true
  while IFS= read -r pod; do
    [ -n "$pod" ] || continue
    kubectl -n "$PLATFORM_NAMESPACE" logs "$pod" --all-containers=true --prefix=true >&2 || true
  done <<< "$pods"
}

# assert_registry_tag <app> <shortsha>: query the authenticated HTTPS v2 API for
# the actual repository/tag. Keep only non-secret tag JSON as run evidence. The
# kind-only query skips verification of the generated Registry certificate.
assert_registry_tag() {
  local app=$1 shortsha=$2 status=0
  local response="$E2E_TMP/registry-tags-response.json"
  start_port_forward "$PLATFORM_NAMESPACE" deployment/drycc-registry 5001 5000
  (
    local username password
    username=$(kubectl -n "$PLATFORM_NAMESPACE" get secret registry-secret \
      -o jsonpath='{.data.username}' | base64 --decode) &&
      password=$(kubectl -n "$PLATFORM_NAMESPACE" get secret registry-secret \
        -o jsonpath='{.data.password}' | base64 --decode) &&
      [ -n "$username" ] && [ -n "$password" ] &&
      curl -k -fsS --max-time 30 --user "$username:$password" \
        "https://127.0.0.1:5001/v2/$app/$app/tags/list" > "$response"
  ) || status=$?
  if [ "$status" -eq 0 ]; then
    python3 - "$response" "$app" "$shortsha" << 'PY' > /dev/null || status=$?
import json
import sys

path, app, shortsha = sys.argv[1:]
payload = json.load(open(path))
if payload.get("name") != "%s/%s" % (app, app):
    sys.exit(1)
if "git-%s" % shortsha not in payload.get("tags", []):
    sys.exit(1)
PY
  fi
  stop_port_forward
  if [ "$status" -ne 0 ]; then
    warn "Registry repository $app/$app did not expose tag git-$shortsha"
    return 1
  fi
  cp "$response" "$E2E_TMP/git-push-build-registry.json"
  log "Registry repository $app/$app contains tag git-$shortsha"
}

# app_release_ready <app> <shortsha>: require both the web Deployment and a
# Ready Pod to carry the newly built image, not an older ReplicaSet's Pod.
app_release_ready() {
  local app=$1 shortsha=$2
  kubectl -n "$app" get deployment "$app-web" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

shortsha = sys.argv[1]
try:
    deploy = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
spec = deploy.get("spec", {})
status = deploy.get("status", {})
desired = spec.get("replicas", 1)
if status.get("observedGeneration", 0) < deploy.get("metadata", {}).get("generation", 0):
    sys.exit(1)
if status.get("updatedReplicas", 0) < desired or status.get("availableReplicas", 0) < desired:
    sys.exit(1)
containers = spec.get("template", {}).get("spec", {}).get("containers", [])
if not any("git-%s" % shortsha in c.get("image", "") for c in containers):
    sys.exit(1)
' "$shortsha" || return 1
  kubectl -n "$app" get pods -o json 2> /dev/null | python3 -c '
import json
import sys

shortsha = sys.argv[1]
try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
for pod in items:
    if pod.get("metadata", {}).get("deletionTimestamp"):
        continue
    conditions = pod.get("status", {}).get("conditions", [])
    if not any(c.get("type") == "Ready" and c.get("status") == "True" for c in conditions):
        continue
    for container in pod.get("spec", {}).get("containers", []):
        if "git-%s" % shortsha in container.get("image", ""):
            sys.exit(0)
sys.exit(1)
' "$shortsha"
}

# wait_build_and_release <app> <shortsha>: prove the builder Job, Registry,
# Controller build/release records, and runtime rollout all refer to this push.
wait_build_and_release() {
  local app=$1 shortsha=$2
  local cli="$E2E_REPO_ROOT/_tests/cli.sh"
  if ! wait_for 900 imagebuild_job_complete "$app" "$shortsha"; then
    dump_imagebuild_pod_logs "$app" "$shortsha"
    fail "imagebuilder Job for $app commit $shortsha did not Complete within 900s"
  fi
  local job
  job=$(imagebuild_job_name "$app" "$shortsha") \
    || fail "could not identify the completed imagebuilder Job for $app commit $shortsha"
  kubectl -n "$PLATFORM_NAMESPACE" get job "$job" -o json \
    > "$E2E_TMP/git-push-build-job.json" \
    || fail "could not record imagebuilder Job $job"
  log "imagebuilder Job $job completed for git-$shortsha"

  assert_registry_tag "$app" "$shortsha" \
    || fail "the built image was not present in the Registry"
  platform_cli_endpoint

  local builds_output releases_output
  if ! builds_output=$("$cli" builds -a "$app" 2>&1); then
    printf '%s\n' "$builds_output" >&2
    fail "drycc builds failed for $app after git push"
  fi
  printf '%s\n' "$builds_output" > "$E2E_TMP/git-push-build-builds.txt"
  printf '%s\n' "$builds_output" | grep -F -- \
    "127.0.0.1:5555/$app/$app:git-$shortsha" > /dev/null \
    || fail "drycc builds did not show image 127.0.0.1:5555/$app/$app:git-$shortsha"
  log "CLI build image: 127.0.0.1:5555/$app/$app:git-$shortsha"

  if ! releases_output=$("$cli" releases -a "$app" 2>&1); then
    printf '%s\n' "$releases_output" >&2
    fail "drycc releases failed for $app after git push"
  fi
  printf '%s\n' "$releases_output" > "$E2E_TMP/git-push-build-releases.txt"
  # Builder uses eight SHA characters for jobs/images; Controller's release
  # summary intentionally prints the first seven.
  local release_sha=${shortsha:0:7}
  printf '%s\n' "$releases_output" | grep -Eq "deployed[[:space:]]+$release_sha([[:space:]]|$)" \
    || fail "drycc releases did not show the deployment of commit $release_sha"
  log "CLI release deployed commit $release_sha for build git-$shortsha"

  if ! wait_for 600 app_release_ready "$app" "$shortsha"; then
    kubectl -n "$app" describe deployment "$app-web" >&2 || true
    kubectl -n "$app" get pods -o wide >&2 || true
    fail "Deployment/$app-web and a Ready Pod with git-$shortsha were not available within 600s"
  fi
  kubectl -n "$app" get deployment "$app-web" -o json \
    > "$E2E_TMP/git-push-build-deployment.json" \
    || fail "could not record Deployment/$app-web"
  kubectl -n "$app" get pods -o json > "$E2E_TMP/git-push-build-pods.json" \
    || fail "could not record the $app web Pods"
  local deployment_image
  deployment_image=$(python3 - "$E2E_TMP/git-push-build-deployment.json" "$shortsha" << 'PY'
import json
import sys

path, shortsha = sys.argv[1:]
deploy = json.load(open(path))
for container in deploy["spec"]["template"]["spec"]["containers"]:
    image = container.get("image", "")
    if "git-%s" % shortsha in image:
        print(image)
        break
PY
  ) || fail "could not read the $app web Deployment image"
  [ -n "$deployment_image" ] || fail "Deployment/$app-web has no image for git-$shortsha"
  log "Deployment/$app-web is Ready with image $deployment_image"
}

# quickwit_index_has_hits <index> [query] [expected_pod expected_log]: silent
# bounded-wait predicate for the log data plane. With an expected Pod and log,
# up to 100 returned hits are examined for exact kubernetes.pod_name equality
# and log.strip() equality instead of accepting the aggregate hit count alone.
# Queries the Quickwit searcher directly on its forwarded port: the
# Controller's /v2/quickwit proxy enforces the controller:logs OAuth scope
# through Passport introspection, which the locally seeded E2E token cannot
# satisfy. A missing index (HTTP 404 before the first ingest), an empty result,
# and commit lag keep polling instead of passing or aborting. Each attempt
# replaces the persisted last outcome. Exact matches retain bounded JSON with
# the original num_hits and only the validated hit's Pod and log fields. Valid
# empty/nonmatching responses leave the error artifact empty, and the helper
# does not add request data to the diagnostic files.
quickwit_index_has_hits() {
  local index=$1 query=${2:-'*'} expected_pod=${3:-} expected_log=${4:-}
  local max_hits=1
  if [ -n "$expected_pod" ]; then
    max_hits=100
  fi
  local outcome="$E2E_TMP/quickwit-last-search-outcome.txt"
  local response="$E2E_TMP/quickwit-last-search-response.json"
  local error="$E2E_TMP/quickwit-last-search-error.txt"
  local raw_response="$response.next" raw_error="$error.next"
  local validated_response="$response.validated"
  local http_status curl_exit=0 parse_status=0
  rm -f "$raw_response" "$raw_error" "$validated_response"
  http_status=$(curl -sS --max-time 10 --get \
    --data-urlencode "query=$query" --data-urlencode "max_hits=$max_hits" \
    -o "$raw_response" -w '%{http_code}' \
    "http://127.0.0.1:17280/api/v1/$index/search" 2> "$raw_error") \
    || curl_exit=$?
  [ -n "$http_status" ] || http_status=000
  printf 'curl_exit=%s\nhttp_status=%s\n' "$curl_exit" "$http_status" > "$outcome"
  if [ -f "$raw_response" ]; then
    head -c 16384 "$raw_response" > "$response"
  else
    : > "$response"
  fi
  if [ -f "$raw_error" ]; then
    head -c 4096 "$raw_error" > "$error"
  else
    : > "$error"
  fi
  if [ "$curl_exit" -ne 0 ]; then
    rm -f "$raw_response" "$raw_error"
    return 1
  fi
  case "$http_status" in
    2??) ;;
    *)
      if [ -f "$raw_response" ]; then
        head -c 4096 "$raw_response" > "$error"
      fi
      rm -f "$raw_response" "$raw_error"
      return 1
      ;;
  esac
  python3 - "$raw_response" "$expected_pod" "$expected_log" \
    > "$validated_response" 2> /dev/null << 'PY' || parse_status=$?
import json
import sys

# Valid empty and nonmatching responses are retryable without error evidence;
# malformed responses use a distinct status so their bounded body can be kept.
try:
    with open(sys.argv[1]) as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError("search response is not an object")
    num_hits = data.get("num_hits", 0)
    if num_hits <= 0:
        sys.exit(1)
except (OSError, TypeError, ValueError):
    sys.exit(2)
expected_pod, expected_log = sys.argv[2:]
if not expected_pod:
    sys.exit(0)
hits = data.get("hits", [])
if not isinstance(hits, list):
    sys.exit(2)
for hit in hits:
    if not isinstance(hit, dict):
        continue
    kubernetes = hit.get("kubernetes", {})
    log = hit.get("log")
    if (isinstance(kubernetes, dict)
            and kubernetes.get("pod_name") == expected_pod
            and isinstance(log, str) and log.strip() == expected_log):
        evidence = {
            "num_hits": num_hits,
            "hits": [{
                "kubernetes": {"pod_name": kubernetes["pod_name"]},
                "log": log,
            }],
        }
        encoded = json.dumps(evidence, separators=(",", ":"))
        if len(encoded.encode("utf-8")) + 1 > 16384:
            sys.exit(3)
        sys.stdout.write(encoded + "\n")
        sys.exit(0)
sys.exit(1)
PY
  case "$parse_status" in
    0)
      if [ -n "$expected_pod" ]; then
        mv "$validated_response" "$response" || parse_status=$?
      fi
      ;;
    1)
      : > "$error"
      ;;
    2)
      if [ ! -s "$raw_error" ] && [ -f "$raw_response" ]; then
        head -c 4096 "$raw_response" > "$error"
      fi
      ;;
    *)
      printf 'Validated Quickwit search evidence exceeded 16 KiB.\n' > "$error"
      ;;
  esac
  rm -f "$raw_response" "$raw_error" "$validated_response"
  [ "$parse_status" -eq 0 ]
}

# quickwit_last_search_diagnostic: print only the last search outcome and its
# already-bounded error evidence. The helper does not add the search
# query, request headers, or a successful log payload to that output.
quickwit_last_search_diagnostic() {
  local outcome="$E2E_TMP/quickwit-last-search-outcome.txt"
  local error="$E2E_TMP/quickwit-last-search-error.txt"
  if [ ! -f "$outcome" ]; then
    printf 'Quickwit last search outcome is unavailable.\n' >&2
    return 0
  fi
  printf '===== Quickwit last search outcome =====\n' >&2
  cat "$outcome" >&2
  if [ -s "$error" ]; then
    printf '===== Quickwit last search error (bounded) =====\n' >&2
    head -c 4096 "$error" >&2
    printf '\n' >&2
  fi
}

# app_ready_web_pod_name <app>: print one Ready web Pod name for log streaming.
# Deleting or unready Pods are skipped; an empty selection is an error.
app_ready_web_pod_name() {
  local app=$1
  kubectl -n "$app" get pods -l "app=$app,type=web" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
for pod in items:
    metadata = pod.get("metadata", {})
    if metadata.get("deletionTimestamp"):
        continue
    conditions = pod.get("status", {}).get("conditions", [])
    if any(c.get("type") == "Ready" and c.get("status") == "True"
           for c in conditions):
        print(metadata.get("name", ""))
        sys.exit(0)
sys.exit(1)
'
}

# Rootless podman needs cgroup v2 (with user delegation) for kind nodes;
# fail loudly here instead of deep inside `kind create cluster`.
check_podman_prerequisites() {
  local rootless cgroup_version
  rootless=$(podman info --format '{{.Host.Security.Rootless}}' 2> /dev/null) \
    || fail "podman info failed; check that podman is usable for this user (rootless socket/service)"
  cgroup_version=$(podman info --format '{{.Host.CgroupsVersion}}' 2> /dev/null) || cgroup_version=
  if [ -z "$cgroup_version" ]; then
    # Older podman releases spell the template field without the "s".
    cgroup_version=$(podman info --format '{{.Host.CgroupVersion}}' 2> /dev/null) || cgroup_version=
  fi
  [ -n "$cgroup_version" ] || fail "could not determine the podman cgroup version"
  log "podman: rootless=$rootless cgroup=$cgroup_version"
  if [ "$rootless" = "true" ] && [ "$cgroup_version" != "v2" ]; then
    fail "rootless podman requires cgroup v2 for kind (found $cgroup_version); enable the unified cgroup hierarchy and user delegation"
  fi
}

# check_keyring_quota: record the host quota before creating a rootless kind
# node. setup_kind sets NoNewKeyring for nested runc containers, but an already
# exhausted quota can still prevent the outer Podman node from starting.
check_keyring_quota() {
  local maxkeys used
  [ -r /proc/sys/kernel/keys/maxkeys ] || return 0
  maxkeys=$(cat /proc/sys/kernel/keys/maxkeys 2> /dev/null) || return 0
  used=$(wc -l < /proc/keys 2> /dev/null) || return 0
  [ -n "$maxkeys" ] && [ -n "$used" ] || return 0
  if [ "$((maxkeys - used))" -lt 100 ]; then
    warn "kernel keyring quota is tight: $used/$maxkeys keys in use for this user; nested keyrings are disabled for this suite, but the outer node and other containers still need free keys"
  else
    log "kernel keyring quota: $used/$maxkeys keys in use"
  fi
}

# ensure_node_registry_dns <registry-host>: some rootless podman hosts hand
# the kind node a DNS upstream that cannot resolve public registries (VPN or
# stub resolvers). The node then cannot pull even preloaded images whose pod
# template sets imagePullPolicy=Always (the Builder's imagebuild Job template
# hardcodes it). When the node cannot resolve the registry but the host can,
# pin the host-resolved IPv4 address in the node's /etc/hosts; containerd
# re-reads it on every pull. No-op when the node resolves the name itself.
ensure_node_registry_dns() {
  local host=$1 node="$CLUSTER-control-plane" ip
  if podman exec "$node" getent hosts "$host" > /dev/null 2>&1; then
    return 0
  fi
  ip=$(getent ahostsv4 "$host" 2> /dev/null | awk 'NR == 1 {print $1}') || ip=
  if [ -z "$ip" ]; then
    warn "node and host cannot resolve $host; registry image pulls may fail"
    return 0
  fi
  log "node DNS cannot resolve $host; pinning $ip in the node /etc/hosts"
  podman exec "$node" sh -c \
    "grep -q ' $host\$' /etc/hosts || echo '$ip $host' >> /etc/hosts" \
    || fail "could not pin $host in the node /etc/hosts"
}

# configure_kind_inotify_instances records the node's inotify-instance limit
# and persistently raises values below 1024. The formal sysctl file and its
# effective value are production configuration and survive normal cleanup.
configure_kind_inotify_instances() {
  local node="$CLUSTER-control-plane" current
  current=$(podman exec "$node" cat /proc/sys/fs/inotify/max_user_instances) \
    || fail "could not read the kind node inotify instance limit"
  log "kind node /proc/sys/fs/inotify/max_user_instances=$current"
  if [ "$current" -ge 1024 ]; then
    log "kind node inotify instance limit is sufficient; no change required"
    return 0
  fi
  podman exec "$node" sh -c \
    "mkdir -p /etc/sysctl.d && printf '%s\n' 'fs.inotify.max_user_instances = 1024' > /etc/sysctl.d/99-drycc-inotify.conf" \
    || fail "could not write the kind node inotify sysctl configuration"
  podman exec "$node" sysctl -w fs.inotify.max_user_instances=1024 \
    || fail "could not apply the kind node inotify instance limit"
}

# install_kind_cri_base_spec gives nested Kubernetes containers sufficient
# nofile soft and hard limits on both new and reused kind nodes. The resolved
# node image supplies its own ctr and default OCI spec, so no node tag or host
# containerd configuration is assumed.
install_kind_cri_base_spec() {
  local node="$CLUSTER-control-plane" node_image
  local default_spec="$E2E_TMP/cri-base-default.json"
  local base_spec="$E2E_TMP/cri-base.json"
  local containerd_config="$E2E_TMP/containerd-config.toml"
  node_image=$(podman inspect "$node" --format '{{.ImageName}}') \
    || fail "could not resolve the kind node image"
  [ -n "$node_image" ] || fail "the kind node image name is empty"
  podman run --rm --entrypoint ctr "$node_image" -n k8s.io oci spec \
    > "$default_spec" || fail "could not generate the kind node OCI spec"
  python3 - "$default_spec" "$base_spec" << 'PY' \
    || fail "could not set nofile limits in the kind node OCI spec"
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    spec = json.load(stream)
process = spec.setdefault("process", {})
rlimits = process.setdefault("rlimits", [])
updated = []
seen_nofile = False
for limit in rlimits:
    if limit.get("type") == "RLIMIT_NOFILE":
        if seen_nofile:
            continue
        seen_nofile = True
        limit = dict(limit)
        limit["soft"] = 65536
        limit["hard"] = 65536
    updated.append(limit)
if not seen_nofile:
    updated.append({"type": "RLIMIT_NOFILE", "soft": 65536, "hard": 65536})
process["rlimits"] = updated
with open(sys.argv[2], "w", encoding="utf-8") as stream:
    json.dump(spec, stream, indent=2)
    stream.write("\n")
PY
  podman cp "$base_spec" "$node:/etc/containerd/cri-base.json" \
    || fail "could not copy the CRI base spec into the kind node"
  podman exec "$node" cat /etc/containerd/config.toml > "$containerd_config" \
    || fail "could not read the kind node containerd config"
  python3 - "$containerd_config" << 'PY' \
    || fail "could not configure the CRI base spec in the kind node"
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
section = '[plugins."io.containerd.grpc.v1.cri"]'
headers = [index for index, line in enumerate(lines) if line.strip() == section]
if len(headers) != 1:
    raise SystemExit(f"expected exactly one {section} table")
start = headers[0]
end = len(lines)
for index in range(start + 1, len(lines)):
    if lines[index].lstrip().startswith("["):
        end = index
        break
body = [
    line for line in lines[start + 1:end]
    if not re.match(r"^\s*base_runtime_spec\s*=", line)
]
lines[start + 1:end] = [
    '  base_runtime_spec = "/etc/containerd/cri-base.json"\n',
    *body,
]
path.write_text("".join(lines), encoding="utf-8")
PY
  podman cp "$containerd_config" "$node:/etc/containerd/config.toml" \
    || fail "could not copy the containerd config into the kind node"
  podman exec "$node" systemctl restart containerd \
    || fail "could not restart containerd in the kind node"
}

setup_kind() {
  require_cmd podman kind kubectl helm curl python3
  # This harness always runs kind on podman, even on hosts that have the
  # docker CLI (a shared agent may have no Docker daemon); never override an
  # inherited provider choice.
  if [ -z "${KIND_EXPERIMENTAL_PROVIDER:-}" ]; then
    export KIND_EXPERIMENTAL_PROVIDER=podman
  fi
  # Preflight: record tool versions. The host kind is authoritative
  # (Controller/Database convention): any valid version is used as-is and
  # recorded, never pinned. Helm v3 and v4 both run this chart's commands.
  local kind_actual helm_actual
  kind_actual=$(kind version 2> /dev/null | awk '{print $2}')
  helm_actual=$(helm version --short 2> /dev/null)
  log "preflight: kind=${kind_actual:-unknown} helm=${helm_actual:-unknown} podman=$(podman --version 2> /dev/null) kubectl=$(kubectl version --client 2> /dev/null | head -n 1)"
  case "$helm_actual" in
    v3.* | v4.*) ;;
    *) fail "helm v3 or v4 required, found ${helm_actual:-unknown}" ;;
  esac
  check_podman_prerequisites
  check_keyring_quota
  local charts_host=${DRYCC_CHARTS_URL#oci://}
  charts_host=${charts_host%%/*}
  if [ "${E2E_REUSE:-0}" = "1" ] && kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    log "reuse kind cluster $CLUSTER"
    install_kind_cri_base_spec
    configure_kind_inotify_instances
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    ensure_node_registry_dns "$charts_host"
    return
  fi
  log "create kind cluster $CLUSTER"
  log "runner: cpus=$(nproc 2> /dev/null || echo unknown) mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2> /dev/null || echo unknown)"
  local config="$E2E_TMP/kind-$CLUSTER.yaml"
  # The in-cluster Registry proxy (registry chart) serves on the node's
  # hostPort 5555 and the Controller pulls app images as
  # 127.0.0.1:5555/<app>:<tag>. containerd must treat that endpoint as plain
  # HTTP: the registry has no TLS in kind, so a mirror entry is required.
  # Rootless podman also charges every nested runc session keyring to the one
  # host uid. This disposable test node shares keyrings (NoNewKeyring) instead
  # of exhausting the kernel's small per-user maxkeys/maxbytes quota.
  cat > "$config" << EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry.mirrors."127.0.0.1:5555"]
    endpoint = ["http://127.0.0.1:5555"]
- |-
  [plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options]
    NoNewKeyring = true
EOF
  # Podman defaults each kind node to 2048 PIDs. The complete platform exceeds
  # that limit and runc then fails with "resource temporarily unavailable".
  # kind has no pids-limit flag, so use its documented containers.conf mechanism
  # for this create call only; never modify the user's host-level configuration.
  local containers_conf="$E2E_TMP/containers.conf"
  cat > "$containers_conf" << 'EOF'
[containers]
pids_limit = 65536
EOF
  CONTAINERS_CONF="$containers_conf" \
    kind create cluster --name "$CLUSTER" --config "$config" --kubeconfig "$KUBECONFIG" \
    || fail "kind cluster creation failed; check the runner CPU/memory/disk"
  # Journal the cluster for the host-side reaper. Only the cluster this run
  # created and owns is registered: a reuse run borrows the fixed dev cluster
  # and must never journal it. E2E_KEEP journals as kept, which the reaper
  # preserves instead of reclaiming.
  if [ -n "${AGENT_CLEANUP_API:-}" ] && [ "${E2E_REUSE:-0}" != "1" ]; then
    if [ "${E2E_KEEP:-0}" = "1" ]; then
      agent_cleanup_keep kind-cluster "$CLUSTER"
    else
      agent_cleanup_register kind-cluster "$CLUSTER"
    fi
  fi
  install_kind_cri_base_spec
  configure_kind_inotify_instances
  kubectl wait --for=condition=Ready nodes --all --timeout=180s
  ensure_node_registry_dns "$charts_host"
}

# prepare_environment: cluster preflight only. The Envoy Gateway and umbrella
# installs live in scenarios so a new scenario can be developed against an
# uninstalled (or reused) cluster.
prepare_environment() {
  setup_kind
}

# dump_diagnostics: bounded failure diagnostics. The orchestrator's ERR trap
# (`dump_diagnostics; exit 1`) exits immediately afterwards, so disabling
# errexit here never lets a failing run continue.
dump_diagnostics() {
  trap - ERR
  set +e
  local dir="$E2E_TMP/diagnostics"
  mkdir -p "$dir"
  printf '\n===== diagnostics (%s) =====\n' "$dir" >&2
  if [ -n "${CLUSTER:-}" ] && command -v kubectl > /dev/null 2>&1 \
    && [ -f "${KUBECONFIG:-}" ]; then
    kubectl get nodes -o wide > "$dir/nodes.txt" 2>&1
    tail -n 20 "$dir/nodes.txt" >&2
    kubectl get pods -A -o wide > "$dir/pods.txt" 2>&1
    kubectl get events -A --sort-by=.lastTimestamp > "$dir/events.txt" 2>&1
    kubectl get gatewayclass -o yaml > "$dir/gatewayclasses.yaml" 2>&1
    kubectl get gateway -A -o yaml > "$dir/gateways.yaml" 2>&1
    kubectl -n "$EG_NAMESPACE" get pods -o wide > "$dir/eg-pods.txt" 2>&1
    kubectl -n "$EG_NAMESPACE" logs deployment/envoy-gateway --tail=100 \
      > "$dir/eg-logs.txt" 2>&1
    kubectl -n "$PLATFORM_NAMESPACE" get pods,deploy,svc,endpoints -o wide \
      > "$dir/platform-resources.txt" 2>&1
    kubectl -n "$PLATFORM_NAMESPACE" get statefulset,job -o wide \
      > "$dir/platform-workloads.txt" 2>&1
    kubectl -n "$PLATFORM_NAMESPACE" describe pods > "$dir/platform-pods.yaml" 2>&1
    local component
    for component in controller-api controller-celery passport-api passport-celery builder; do
      kubectl -n "$PLATFORM_NAMESPACE" logs "deployment/drycc-$component" --tail=80 \
        > "$dir/$component.log" 2>&1
    done
    # Collector failures need both sides of a restart. Absent previous logs are
    # evidence, not a diagnostic failure; every command remains best effort.
    kubectl -n "$PLATFORM_NAMESPACE" logs -l app=drycc-fluentbit \
      --tail=100 --prefix=true > "$dir/fluentbit-current.log" 2>&1
    kubectl -n "$PLATFORM_NAMESPACE" logs -l app=drycc-fluentbit \
      --previous --tail=100 --prefix=true > "$dir/fluentbit-previous.log" 2>&1
    # Retain only termination-relevant Pod JSON, never container environment
    # values or other Pod spec data that can carry credentials.
    kubectl -n "$PLATFORM_NAMESPACE" get pods -l app=drycc-fluentbit -o json \
      2> "$dir/fluentbit-pods-error.txt" | python3 -c '
import json
import sys

try:
    data = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
items = []
for pod in data.get("items", []):
    statuses = []
    for field in ("initContainerStatuses", "containerStatuses"):
        for status in pod.get("status", {}).get(field, []):
            statuses.append({
                key: status[key]
                for key in ("name", "ready", "restartCount", "state", "lastState")
                if key in status
            })
    metadata = pod.get("metadata", {})
    items.append({
        "metadata": {"name": metadata.get("name"), "namespace": metadata.get("namespace")},
        "containerStatuses": statuses,
    })
json.dump({"items": items}, sys.stdout, indent=2)
sys.stdout.write("\n")
' > "$dir/fluentbit-pods.json" 2>&1
    local quickwit_role
    for quickwit_role in indexer searcher; do
      kubectl -n "$PLATFORM_NAMESPACE" logs -l "app=drycc-quickwit-$quickwit_role" \
        --tail=100 --prefix=true > "$dir/quickwit-$quickwit_role.log" 2>&1
    done
    kubectl get providers,functions,addonclasses,compositions,xrds -o wide \
      > "$dir/addons-resources.txt" 2>&1
    kubectl get releases.helm.m.crossplane.io -A -o yaml \
      > "$dir/addons-releases.yaml" 2>&1
    kubectl get generic.addons.drycc.dev -A -o yaml \
      > "$dir/addons-generic.yaml" 2>&1
    kubectl -n crossplane-system logs deployment/crossplane --tail=100 \
      > "$dir/addons-crossplane.log" 2>&1
    kubectl -n addons-e2e logs deployment/chart-registry --tail=100 \
      > "$dir/addons-chart-registry.log" 2>&1
    if command -v helm > /dev/null 2>&1; then
      helm list -A > "$dir/helm-releases.txt" 2>&1
      helm status drycc -n "$PLATFORM_NAMESPACE" > "$dir/helm-status.txt" 2>&1
    fi
    tail -n 20 "$dir/eg-pods.txt" >&2
    tail -n 20 "$dir/platform-resources.txt" >&2
    tail -n 20 "$dir/platform-workloads.txt" >&2
    tail -n 20 "$dir/events.txt" >&2
    tail -n 40 "$dir/fluentbit-current.log" >&2
    tail -n 40 "$dir/fluentbit-previous.log" >&2
    tail -n 60 "$dir/fluentbit-pods.json" >&2
    tail -n 40 "$dir/quickwit-indexer.log" >&2
    tail -n 40 "$dir/quickwit-searcher.log" >&2
  fi
}

cleanup() {
  set +e
  stop_port_forward
  remove_platform_hostnames
  if declare -F addons_e2e_cleanup > /dev/null; then
    addons_e2e_cleanup
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ "${E2E_REUSE:-0}" != "1" ] && [ -n "${CLUSTER:-}" ]; then
    # Delete only the cluster this run created; never `kind delete clusters`.
    kind delete cluster --name "$CLUSTER" --kubeconfig "${KUBECONFIG:-}" 2> /dev/null
    # Remove only a kubeconfig this harness created under $E2E_TMP; an
    # inherited KUBECONFIG belongs to the developer and must survive.
    case "${KUBECONFIG:-}" in
      "$E2E_TMP"/*) rm -f "$KUBECONFIG" ;;
    esac
  fi
  if [ "${E2E_KEEP:-0}" != "1" ] && [ -n "${E2E_TMP:-}" ]; then
    rm -rf "$E2E_TMP"
  fi
}