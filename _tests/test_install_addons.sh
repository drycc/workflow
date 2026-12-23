#!/usr/bin/env bash
# Hermetic contract tests for install-addons.sh.
#
# Fake Helm and kubectl executables record one ordered line per invocation.
# They never contact a registry or cluster. Health and command failures are
# injected at the external-process boundary so the real installer control flow
# is exercised.
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
INSTALLER="$REPO_ROOT/install-addons.sh"
VERSIONS="$REPO_ROOT/addons/versions.env"
QUICKSTART="$REPO_ROOT/addons/values/quickstart.yaml"
PRODUCTION="$REPO_ROOT/addons/values/production.example.yaml"
DEFAULT_CHARTS="oci://registry.drycc.cc/drycc-addons/charts"

PASS=0
FAILED=0
TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/install-addons-test.XXXXXX")
trap 'rm -rf "$TEST_TMP"' EXIT

check() {
  local description=$1
  shift
  (set -e; "$@")
  local status=$?
  if [ "$status" -eq 0 ]; then
    printf 'ok - %s\n' "$description"
    PASS=$((PASS + 1))
  else
    printf 'not ok - %s\n' "$description" >&2
    FAILED=$((FAILED + 1))
  fi
}

new_case() {
  CASE_DIR=$(mktemp -d "$TEST_TMP/case.XXXXXX")
  FAKE_BIN="$CASE_DIR/bin"
  CALL_LOG="$CASE_DIR/calls.log"
  STDOUT_LOG="$CASE_DIR/stdout.log"
  STDERR_LOG="$CASE_DIR/stderr.log"
  EXPECTED_LOG="$CASE_DIR/expected.log"
  mkdir -p "$FAKE_BIN"
  : > "$CALL_LOG"

  cat > "$FAKE_BIN/helm" <<'EOF'
#!/usr/bin/env bash
{
  printf 'helm'
  for argument in "$@"; do
    printf ' %s' "$argument"
  done
  printf '\n'
} >> "$FAKE_CALL_LOG"
if [[ -n ${FAKE_HELM_FAIL_MATCH:-} && " $* " == *"${FAKE_HELM_FAIL_MATCH}"* ]]; then
  printf 'Error: simulated Helm failure at %s\n' "$FAKE_HELM_FAIL_MATCH" >&2
  exit 41
fi
EOF

  cat > "$FAKE_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
{
  printf 'kubectl'
  for argument in "$@"; do
    printf ' %s' "$argument"
  done
  printf '\n'
} >> "$FAKE_CALL_LOG"
if [[ " $* " == *' provider --selector app.kubernetes.io/instance=drycc-addons-runtime '* \
  && ${FAKE_PROVIDER_HEALTH:-healthy} != healthy ]]; then
  printf 'error: provider/provider-helm is %s: Healthy condition is False\n' \
    "$FAKE_PROVIDER_HEALTH" >&2
  exit 42
fi
if [[ -n ${FAKE_KUBECTL_FAIL_MATCH:-} && " $* " == *"${FAKE_KUBECTL_FAIL_MATCH}"* ]]; then
  printf 'error: simulated kubectl failure at %s\n' "$FAKE_KUBECTL_FAIL_MATCH" >&2
  exit 43
fi
if [[ " $* " == *' get compositeresourcedefinitions '* ]]; then
  if [[ -n ${FAKE_XRD_EMPTY_PROVIDER:-} \
    && " $* " == *"app.kubernetes.io/instance=drycc-addons-provider-${FAKE_XRD_EMPTY_PROVIDER}"* ]]; then
    exit 0
  fi
  printf 'compositeresourcedefinition.apiextensions.crossplane.io/generic.addons.drycc.cc\n'
fi
EOF
  chmod +x "$FAKE_BIN/helm" "$FAKE_BIN/kubectl"
}

run_installer() {
  set +e
  PATH="$FAKE_BIN:$PATH" \
    FAKE_CALL_LOG="$CALL_LOG" \
    FAKE_HELM_FAIL_MATCH="${HELM_FAIL_MATCH:-}" \
    FAKE_KUBECTL_FAIL_MATCH="${KUBECTL_FAIL_MATCH:-}" \
    FAKE_PROVIDER_HEALTH="${PROVIDER_HEALTH:-healthy}" \
    FAKE_XRD_EMPTY_PROVIDER="${XRD_EMPTY_PROVIDER:-}" \
    ADDONS_CHARTS_URL="${CHARTS_URL:-$DEFAULT_CHARTS}" \
    ADDONS_PLAIN_HTTP="${PLAIN_HTTP:-0}" \
    ADDONS_PROVIDER_HELM_REPOSITORY="${PROVIDER_HELM_REPOSITORY:-}" \
    ADDONS_VERSIONS_FILE="${VERSIONS_FILE:-$VERSIONS}" \
    bash "$INSTALLER" "$@" > "$STDOUT_LOG" 2> "$STDERR_LOG"
  STATUS=$?
  set -e
  return 0
}

assert_stderr_contains() {
  local expected=$1
  if ! grep -q -- "$expected" "$STDERR_LOG"; then
    printf 'expected stderr to contain: %s\nactual stderr:\n' "$expected" >&2
    cat "$STDERR_LOG" >&2
    return 1
  fi
}

assert_log_empty() {
  if [ -s "$CALL_LOG" ]; then
    printf 'expected no Helm or kubectl calls, got:\n' >&2
    cat "$CALL_LOG" >&2
    return 1
  fi
}

write_all_versions() {
  VERSIONS_FILE="$CASE_DIR/versions.env"
  cat > "$VERSIONS_FILE" <<'EOF'
RUNTIME_VERSION=1.2.3
API_VERSION=2.3.4
PROVIDER_HELM_VERSION=3.4.5
PROVIDER_AWS_VERSION=4.5.6
PROVIDER_ALIYUN_VERSION=5.6.7
EOF
}

expected_helm_success_log() {
  cat > "$EXPECTED_LOG" <<EOF
helm upgrade --install drycc-addons-runtime $DEFAULT_CHARTS/runtime --version 0.1.0 --namespace crossplane-system --create-namespace --values $QUICKSTART --wait --timeout 15m
kubectl wait --for=condition=Available deployment/crossplane --namespace crossplane-system --timeout 10m
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout 10m
kubectl wait --for=condition=Healthy provider --selector app.kubernetes.io/instance=drycc-addons-runtime --timeout 10m
kubectl wait --for=condition=Established crd/releases.helm.m.crossplane.io --timeout 10m
helm upgrade --install drycc-addons-api $DEFAULT_CHARTS/api --version 0.1.0 --namespace crossplane-system --create-namespace --wait --timeout 15m
kubectl wait --for=condition=Established crd/addonclasses.addons.drycc.cc --timeout 10m
helm upgrade --install drycc-addons-provider-helm $DEFAULT_CHARTS/provider-helm --version 0.1.0 --namespace crossplane-system --create-namespace --set-string addon= --set repository=$DEFAULT_CHARTS --set plainHTTP=false --wait --timeout 15m
kubectl get compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-helm --output name
kubectl wait --for=condition=Established compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-helm --timeout 10m
EOF
}

expected_calls_through_release_crd_wait() {
  cat > "$EXPECTED_LOG" <<EOF
helm upgrade --install drycc-addons-runtime $DEFAULT_CHARTS/runtime --version 0.1.0 --namespace crossplane-system --create-namespace --values $QUICKSTART --wait --timeout 15m
kubectl wait --for=condition=Available deployment/crossplane --namespace crossplane-system --timeout 10m
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout 10m
kubectl wait --for=condition=Healthy provider --selector app.kubernetes.io/instance=drycc-addons-runtime --timeout 10m
kubectl wait --for=condition=Established crd/releases.helm.m.crossplane.io --timeout 10m
EOF
}

test_installer_is_executable() {
  [ -x "$INSTALLER" ]
}

test_helm_order_versions_values_and_health_gates() {
  new_case
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -eq 0 ] || {
    cat "$STDERR_LOG" >&2
    return 1
  }
  expected_helm_success_log
  diff -u "$EXPECTED_LOG" "$CALL_LOG"
}

test_provider_order_and_native_catalog_only_installation() {
  new_case
  write_all_versions
  run_installer --providers aws,helm,aliyun --values "$QUICKSTART"
  [ "$STATUS" -eq 0 ] || {
    cat "$STDERR_LOG" >&2
    return 1
  }

  grep '^helm .*drycc-addons-provider-' "$CALL_LOG" > "$CASE_DIR/catalogs.log"
  cat > "$EXPECTED_LOG" <<EOF
helm upgrade --install drycc-addons-provider-aws $DEFAULT_CHARTS/provider-aws --version 4.5.6 --namespace crossplane-system --create-namespace --wait --timeout 15m
helm upgrade --install drycc-addons-provider-helm $DEFAULT_CHARTS/provider-helm --version 3.4.5 --namespace crossplane-system --create-namespace --set-string addon= --set repository=$DEFAULT_CHARTS --set plainHTTP=false --wait --timeout 15m
helm upgrade --install drycc-addons-provider-aliyun $DEFAULT_CHARTS/provider-aliyun --version 5.6.7 --namespace crossplane-system --create-namespace --wait --timeout 15m
EOF
  diff -u "$EXPECTED_LOG" "$CASE_DIR/catalogs.log"
  grep 'compositeresourcedefinitions' "$CALL_LOG" > "$CASE_DIR/xrd-health.log"
  cat > "$EXPECTED_LOG" <<EOF
kubectl get compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-aws --output name
kubectl wait --for=condition=Established compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-aws --timeout 10m
kubectl get compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-helm --output name
kubectl wait --for=condition=Established compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-helm --timeout 10m
kubectl get compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-aliyun --output name
kubectl wait --for=condition=Established compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-aliyun --timeout 10m
EOF
  diff -u "$EXPECTED_LOG" "$CASE_DIR/xrd-health.log"
  grep -q "drycc-addons-runtime $DEFAULT_CHARTS/runtime --version 1.2.3" "$CALL_LOG"
  grep -q "drycc-addons-api $DEFAULT_CHARTS/api --version 2.3.4" "$CALL_LOG"
  if grep '^helm .*drycc-addons-provider-\(aws\|aliyun\)' "$CALL_LOG" \
    | grep -Eq 'addon=|instance=|repository=|plainHTTP='; then
    printf 'native catalogs received Helm dispatch values\n' >&2
    return 1
  fi
}

test_plain_http_option_and_custom_channel_root() {
  new_case
  CHARTS_URL="oci://127.0.0.1:5555/drycc-addons/charts-testing"
  PLAIN_HTTP=1
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -eq 0 ] || {
    cat "$STDERR_LOG" >&2
    return 1
  }
  [ "$(grep -c '^helm ' "$CALL_LOG")" -eq 3 ]
  [ "$(grep -c -- '--plain-http' "$CALL_LOG")" -eq 3 ]
  grep -q "drycc-addons-runtime $CHARTS_URL/runtime --version 0.1.0" "$CALL_LOG"
  grep -q "drycc-addons-api $CHARTS_URL/api --version 0.1.0" "$CALL_LOG"
  grep -q -- "--set repository=$CHARTS_URL --set plainHTTP=true" "$CALL_LOG"
}

test_provider_helm_repository_uses_in_cluster_endpoint() {
  new_case
  CHARTS_URL="oci://127.0.0.1:15000/drycc-addons/charts-testing"
  PROVIDER_HELM_REPOSITORY="oci://chart-registry.addons-e2e.svc:5000/drycc-addons/charts-testing"
  PLAIN_HTTP=1
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -eq 0 ] || {
    cat "$STDERR_LOG" >&2
    return 1
  }
  grep -q "drycc-addons-runtime $CHARTS_URL/runtime --version 0.1.0" "$CALL_LOG"
  grep -q "drycc-addons-api $CHARTS_URL/api --version 0.1.0" "$CALL_LOG"
  grep -q "drycc-addons-provider-helm $CHARTS_URL/provider-helm --version 0.1.0" "$CALL_LOG"
  grep -q -- "--set repository=$PROVIDER_HELM_REPOSITORY --set plainHTTP=true" "$CALL_LOG"
}

test_idempotent_reinstall_uses_the_same_ordered_upgrade_commands() {
  new_case
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -eq 0 ]
  cp "$CALL_LOG" "$CASE_DIR/first.log"
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -eq 0 ]
  cat "$CASE_DIR/first.log" "$CASE_DIR/first.log" > "$EXPECTED_LOG"
  diff -u "$EXPECTED_LOG" "$CALL_LOG"
  [ "$(grep -c '^helm upgrade --install ' "$CALL_LOG")" -eq 6 ]
  if grep -Eq '^helm (install|template|show|pull)( |$)' "$CALL_LOG"; then
    printf 'reinstall used a non-idempotent or auxiliary Helm operation\n' >&2
    return 1
  fi
}

test_unknown_provider_fails_before_any_change() {
  new_case
  run_installer --providers helm,unknown --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains "unknown provider 'unknown'"
  assert_log_empty
}

test_unimplemented_native_providers_fail_before_any_change() {
  local provider variable
  for provider in aws aliyun; do
    case "$provider" in
      aws) variable=PROVIDER_AWS_VERSION ;;
      aliyun) variable=PROVIDER_ALIYUN_VERSION ;;
    esac
    new_case
    run_installer --providers "$provider" --values "$QUICKSTART"
    [ "$STATUS" -ne 0 ]
    assert_stderr_contains "provider $provider is not implemented"
    assert_stderr_contains "$variable"
    assert_log_empty
  done
}

test_missing_values_arguments_and_file_fail_before_any_change() {
  new_case
  run_installer --providers helm --values "$CASE_DIR/absent.yaml"
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains 'values file not found'
  assert_log_empty

  run_installer --providers helm
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains '--values is required'
  assert_log_empty

  run_installer --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains '--providers is required'
  assert_log_empty
}

test_missing_versions_file_or_entry_fails_before_any_change() {
  new_case
  VERSIONS_FILE="$CASE_DIR/absent.env"
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains 'versions file not found'
  assert_log_empty

  VERSIONS_FILE="$CASE_DIR/incomplete.env"
  cat > "$VERSIONS_FILE" <<'EOF'
RUNTIME_VERSION=0.1.0
API_VERSION=
PROVIDER_HELM_VERSION=0.1.0
EOF
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains 'API_VERSION'
  assert_log_empty
}

test_invalid_exact_versions_fail_before_external_calls() {
  local variable invalid name current_value
  while IFS='|' read -r variable invalid; do
    new_case
    write_all_versions
    while IFS='=' read -r name current_value; do
      if [ "$name" = "$variable" ]; then
        printf '%s=%s\n' "$name" "$invalid"
      else
        printf '%s=%s\n' "$name" "$current_value"
      fi
    done < "$VERSIONS_FILE" > "$CASE_DIR/updated-versions.env"
    mv "$CASE_DIR/updated-versions.env" "$VERSIONS_FILE"

    run_installer --providers helm,aws,aliyun --values "$QUICKSTART"
    if [ "$STATUS" -eq 0 ]; then
      printf 'accepted invalid exact version %s=%s\n' "$variable" "$invalid" >&2
      return 1
    fi
    assert_stderr_contains "$variable must contain an exact chart version"
    assert_log_empty
  done <<'EOF'
RUNTIME_VERSION|latest
RUNTIME_VERSION|1.2
RUNTIME_VERSION|^1.2.3
RUNTIME_VERSION|1.2.*
API_VERSION|latest
API_VERSION|2.3
API_VERSION|^2.3.4
API_VERSION|2.3.*
PROVIDER_HELM_VERSION|latest
PROVIDER_HELM_VERSION|3.4
PROVIDER_HELM_VERSION|^3.4.5
PROVIDER_HELM_VERSION|3.4.*
PROVIDER_AWS_VERSION|latest
PROVIDER_AWS_VERSION|4.5
PROVIDER_AWS_VERSION|^4.5.6
PROVIDER_AWS_VERSION|4.5.*
PROVIDER_ALIYUN_VERSION|latest
PROVIDER_ALIYUN_VERSION|5.6
PROVIDER_ALIYUN_VERSION|^5.6.7
PROVIDER_ALIYUN_VERSION|5.6.*
EOF

  new_case
  VERSIONS_FILE="$CASE_DIR/testing-versions.env"
  cat > "$VERSIONS_FILE" <<'EOF'
RUNTIME_VERSION=1.2.3-testing.101
API_VERSION=2.3.4-testing.102
PROVIDER_HELM_VERSION=3.4.5-testing.103
PROVIDER_AWS_VERSION=4.5.6-testing.104
PROVIDER_ALIYUN_VERSION=5.6.7-testing.105
EOF
  run_installer --providers helm,aws,aliyun --values "$QUICKSTART"
  if [ "$STATUS" -ne 0 ]; then
    printf 'rejected immutable testing prerelease versions\n' >&2
    cat "$STDERR_LOG" >&2
    return 1
  fi
  grep -Fq "drycc-addons-runtime $DEFAULT_CHARTS/runtime --version 1.2.3-testing.101" "$CALL_LOG"
  grep -Fq "drycc-addons-api $DEFAULT_CHARTS/api --version 2.3.4-testing.102" "$CALL_LOG"
  grep -Fq "drycc-addons-provider-helm $DEFAULT_CHARTS/provider-helm --version 3.4.5-testing.103" "$CALL_LOG"
  grep -Fq "drycc-addons-provider-aws $DEFAULT_CHARTS/provider-aws --version 4.5.6-testing.104" "$CALL_LOG"
  grep -Fq "drycc-addons-provider-aliyun $DEFAULT_CHARTS/provider-aliyun --version 5.6.7-testing.105" "$CALL_LOG"
}

test_runtime_helm_failure_stops_before_health_checks() {
  new_case
  HELM_FAIL_MATCH=drycc-addons-runtime
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  [ "$(wc -l < "$CALL_LOG")" -eq 1 ]
  grep -q '^helm upgrade --install drycc-addons-runtime ' "$CALL_LOG"
}

test_crossplane_health_failure_blocks_api_and_catalog() {
  new_case
  KUBECTL_FAIL_MATCH=deployment/crossplane
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  [ "$(wc -l < "$CALL_LOG")" -eq 2 ]
  grep -q 'deployment/crossplane' "$CALL_LOG"
  if grep -Eq 'drycc-addons-api|drycc-addons-provider-helm' "$CALL_LOG"; then
    return 1
  fi
}

test_function_health_failure_blocks_provider_wait_api_and_catalog() {
  new_case
  KUBECTL_FAIL_MATCH=function/function-patch-and-transform
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  [ "$(wc -l < "$CALL_LOG")" -eq 3 ]
  if grep -Eq 'provider .*drycc-addons-runtime|drycc-addons-api|drycc-addons-provider-helm' "$CALL_LOG"; then
    return 1
  fi
}

test_unhealthy_upstream_provider_blocks_api_and_catalog() {
  new_case
  PROVIDER_HEALTH=unhealthy
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains 'provider/provider-helm is unhealthy'
  cat > "$EXPECTED_LOG" <<EOF
helm upgrade --install drycc-addons-runtime $DEFAULT_CHARTS/runtime --version 0.1.0 --namespace crossplane-system --create-namespace --values $QUICKSTART --wait --timeout 15m
kubectl wait --for=condition=Available deployment/crossplane --namespace crossplane-system --timeout 10m
kubectl wait --for=condition=Healthy function/function-patch-and-transform --timeout 10m
kubectl wait --for=condition=Healthy provider --selector app.kubernetes.io/instance=drycc-addons-runtime --timeout 10m
EOF
  diff -u "$EXPECTED_LOG" "$CALL_LOG"
  if grep -Eq 'drycc-addons-api|drycc-addons-provider-' "$CALL_LOG"; then
    printf 'an unhealthy upstream Provider allowed dependent installation\n' >&2
    return 1
  fi
}

test_release_crd_health_failure_blocks_api_and_catalogs() {
  new_case
  KUBECTL_FAIL_MATCH=crd/releases.helm.m.crossplane.io
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  expected_calls_through_release_crd_wait
  diff -u "$EXPECTED_LOG" "$CALL_LOG"
  if grep -Eq 'drycc-addons-api|addonclasses\.addons\.drycc\.cc|drycc-addons-provider-' "$CALL_LOG"; then
    printf 'Release CRD failure allowed API or catalog installation\n' >&2
    return 1
  fi
}

test_api_helm_failure_stops_before_api_health_and_catalogs() {
  new_case
  HELM_FAIL_MATCH=drycc-addons-api
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  expected_calls_through_release_crd_wait
  cat >> "$EXPECTED_LOG" <<EOF
helm upgrade --install drycc-addons-api $DEFAULT_CHARTS/api --version 0.1.0 --namespace crossplane-system --create-namespace --wait --timeout 15m
EOF
  diff -u "$EXPECTED_LOG" "$CALL_LOG"
  if grep -q 'drycc-addons-provider-' "$CALL_LOG"; then
    printf 'API Helm failure allowed provider catalog installation\n' >&2
    return 1
  fi
}

test_api_crd_health_failure_blocks_catalog() {
  new_case
  KUBECTL_FAIL_MATCH=crd/addonclasses.addons.drycc.cc
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  grep -q 'drycc-addons-api' "$CALL_LOG"
  if grep -q 'drycc-addons-provider-helm' "$CALL_LOG"; then
    return 1
  fi
}

test_catalog_helm_failure_stops_later_catalogs() {
  new_case
  write_all_versions
  HELM_FAIL_MATCH=drycc-addons-provider-aws
  run_installer --providers aws,helm,aliyun --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  grep -q 'drycc-addons-provider-aws' "$CALL_LOG"
  if grep -Eq 'drycc-addons-provider-(helm|aliyun)' "$CALL_LOG"; then
    return 1
  fi
}

test_empty_catalog_xrd_selection_stops_later_catalogs() {
  new_case
  write_all_versions
  XRD_EMPTY_PROVIDER=aws
  run_installer --providers aws,helm,aliyun --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  assert_stderr_contains 'provider aws catalog has no XRDs'
  grep -q 'drycc-addons-provider-aws' "$CALL_LOG"
  grep -q '^kubectl get compositeresourcedefinitions .*drycc-addons-provider-aws' "$CALL_LOG"
  if grep -Eq '^helm .*drycc-addons-provider-(helm|aliyun)' "$CALL_LOG"; then
    printf 'an empty XRD selection allowed a later catalog installation\n' >&2
    return 1
  fi
}

test_unestablished_catalog_xrd_stops_later_catalogs() {
  new_case
  write_all_versions
  KUBECTL_FAIL_MATCH='Established compositeresourcedefinitions --selector app.kubernetes.io/instance=drycc-addons-provider-aws'
  run_installer --providers aws,helm,aliyun --values "$QUICKSTART"
  [ "$STATUS" -ne 0 ]
  grep -q '^kubectl get compositeresourcedefinitions .*drycc-addons-provider-aws' "$CALL_LOG"
  grep -q '^kubectl wait .*drycc-addons-provider-aws' "$CALL_LOG"
  if grep -Eq '^helm .*drycc-addons-provider-(helm|aliyun)' "$CALL_LOG"; then
    printf 'an unhealthy XRD allowed a later catalog installation\n' >&2
    return 1
  fi
}

test_installer_never_deletes_resources_or_creates_xrs() {
  new_case
  run_installer --providers helm --values "$QUICKSTART"
  [ "$STATUS" -eq 0 ]
  if grep -Eiq '(^|[[:space:]])(delete|uninstall|remove)([[:space:]]|$)' "$CALL_LOG"; then
    printf 'resource deletion command found:\n' >&2
    cat "$CALL_LOG" >&2
    return 1
  fi
  awk '$1 == "kubectl" && $2 != "wait" && $2 != "get" { exit 1 }' "$CALL_LOG"
  awk '$1 == "helm" && ($2 != "upgrade" || $3 != "--install") { exit 1 }' "$CALL_LOG"
}

test_values_pin_helm_provider_function_and_exact_activation() {
  python3 - "$QUICKSTART" "$PRODUCTION" <<'PY'
import sys
import yaml

expected_provider = {
    "name": "provider-helm",
    "package": "xpkg.crossplane.io/crossplane-contrib/provider-helm:v1.2.0",
    "runtimeConfig": {
        "serviceAccountTemplate": {"metadata": {"name": "provider-helm"}}
    },
}
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as stream:
        values = yaml.safe_load(stream)
    assert values["providers"] == [expected_provider], (path, values["providers"])
    assert values["function"] == {
        "name": "function-patch-and-transform",
        "package": "xpkg.crossplane.io/crossplane-contrib/function-patch-and-transform:v0.11.3",
    }, (path, values["function"])
    activations = values["crossplane"]["provider"]["defaultActivations"]
    assert activations == ["releases.helm.m.crossplane.io"], (path, activations)
    assert all("*" not in activation for activation in activations)
PY
}

check 'installer is executable' test_installer_is_executable
check 'Helm install order, exact versions, values, and health gates' \
  test_helm_order_versions_values_and_health_gates
check 'provider order and native catalog-only installation without dispatch values' \
  test_provider_order_and_native_catalog_only_installation
check 'plain HTTP option and custom OCI channel root' \
  test_plain_http_option_and_custom_channel_root
check 'provider-helm Composition repository can use the in-cluster OCI endpoint' \
  test_provider_helm_repository_uses_in_cluster_endpoint
check 'idempotent reinstall repeats ordered helm upgrade --install commands' \
  test_idempotent_reinstall_uses_the_same_ordered_upgrade_commands
check 'unknown provider fails before any change' \
  test_unknown_provider_fails_before_any_change
check 'unimplemented native providers fail before any change' \
  test_unimplemented_native_providers_fail_before_any_change
check 'missing values arguments and files fail before any change' \
  test_missing_values_arguments_and_file_fail_before_any_change
check 'missing versions file or entry fails before any change' \
  test_missing_versions_file_or_entry_fails_before_any_change
check 'invalid exact versions fail before external calls; testing prereleases are valid' \
  test_invalid_exact_versions_fail_before_external_calls
check 'runtime Helm failure stops before health checks' \
  test_runtime_helm_failure_stops_before_health_checks
check 'Crossplane health failure blocks API and catalog' \
  test_crossplane_health_failure_blocks_api_and_catalog
check 'shared function health failure blocks provider wait, API, and catalog' \
  test_function_health_failure_blocks_provider_wait_api_and_catalog
check 'unhealthy upstream Provider blocks both API and catalog installation' \
  test_unhealthy_upstream_provider_blocks_api_and_catalog
check 'Release CRD health failure blocks API and catalog installation' \
  test_release_crd_health_failure_blocks_api_and_catalogs
check 'API Helm failure stops before API health and catalog installation' \
  test_api_helm_failure_stops_before_api_health_and_catalogs
check 'API CRD health failure blocks catalog installation' \
  test_api_crd_health_failure_blocks_catalog
check 'catalog Helm failure stops later catalogs' \
  test_catalog_helm_failure_stops_later_catalogs
check 'empty catalog XRD selection stops later catalogs' \
  test_empty_catalog_xrd_selection_stops_later_catalogs
check 'unestablished catalog XRD stops later catalogs' \
  test_unestablished_catalog_xrd_stops_later_catalogs
check 'installer never deletes resources or creates Addon XRs' \
  test_installer_never_deletes_resources_or_creates_xrs
check 'values pin Helm Provider, shared function, and exact activation' \
  test_values_pin_helm_provider_function_and_exact_activation

printf '\n%d passed; %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]
