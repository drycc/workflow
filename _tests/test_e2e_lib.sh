#!/usr/bin/env bash
# Unit tests for _tests/e2e_lib.sh and the platform-e2e.sh orchestrator.
#
# Runs with host bash only. It must not create a kind cluster or call real
# cluster tools: fake executables live in a temporary PATH directory and
# record their arguments for assertions.
#
# Asserts:
#   - require_cmd fails (non-zero, clear message) for a missing tool and
#     succeeds for present tools; wait_for bounds a poll correctly.
#   - e2e_cluster_name honors E2E_REUSE: prints the fixed dev name when
#     E2E_REUSE=1, otherwise drycc-platform-e2e-<pid>-<epoch>.
#   - cleanup deletes only the named cluster (never a blanket
#     `kind delete clusters` or --all), removes only $E2E_TMP, preserves a
#     KUBECONFIG inherited from outside $E2E_TMP, and E2E_KEEP/E2E_REUSE
#     suppress the deletions they must suppress.
#   - setup_kind asserts podman/kind/kubectl/helm/curl/python3, records
#     versions, accepts the host kind (v0.33.0 as on the CI e2e agent) and
#     helm v3 or v4, rejects helm v2, selects the podman provider unless one
#     is inherited, creates or reuses the named cluster, waits for node Ready
#     on both paths, and writes the kind config with the 127.0.0.1:5555
#     containerd registry mirror (plain HTTP for the in-cluster registry
#     proxy's node hostPort).
#   - install_gateway_crds renders the standard channel and applies the CRDs
#     server-side with force-conflicts, and fails loudly when the ListenerSet
#     CRD is missing.
#   - install_envoy_gateway preloads the controller image and installs the
#     chart in GatewayNamespace mode with the chart CRDs disabled.
#   - install_gateway_class applies EnvoyProxy BEFORE GatewayClass (EG v1.10
#     only evaluates parametersRef on GatewayClass events), with a ClusterIP
#     data-plane Service, the pinned data-plane image, and GatewayClass/eg
#     referencing EnvoyProxy/eg.
#   - apply_preflight_gateway/remove_preflight_gateway use the fixed drycc
#     namespace and a throwaway Gateway named drycc-platform-e2e-preflight;
#     apply preloads the Envoy data-plane image before creating the Gateway.
#   - gatewayclass_accepted and preflight_gateway_accepted_programmed accept
#     only Accepted/Programmed=True, and preflight_envoy_dataplane_ready
#     requires a labeled Deployment/Service with a ready endpoint.
#   - platform-e2e.sh --list matches the scenario registry for PROFILE=core
#     and PROFILE=extended, splits E2E_ONLY on commas, and unknown scenarios
#     fail before any cluster work.

# The tests deliberately set CLUSTER/KUBECONFIG/E2E_*/PATH/FAKE_* inside
# subshells for isolation; the sourced library (cleanup/setup_kind) reads
# them. Suppress the resulting unused-variable and subshell-modification
# notices file-wide rather than annotating every assignment.
# shellcheck disable=SC2030,SC2031,SC2034
set -u

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$SCRIPT_DIR/e2e_lib.sh"

PASS=0
FAILED=0

check() {
  local desc=$1
  shift
  if "$@"; then
    printf 'ok - %s\n' "$desc"
    PASS=$((PASS + 1))
  else
    printf 'not ok - %s\n' "$desc" >&2
    FAILED=$((FAILED + 1))
  fi
}

TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/platform-e2e-lib-test.XXXXXX")
cleanup_test_tmp() { rm -rf "$TEST_TMP"; }
trap cleanup_test_tmp EXIT

# Fake `kind` records every invocation so we can prove cleanup is surgical.
FAKE_BIN="$TEST_TMP/fakebin"
KIND_LOG="$TEST_TMP/kind.log"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$KIND_LOG"
EOF
chmod +x "$FAKE_BIN/kind"
export PATH="$FAKE_BIN:$PATH"

# Pin E2E_TMP so sourcing the library does not allocate its own directory.
export E2E_TMP="$TEST_TMP/e2e"
mkdir -p "$E2E_TMP/bin"

if [ ! -f "$LIB" ]; then
  printf 'not ok - %s exists\n' "$LIB" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "$LIB"

# ---------------------------------------------------------------- require_cmd

require_cmd_present_ok() {
  require_cmd sh bash
}

require_cmd_missing_fails() {
  local out status
  out=$(
    E2E_TMP="$TEST_TMP/require-cmd" \
      bash -c "source '$LIB'; require_cmd no-such-tool-e2e-xyz" 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'no-such-tool-e2e-xyz' || return 1
}

check "require_cmd succeeds for present commands" require_cmd_present_ok
check "require_cmd exits non-zero naming the missing tool" require_cmd_missing_fails

# ------------------------------------------------------------ e2e_cluster_name

cluster_name_reuse() {
  local name
  name=$(E2E_REUSE=1 e2e_cluster_name)
  [ "$name" = "drycc-platform-e2e-dev" ]
}

cluster_name_fresh() {
  local name
  name=$(E2E_REUSE=0 e2e_cluster_name)
  case "$name" in
    drycc-platform-e2e-[0-9]*-[0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

check "e2e_cluster_name prints the fixed dev name when E2E_REUSE=1" cluster_name_reuse
check "e2e_cluster_name prints drycc-platform-e2e-<pid>-<epoch> otherwise" cluster_name_fresh

# -------------------------------------------------------------------- wait_for

wait_for_true_ok() {
  wait_for 0 true
}

wait_for_false_times_out() {
  ! wait_for 0 false
}

check "wait_for returns 0 when the command succeeds" wait_for_true_ok
check "wait_for returns 1 when the deadline passes" wait_for_false_times_out

# --------------------------------------------------------------------- cleanup

# cleanup must delete exactly one kind cluster, by name, and remove only
# $E2E_TMP. A decoy outside $E2E_TMP must survive.
cleanup_deletes_named_cluster_and_tmp_only() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-delete"
  mkdir -p "$dir/sub"
  local kc="$dir/kubeconfig"
  touch "$kc"
  local decoy="$TEST_TMP/decoy"
  mkdir -p "$decoy"
  touch "$decoy/keep"

  (
    CLUSTER=drycc-platform-e2e-4242-1700000000
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # Exactly one kind invocation, `delete cluster` with the explicit name.
  [ "$(wc -l < "$KIND_LOG")" -eq 1 ] || return 1
  grep -q '^kind delete cluster --name drycc-platform-e2e-4242-1700000000 --kubeconfig '"$dir"'/kubeconfig$' "$KIND_LOG" || return 1
  # Never the blanket multi-cluster form.
  grep -q 'delete clusters' "$KIND_LOG" && return 1
  grep -q -- '--all' "$KIND_LOG" && return 1
  # Only $E2E_TMP (including the kubeconfig inside it) was removed.
  [ ! -e "$dir" ] || return 1
  [ -e "$decoy/keep" ] || return 1
}

cleanup_keeps_cluster_and_tmp_when_e2e_keep() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-keep"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-platform-e2e-keep
    KUBECONFIG=""
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=1
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ -d "$dir" ]
}

cleanup_reuse_keeps_cluster_deletes_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-reuse"
  mkdir -p "$dir"

  (
    CLUSTER=drycc-platform-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-platform-e2e/kubeconfig-drycc-platform-e2e-dev"
    E2E_TMP="$dir"
    E2E_REUSE=1
    E2E_KEEP=0
    cleanup
  )

  [ ! -s "$KIND_LOG" ] || return 1
  [ ! -e "$dir" ]
}

check "cleanup deletes only the named cluster and \$E2E_TMP" \
  cleanup_deletes_named_cluster_and_tmp_only
check "cleanup keeps cluster and artifacts when E2E_KEEP=1" \
  cleanup_keeps_cluster_and_tmp_when_e2e_keep
check "cleanup keeps the cluster when E2E_REUSE=1" \
  cleanup_reuse_keeps_cluster_deletes_tmp

# cleanup must never delete an inherited KUBECONFIG: only a kubeconfig the
# harness created under $E2E_TMP may be removed. The fake kind binary keeps
# the cluster deletion observable without a real cluster.
cleanup_preserves_inherited_kubeconfig() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-inherited-tmp"
  local inherited_dir="$TEST_TMP/inherited"
  mkdir -p "$dir" "$inherited_dir"
  local kc="$inherited_dir/kubeconfig"
  printf 'inherited user kubeconfig\n' > "$kc"

  (
    CLUSTER=drycc-platform-e2e-inherited
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # The inherited file survives with its content; only $E2E_TMP is removed.
  [ -f "$kc" ] || return 1
  grep -q 'inherited user kubeconfig' "$kc" || return 1
  [ ! -e "$dir" ] || return 1
  # An inherited KUBECONFIG still never implies a blanket cluster delete.
  [ "$(wc -l < "$KIND_LOG")" -eq 1 ] || return 1
  grep -q '^kind delete cluster --name drycc-platform-e2e-inherited ' "$KIND_LOG" || return 1
  if grep -q 'delete clusters' "$KIND_LOG"; then
    return 1
  fi
  return 0
}

cleanup_removes_harness_kubeconfig_under_tmp() {
  : > "$KIND_LOG"
  local dir="$TEST_TMP/cleanup-harness-kc"
  mkdir -p "$dir"
  local kc="$dir/kubeconfig"
  touch "$kc"

  (
    CLUSTER=drycc-platform-e2e-harness-kc
    KUBECONFIG="$kc"
    E2E_TMP="$dir"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  )

  # The harness-created kubeconfig (and its $E2E_TMP) is gone.
  [ ! -e "$kc" ] || return 1
  [ ! -e "$dir" ]
}

check "cleanup preserves an inherited KUBECONFIG outside \$E2E_TMP" \
  cleanup_preserves_inherited_kubeconfig
check "cleanup removes a harness kubeconfig under \$E2E_TMP" \
  cleanup_removes_harness_kubeconfig_under_tmp

# ------------------------------------------------------------------ setup_kind

# make_setup_sandbox <dir> <kind-log> <kubectl-log> <podman-log>: a PATH
# directory with fake cluster tools plus symlinks to the coreutils
# setup_kind needs. Restricting PATH to this directory makes Docker presence
# deterministic: absent by default, or add a fake `docker` to simulate a host
# that has the CLI.
make_setup_sandbox() {
  local dir=$1 kind_log=$2 kubectl_log=$3 podman_log=$4
  mkdir -p "$dir"
  : > "$kind_log"; : > "$kubectl_log"; : > "$podman_log"
  local tool
  for tool in awk bash cat curl env grep head mkdir nproc python3 tail; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$kind_log"
if [ "\$1" = "version" ]; then
  printf 'kind %s go1.26.3 linux/amd64\n' "\${FAKE_KIND_VERSION:-v0.32.0}"
fi
if [ "\$1" = "get" ] && [ "\$2" = "clusters" ]; then
  printf '%s\n' "\${FAKE_KIND_CLUSTERS:-}"
fi
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$kubectl_log"
if [ "\$1" = "version" ]; then
  printf 'Client Version: v1.36.1\n'
fi
exit 0
EOF
  cat > "$dir/helm" << 'EOF'
#!/usr/bin/env bash
if [ "$1" = "version" ]; then
  printf '%s\n' "${FAKE_HELM_VERSION:-v4.2.0+g0646808}"
fi
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$podman_log"
if [ "\$1" = "--version" ]; then
  printf 'podman version 5.8.1\n'
fi
if [ "\$1" = "info" ]; then
  if [ "\${FAKE_PODMAN_INFO_FAIL:-0}" = "1" ]; then
    exit 1
  fi
  case "\$3" in
    '{{.Host.Security.Rootless}}') printf '%s\n' "\${FAKE_PODMAN_ROOTLESS:-true}" ;;
    '{{.Host.CgroupsVersion}}')
      if [ "\${FAKE_PODMAN_LEGACY_FIELD:-0}" != "1" ]; then
        printf '%s\n' "\${FAKE_PODMAN_CGROUP:-v2}"
      fi
      ;;
    '{{.Host.CgroupVersion}}') printf '%s\n' "\${FAKE_PODMAN_CGROUP:-v2}" ;;
  esac
fi
exit 0
EOF
  chmod +x "$dir/kind" "$dir/kubectl" "$dir/helm" "$dir/podman"
}

setup_kind_creates_cluster_and_waits_ready() {
  local dir="$TEST_TMP/setup-ok"
  local kind_log="$TEST_TMP/setup-ok-kind.log"
  local kubectl_log="$TEST_TMP/setup-ok-kubectl.log"
  local podman_log="$TEST_TMP/setup-ok-podman.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  (
    export PATH="$dir"
    unset KIND_EXPERIMENTAL_PROVIDER
    CLUSTER=drycc-platform-e2e-setup-ok
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-ok"
    E2E_REUSE=0
    setup_kind || exit 1
    # Docker is absent from the sandbox PATH, so podman must be selected.
    [ "${KIND_EXPERIMENTAL_PROVIDER:-}" = "podman" ]
  ) || return 1
  grep -q '^kind create cluster --name drycc-platform-e2e-setup-ok --config .* --kubeconfig ' "$kind_log" || return 1
  grep -q '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' "$kubectl_log" || return 1
  # Preflight recorded the tool versions.
  grep -q '^kind version$' "$kind_log" || return 1
  grep -q '^podman --version$' "$podman_log" || return 1
}

# The in-cluster Registry proxy serves on the node hostPort 5555; containerd
# must treat 127.0.0.1:5555 as plain HTTP, so the kind config carries the
# registry mirror patch alongside the node definition.
setup_kind_config_writes_registry_mirror() {
  local dir="$TEST_TMP/setup-mirror"
  make_setup_sandbox "$dir" "$TEST_TMP/setup-mirror-kind.log" \
    "$TEST_TMP/setup-mirror-kubectl.log" "$TEST_TMP/setup-mirror-podman.log"
  (
    export PATH="$dir"
    CLUSTER=drycc-platform-e2e-mirror
    KUBECONFIG="$E2E_TMP/kubeconfig-mirror"
    E2E_REUSE=0
    setup_kind
  ) > /dev/null 2>&1 || return 1
  local config="$E2E_TMP/kind-drycc-platform-e2e-mirror.yaml"
  [ -f "$config" ] || return 1
  grep -q '^kind: Cluster$' "$config" || return 1
  grep -q '^- role: control-plane$' "$config" || return 1
  grep -q '^containerdConfigPatches:$' "$config" || return 1
  grep -q '^  \[plugins."io.containerd.grpc.v1.cri".registry.mirrors."127.0.0.1:5555"\]$' "$config" || return 1
  grep -q '^    endpoint = \["http://127.0.0.1:5555"\]$' "$config" || return 1
  # The patch file is what kind is actually given.
  grep -q '^kind create cluster --name drycc-platform-e2e-mirror --config '"$config"' ' \
    "$TEST_TMP/setup-mirror-kind.log"
}

setup_kind_reuse_waits_ready() {
  local dir="$TEST_TMP/setup-reuse"
  local kind_log="$TEST_TMP/setup-reuse-kind.log"
  local kubectl_log="$TEST_TMP/setup-reuse-kubectl.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" \
    "$TEST_TMP/setup-reuse-podman.log"
  (
    export PATH="$dir"
    export FAKE_KIND_CLUSTERS=drycc-platform-e2e-dev
    CLUSTER=drycc-platform-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-platform-e2e/kubeconfig-drycc-platform-e2e-dev"
    E2E_REUSE=1
    setup_kind
  ) || return 1
  # The existing cluster is reused, never recreated, and node Ready is
  # still asserted before scenarios run.
  grep -q 'create cluster' "$kind_log" && return 1
  grep -q '^kind get clusters$' "$kind_log" || return 1
  grep -q '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' "$kubectl_log"
}

# The host kind is authoritative: the CI e2e agent runs kind v0.33.0, and it
# must be accepted as-is and recorded, never pinned.
setup_kind_accepts_host_kind_version() {
  local dir="$TEST_TMP/setup-hostkind" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-hostkind-kind.log" \
    "$TEST_TMP/setup-hostkind-kubectl.log" "$TEST_TMP/setup-hostkind-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_KIND_VERSION=v0.33.0
    CLUSTER=drycc-platform-e2e-hostkind
    KUBECONFIG="$E2E_TMP/kubeconfig-hostkind"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'kind=v0.33.0' || return 1
  grep -q 'create cluster' "$TEST_TMP/setup-hostkind-kind.log"
}

# Helm v3 (the CI e2e agent's v3.22.1) and v4 are both accepted and recorded.
setup_kind_accepts_helm_v3() {
  local dir="$TEST_TMP/setup-helmv3" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-helmv3-kind.log" \
    "$TEST_TMP/setup-helmv3-kubectl.log" "$TEST_TMP/setup-helmv3-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_HELM_VERSION=v3.22.1+gd6c1a0e
    CLUSTER=drycc-platform-e2e-helmv3
    KUBECONFIG="$E2E_TMP/kubeconfig-helmv3"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'helm=v3.22.1' || return 1
}

setup_kind_accepts_helm_v4() {
  local dir="$TEST_TMP/setup-helmv4" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-helmv4-kind.log" \
    "$TEST_TMP/setup-helmv4-kubectl.log" "$TEST_TMP/setup-helmv4-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_HELM_VERSION=v4.2.0+g0646808
    CLUSTER=drycc-platform-e2e-helmv4
    KUBECONFIG="$E2E_TMP/kubeconfig-helmv4"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  printf '%s' "$out" | grep -q 'helm=v4.2.0' || return 1
}

setup_kind_rejects_helm_v2() {
  local dir="$TEST_TMP/setup-helmv2" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-helmv2-kind.log" \
    "$TEST_TMP/setup-helmv2-kubectl.log" "$TEST_TMP/setup-helmv2-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_HELM_VERSION=v2.17.0
    CLUSTER=drycc-platform-e2e-helmv2
    KUBECONFIG="$E2E_TMP/kubeconfig-helmv2"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'helm v3 or v4 required' || return 1
  ! grep -q 'create cluster' "$TEST_TMP/setup-helmv2-kind.log"
}

setup_kind_keeps_existing_provider_with_docker() {
  local dir="$TEST_TMP/setup-docker"
  make_setup_sandbox "$dir" "$TEST_TMP/setup-docker-kind.log" \
    "$TEST_TMP/setup-docker-kubectl.log" "$TEST_TMP/setup-docker-podman.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/docker"
  chmod +x "$dir/docker"
  (
    export PATH="$dir"
    export KIND_EXPERIMENTAL_PROVIDER=docker
    CLUSTER=drycc-platform-e2e-setup-docker
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-docker"
    E2E_REUSE=0
    setup_kind || exit 1
    [ "$KIND_EXPERIMENTAL_PROVIDER" = "docker" ]
  )
}

setup_kind_selects_podman_even_with_docker() {
  local dir="$TEST_TMP/setup-docker-unset"
  make_setup_sandbox "$dir" "$TEST_TMP/setup-docker-unset-kind.log" \
    "$TEST_TMP/setup-docker-unset-kubectl.log" "$TEST_TMP/setup-docker-unset-podman.log"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/docker"
  chmod +x "$dir/docker"
  (
    export PATH="$dir"
    unset KIND_EXPERIMENTAL_PROVIDER
    CLUSTER=drycc-platform-e2e-setup-docker-unset
    KUBECONFIG="$E2E_TMP/kubeconfig-setup-docker-unset"
    E2E_REUSE=0
    setup_kind || exit 1
    # The harness always runs kind on podman, even when the docker CLI
    # exists on the host (a shared agent may have no Docker daemon).
    [ "${KIND_EXPERIMENTAL_PROVIDER:-}" = "podman" ]
  )
}

setup_kind_fails_on_rootless_cgroup_v1() {
  local dir="$TEST_TMP/setup-cgv1" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-cgv1-kind.log" \
    "$TEST_TMP/setup-cgv1-kubectl.log" "$TEST_TMP/setup-cgv1-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_PODMAN_ROOTLESS=true
    export FAKE_PODMAN_CGROUP=v1
    CLUSTER=drycc-platform-e2e-cgv1
    KUBECONFIG="$E2E_TMP/kubeconfig-cgv1"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'cgroup v2' || return 1
  ! grep -q 'create cluster' "$TEST_TMP/setup-cgv1-kind.log"
}

setup_kind_fails_when_podman_unusable() {
  local dir="$TEST_TMP/setup-podman-fail" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-podman-fail-kind.log" \
    "$TEST_TMP/setup-podman-fail-kubectl.log" "$TEST_TMP/setup-podman-fail-podman.log"
  out=$(
    export PATH="$dir"
    export FAKE_PODMAN_INFO_FAIL=1
    CLUSTER=drycc-platform-e2e-podman-fail
    KUBECONFIG="$E2E_TMP/kubeconfig-podman-fail"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'podman info failed' || return 1
}

setup_kind_fails_without_podman() {
  local dir="$TEST_TMP/setup-no-podman" out status
  make_setup_sandbox "$dir" "$TEST_TMP/setup-no-podman-kind.log" \
    "$TEST_TMP/setup-no-podman-kubectl.log" "$TEST_TMP/setup-no-podman-podman.log"
  rm -f "$dir/podman"
  out=$(
    export PATH="$dir"
    CLUSTER=drycc-platform-e2e-no-podman
    KUBECONFIG="$E2E_TMP/kubeconfig-no-podman"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'podman' || return 1
}

check "setup_kind creates the named cluster, waits Ready, selects podman" \
  setup_kind_creates_cluster_and_waits_ready
check "setup_kind config carries the 127.0.0.1:5555 containerd mirror patch" \
  setup_kind_config_writes_registry_mirror
check "setup_kind reuse path waits for node Ready without recreating" \
  setup_kind_reuse_waits_ready
check "setup_kind accepts a host kind version and records it" \
  setup_kind_accepts_host_kind_version
check "setup_kind accepts helm v3 and records it" setup_kind_accepts_helm_v3
check "setup_kind accepts helm v4 and records it" setup_kind_accepts_helm_v4
check "setup_kind rejects helm v2 loudly" setup_kind_rejects_helm_v2
check "setup_kind keeps an inherited provider when Docker is present" \
  setup_kind_keeps_existing_provider_with_docker
check "setup_kind selects podman even when Docker is present" \
  setup_kind_selects_podman_even_with_docker
check "setup_kind fails loudly on rootless podman with cgroup v1" \
  setup_kind_fails_on_rootless_cgroup_v1
check "setup_kind fails loudly when podman info is unusable" \
  setup_kind_fails_when_podman_unusable
check "setup_kind fails when podman is missing" setup_kind_fails_without_podman

# ------------------------------------------------------ Envoy Gateway helpers

# make_eg_sandbox <dir>: a restricted PATH directory with fake
# helm/kubectl/podman/kind that record invocations, plus coreutils symlinks.
# kubectl `get crd` succeeds unless FAKE_CRD_MISSING=1 models a standard
# channel without the ListenerSet CRD; `apply ... -f -` captures stdin so the
# EnvoyProxy-before-GatewayClass ordering is assertable; `create namespace`
# models --dry-run=client -o yaml.
make_eg_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  : > "$dir/helm.log"; : > "$dir/kubectl.log"
  : > "$dir/podman.log"; : > "$dir/kind.log"
  local tool
  for tool in awk bash cat date grep head mkdir python3 rm sleep tr wc; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$dir/helm.log"
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
if [ "\$1" = "get" ] && [ "\$2" = "crd" ]; then
  if [ "\${FAKE_CRD_MISSING:-0}" = "1" ]; then
    case "\$*" in
      *listenersets.gateway.networking.k8s.io*) exit 1 ;;
      *'-o name'*) printf 'customresourcedefinition.apiextensions.k8s.io/gatewayclasses.gateway.networking.k8s.io\n' ;;
    esac
    exit 0
  fi
fi
if [ "\$1" = "create" ] && [ "\$2" = "namespace" ]; then
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "\$3"
fi
case "\$*" in
  *'apply --server-side -f -'*) cat > "$dir/apply-stdin.yaml" ;;
  *'apply -f -'*) cat > "$dir/apply-namespace.yaml" ;;
esac
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$dir/podman.log"
if [ "\$1" = "image" ] && [ "\$2" = "exists" ]; then
  [ "\${FAKE_IMAGE_EXISTS:-0}" = "1" ] && exit 1
fi
exit 0
EOF
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$dir/kind.log"
exit 0
EOF
  chmod +x "$dir/helm" "$dir/kubectl" "$dir/podman" "$dir/kind"
}

install_gateway_crds_renders_standard_channel() {
  local dir="$TEST_TMP/eg-crds"
  make_eg_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-platform-e2e-test
    install_gateway_crds
  ) > /dev/null 2>&1 || return 1
  grep -q '^helm template envoy-gateway-crds oci://docker.io/envoyproxy/gateway-crds-helm --version v1.10.0 --set crds.gatewayAPI.enabled=true --set crds.gatewayAPI.channel=standard --set crds.envoyGateway.enabled=true$' "$dir/helm.log" || return 1
  grep -q "^kubectl apply --server-side --force-conflicts -f $E2E_TMP/gateway-crds.yaml$" "$dir/kubectl.log" || return 1
  grep -q '^kubectl get crd listenersets.gateway.networking.k8s.io$' "$dir/kubectl.log"
}

install_gateway_crds_fails_without_listenerset() {
  local dir="$TEST_TMP/eg-crds-missing" out status
  make_eg_sandbox "$dir"
  out=$(
    export PATH="$dir"
    export FAKE_CRD_MISSING=1
    CLUSTER=drycc-platform-e2e-test
    install_gateway_crds 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'ListenerSet CRD missing'
}

install_envoy_gateway_uses_gateway_namespace_mode() {
  local dir="$TEST_TMP/eg-install"
  make_eg_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-platform-e2e-test
    install_envoy_gateway
  ) > /dev/null 2>&1 || return 1
  # The controller image is preloaded so the install never waits on
  # in-cluster registry egress.
  grep -q '^podman image exists docker.io/envoyproxy/gateway:v1.10.0$' "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_envoyproxy_gateway_v1.10.0.tar --name drycc-platform-e2e-test$" "$dir/kind.log" || return 1
  grep -q '^helm upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 -n envoy-gateway-system --create-namespace --set crds.enabled=false --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace --wait --timeout 300s$' "$dir/helm.log"
}

# EnvoyProxy must exist before the GatewayClass: EG v1.10 only evaluates
# parametersRef on GatewayClass events (install.sh 294a2e8c).
install_gateway_class_orders_envoyproxy_first_with_clusterip() {
  local dir="$TEST_TMP/eg-class"
  make_eg_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-platform-e2e-test
    install_gateway_class
  ) > /dev/null 2>&1 || return 1
  local manifest="$dir/apply-stdin.yaml"
  grep -q '^kubectl apply --server-side -f -$' "$dir/kubectl.log" || return 1
  local proxy_line class_line
  proxy_line=$(grep -n '^kind: EnvoyProxy$' "$manifest" | cut -d: -f1)
  class_line=$(grep -n '^kind: GatewayClass$' "$manifest" | cut -d: -f1)
  [ -n "$proxy_line" ] && [ -n "$class_line" ] || return 1
  [ "$proxy_line" -lt "$class_line" ] || return 1
  grep -q '^  name: eg$' "$manifest" || return 1
  grep -q '^      envoyService:$' "$manifest" || return 1
  grep -q '^        type: ClusterIP$' "$manifest" || return 1
  grep -q '^          image: docker.io/envoyproxy/envoy:distroless-v1.40.2$' "$manifest" || return 1
  grep -q '^  controllerName: gateway.envoyproxy.io/gatewayclass-controller$' "$manifest" || return 1
  grep -q '^    kind: EnvoyProxy$' "$manifest" || return 1
  # No MetalLB dependency: the data-plane Service is never LoadBalancer.
  grep -q 'type: LoadBalancer' "$manifest" && return 1
  return 0
}

apply_preflight_gateway_uses_fixed_namespace() {
  local dir="$TEST_TMP/eg-preflight-gw"
  make_eg_sandbox "$dir"
  (
    export PATH="$dir"
    CLUSTER=drycc-platform-e2e-test
    apply_preflight_gateway
  ) > /dev/null 2>&1 || return 1
  # The Envoy data-plane image is preloaded before the Gateway spawns it.
  grep -q '^podman image exists docker.io/envoyproxy/envoy:distroless-v1.40.2$' "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_envoyproxy_envoy_distroless-v1.40.2.tar --name drycc-platform-e2e-test$" "$dir/kind.log" || return 1
  grep -q '^kubectl create namespace drycc --dry-run=client -o yaml$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl apply -f -$' "$dir/kubectl.log" || return 1
  grep -q '^kind: Namespace$' "$dir/apply-namespace.yaml" || return 1
  grep -q '^  name: drycc$' "$dir/apply-namespace.yaml" || return 1
  grep -q '^kind: Gateway$' "$dir/apply-stdin.yaml" || return 1
  grep -q '^  name: drycc-platform-e2e-preflight$' "$dir/apply-stdin.yaml" || return 1
  grep -q '^  gatewayClassName: eg$' "$dir/apply-stdin.yaml" || return 1
  grep -q '^  namespace: drycc$' "$dir/apply-stdin.yaml"
}

remove_preflight_gateway_deletes_only_that_gateway() {
  local dir="$TEST_TMP/eg-preflight-rm"
  make_eg_sandbox "$dir"
  (
    export PATH="$dir"
    remove_preflight_gateway
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl -n drycc delete gateway drycc-platform-e2e-preflight --ignore-not-found$' "$dir/kubectl.log"
}

check "install_gateway_crds renders the standard channel and applies server-side" \
  install_gateway_crds_renders_standard_channel
check "install_gateway_crds fails loudly when the ListenerSet CRD is absent" \
  install_gateway_crds_fails_without_listenerset
check "install_envoy_gateway preloads and installs in GatewayNamespace mode" \
  install_envoy_gateway_uses_gateway_namespace_mode
check "install_gateway_class applies EnvoyProxy first with a ClusterIP Service" \
  install_gateway_class_orders_envoyproxy_first_with_clusterip
check "apply_preflight_gateway uses the fixed drycc namespace" \
  apply_preflight_gateway_uses_fixed_namespace
check "remove_preflight_gateway deletes only the run's throwaway Gateway" \
  remove_preflight_gateway_deletes_only_that_gateway

# ---------------------------------------------- Gateway API status helpers

make_status_sandbox() {
  local dir=$1
  make_eg_sandbox "$dir"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  'get gatewayclass eg -o jsonpath='*'Accepted'*)
    printf '%s' "\${FAKE_GATEWAYCLASS_ACCEPTED:-True}" ;;
  '-n drycc get gateway drycc-platform-e2e-preflight -o jsonpath='*'Accepted'*)
    printf '%s' "\${FAKE_GATEWAY_ACCEPTED:-True}" ;;
  '-n drycc get gateway drycc-platform-e2e-preflight -o jsonpath='*'Programmed'*)
    printf '%s' "\${FAKE_GATEWAY_PROGRAMMED:-True}" ;;
esac
exit 0
EOF
  chmod +x "$dir/kubectl"
}

status_helpers_accept_only_true() {
  local dir="$TEST_TMP/status-ok"
  make_status_sandbox "$dir"
  # Every helper is silent on success (wait_for must not leak output).
  local out
  out=$(
    export PATH="$dir"
    gatewayclass_accepted || exit 1
    preflight_gateway_accepted_programmed || exit 1
  ) 2>&1 || return 1
  [ -z "$out" ] || return 1
  (
    export PATH="$dir"
    export FAKE_GATEWAYCLASS_ACCEPTED=False
    gatewayclass_accepted && exit 1
    exit 0
  ) || return 1
  (
    export PATH="$dir"
    export FAKE_GATEWAY_ACCEPTED=False
    preflight_gateway_accepted_programmed && exit 1
    exit 0
  ) || return 1
  (
    export PATH="$dir"
    export FAKE_GATEWAY_PROGRAMMED=False
    preflight_gateway_accepted_programmed && exit 1
    exit 0
  ) || return 1
  return 0
}

check "Gateway status helpers accept only Accepted/Programmed=True" \
  status_helpers_accept_only_true

# ------------------------------------------------------- orchestrator registry

orchestrator_list_core() {
  local out
  out=$(E2E_TMP="$TEST_TMP/list-core" PROFILE=core \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2> /dev/null) || return 1
  [ "$out" = "preflight" ]
}

orchestrator_list_extended() {
  local out
  out=$(E2E_TMP="$TEST_TMP/list-extended" PROFILE=extended \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2> /dev/null) || return 1
  [ "$out" = "preflight" ]
}

orchestrator_list_splits_e2e_only_on_commas() {
  local out
  out=$(E2E_TMP="$TEST_TMP/list-only" PROFILE=core \
    E2E_ONLY="preflight,preflight" \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2> /dev/null) || return 1
  [ "$(printf '%s\n' "$out" | grep -c '^preflight$')" -eq 2 ]
}

orchestrator_rejects_unknown_scenario_before_cluster_work() {
  local out status
  out=$(E2E_TMP="$TEST_TMP/list-unknown" PROFILE=core E2E_ONLY=nope \
    bash "$SCRIPT_DIR/platform-e2e.sh" 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'unknown scenario: nope'
}

orchestrator_rejects_unknown_profile() {
  local out status
  out=$(E2E_TMP="$TEST_TMP/list-profile" PROFILE=weird \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2>&1)
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'PROFILE must be core or extended'
}

check "platform-e2e.sh --list prints the core scenario registry" orchestrator_list_core
check "platform-e2e.sh --list prints the extended scenario registry" \
  orchestrator_list_extended
check "platform-e2e.sh splits E2E_ONLY on commas" \
  orchestrator_list_splits_e2e_only_on_commas
check "platform-e2e.sh rejects unknown scenarios before cluster work" \
  orchestrator_rejects_unknown_scenario_before_cluster_work
check "platform-e2e.sh rejects an unknown PROFILE" orchestrator_rejects_unknown_profile

# ------------------------------------------------------------------- summary

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]