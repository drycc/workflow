#!/usr/bin/env bash
# Install the independent Drycc Addon charts in dependency order.
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VERSIONS_FILE="${ADDONS_VERSIONS_FILE:-$SCRIPT_DIR/addons/versions.env}"
CHARTS_URL="${ADDONS_CHARTS_URL:-oci://registry.drycc.dev/drycc-addons/charts}"
NAMESPACE="${ADDONS_NAMESPACE:-crossplane-system}"
HELM_TIMEOUT="${ADDONS_HELM_TIMEOUT:-15m}"
HEALTH_TIMEOUT="${ADDONS_HEALTH_TIMEOUT:-10m}"
PLAIN_HTTP="${ADDONS_PLAIN_HTTP:-0}"
PROVIDER_LIST=""
VALUES_FILE=""

usage() {
  cat <<'EOF'
Usage: install-addons.sh --providers <helm[,aws,aliyun]> --values <file>

Install runtime, wait for Crossplane and its packages, install api, then install
provider catalogs. The values file configures the runtime release. Exact chart
versions come from addons/versions.env, or ADDONS_VERSIONS_FILE when set.

Environment:
  ADDONS_CHARTS_URL     OCI channel root (default: stable Drycc Addons channel)
  ADDONS_VERSIONS_FILE  Exact chart version matrix override
  ADDONS_NAMESPACE      Shared release namespace (default: crossplane-system)
  ADDONS_HELM_TIMEOUT   Timeout for each Helm release (default: 15m)
  ADDONS_HEALTH_TIMEOUT Timeout for each health wait (default: 10m)
  ADDONS_PLAIN_HTTP     Set to 1 for an isolated plain-HTTP OCI registry
  ADDONS_PROVIDER_HELM_REPOSITORY
                        OCI root written to provider-helm Compositions
                        (default: ADDONS_CHARTS_URL)
EOF
}

fail() {
  printf 'install-addons: error: %s\n' "$*" >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --providers)
      [ "$#" -ge 2 ] || fail '--providers requires a value'
      PROVIDER_LIST=$2
      shift 2
      ;;
    --values)
      [ "$#" -ge 2 ] || fail '--values requires a path'
      VALUES_FILE=$2
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      fail "unknown argument '$1'"
      ;;
  esac
done

[ -n "$PROVIDER_LIST" ] || fail '--providers is required'
[ -n "$VALUES_FILE" ] || fail '--values is required'
[ -f "$VALUES_FILE" ] || fail "values file not found: $VALUES_FILE"
[ -r "$VALUES_FILE" ] || fail "values file is not readable: $VALUES_FILE"
[ -f "$VERSIONS_FILE" ] || fail "versions file not found: $VERSIONS_FILE"
[ -r "$VERSIONS_FILE" ] || fail "versions file is not readable: $VERSIONS_FILE"
[[ "$CHARTS_URL" == oci://* && "$CHARTS_URL" != oci:// ]] \
  || fail 'ADDONS_CHARTS_URL must be a non-empty oci:// channel root'
CHARTS_URL=${CHARTS_URL%/}
PROVIDER_HELM_REPOSITORY="${ADDONS_PROVIDER_HELM_REPOSITORY:-$CHARTS_URL}"
PROVIDER_HELM_REPOSITORY=${PROVIDER_HELM_REPOSITORY%/}
[[ "$PROVIDER_HELM_REPOSITORY" == oci://* \
  && "$PROVIDER_HELM_REPOSITORY" != oci:// ]] \
  || fail 'ADDONS_PROVIDER_HELM_REPOSITORY must be a non-empty oci:// channel root'
[[ "$PLAIN_HTTP" == 0 || "$PLAIN_HTTP" == 1 ]] \
  || fail 'ADDONS_PLAIN_HTTP must be 0 or 1'
[ -n "$NAMESPACE" ] || fail 'ADDONS_NAMESPACE must not be empty'
[ -n "$HELM_TIMEOUT" ] || fail 'ADDONS_HELM_TIMEOUT must not be empty'
[ -n "$HEALTH_TIMEOUT" ] || fail 'ADDONS_HEALTH_TIMEOUT must not be empty'

IFS=',' read -r -a PROVIDERS <<< "$PROVIDER_LIST"
declare -A SELECTED=()
for provider in "${PROVIDERS[@]}"; do
  case "$provider" in
    helm|aws|aliyun)
      ;;
    *)
      fail "unknown provider '$provider' (supported names: helm, aws, aliyun)"
      ;;
  esac
  [ -z "${SELECTED[$provider]+configured}" ] \
    || fail "provider '$provider' is listed more than once"
  SELECTED[$provider]=1
done

# Read only the trusted matrix; inherited shell variables must not supply a
# missing chart version accidentally.
unset RUNTIME_VERSION API_VERSION PROVIDER_HELM_VERSION \
  PROVIDER_AWS_VERSION PROVIDER_ALIYUN_VERSION
# shellcheck source=/dev/null
source "$VERSIONS_FILE"
RUNTIME_VERSION=${RUNTIME_VERSION:-}
API_VERSION=${API_VERSION:-}
PROVIDER_HELM_VERSION=${PROVIDER_HELM_VERSION:-}
PROVIDER_AWS_VERSION=${PROVIDER_AWS_VERSION:-}
PROVIDER_ALIYUN_VERSION=${PROVIDER_ALIYUN_VERSION:-}

require_exact_version() {
  local name=$1
  local version=$2
  local exact_version='^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$'
  [[ "$version" =~ $exact_version ]] \
    || fail "$name must contain an exact chart version in $VERSIONS_FILE"
}

provider_version_variable() {
  case "$1" in
    helm) printf '%s\n' PROVIDER_HELM_VERSION ;;
    aws) printf '%s\n' PROVIDER_AWS_VERSION ;;
    aliyun) printf '%s\n' PROVIDER_ALIYUN_VERSION ;;
  esac
}

require_exact_version RUNTIME_VERSION "$RUNTIME_VERSION"
require_exact_version API_VERSION "$API_VERSION"
for provider in "${PROVIDERS[@]}"; do
  version_variable=$(provider_version_variable "$provider")
  version=${!version_variable}
  if [ -z "$version" ]; then
    fail "provider $provider is not implemented: $version_variable must name an exact chart version in $VERSIONS_FILE"
  fi
  require_exact_version "$version_variable" "$version"
done

command -v helm >/dev/null 2>&1 || fail 'helm is required'
command -v kubectl >/dev/null 2>&1 || fail 'kubectl is required'

PLAIN_HTTP_ARGS=()
PROVIDER_PLAIN_HTTP=false
if [ "$PLAIN_HTTP" = 1 ]; then
  PLAIN_HTTP_ARGS=(--plain-http)
  PROVIDER_PLAIN_HTTP=true
fi

printf 'Installing Addons runtime %s\n' "$RUNTIME_VERSION"
helm upgrade --install drycc-addons-runtime "$CHARTS_URL/runtime" \
  --version "$RUNTIME_VERSION" \
  --namespace "$NAMESPACE" --create-namespace \
  --values "$VALUES_FILE" \
  --wait --timeout "$HELM_TIMEOUT" "${PLAIN_HTTP_ARGS[@]}"

printf 'Waiting for Crossplane and shared packages\n'
kubectl wait --for=condition=Available deployment/crossplane \
  --namespace "$NAMESPACE" --timeout "$HEALTH_TIMEOUT"
kubectl wait --for=condition=Healthy function/function-patch-and-transform \
  --timeout "$HEALTH_TIMEOUT"
# Only runtime-managed upstream Providers gate dependent installation.
kubectl wait --for=condition=Healthy provider \
  --selector app.kubernetes.io/instance=drycc-addons-runtime \
  --timeout "$HEALTH_TIMEOUT"
if [ -n "${SELECTED[helm]+configured}" ]; then
  kubectl wait --for=condition=Established crd/releases.helm.m.crossplane.io \
    --timeout "$HEALTH_TIMEOUT"
fi

printf 'Installing Addons API %s\n' "$API_VERSION"
helm upgrade --install drycc-addons-api "$CHARTS_URL/api" \
  --version "$API_VERSION" \
  --namespace "$NAMESPACE" --create-namespace \
  --wait --timeout "$HELM_TIMEOUT" "${PLAIN_HTTP_ARGS[@]}"
kubectl wait --for=condition=Established crd/addonclasses.addons.drycc.dev \
  --timeout "$HEALTH_TIMEOUT"

for provider in "${PROVIDERS[@]}"; do
  version_variable=$(provider_version_variable "$provider")
  version=${!version_variable}
  printf 'Installing provider-%s catalog %s\n' "$provider" "$version"
  CATALOG_ARGS=(
    upgrade --install "drycc-addons-provider-$provider"
    "$CHARTS_URL/provider-$provider"
    --version "$version"
    --namespace "$NAMESPACE" --create-namespace
  )
  if [ "$provider" = helm ]; then
    CATALOG_ARGS+=(
      --set-string addon=
      --set "repository=$PROVIDER_HELM_REPOSITORY"
      --set "plainHTTP=$PROVIDER_PLAIN_HTTP"
    )
  fi
  CATALOG_ARGS+=(--wait --timeout "$HELM_TIMEOUT")
  helm "${CATALOG_ARGS[@]}" "${PLAIN_HTTP_ARGS[@]}"

  xrd_selector="app.kubernetes.io/instance=drycc-addons-provider-$provider"
  xrd_names=$(kubectl get compositeresourcedefinitions \
    --selector "$xrd_selector" --output name)
  [ -n "$xrd_names" ] \
    || fail "provider $provider catalog has no XRDs matching $xrd_selector"
  kubectl wait --for=condition=Established compositeresourcedefinitions \
    --selector "$xrd_selector" --timeout "$HEALTH_TIMEOUT"
done

printf 'Addons installation completed; create Addon instances through Controller.\n'
