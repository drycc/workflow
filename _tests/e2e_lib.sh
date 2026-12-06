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
e2e_cluster_name() {
  if [ "${E2E_REUSE:-0}" = "1" ]; then
    printf 'drycc-platform-e2e-dev\n'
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

# kind_load_image <image>: pull on the host if absent, then load into this
# run's kind cluster so pods never depend on in-cluster registry egress.
# `kind load docker-image` shells out to the docker CLI for the host-side
# inspect/save even under the podman provider, so save a docker-archive with
# podman and load that instead.
kind_load_image() {
  local image=$1
  log "preload image $image into kind cluster $CLUSTER"
  podman image exists "$image" || podman pull "$image"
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
      envoyService:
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

# --------------------------------------------------------- routing helpers

# Generic background port-forward, used from Task 2 on to reach the ClusterIP
# data-plane Service (no MetalLB in kind). PORT_FORWARD_PID is stopped by
# cleanup.
PORT_FORWARD_PID=

# start_port_forward <namespace> <service> <local-port> <remote-port>
start_port_forward() {
  local namespace=$1 service=$2 local_port=$3 remote_port=$4
  require_cmd curl
  log "port-forward service/$service $local_port:$remote_port in $namespace"
  kubectl -n "$namespace" port-forward "service/$service" \
    "$local_port:$remote_port" > "$E2E_TMP/port-forward.log" 2>&1 &
  PORT_FORWARD_PID=$!
  wait_for 60 curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$local_port/" \
    || fail "port-forward to service/$service did not answer on 127.0.0.1:$local_port within 60s"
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
  if [ "${E2E_REUSE:-0}" = "1" ] && kind get clusters 2> /dev/null | grep -qx "$CLUSTER"; then
    log "reuse kind cluster $CLUSTER"
    kubectl wait --for=condition=Ready nodes --all --timeout=180s
    return
  fi
  log "create kind cluster $CLUSTER"
  log "runner: cpus=$(nproc 2> /dev/null || echo unknown) mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2> /dev/null || echo unknown)"
  local config="$E2E_TMP/kind-$CLUSTER.yaml"
  # The in-cluster Registry proxy (registry chart) serves on the node's
  # hostPort 5555 and the Controller pulls app images as
  # 127.0.0.1:5555/<app>:<tag>. containerd must treat that endpoint as plain
  # HTTP: the registry has no TLS in kind, so a mirror entry is required.
  cat > "$config" << EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
containerdConfigPatches:
- |-
  [plugins."io.containerd.grpc.v1.cri".registry.mirrors."127.0.0.1:5555"]
    endpoint = ["http://127.0.0.1:5555"]
EOF
  kind create cluster --name "$CLUSTER" --config "$config" --kubeconfig "$KUBECONFIG" \
    || fail "kind cluster creation failed; check the runner CPU/memory/disk"
  kubectl wait --for=condition=Ready nodes --all --timeout=180s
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
    if command -v helm > /dev/null 2>&1; then
      helm list -A > "$dir/helm-releases.txt" 2>&1
    fi
    tail -n 20 "$dir/eg-pods.txt" >&2
    tail -n 20 "$dir/platform-resources.txt" >&2
    tail -n 20 "$dir/events.txt" >&2
  fi
}

cleanup() {
  set +e
  stop_port_forward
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