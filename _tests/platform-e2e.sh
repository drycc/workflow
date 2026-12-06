#!/usr/bin/env bash
# Workflow platform E2E orchestrator (kind).
#
# Installs the assembled Drycc platform from the umbrella chart and drives the
# user journey through workflow-cli. Envoy Gateway is installed outside the
# umbrella, exactly as install.sh does.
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
#   EG_CHARTS_URL          OCI registry for Envoy Gateway charts
#                          (default: oci://docker.io/envoyproxy)
#   ENVOY_GATEWAY_VERSION  Envoy Gateway release (default: v1.10.0)
#   EG_CONTROLLER_IMAGE    EG control-plane image preloaded into kind
#   EG_ENVOY_IMAGE         Envoy data-plane image preloaded into kind
#                          (see _tests/README.md for defaults)
#
# Scenario names use hyphens everywhere the user sees them; they map to
# scenario_<underscored> shell functions below.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=/dev/null
source "$SCRIPT_DIR/e2e_lib.sh"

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

# Scenario registry. `preflight` proves the harness itself: kind cluster,
# Envoy Gateway install, GatewayClass/eg Accepted, and a throwaway Gateway
# Programmed in the fixed drycc namespace. The platform install and journey
# scenarios are added by later tasks; they extend these lists.
CORE_SCENARIOS=(preflight)
EXTENDED_SCENARIOS=()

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
  if ! declare -F "$function_name" > /dev/null; then
    fail "unknown scenario: $name"
  fi
  log "scenario $name"
  "$function_name"
  log "PASS $name"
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

  trap cleanup EXIT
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