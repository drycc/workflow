#!/usr/bin/env bash
# Workflow platform E2E orchestrator (kind).
#
# Installs the assembled Drycc platform from the umbrella chart and drives the
# user journey through workflow-cli. Envoy Gateway and cert-manager are
# installed outside the umbrella, exactly as install.sh does.
#
# Usage:
#   _tests/platform-e2e.sh --list
#   _tests/platform-e2e.sh [--only <scenario>[,<scenario>...]]
#
# Environment:
#   PROFILE=core|extended  scenario profile (default: core)
#   E2E_REUSE=1            reuse a fixed kind cluster for development
#   E2E_KEEP=1             keep the cluster and artifacts after the run
#   E2E_ONLY=<names>       run the named scenarios (comma-separated)
#   E2E_PRELOAD=0          skip preloading the umbrella images into kind
#   CLI_BIN                existing workflow-cli binary (overrides build/image)
#   CLI_IMAGE              published CLI image fallback
#                          (default: registry.drycc.cc/drycc/workflow-cli:latest-linux-amd64)
#   DRYCC_CHARTS_URL       OCI registry for the component charts
#                          (default: oci://registry.drycc.cc/drycc/charts-testing)
#   E2E_PASSPORT_ADMIN_PASSWORD
#                          Passport admin password (default: generated per run)
#   EG_CHARTS_URL          OCI registry for Envoy Gateway charts
#                          (default: oci://docker.io/envoyproxy)
#   ENVOY_GATEWAY_VERSION  Envoy Gateway release (default: v1.10.0)
#   EG_CONTROLLER_IMAGE    EG control-plane image preloaded into kind
#   EG_ENVOY_IMAGE         Envoy data-plane image preloaded into kind
#                          (see _tests/README.md for defaults)
#   CERT_MANAGER_CHART_URL cert-manager chart (default: install.sh's testing chart)
#
# Scenario names use hyphens everywhere the user sees them; they map to
# scenario_<underscored> shell functions below.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/e2e_lib.sh"

# Agent-cleanup journaling (Woodpecker e2e agents only): CI cancel/timeout
# SIGKILLs the whole process group, so the EXIT trap below never runs and a
# kind cluster would be orphaned on the agent. The host-side reaper reclaims
# journaled resources of dead runs. Machines without the library keep the
# harness's own EXIT trap as the only cleanup, so everything here is optional.
if [ -z "${AGENT_CLEANUP_API:-}" ] && [ -r /usr/local/lib/agent-cleanup/lib.sh ]; then
  # shellcheck source=/dev/null
  source /usr/local/lib/agent-cleanup/lib.sh
fi
if [ -n "${AGENT_CLEANUP_API:-}" ]; then
  agent_cleanup_run_begin
fi
if ! declare -F agent_cleanup_run_end >/dev/null; then
  agent_cleanup_run_end() { :; }
fi

PROFILE=${PROFILE:-core}
E2E_REUSE=${E2E_REUSE:-0}
E2E_KEEP=${E2E_KEEP:-0}
E2E_ONLY=${E2E_ONLY:-}
case "$PROFILE" in
  core | extended) ;;
  *) die "PROFILE must be core or extended, found: $PROFILE" ;;
esac
export REPO_ROOT
export PROFILE E2E_REUSE E2E_KEEP E2E_ONLY

CLUSTER=${CLUSTER:-$(e2e_cluster_name)}
if [ "$E2E_REUSE" = "1" ]; then
  mkdir -p "$HOME/.cache/drycc-platform-e2e"
  export KUBECONFIG=${KUBECONFIG:-$HOME/.cache/drycc-platform-e2e/kubeconfig-$CLUSTER}
else
  export KUBECONFIG=${KUBECONFIG:-$E2E_TMP/kubeconfig}
fi
export CLUSTER KUBECONFIG
export PATH="$E2E_TMP/bin:$PATH"

# Scenario registry. `install` proves the assembled platform: kind cluster,
# Envoy Gateway, cert-manager, GeeseFS/RustFS ReadWriteMany storage, the CoreDNS
# Passport rewrite, and the generated umbrella chart. `preflight` is the smaller
# harness-only smoke test; it is no longer part of the default core flow but
# stays runnable with --only preflight for debugging.
CORE_SCENARIOS=(install seed-cli create-config git-push-build ps-route redeploy logs scale-destroy-rwx)
EXTENDED_SCENARIOS=(full-umbrella fluentbit-logs upgrade tls failure)
E2E_CLI_APP=e2eapp

# scenario_install: install the assembled platform and prove it is healthy.
# Order mirrors docs/specs/2026-12-06-platform-e2e-design.md section 8.3:
# Envoy Gateway (CRDs, controller, GatewayClass), the complete cert-manager
# chart, the CoreDNS Passport rewrite (before the umbrella so Controller/Builder
# can resolve the public Passport name), then the generated umbrella chart.
# csi-s3 runs after the platform is
# Ready because it uses RustFS and reads storage-creds from the umbrella.
# Idempotent for E2E_REUSE=1: helm upgrade --install and kubectl apply.
scenario_install() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class
  install_cert_manager
  add_passport_dns
  # Both run profiles install the core dependency set first. PROFILE=extended
  # adds the complete umbrella later in scenario_full_umbrella.
  E2E_UMBRELLA_DEPENDENCY_PROFILE=core generate_umbrella
  install_umbrella
  wait_platform_ready
  install_rwx_storage

  wait_for 300 gatewayclass_accepted \
    || fail "GatewayClass/eg did not reach Accepted=True within 300s"
  log "GatewayClass/eg Accepted=True"

  wait_for 300 platform_gateway_programmed \
    || fail "Gateway/drycc-gateway did not reach Accepted=True and Programmed=True within 300s"
  log "Gateway/drycc-gateway Accepted=True Programmed=True"
  wait_for 300 certificate_ready \
    || fail "Certificate/drycc-tls did not reach Ready=True within 300s"
  log "Certificate/drycc-tls Ready=True"
  wait_for 60 tls_secret_present \
    || fail "Secret/drycc-tls did not contain tls.crt and tls.key within 60s"
  log "Secret/drycc-tls contains both TLS PEM fields"
  wait_for 300 gateway_https_listener_programmed \
    || fail "Gateway/drycc-gateway listener https-443 was not Programmed within 300s"
  log "Gateway/drycc-gateway listener https-443 is Programmed"
  assert_platform_https_endpoints

  wait_for 120 platform_passport_creds_ok \
    || fail "secret/passport-creds is missing the Builder OAuth client with the controller:hook scope"
  log "secret/passport-creds carries the Builder key, secret and controller:hook scope"

  registry_requires_auth \
    || fail "the Registry did not answer 401 for an unauthenticated GET /v2/"
  log "Registry answers 401 for an unauthenticated /v2/"

  # The Passport name resolution needs the Passport Service the umbrella just
  # created (the rewrite itself was installed before the umbrella).
  assert_passport_name_resolves
  assert_passport_name_resolves_in_controller
  storageclass_s3_rwx_present \
    || fail "StorageClass/$RWX_STORAGE_CLASS is missing"
  log "StorageClass/$RWX_STORAGE_CLASS present"
}

# scenario_seed_cli: acquire the CLI, reach the Controller through a local
# port-forward, seed a headless token, and create/select the shared workspace.
scenario_seed_cli() {
  acquire_cli
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80
  DRYCC_ENDPOINT=http://127.0.0.1:38080
  export DRYCC_ENDPOINT
  seed_admin_token
  cli_env

  local cli="$E2E_REPO_ROOT/_tests/cli.sh" whoami_output
  if ! whoami_output=$("$cli" whoami 2>&1); then
    printf '%s\n' "$whoami_output" >&2
    fail "drycc whoami failed for the seeded $E2E_CLI_USER user"
  fi
  printf '%s\n' "$whoami_output" | grep -q "You are $E2E_CLI_USER " \
    || fail "drycc whoami did not name the seeded $E2E_CLI_USER user"
  log "$whoami_output"
  create_workspace "$E2E_CLI_WORKSPACE"
  log "CLI authenticated as $E2E_CLI_USER; workspace $DRYCC_WORKSPACE selected"
}

# scenario_create_config: create the app and its config/RWX volume through the
# CLI. Keep the app for the build; the web=/data mount is asserted only after
# that build creates the web ptype. Namespace/PVC checks make reruns idempotent
# without hiding a malformed live object.
scenario_create_config() {
  cli_env
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" app="$E2E_CLI_APP"
  if kubectl get namespace "$app" > /dev/null 2>&1; then
    log "reuse app $app (namespace already exists)"
  else
    "$cli" create "$app" --no-remote \
      || fail "drycc create $app --no-remote failed"
  fi
  kubectl get namespace "$app" > /dev/null 2>&1 \
    || fail "Controller did not create namespace $app"

  "$cli" config set E2E_PROBE=platform -a "$app" \
    || fail "drycc config set failed for $app"
  local config_output
  if ! config_output=$("$cli" config -a "$app" 2>&1); then
    printf '%s\n' "$config_output" >&2
    fail "drycc config list failed for $app"
  fi
  printf '%s\n' "$config_output" > "$E2E_TMP/create-config-config.txt"
  printf '%s\n' "$config_output" | grep -qx 'E2E_PROBE=platform' \
    || fail "drycc config did not show E2E_PROBE=platform for $app"
  log "app $app config contains E2E_PROBE=platform"

  if kubectl -n "$app" get pvc data > /dev/null 2>&1; then
    log "reuse app $app volume data (PVC already exists)"
  else
    "$cli" volumes add data 1G -a "$app" \
      || fail "drycc volumes add data failed for $app"
  fi
  if ! wait_for 300 pvc_csi_rwx_bound "$app" data; then
    kubectl -n "$app" describe pvc data >&2 || true
    fail "PVC $app/data did not become Bound with ReadWriteMany on $RWX_STORAGE_CLASS within 300s"
  fi
  kubectl -n "$app" get pvc data -o json > "$E2E_TMP/create-config-pvc.json" \
    || fail "could not record PVC $app/data"
  log "PVC $app/data is Bound with ReadWriteMany on $RWX_STORAGE_CLASS"

  local volume_output
  if ! volume_output=$("$cli" volumes info data -a "$app" 2>&1); then
    printf '%s\n' "$volume_output" >&2
    fail "drycc volumes info data failed for $app"
  fi
  printf '%s\n' "$volume_output" > "$E2E_TMP/create-config-volume.txt"
  printf '%s\n' "$volume_output" | grep -Eq '^Name:[[:space:]]*data[[:space:]]*$' \
    || fail "drycc volumes info did not show volume data for $app"
  printf '%s\n' "$volume_output" | grep -Eq '^Type:[[:space:]]*csi[[:space:]]*$' \
    || fail "drycc volumes info did not show the csi type for $app/data"
  log "app $app volume data recorded; app retained for the build and post-build mount"
}

# volume_data_web_mounted: the Controller queues mount_app after committing the
# volume PATCH, so a successful CLI request does not make the path immediately
# visible. Keep the latest CLI rendering as run evidence.
volume_data_web_mounted() {
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" app="$E2E_CLI_APP"
  local volume_output status=0
  volume_output=$("$cli" volumes info data -a "$app" 2>&1) || status=$?
  printf '%s\n' "$volume_output" > "$E2E_TMP/git-push-build-volume.txt"
  [ "$status" -eq 0 ] || return 1
  printf '%s\n' "$volume_output" | grep -Eq "web[[:space:]]*=[[:space:]]*['\"]?/data"
}

# scenario_git_push_build: drive the central user journey through the real
# Builder SSH endpoint. The streamed log is the primary build evidence; all
# subsequent checks pin the resulting Job, Registry tag, CLI Release and Pod to
# the exact commit pushed here. Mount the pre-created RWX volume only after the
# first Release has supplied the web ptype.
scenario_git_push_build() {
  cli_env
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" app="$E2E_CLI_APP"
  push_base_image "$app"
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80
  configure_git_remote
  start_tcp_port_forward "$PLATFORM_NAMESPACE" service/drycc-builder 32222 2222

  local shortsha push_log="$E2E_TMP/git-push-build.log" status=0
  shortsha=$(git -C "$E2E_TMP/app" rev-parse --short=8 HEAD) \
    || fail "could not resolve the sample app commit"
  GIT_SSH_COMMAND="ssh -i $E2E_TMP/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
    timeout 900 git -C "$E2E_TMP/app" push drycc HEAD:master \
    > "$push_log" 2>&1 || status=$?
  stop_port_forward
  if [ "$status" -ne 0 ]; then
    cat "$push_log" >&2 || true
    dump_imagebuild_pod_logs "$app" "$shortsha"
    fail "git push/build for $app commit $shortsha failed with exit $status"
  fi
  tail -n 20 "$push_log"
  log "git push for $app commit $shortsha exited 0; build log captured in $push_log"

  wait_build_and_release "$app" "$shortsha"

  "$cli" volumes mount data web=/data -a "$app" \
    || fail "drycc volumes mount data web=/data failed for $app after its first Release"
  wait_for 120 volume_data_web_mounted \
    || fail "drycc volumes info data did not show web=/data for $app within 120s"
  log "app $app volume data is mounted at web=/data"
}

# scenario_ps_route: prove the CLI sees a running web process with its RWX
# mount, attach the explicit app domain, and drive an HTTP request through the
# per-app Envoy data plane. The Controller creates no default app domain.
scenario_ps_route() {
  cli_env
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" app="$E2E_CLI_APP"
  local domain="$app.$PLATFORM_DOMAIN" marker="drycc platform e2e $app"
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80

  local ps_output
  if ! ps_output=$("$cli" ps -a "$app" 2>&1); then
    printf '%s\n' "$ps_output" >&2
    fail "drycc ps failed for $app"
  fi
  printf '%s\n' "$ps_output" > "$E2E_TMP/ps-route-ps.txt"
  printf '%s\n' "$ps_output" | awk '
    NR == 1 { next }
    $3 == "up" && $4 == "web" {
      split($5, ready, "/")
      if (ready[1] ~ /^[1-9][0-9]*$/ && ready[1] == ready[2]) found = 1
    }
    END { exit(found ? 0 : 1) }
  ' || fail "drycc ps did not show a fully Ready running web pod for $app"
  log "drycc ps shows a running web process with a Ready pod"

  wait_for 300 app_web_pod_data_ready "$app" \
    || fail "no Ready $app web Pod mounted PVC/data at /data within 300s"
  kubectl -n "$app" get pods -l "app=$app,type=web" -o json \
    > "$E2E_TMP/ps-route-pods.json" \
    || fail "could not record the mounted $app web Pods"
  log "a Ready $app web Pod has PVC/data mounted at /data"

  # The current CLI requires an explicit ptype for domains add; web is the
  # process served by the Controller's default Service and HTTPRoute.
  local domain_output domain_status=0
  domain_output=$("$cli" domains add "$domain" -a "$app" --ptype web 2>&1) \
    || domain_status=$?
  printf '%s\n' "$domain_output" > "$E2E_TMP/ps-route-domain.txt"
  if [ "$domain_status" -ne 0 ]; then
    # Reuse runs may already own the domain; an existing correct attachment is
    # idempotent, but any other CLI error remains a failure with its output.
    if ! app_domain_route_ready "$app" "$domain"; then
      printf '%s\n' "$domain_output" >&2
      fail "drycc domains add $domain failed for $app"
    fi
    log "reuse existing domain attachment $domain"
  fi
  wait_for 300 app_domain_route_ready "$app" "$domain" \
    || fail "ListenerSet/HTTPRoute for $app did not attach $domain within 300s"
  kubectl -n "$app" get listenerset "$app-http-80" -o json \
    > "$E2E_TMP/ps-route-listenerset.json" \
    || fail "could not record ListenerSet/$app-http-80"
  kubectl -n "$app" get httproute "$app" -o json \
    > "$E2E_TMP/ps-route-httproute.json" \
    || fail "could not record HTTPRoute/$app"
  log "ListenerSet/$app-http-80 and HTTPRoute/$app carry $domain"

  wait_for 300 app_gateway_accepted_programmed "$app" \
    || fail "Gateway/$app did not reach Accepted=True and Programmed=True within 300s"
  kubectl -n "$app" get gateway "$app" -o json \
    > "$E2E_TMP/ps-route-gateway.json" \
    || fail "could not record Gateway/$app"
  wait_for 300 app_envoy_dataplane_ready "$app" \
    || fail "the ClusterIP Envoy data plane for Gateway/$app was not Ready within 300s"
  local svc service_type
  svc=$(envoy_service_for_app "$app") \
    || fail "could not identify the Envoy Service for Gateway/$app"
  kubectl -n "$app" get service "$svc" -o json \
    > "$E2E_TMP/ps-route-envoy-service.json" \
    || fail "could not record Service/$svc"
  service_type=$(kubectl -n "$app" get service "$svc" -o jsonpath='{.spec.type}') \
    || fail "could not read Service/$svc type"
  [ "$service_type" = "ClusterIP" ] \
    || fail "Envoy Service/$svc has type ${service_type:-unknown}, expected ClusterIP"
  log "Gateway/$app is Accepted/Programmed; Service/$svc is Ready ClusterIP"

  port_forward_envoy "$app" 18080
  wait_for 120 app_http_marker_responding "$domain" "$marker" \
    || fail "GET / through Service/$svc with Host $domain did not return the sample marker within 120s"
  curl -fsS --max-time 10 -H "Host: $domain" http://127.0.0.1:18080/ \
    > "$E2E_TMP/ps-route-http.html" \
    || fail "could not record the HTTP response from Service/$svc"
  grep -Fq "$marker" "$E2E_TMP/ps-route-http.html" \
    || fail "the recorded HTTP response did not contain $marker"
  log "HTTP 127.0.0.1:18080/ with Host $domain returned: $marker"
  stop_port_forward
}

# scenario_redeploy: push a second commit to the live app and prove the rolling
# update end to end. Reuses the repository and registered Builder SSH key from
# git-push-build and the domain attached by ps-route; it must not call
# configure_git_remote, which would recreate the repository and drop the new
# commit. The new marker is absent from the original page, so the HTTP
# assertion can only pass once the new Release serves traffic.
scenario_redeploy() {
  cli_env
  local app="$E2E_CLI_APP"
  local domain="$app.$PLATFORM_DOMAIN"
  local marker="drycc platform e2e $app redeployed"
  local old_sha new_sha

  old_sha=$(git -C "$E2E_TMP/app" rev-parse --short=8 HEAD) \
    || fail "could not resolve the sample app commit before redeploy"
  sed -i "s|<body>.*</body>|<body>$marker</body>|" "$E2E_TMP/app/index.html" \
    || fail "could not rewrite the sample app marker for redeploy"
  git -C "$E2E_TMP/app" add index.html \
    || fail "could not stage the redeploy marker change"
  git -C "$E2E_TMP/app" commit -m "Platform E2E redeploy" > /dev/null \
    || fail "could not commit the redeploy marker change"
  new_sha=$(git -C "$E2E_TMP/app" rev-parse --short=8 HEAD) \
    || fail "could not resolve the redeploy sample app commit"
  [ "$new_sha" != "$old_sha" ] \
    || fail "the redeploy edit did not produce a new commit for $app"

  # The volume mount after the first build restarts the web ptype through a
  # deploy pipeline that can still hold the Controller's per-ptype lock when
  # this push arrives ("there is an executing pipeline"). Retry only that
  # lock contention with a bounded backoff; any other push error fails at once.
  local push_log="$E2E_TMP/redeploy-git-push.log" status=1 attempt
  for attempt in $(seq 1 10); do
    start_tcp_port_forward "$PLATFORM_NAMESPACE" service/drycc-builder 32222 2222
    status=0
    GIT_SSH_COMMAND="ssh -i $E2E_TMP/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
      timeout 900 git -C "$E2E_TMP/app" push drycc HEAD:master \
      > "$push_log" 2>&1 || status=$?
    stop_port_forward
    [ "$status" -eq 0 ] && break
    if ! grep -q 'there is an executing pipeline' "$push_log"; then
      break
    fi
    log "redeploy push attempt $attempt: the previous deploy pipeline still holds the web lock; retrying in 30s"
    sleep 30
  done
  if [ "$status" -ne 0 ]; then
    cat "$push_log" >&2 || true
    dump_imagebuild_pod_logs "$app" "$new_sha"
    fail "redeploy git push/build for $app commit $new_sha failed with exit $status"
  fi
  log "redeploy push for $app commit $new_sha exited 0"

  wait_build_and_release "$app" "$new_sha"

  port_forward_envoy "$app" 18080
  wait_for 300 app_http_marker_responding "$domain" "$marker" \
    || fail "GET / with Host $domain did not return the redeployed marker within 300s"
  curl -fsS --max-time 10 -H "Host: $domain" http://127.0.0.1:18080/ \
    > "$E2E_TMP/redeploy-http.html" \
    || fail "could not record the HTTP response after redeploy"
  grep -Fq "$marker" "$E2E_TMP/redeploy-http.html" \
    || fail "the recorded redeploy HTTP response did not contain $marker"
  stop_port_forward
  log "redeploy of $app serves the new marker through Envoy: $marker"
}

# scenario_logs: prove both log paths available in the core profile. The CLI
# ps logs command streams a container log through the Controller websocket and
# the Kubernetes API; its exit code is the assertion because the sample httpd
# may not print anything. The Controller's release pipeline also ingests
# application event logs into Quickwit (logs-<app> index); query the searcher
# directly because the Controller's quickwit proxy requires a Passport-issued
# controller:logs token that the seeded headless token cannot provide.
scenario_logs() {
  cli_env
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" app="$E2E_CLI_APP"
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80
  local pod
  pod=$(app_ready_web_pod_name "$app") \
    || fail "no Ready web Pod found for $app to stream logs from"

  local logs_output
  if ! logs_output=$("$cli" ps logs "$pod" --lines 50 -a "$app" 2>&1); then
    printf '%s\n' "$logs_output" >&2
    fail "drycc ps logs $pod failed for $app"
  fi
  printf '%s\n' "$logs_output" > "$E2E_TMP/logs-ps-logs.txt"
  log "drycc ps logs $pod succeeded for $app (websocket stream established)"

  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-quickwit-searcher 17280 7280
  wait_for 300 quickwit_index_has_hits "logs-$app" \
    || fail "Quickwit index logs-$app had no Controller event log hits within 300s"
  curl -fsS --max-time 10 --get \
    --data-urlencode 'query=*' --data-urlencode 'max_hits=1' \
    "http://127.0.0.1:17280/api/v1/logs-$app/search" \
    > "$E2E_TMP/logs-quickwit-search.json" \
    || fail "could not record the Quickwit search response for logs-$app"
  stop_port_forward
  log "Quickwit index logs-$app returns ingested Controller event logs"
}

# app_web_replicas_ready <app> <expected>: the web Deployment has completed its
# scale and exactly <expected> current Ready web Pods all mount PVC/data at
# /data. Requiring the mount on both Pods prevents a container-local directory
# from masquerading as a successful cross-Pod RWX check.
app_web_replicas_ready() {
  local app=$1 expected=$2
  kubectl -n "$app" get deployment "$app-web" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

expected = int(sys.argv[1])
try:
    deploy = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
spec = deploy.get("spec", {})
status = deploy.get("status", {})
if spec.get("replicas", 0) != expected:
    sys.exit(1)
if status.get("observedGeneration", 0) < deploy.get("metadata", {}).get("generation", 0):
    sys.exit(1)
for field in ("updatedReplicas", "availableReplicas", "readyReplicas"):
    if status.get(field, 0) != expected:
        sys.exit(1)
' "$expected" || return 1
  kubectl -n "$app" get pods -l "app=$app,type=web" -o json 2> /dev/null \
    | python3 -c '
import json
import sys

expected = int(sys.argv[1])
try:
    items = json.load(sys.stdin).get("items", [])
except ValueError:
    sys.exit(1)
ready = []
for pod in items:
    metadata = pod.get("metadata", {})
    if metadata.get("deletionTimestamp"):
        continue
    labels = metadata.get("labels", {})
    if labels.get("app") != sys.argv[2] or labels.get("type") != "web":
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
        sys.exit(1)
    mounted = any(
        mount.get("name") == "data" and mount.get("mountPath") == "/data"
        for container in spec.get("containers", [])
        for mount in container.get("volumeMounts", [])
    )
    if not mounted:
        sys.exit(1)
    ready.append(metadata.get("name"))
if len(ready) != expected or any(not name for name in ready):
    sys.exit(1)
' "$expected" "$app"
}

# app_destroyed <app>: wait until the namespace and the app-owned default
# HTTPRoute/Gateway are all absent. The explicit route checks make deletion
# evidence independent of the Controller API returning success.
app_destroyed() {
  local app=$1
  if kubectl get namespace "$app" > /dev/null 2>&1; then
    return 1
  fi
  if kubectl -n "$app" get httproute "$app" > /dev/null 2>&1; then
    return 1
  fi
  if kubectl -n "$app" get gateway "$app" > /dev/null 2>&1; then
    return 1
  fi
  return 0
}

# scenario_scale_destroy_rwx: scale the real web Deployment, exchange a marker
# between two mounted Pods, then destroy the app and prove namespace/route
# cleanup. The marker and path are fixed, non-secret test data.
scenario_scale_destroy_rwx() {
  cli_env
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" app="$E2E_CLI_APP"
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80

  local scale_output
  if ! scale_output=$("$cli" scale web=2 -a "$app" 2>&1); then
    printf '%s\n' "$scale_output" >&2
    fail "drycc scale web=2 failed for $app"
  fi
  printf '%s\n' "$scale_output" > "$E2E_TMP/scale-destroy-rwx-scale.txt"
  wait_for 600 app_web_replicas_ready "$app" 2 \
    || fail "Deployment/$app-web did not reach two Ready mounted Pods within 600s"
  kubectl -n "$app" get pods -l "app=$app,type=web" -o json \
    > "$E2E_TMP/scale-destroy-rwx-pods.json" \
    || fail "could not record the two scaled $app web Pods"

  local pod_names
  pod_names=$(python3 - "$E2E_TMP/scale-destroy-rwx-pods.json" << 'PY'
import json
import sys

items = json.load(open(sys.argv[1])).get("items", [])
ready = []
for pod in items:
    metadata = pod.get("metadata", {})
    if metadata.get("deletionTimestamp"):
        continue
    conditions = pod.get("status", {}).get("conditions", [])
    if any(c.get("type") == "Ready" and c.get("status") == "True" for c in conditions):
        ready.append(metadata.get("name", ""))
if len(ready) != 2 or any(not name for name in ready):
    sys.exit(1)
print("\n".join(ready))
PY
  ) || fail "could not identify exactly two Ready $app web Pods"
  local -a pods=()
  mapfile -t pods <<< "$pod_names"
  [ "${#pods[@]}" -eq 2 ] || fail "expected two web Pod names, found ${#pods[@]}"
  [ "${pods[0]}" != "${pods[1]}" ] || fail "the RWX proof requires two distinct web Pods"
  log "scale web=2 produced Ready mounted Pods ${pods[0]} and ${pods[1]}"

  local marker=drycc-platform-e2e-rwx-cross-pod
  local marker_path=/data/drycc-platform-e2e-rwx-cross-pod actual
  kubectl -n "$app" exec "${pods[0]}" -- \
    sh -c "printf '%s\\n' '$marker' > '$marker_path'" \
    || fail "could not write the RWX marker in ${pods[0]}"
  if ! actual=$(kubectl -n "$app" exec "${pods[1]}" -- cat "$marker_path"); then
    fail "could not read the RWX marker written by ${pods[0]} from ${pods[1]}"
  fi
  [ "$actual" = "$marker" ] \
    || fail "cross-Pod RWX read returned an unexpected marker"
  printf 'writer=%s\nreader=%s\nmarker=%s\n' \
    "${pods[0]}" "${pods[1]}" "$actual" > "$E2E_TMP/scale-destroy-rwx-rwx.txt"
  log "RWX marker $actual written by ${pods[0]} and read from ${pods[1]}"

  kubectl -n "$app" get httproute "$app" > /dev/null 2>&1 \
    || fail "HTTPRoute/$app was absent before destroy"
  kubectl -n "$app" get gateway "$app" > /dev/null 2>&1 \
    || fail "Gateway/$app was absent before destroy"
  local destroy_output
  if ! destroy_output=$("$cli" destroy -a "$app" --confirm "$app" 2>&1); then
    printf '%s\n' "$destroy_output" >&2
    fail "drycc destroy failed for $app"
  fi
  printf '%s\n' "$destroy_output" > "$E2E_TMP/scale-destroy-rwx-destroy.txt"
  wait_for 300 app_destroyed "$app" \
    || fail "namespace $app and its HTTPRoute/Gateway were not removed within 300s"
  if kubectl get namespace "$app" > /dev/null 2>&1; then
    fail "namespace $app still exists after destroy"
  fi
  if kubectl -n "$app" get httproute "$app" > /dev/null 2>&1; then
    fail "HTTPRoute/$app still exists after destroy"
  fi
  if kubectl -n "$app" get gateway "$app" > /dev/null 2>&1; then
    fail "Gateway/$app still exists after destroy"
  fi
  printf 'namespace=%s absent\nhttproute=%s absent\ngateway=%s absent\n' \
    "$app" "$app" "$app" > "$E2E_TMP/scale-destroy-rwx-absent.txt"
  log "drycc destroy removed namespace $app, HTTPRoute/$app, and Gateway/$app"
  stop_port_forward
}

# scenario_full_umbrella: move from the core dependency set used by install to
# the complete working-tree umbrella. Reuse the runtime values generated by the
# initial install and preserve the resolved chart versions as run evidence.
scenario_full_umbrella() {
  generate_full_umbrella
  preload_umbrella_images
  upgrade_umbrella
  wait_platform_ready --allow-missing-controller-job
  wait_for 600 observability_components_ready \
    || fail "Grafana, FluentBit, and VictoriaMetrics were not all present and Ready within 600s"
  log "full umbrella is Ready with Grafana, FluentBit, and VictoriaMetrics"
}

# scenario_fluentbit_logs: prove the FluentBit collection data plane delivers
# this run's container stdout into Quickwit. A short-lived BusyBox Pod emits a
# UUID that cannot match an earlier run. The server-side query filters on the
# marker Pod name, and the predicate also requires a returned hit from exactly
# that Pod whose log.strip() is exactly the marker; Quickwit's own search logs
# and num_hits alone cannot pass. The assertion queries the searcher directly
# because the Controller's quickwit proxy enforces a Passport-introspected
# controller:logs scope that the seeded headless token cannot satisfy. The
# bounded poll absorbs FluentBit flush intervals and Quickwit commit lag.
scenario_fluentbit_logs() {
  local marker pod query
  marker=$(python3 -c 'import uuid; print(uuid.uuid4())') \
    || fail "could not generate the FluentBit delivery marker"
  pod="drycc-fluentbit-marker-$marker"
  query="kubernetes.pod_name:\"$pod\" AND \"$marker\""
  kubectl -n "$PLATFORM_NAMESPACE" run "$pod" \
    --image="$BUSYBOX_IMAGE" --restart=Never --image-pull-policy=IfNotPresent \
    --command -- sh -c "printf '%s\n' '$marker'" > /dev/null \
    || fail "could not create the FluentBit marker Pod $pod"

  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-quickwit-searcher 17280 7280
  if ! wait_for 600 quickwit_index_has_hits logs-drycc "$query" "$pod" "$marker"; then
    quickwit_last_search_diagnostic
    fail "Quickwit index logs-drycc had no FluentBit-delivered record for marker $marker within 600s"
  fi
  cp "$E2E_TMP/quickwit-last-search-response.json" \
    "$E2E_TMP/fluentbit-logs-search.json" \
    || fail "could not save the validated Quickwit search response for marker $marker in logs-drycc"
  kubectl -n "$PLATFORM_NAMESPACE" delete pod "$pod" \
    --ignore-not-found --wait=true --timeout=180s > /dev/null \
    || fail "could not delete the FluentBit marker Pod $pod after its record was indexed"
  stop_port_forward
  log "Quickwit index logs-drycc returns this run's FluentBit-delivered marker $marker"
}

# scenario_upgrade: exercise the documented no-change helm upgrade with exactly
# the same chart and values. The core journey has destroyed its app by now, so
# prove the API with whoami and apps list rather than requiring a replacement.
scenario_upgrade() {
  upgrade_umbrella
  wait_platform_ready --allow-missing-controller-job
  cli_env
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" whoami_output apps_output
  if ! whoami_output=$("$cli" whoami 2>&1); then
    printf '%s\n' "$whoami_output" >&2
    fail "drycc whoami failed after the umbrella upgrade"
  fi
  printf '%s\n' "$whoami_output" > "$E2E_TMP/upgrade-whoami.txt"
  printf '%s\n' "$whoami_output" | grep -q "You are $E2E_CLI_USER " \
    || fail "drycc whoami did not name $E2E_CLI_USER after the umbrella upgrade"
  if ! apps_output=$("$cli" apps list 2>&1); then
    printf '%s\n' "$apps_output" >&2
    fail "drycc apps list failed after the umbrella upgrade"
  fi
  printf '%s\n' "$apps_output" > "$E2E_TMP/upgrade-apps.txt"
  log "helm upgrade preserved platform readiness, whoami, and apps list"
}

# scenario_tls: reuse core's complete cert-manager installation. Core installs
# with the selfSigned issuer; enable_tls switches the issuer to acme and upgrades,
# then substitutes a same-name selfSigned Issuer because kind cannot satisfy
# public ACME HTTP01.
scenario_tls() {
  enable_tls
  wait_for 300 certificate_ready \
    || fail "Certificate/drycc-tls did not reach Ready=True within 300s"
  log "Certificate/drycc-tls Ready=True"
  wait_for 60 tls_secret_present \
    || fail "Secret/drycc-tls did not contain tls.crt and tls.key within 60s"
  log "Secret/drycc-tls contains both TLS PEM fields"
  wait_for 300 platform_gateway_programmed \
    || fail "Gateway/drycc-gateway was not Accepted/Programmed after enabling TLS within 300s"
  wait_for 300 gateway_https_listener_programmed \
    || fail "Gateway/drycc-gateway listener https-443 was not Programmed within 300s"
  kubectl -n "$PLATFORM_NAMESPACE" get gateway drycc-gateway -o json \
    > "$E2E_TMP/tls-gateway.json" \
    || fail "could not record Gateway/drycc-gateway after enabling TLS"
  log "Gateway/drycc-gateway listener https-443 is Programmed with drycc-tls"
}

# scenario_failure: prove user-facing API validation and the failing-build path.
# Current Controller versions create an initial v1 Release with the app. Capture
# the Release list before the push and require it to be unchanged afterwards, so
# the assertion covers both that behavior and older versions with no Releases.
scenario_failure() {
  cli_env
  local cli="$E2E_REPO_ROOT/_tests/cli.sh" app=e2ebad
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80

  local invalid_output invalid_status=0
  invalid_output=$("$cli" create Invalid_App --no-remote 2>&1) || invalid_status=$?
  printf '%s\n' "$invalid_output" > "$E2E_TMP/failure-invalid-create.txt"
  [ "$invalid_status" -ne 0 ] \
    || fail "drycc create Invalid_App unexpectedly succeeded"
  printf '%s\n' "$invalid_output" | grep -Eq '(^|[^0-9])4[0-9]{2}([^0-9]|$)' \
    || fail "invalid app creation did not report its 4xx API status"
  printf '%s\n' "$invalid_output" | grep -Eiq 'app name|invalid.*name' \
    || fail "invalid app creation did not explain the app-name validation error"
  log "invalid app name failed with a clear 4xx API validation error"

  "$cli" create "$app" --no-remote \
    || fail "drycc create $app --no-remote failed"
  kubectl get namespace "$app" > /dev/null 2>&1 \
    || fail "Controller did not create namespace $app"
  local releases_before
  if ! releases_before=$("$cli" releases -a "$app" 2>&1); then
    printf '%s\n' "$releases_before" >&2
    fail "drycc releases failed for $app before the intentional build failure"
  fi
  printf '%s\n' "$releases_before" > "$E2E_TMP/failure-releases-before.txt"
  push_base_image "$app"
  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80
  E2E_CLI_APP="$app" configure_git_remote
  cat > "$E2E_TMP/app/Dockerfile" << EOF
FROM 127.0.0.1:5555/$app/$app:base
RUN exit 1
EOF
  git -C "$E2E_TMP/app" add Dockerfile \
    || fail "could not stage the intentionally failing Dockerfile"
  git -C "$E2E_TMP/app" commit -m "Intentionally fail the platform E2E build" > /dev/null \
    || fail "could not commit the intentionally failing Dockerfile"
  local shortsha
  shortsha=$(git -C "$E2E_TMP/app" rev-parse --short=8 HEAD) \
    || fail "could not resolve the failing sample app commit"
  start_tcp_port_forward "$PLATFORM_NAMESPACE" service/drycc-builder 32222 2222

  local push_log="$E2E_TMP/failure-git-push.log" push_status=0
  GIT_SSH_COMMAND="ssh -i $E2E_TMP/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
    timeout 900 git -C "$E2E_TMP/app" push drycc HEAD:master \
    > "$push_log" 2>&1 || push_status=$?
  stop_port_forward
  [ "$push_status" -ne 0 ] \
    || fail "git push for intentionally broken $app commit $shortsha unexpectedly succeeded"
  grep -q 'error: failed to push some refs' "$push_log" \
    || fail "the failing $app push did not report a git error"
  log "failing Dockerfile push for $app commit $shortsha exited $push_status"

  if ! wait_for 900 imagebuild_job_failed "$app" "$shortsha"; then
    dump_imagebuild_pod_logs "$app" "$shortsha"
    fail "imagebuilder Job for $app commit $shortsha did not reach Failed=True within 900s"
  fi
  local job failed
  job=$(imagebuild_job_name "$app" "$shortsha") \
    || fail "could not identify the failed imagebuilder Job for $app commit $shortsha"
  failed=$(kubectl -n "$PLATFORM_NAMESPACE" get job "$job" \
    -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}') \
    || fail "could not read the failed imagebuilder Job condition"
  [ "$failed" = "True" ] || fail "imagebuilder Job $job did not have Failed=True"
  printf 'job=%s failed=%s\n' "$job" "$failed" > "$E2E_TMP/failure-job.txt"
  dump_imagebuild_pod_logs "$app" "$shortsha"
  log "imagebuilder Job $job is Failed=True for the intentional RUN exit 1"

  start_port_forward "$PLATFORM_NAMESPACE" service/drycc-controller-api 38080 80
  local releases_output
  if ! releases_output=$("$cli" releases -a "$app" 2>&1); then
    printf '%s\n' "$releases_output" >&2
    fail "drycc releases failed for $app after the intentional build failure"
  fi
  printf '%s\n' "$releases_output" > "$E2E_TMP/failure-releases.txt"
  if [ "$releases_output" != "$releases_before" ]; then
    printf 'Release list before the failed push:\n%s\nRelease list afterwards:\n%s\n' \
      "$releases_before" "$releases_output" >&2
    fail "the failing build created or changed a Release for $app"
  fi
  log "the failed build created no new Release and left the existing Release list unchanged for $app"

  local destroy_output
  if ! destroy_output=$("$cli" destroy -a "$app" --confirm "$app" 2>&1); then
    printf '%s\n' "$destroy_output" >&2
    fail "drycc destroy failed for throwaway app $app"
  fi
  printf '%s\n' "$destroy_output" > "$E2E_TMP/failure-destroy.txt"
  wait_for 300 app_destroyed "$app" \
    || fail "throwaway app $app was not destroyed within 300s"
  stop_port_forward
  log "destroyed throwaway app $app after the failed-build assertions"
}

# scenario_preflight: kind + Envoy Gateway smoke test. It creates the cluster
# (prepare_environment), installs the EG CRDs/controller/GatewayClass in the
# install.sh order, then applies a minimal Gateway in drycc and waits for
# Accepted=True, Programmed=True and a Ready Envoy data plane. The throwaway
# Gateway is deleted again before the scenario ends.
scenario_preflight() {
  install_gateway_crds
  install_envoy_gateway
  install_gateway_class

  wait_for 300 gatewayclass_accepted \
    || fail "GatewayClass/eg did not reach Accepted=True within 300s"
  log "GatewayClass/eg Accepted=True"

  apply_preflight_gateway
  wait_for 300 preflight_gateway_accepted_programmed \
    || fail "Gateway/$PREFLIGHT_GATEWAY_NAME did not reach Accepted=True and Programmed=True within 300s"
  log "Gateway/$PREFLIGHT_GATEWAY_NAME Accepted=True Programmed=True in $PLATFORM_NAMESPACE"

  wait_for 300 preflight_envoy_dataplane_ready \
    || fail "Envoy data-plane Deployment/Service for Gateway/$PREFLIGHT_GATEWAY_NAME not Ready within 300s"
  log "Envoy data plane for Gateway/$PREFLIGHT_GATEWAY_NAME Ready"

  remove_preflight_gateway
}

selected_scenarios() {
  local all=("${CORE_SCENARIOS[@]+"${CORE_SCENARIOS[@]}"}")
  if [ "$PROFILE" = "extended" ]; then
    all+=("${EXTENDED_SCENARIOS[@]+"${EXTENDED_SCENARIOS[@]}"}")
  fi
  if [ -n "$E2E_ONLY" ]; then
    printf '%s\n' "$E2E_ONLY" | tr ',' '\n' | tr -d ' '
    return
  fi
  printf '%s\n' "${all[@]+"${all[@]}"}"
}

run_scenario() {
  local name=$1
  local function_name="scenario_${name//-/_}"
  local start=$SECONDS
  if ! declare -F "$function_name" > /dev/null; then
    fail "unknown scenario: $name"
  fi
  log "scenario $name"
  "$function_name"
  log "PASS $name ($((SECONDS - start))s)"
}

main() {
  if [ "${1:-}" = "--list" ]; then
    selected_scenarios
    # --list never creates a cluster; drop only a temp dir this run owns.
    if [ "${E2E_TMP_OWNED:-0}" = "1" ]; then
      rm -rf "$E2E_TMP"
    fi
    return
  fi
  if [ "${1:-}" = "--only" ]; then
    E2E_ONLY=${2:?scenario name required}
    export E2E_ONLY
  fi

  trap 'cleanup; agent_cleanup_run_end' EXIT
  # dump_diagnostics disables errexit while collecting; exit immediately so
  # a failing command cannot let the run continue past the first failure.
  trap 'dump_diagnostics; exit 1' ERR

  local scenario
  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    if ! declare -F "scenario_${scenario//-/_}" > /dev/null; then
      fail "unknown scenario: $scenario"
    fi
  done < <(selected_scenarios)

  prepare_environment

  while IFS= read -r scenario; do
    [ -n "$scenario" ] || continue
    run_scenario "$scenario"
  done < <(selected_scenarios)
}

main "$@"