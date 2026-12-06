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
#     proxy's node hostPort) and NoNewKeyring for rootless podman.
#   - install_gateway_crds renders the standard channel and applies the CRDs
#     server-side with force-conflicts, and fails loudly when the ListenerSet
#     CRD is missing.
#   - install_envoy_gateway preloads the controller image and installs the
#     chart in GatewayNamespace mode with the chart CRDs disabled.
#   - install_gateway_class preloads the data-plane image, applies EnvoyProxy
#     BEFORE GatewayClass (EG v1.10 only evaluates parametersRef on
#     GatewayClass events), with a ClusterIP data-plane Service, the pinned
#     data-plane image, and GatewayClass/eg referencing EnvoyProxy/eg.
#   - apply_preflight_gateway/remove_preflight_gateway use the fixed drycc
#     namespace and a throwaway Gateway named drycc-platform-e2e-preflight;
#     apply preloads the Envoy data-plane image before creating the Gateway.
#   - gatewayclass_accepted and preflight_gateway_accepted_programmed accept
#     only Accepted/Programmed=True, and preflight_envoy_dataplane_ready
#     requires a labeled Deployment/Service with a ready endpoint.
#   - values-core.yaml/values-extended.yaml agree with PLATFORM_DOMAIN and
#     carry the kind wiring (eg gateway classes, s3-rwx storage class); the
#     tracked values keep credential placeholders, csi-s3.yaml configures
#     GeeseFS without credentials, and no NFS fixture files remain.
#   - strip_observability_dependencies drops exactly the observability
#     dependency entries; umbrella_image_list returns unique images.
#   - generate_install_values injects a runtime Passport password into a 0600
#     $E2E_TMP/values.yaml without touching the tracked file.
#   - generate_umbrella substitutes the OCI repository, drops the observability
#     entries AND their .tgz files for core, keeps them for extended, and
#     records the resolved chart versions.
#   - add_passport_dns inserts the rewrite immediately before the kubernetes
#     plugin line, restarts CoreDNS, and is idempotent on a second run.
#   - install_rwx_storage reads the RustFS credentials without logging them,
#     installs csi-s3 from its upstream chart with the pinned version after
#     preloading its images, waits for the provisioner and node plugin, verifies
#     (or applies) the s3-rwx StorageClass, binds and mounts a ReadWriteMany test
#     claim, writes and reads a marker through GeeseFS, and waits for PV cleanup.
#   - install_umbrella generates the runtime values, preloads every rendered
#     image plus the filer image, and runs helm upgrade --install with --wait;
#     E2E_PRELOAD=0 skips the preload.
#   - platform_workloads_ready, platform_jobs_complete,
#     platform_gateway_programmed, platform_passport_creds_ok,
#     storageclass_s3_rwx_present and registry_requires_auth accept only a
#     healthy platform and reject each broken condition.
#   - platform-e2e.sh --list matches the scenario registry for PROFILE=core
#     and PROFILE=extended, splits E2E_ONLY on commas, and unknown scenarios
#     fail before any cluster work.

# The tests deliberately set CLUSTER/KUBECONFIG/E2E_*/PATH/FAKE_* inside
# subshells for isolation, and the stubbed helpers (assert_passport_name_resolves,
# start_port_forward) are called indirectly by the sourced library. Suppress the
# resulting unused-variable and never-invoked notices file-wide rather than
# annotating every assignment.
# shellcheck disable=SC2030,SC2031,SC2034,SC2329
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
  # Rootless podman accounts every nested runc session keyring to one user.
  # The disposable kind node shares keyrings instead of exhausting maxkeys.
  grep -q '^  \[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options\]$' "$config" || return 1
  grep -q '^    NoNewKeyring = true$' "$config" || return 1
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
check "setup_kind config carries the registry mirror and no-new-keyring patches" \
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
  # The data-plane image is preloaded: every Gateway on this class, including
  # the Controller-created per-app Gateways, spawns one.
  grep -q '^podman image exists docker.io/envoyproxy/envoy:distroless-v1.40.2$' "$dir/podman.log" || return 1
  grep -q "^kind load image-archive $E2E_TMP/docker.io_envoyproxy_envoy_distroless-v1.40.2.tar --name drycc-platform-e2e-test$" "$dir/kind.log" || return 1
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

# ------------------------------------------------- platform install helpers

# make_platform_sandbox <dir>: restricted PATH with fake helm/kubectl/podman/
# kind that record invocations. helm dependency update creates the .tgz files
# a real update would download (including the observability charts, so the
# core generation has something to delete). helm template prints one image.
make_platform_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  : > "$dir/helm.log"; : > "$dir/kubectl.log"
  : > "$dir/podman.log"; : > "$dir/kind.log"
  local tool
  for tool in awk base64 bash cat chmod cp date grep head ls mkdir mv python3 rm sed sleep sort tr wc; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$dir/helm.log"
case "\$1" in
  repo) exit 0 ;;
  dependency)
    case "\$2" in
      update)
        mkdir -p "\$3/charts"
        for name in builder imagebuilder controller fluentbit gateway quickwit valkey storage grafana database registry passport victoriametrics; do
          : > "\$3/charts/\$name-1.0.0.tgz"
        done
        ;;
      list) printf 'NAME\tVERSION\tREPOSITORY\tSTATUS\n' ;;
    esac
    ;;
  template)
    case "\$*" in
      *csi-s3/csi-s3*)
        cat <<'YAML'
            image: "cr.yandex/crp9ftr22d26age3hulg/yandex-cloud/csi-s3/csi-s3-driver:0.43.7"
            image: "cr.yandex/crp9ftr22d26age3hulg/yandex-cloud/csi-s3/csi-provisioner:v6.2.0"
            image: "cr.yandex/crp9ftr22d26age3hulg/yandex-cloud/csi-s3/csi-node-driver-registrar:v2.16.0"
YAML
        ;;
      *)
        cat <<'YAML'
spec:
  containers:
  - name: platform
    image: registry.drycc.cc/drycc/controller:canary
---
      image: "registry.drycc.cc/drycc/builder:canary"
YAML
        ;;
    esac
    ;;
  list) printf 'NAMESPACE\tNAME\tREVISION\n' ;;
esac
exit 0
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
exit 0
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$dir/podman.log"
exit 0
EOF
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$dir/kind.log"
exit 0
EOF
  chmod +x "$dir/helm" "$dir/kubectl" "$dir/podman" "$dir/kind"
}

platform_values_match_library() {
  grep -qx "  platformDomain: $PLATFORM_DOMAIN" "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx "  platformDomain: $PLATFORM_DOMAIN" "$SCRIPT_DIR/values-extended.yaml" || return 1
  grep -qx '  gatewayClass: eg' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  appGatewayClass: eg' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  appStorageClass: s3-rwx' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  appStorageClass: s3-rwx' "$SCRIPT_DIR/values-extended.yaml" || return 1
  grep -qx '  filerImage: registry.drycc.cc/drycc/filer:canary' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  adminPassword: ""' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  adminPassword: ""' "$SCRIPT_DIR/values-extended.yaml" || return 1
  grep -qx '  password: ""' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  password: ""' "$SCRIPT_DIR/values-extended.yaml" || return 1
  sed -n '/^valkey:$/,/^$/p' "$SCRIPT_DIR/values-core.yaml" | grep -qx '  replicas: 1' || return 1
  sed -n '/^valkey:$/,/^$/p' "$SCRIPT_DIR/values-extended.yaml" | grep -qx '  replicas: 1' || return 1

  local values="$SCRIPT_DIR/csi-s3.yaml"
  [ -f "$values" ] || return 1
  grep -qx '  create: true' "$values" || return 1
  grep -qx '  name: s3-rwx' "$values" || return 1
  grep -qx '  mounter: geesefs' "$values" || return 1
  grep -qx '  mountOptions: "--memory-limit 512 --dir-mode 0777 --file-mode 0666 --no-systemd"' "$values" || return 1
  grep -qx '  reclaimPolicy: Delete' "$values" || return 1
  grep -qx '  name: csi-s3-secret' "$values" || return 1
  grep -qx '  endpoint: http://drycc-storage.drycc.svc:9000' "$values" || return 1
  grep -qx '  region: ""' "$values" || return 1
  # Credentials are runtime inputs, never tracked values.
  ! grep -Eq '^  (accessKey|secretKey): "?[^"[:space:]]' "$values" || return 1
  [ ! -e "$SCRIPT_DIR/nfs.yaml" ] || return 1
  [ ! -e "$SCRIPT_DIR/csi-driver-nfs.yaml" ]
}

strip_observability_dependencies_drops_entries() {
  local out
  out=$(strip_observability_dependencies "$SCRIPT_DIR/../charts/workflow/Chart.yaml") || return 1
  local name
  for name in builder imagebuilder controller gateway valkey storage database registry passport; do
    printf '%s\n' "$out" | grep -qx -- "- name: $name" || return 1
  done
  for name in fluentbit grafana quickwit victoriametrics; do
    if printf '%s\n' "$out" | grep -qx -- "- name: $name"; then
      return 1
    fi
  done
  printf '%s\n' "$out" | grep -qx 'name: workflow' || return 1
  printf '%s\n' "$out" | grep -qx 'version: v1.0.0'
}

umbrella_image_list_is_unique() {
  local file="$TEST_TMP/images-render.yaml"
  cat > "$file" << 'EOF'
spec:
  containers:
  - name: a
    image: registry.drycc.cc/drycc/builder:canary
  - name: b
    image: "registry.drycc.cc/drycc/controller:canary"
---
      image: registry.drycc.cc/drycc/builder:canary
EOF
  local out
  out=$(umbrella_image_list "$file") || return 1
  [ "$out" = "$(printf '%s\n' \
    registry.drycc.cc/drycc/builder:canary \
    registry.drycc.cc/drycc/controller:canary)" ]
}

generate_install_values_injects_runtime_password() {
  local dir="$TEST_TMP/gen-values"
  mkdir -p "$dir"
  (
    export E2E_TMP="$dir"
    export PROFILE=core
    export E2E_PASSPORT_ADMIN_PASSWORD='e2e-runtime-Passw0rd'
    generate_install_values
  ) > /dev/null 2>&1 || return 1
  [ -f "$dir/values.yaml" ] || return 1
  [ "$(stat -c %a "$dir/values.yaml")" = "600" ] || return 1
  grep -qx '  adminPassword: "e2e-runtime-Passw0rd"' "$dir/values.yaml" || return 1
  grep -qx '  password: ""' "$dir/values.yaml" || return 1
  # Single-replica kind wiring retains the chart-generated password and proxy.
  ! grep -q '__E2E_VALKEY_PASSWORD__\|valkeyUrl:' "$dir/values.yaml" || return 1
  [ "$(grep -c '^passport:$' "$dir/values.yaml")" -eq 1 ] || return 1
  # The tracked file keeps only the empty placeholder.
  grep -qx '  adminPassword: ""' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  password: ""' "$SCRIPT_DIR/values-core.yaml" || return 1
  if grep -q 'e2e-runtime-Passw0rd' "$SCRIPT_DIR/values-core.yaml"; then
    return 1
  fi
  # Every other core value survives the copy.
  grep -qx '  platformDomain: '"$PLATFORM_DOMAIN" "$dir/values.yaml"
}

generate_umbrella_core_keeps_only_core_charts() {
  local dir="$TEST_TMP/gen-umbrella-sandbox"
  local tmp="$TEST_TMP/gen-umbrella-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    PROFILE=core
    generate_umbrella
  ) > /dev/null 2>&1 || return 1
  local chart="$tmp/umbrella/Chart.yaml"
  [ -f "$chart" ] || return 1
  grep -q 'repository: oci://registry.drycc.cc/drycc/charts-testing' "$chart" || return 1
  if grep -q '{{repository}}' "$chart"; then
    return 1
  fi
  local name
  for name in fluentbit grafana quickwit victoriametrics; do
    if grep -qx -- "- name: $name" "$chart"; then
      return 1
    fi
    if ls "$tmp/umbrella/charts/$name"-*.tgz > /dev/null 2>&1; then
      return 1
    fi
  done
  ls "$tmp/umbrella/charts/builder"-*.tgz > /dev/null 2>&1 || return 1
  grep -q "^helm dependency update $tmp/umbrella$" "$dir/helm.log" || return 1
  grep -qx 'builder-1.0.0.tgz' "$tmp/resolved-charts.txt"
}

generate_umbrella_extended_keeps_observability() {
  local dir="$TEST_TMP/gen-umbrella-ext-sandbox"
  local tmp="$TEST_TMP/gen-umbrella-ext-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    PROFILE=extended
    generate_umbrella
  ) > /dev/null 2>&1 || return 1
  local name
  for name in fluentbit grafana quickwit victoriametrics; do
    grep -qx -- "- name: $name" "$tmp/umbrella/Chart.yaml" || return 1
    ls "$tmp/umbrella/charts/$name"-*.tgz > /dev/null 2>&1 || return 1
  done
  return 0
}

check "values files match the library domain and kind wiring" \
  platform_values_match_library
check "strip_observability_dependencies drops only observability entries" \
  strip_observability_dependencies_drops_entries
check "umbrella_image_list returns unique images" umbrella_image_list_is_unique
check "generate_install_values injects a runtime password into a 0600 file" \
  generate_install_values_injects_runtime_password
check "generate_umbrella keeps only the core charts for PROFILE=core" \
  generate_umbrella_core_keeps_only_core_charts
check "generate_umbrella keeps the observability charts for PROFILE=extended" \
  generate_umbrella_extended_keeps_observability

# ------------------------------------------------------------ CoreDNS rewrite

COREDNS_FIXTURE='{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"coredns","namespace":"kube-system"},"data":{"Corefile":".:53 {\n    errors\n    health {\n       lameduck 5s\n    }\n    kubernetes cluster.local in-addr.arpa ip6.arpa {\n       pods insecure\n       fallthrough in-addr.arpa ip6.arpa\n       ttl 30\n    }\n    forward . /etc/resolv.conf\n}\n"}}'

# make_dns_sandbox <dir>: kubectl serves the Corefile from <dir>/coredns.json
# and stores whatever `kubectl apply -f <file>` received, so a second run sees
# the mutated ConfigMap and must not apply again.
make_dns_sandbox() {
  local dir=$1
  make_platform_sandbox "$dir"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n kube-system get configmap coredns -o json')
    cat "$dir/coredns-json"
    ;;
  *'apply -f '*)
    cp "\${@: -1}" "$dir/applied-coredns-json"
    cp "\${@: -1}" "$dir/coredns-json"
    ;;
esac
exit 0
EOF
  chmod +x "$dir/kubectl"
}

add_passport_dns_inserts_rewrite_idempotently() {
  local dir="$TEST_TMP/dns-sandbox"
  local tmp="$TEST_TMP/dns-tmp"
  make_dns_sandbox "$dir"
  mkdir -p "$tmp"
  printf '%s' "$COREDNS_FIXTURE" > "$dir/coredns-json"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    PLATFORM_DOMAIN=example.test
    assert_passport_name_resolves() { :; }
    add_passport_dns
  ) > /dev/null 2>&1 || return 1
  python3 - "$dir/applied-coredns-json" << 'PY' || return 1
import json
import sys

corefile = json.load(open(sys.argv[1]))["data"]["Corefile"]
lines = [line.strip() for line in corefile.splitlines()]
rewrite = "rewrite name exact drycc-passport.example.test drycc-passport.drycc.svc.cluster.local"
position = lines.index(rewrite)
if not lines[position + 1].startswith("kubernetes "):
    sys.exit("rewrite is not immediately before the kubernetes line")
PY
  grep -q '^kubectl -n kube-system rollout restart deployment/coredns$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n kube-system rollout status deployment/coredns --timeout=180s$' "$dir/kubectl.log" || return 1
  local applies_before
  applies_before=$(grep -c 'apply -f' "$dir/kubectl.log")
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    PLATFORM_DOMAIN=example.test
    assert_passport_name_resolves() { :; }
    add_passport_dns
  ) > /dev/null 2>&1 || return 1
  # The rewrite was already present: no second apply, no second restart.
  [ "$(grep -c 'apply -f' "$dir/kubectl.log")" -eq "$applies_before" ] || return 1
  [ "$(grep -c 'rollout restart' "$dir/kubectl.log")" -eq 1 ] || return 1
  # Exactly one rewrite directive in the Corefile.
  python3 - "$dir/coredns-json" << 'PY'
import json
import sys

corefile = json.load(open(sys.argv[1]))["data"]["Corefile"]
if corefile.count("rewrite name exact drycc-passport.example.test") != 1:
    sys.exit("rewrite duplicated")
PY
}

check "add_passport_dns inserts one rewrite before kubernetes and is idempotent" \
  add_passport_dns_inserts_rewrite_idempotently

# ------------------------------------------------------------- RWX storage

# make_rwx_sandbox <dir>: kubectl answers the csi-s3/StorageClass/PVC/Pod
# interactions and captures every manifest created from stdin. Set
# FAKE_STORAGECLASS_MISSING=1 to exercise the direct StorageClass fallback.
make_rwx_sandbox() {
  local dir=$1
  make_platform_sandbox "$dir"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n drycc get secret storage-creds -o jsonpath={.data.accesskey}')
    # Fake credential: decodes to test-access-key.
    printf 'dGVzdC1hY2Nlc3Mta2V5'
    ;;
  '-n drycc get secret storage-creds -o jsonpath={.data.secretkey}')
    # Fake credential: decodes to test-secret-key.
    printf 'dGVzdC1zZWNyZXQta2V5'
    ;;
  'apply -f -')
    cat > "$dir/stdin.yaml"
    if grep -q '^kind: StorageClass$' "$dir/stdin.yaml"; then
      cp "$dir/stdin.yaml" "$dir/storageclass.yaml"
      : > "$dir/storageclass-state"
    elif grep -q '^kind: PersistentVolumeClaim$' "$dir/stdin.yaml"; then
      cp "$dir/stdin.yaml" "$dir/pvc.yaml"
    elif grep -q '^kind: Pod$' "$dir/stdin.yaml"; then
      cp "$dir/stdin.yaml" "$dir/pod.yaml"
    fi
    ;;
  'get storageclass s3-rwx -o jsonpath={.provisioner}')
    if [ "\${FAKE_STORAGECLASS_MISSING:-0}" != "1" ] || [ -f "$dir/storageclass-state" ]; then
      printf 'ru.yandex.s3.csi'
    fi
    ;;
  '-n drycc get pvc drycc-platform-e2e-rwx-probe -o jsonpath={.status.phase}') printf 'Bound' ;;
  '-n drycc get pvc drycc-platform-e2e-rwx-probe -o jsonpath={.spec.volumeName}') printf 'pvc-e2e-uid' ;;
  '-n drycc get pod drycc-platform-e2e-rwx-probe -o jsonpath='*'Ready'*) printf 'True' ;;
  '-n drycc exec drycc-platform-e2e-rwx-probe -- cat /data/rwx-probe')
    printf 'drycc-platform-e2e-rwx-ok\n'
    ;;
  'get persistentvolume pvc-e2e-uid') exit 1 ;;
esac
exit 0
EOF
  chmod +x "$dir/kubectl"
}

install_rwx_storage_installs_csi_driver_and_mounts_claim() {
  local dir="$TEST_TMP/rwx-sandbox"
  local tmp="$TEST_TMP/rwx-tmp"
  make_rwx_sandbox "$dir"
  mkdir -p "$tmp"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    CLUSTER=drycc-platform-e2e-test
    install_rwx_storage
  ) > /dev/null 2>&1 || return 1
  # csi-s3 comes from its upstream chart at the pinned version. Runtime keys
  # are injected only into the install, never into the tracked values or render.
  grep -q '^helm repo add csi-s3 https://yandex-cloud.github.io/k8s-csi-s3/charts --force-update$' "$dir/helm.log" || return 1
  grep -q '^helm repo update csi-s3$' "$dir/helm.log" || return 1
  grep -q '^helm template csi-s3 csi-s3/csi-s3 --version 0.43.7 -n kube-system --values '"$SCRIPT_DIR"'/csi-s3.yaml$' "$dir/helm.log" || return 1
  grep -q '^helm upgrade --install csi-s3 csi-s3/csi-s3 --version 0.43.7 -n kube-system --values '"$SCRIPT_DIR"'/csi-s3.yaml --set-string secret.accessKey=test-access-key --set-string secret.secretKey=test-secret-key --wait --timeout 300s$' "$dir/helm.log" || return 1
  grep -q '^kubectl -n kube-system rollout status statefulset/csi-s3-provisioner --timeout=300s$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n kube-system rollout status daemonset/csi-s3 --timeout=300s$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl get storageclass s3-rwx -o jsonpath={.provisioner}$' "$dir/kubectl.log" || return 1
  # All three chart images and the busybox mount-probe image were preloaded.
  grep -q '^kind load image-archive .*csi-s3-driver_0.43.7.tar --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*csi-provisioner_v6.2.0.tar --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*csi-node-driver-registrar_v2.16.0.tar --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*busybox_1.37.tar --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  # The claim requested ReadWriteMany from s3-rwx and the probe Pod mounted it.
  grep -q '^  - ReadWriteMany$' "$dir/pvc.yaml" || return 1
  grep -q '^  storageClassName: s3-rwx$' "$dir/pvc.yaml" || return 1
  grep -q '^      storage: 1Mi$' "$dir/pvc.yaml" || return 1
  grep -q '^    image: docker.io/library/busybox:1.37$' "$dir/pod.yaml" || return 1
  grep -q '^      mountPath: /data$' "$dir/pod.yaml" || return 1
  grep -q '^      claimName: drycc-platform-e2e-rwx-probe$' "$dir/pod.yaml" || return 1
  grep -q '^kubectl -n drycc exec drycc-platform-e2e-rwx-probe -- sh -c ' "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n drycc exec drycc-platform-e2e-rwx-probe -- cat /data/rwx-probe$' "$dir/kubectl.log" || return 1
  # The Pod is removed before the claim, then PV cleanup is checked.
  grep -q '^kubectl -n drycc delete pod drycc-platform-e2e-rwx-probe --ignore-not-found --wait=true --timeout=180s$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl -n drycc delete pvc drycc-platform-e2e-rwx-probe --wait=true --timeout=180s$' "$dir/kubectl.log" || return 1
  grep -q '^kubectl get persistentvolume pvc-e2e-uid$' "$dir/kubectl.log"
}

install_rwx_storage_falls_back_to_a_direct_storageclass() {
  local dir="$TEST_TMP/rwx-fallback-sandbox"
  local tmp="$TEST_TMP/rwx-fallback-tmp"
  make_rwx_sandbox "$dir"
  mkdir -p "$tmp"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    export FAKE_STORAGECLASS_MISSING=1
    CLUSTER=drycc-platform-e2e-test
    install_rwx_storage
  ) > /dev/null 2>&1 || return 1
  grep -q '^kubectl delete storageclass s3-rwx --ignore-not-found$' "$dir/kubectl.log" || return 1
  grep -q '^kind: StorageClass$' "$dir/storageclass.yaml" || return 1
  grep -q '^provisioner: ru.yandex.s3.csi$' "$dir/storageclass.yaml" || return 1
  grep -q '^  mounter: geesefs$' "$dir/storageclass.yaml" || return 1
  grep -q '^  options: "--memory-limit 512 --dir-mode 0777 --file-mode 0666 --no-systemd"$' "$dir/storageclass.yaml" || return 1
  grep -q '^  csi.storage.k8s.io/provisioner-secret-name: csi-s3-secret$' "$dir/storageclass.yaml" || return 1
  grep -q '^  csi.storage.k8s.io/provisioner-secret-namespace: kube-system$' "$dir/storageclass.yaml" || return 1
  grep -q '^  csi.storage.k8s.io/node-publish-secret-name: csi-s3-secret$' "$dir/storageclass.yaml" || return 1
  grep -q '^  csi.storage.k8s.io/node-publish-secret-namespace: kube-system$' "$dir/storageclass.yaml" || return 1
  # The probe claim still bound and mounted through the fallback class.
  grep -q '^  storageClassName: s3-rwx$' "$dir/pvc.yaml" || return 1
  grep -q '^kind: Pod$' "$dir/pod.yaml"
}

check "install_rwx_storage installs csi-s3 and mounts/cleans a RWX claim" \
  install_rwx_storage_installs_csi_driver_and_mounts_claim
check "install_rwx_storage applies a StorageClass when the chart does not" \
  install_rwx_storage_falls_back_to_a_direct_storageclass

# ---------------------------------------------------------- umbrella install

install_umbrella_preloads_then_installs() {
  local dir="$TEST_TMP/umbrella-sandbox"
  local tmp="$TEST_TMP/umbrella-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp/umbrella"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    export PROFILE=core
    export E2E_PASSPORT_ADMIN_PASSWORD='e2e-runtime-Passw0rd'
    CLUSTER=drycc-platform-e2e-test
    install_umbrella
  ) > /dev/null 2>&1 || return 1
  # helm template (preload list) runs before the install.
  local template_line upgrade_line
  template_line=$(grep -n '^helm template ' "$dir/helm.log" | head -n 1 | cut -d: -f1)
  upgrade_line=$(grep -n '^helm upgrade --install drycc ' "$dir/helm.log" | head -n 1 | cut -d: -f1)
  [ -n "$template_line" ] && [ -n "$upgrade_line" ] || return 1
  [ "$template_line" -lt "$upgrade_line" ] || return 1
  grep -q "^helm upgrade --install drycc $tmp/umbrella -n drycc --create-namespace --values $tmp/values.yaml --wait --timeout 30m$" "$dir/helm.log" || return 1
  # Every rendered image plus the on-demand filer image loaded into kind.
  grep -q '^kind load image-archive .*registry.drycc.cc_drycc_controller_canary.* --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*registry.drycc.cc_drycc_builder_canary.* --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*registry.drycc.cc_drycc_filer_canary.* --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -qx 'registry.drycc.cc/drycc/filer:canary' "$tmp/images.txt" || return 1
  # The resolution and release records are kept for the report.
  [ -f "$tmp/dependency-list.txt" ] || return 1
  [ -f "$tmp/helm-list.txt" ]
}

install_umbrella_skips_preload_when_disabled() {
  local dir="$TEST_TMP/umbrella-nopreload-sandbox"
  local tmp="$TEST_TMP/umbrella-nopreload-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp/umbrella"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    export PROFILE=core
    export E2E_PRELOAD=0
    export E2E_PASSPORT_ADMIN_PASSWORD='e2e-runtime-Passw0rd'
    CLUSTER=drycc-platform-e2e-test
    install_umbrella
  ) > /dev/null 2>&1 || return 1
  # The image list is still recorded; nothing is loaded.
  [ -s "$tmp/images.txt" ] || return 1
  [ ! -s "$dir/kind.log" ] || return 1
  grep -q '^helm upgrade --install drycc ' "$dir/helm.log"
}

check "install_umbrella preloads the rendered images then installs" \
  install_umbrella_preloads_then_installs
check "install_umbrella skips the preload with E2E_PRELOAD=0" \
  install_umbrella_skips_preload_when_disabled

# ------------------------------------------------------ platform assertions

# make_status_platform_sandbox <dir>: kubectl serves the recorded platform
# fixtures, so each assertion proves both the healthy and the broken case.
make_status_platform_sandbox() {
  local dir=$1
  make_platform_sandbox "$dir"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n drycc get deployment,statefulset -o json') cat "$dir/workloads.json" ;;
  '-n drycc get job -o json') cat "$dir/jobs.json" ;;
  '-n drycc get gateway drycc-gateway -o jsonpath='*'Accepted'*)
    printf '%s' "\${FAKE_GATEWAY_ACCEPTED:-True}" ;;
  '-n drycc get gateway drycc-gateway -o jsonpath='*'Programmed'*)
    printf '%s' "\${FAKE_GATEWAY_PROGRAMMED:-True}" ;;
  '-n drycc get secret passport-creds -o json') cat "$dir/passport-creds.json" ;;
  'get storageclass s3-rwx -o jsonpath={.metadata.name}')
    printf '%s' "\${FAKE_STORAGECLASS:-s3-rwx}" ;;
esac
exit 0
EOF
  chmod +x "$dir/kubectl"
  cat > "$dir/workloads.json" << 'EOF'
{"items":[
 {"kind":"Deployment","metadata":{"name":"drycc-controller-api"},
  "spec":{"replicas":1},"status":{"availableReplicas":1,"updatedReplicas":1}},
 {"kind":"StatefulSet","metadata":{"name":"drycc-database"},
  "spec":{"replicas":3},
  "status":{"readyReplicas":3,"currentRevision":"rev-1","updateRevision":"rev-1"}}
]}
EOF
  cat > "$dir/jobs.json" << 'EOF'
{"items":[
 {"metadata":{"name":"drycc-controller-job-upgrade"},
  "status":{"conditions":[{"type":"Complete","status":"True"}]}},
 {"metadata":{"name":"drycc-passport-job-upgrade-1"},
  "status":{"conditions":[{"type":"Complete","status":"True"}]}},
 {"metadata":{"name":"drycc-controller-cronjob-hourly-29000000"},
  "status":{"conditions":[{"type":"Complete","status":"False"}]}}
]}
EOF
  cat > "$dir/passport-creds.json" << 'EOF'
{"data":{
 "drycc-passport-builder-key":"azE=",
 "drycc-passport-builder-secret":"czE=",
 "drycc-passport-builder-scopes":"Y29udHJvbGxlcjpob29r"}}
EOF
}

platform_assertions_accept_healthy_platform() {
  local dir="$TEST_TMP/status-platform"
  make_status_platform_sandbox "$dir"
  (
    export PATH="$dir"
    platform_workloads_ready || exit 1
    platform_jobs_complete || exit 1
    platform_gateway_programmed || exit 1
    platform_passport_creds_ok || exit 1
    storageclass_s3_rwx_present || exit 1
    PLATFORM_READY_TIMEOUT=5 wait_platform_ready > /dev/null 2>&1 || exit 1
  )
}

platform_assertions_reject_broken_platform() {
  local dir="$TEST_TMP/status-platform-broken"
  make_status_platform_sandbox "$dir"
  # A Deployment with a missing replica.
  python3 - "$dir/workloads.json" << 'PY'
import json
import sys

path = sys.argv[1]
data = json.load(open(path))
data["items"][0]["status"]["availableReplicas"] = 0
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if platform_workloads_ready; then exit 1; fi
    exit 0
  ) || return 1

  make_status_platform_sandbox "$dir"
  # A StatefulSet still rolling.
  python3 - "$dir/workloads.json" << 'PY'
import json
import sys

path = sys.argv[1]
data = json.load(open(path))
data["items"][1]["status"]["readyReplicas"] = 1
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if platform_workloads_ready; then exit 1; fi
    exit 0
  ) || return 1

  make_status_platform_sandbox "$dir"
  # The Passport upgrade Job is missing.
  python3 - "$dir/jobs.json" << 'PY'
import json
import sys

path = sys.argv[1]
data = json.load(open(path))
data["items"] = [item for item in data["items"]
                 if not item["metadata"]["name"].startswith("drycc-passport-job-upgrade")]
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if platform_jobs_complete; then exit 1; fi
    exit 0
  ) || return 1

  make_status_platform_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_GATEWAY_ACCEPTED=True
    export FAKE_GATEWAY_PROGRAMMED=False
    if platform_gateway_programmed; then exit 1; fi
    exit 0
  ) || return 1

  make_status_platform_sandbox "$dir"
  # Scopes without controller:hook.
  python3 - "$dir/passport-creds.json" << 'PY'
import json
import sys

path = sys.argv[1]
data = json.load(open(path))
data["data"]["drycc-passport-builder-scopes"] = "b3Blbmlk"
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if platform_passport_creds_ok; then exit 1; fi
    exit 0
  ) || return 1

  make_status_platform_sandbox "$dir"
  (
    export PATH="$dir"
    export FAKE_STORAGECLASS=standard
    if storageclass_s3_rwx_present; then exit 1; fi
    exit 0
  )
}

check "platform assertions accept a healthy platform" \
  platform_assertions_accept_healthy_platform
check "platform assertions reject each broken condition" \
  platform_assertions_reject_broken_platform

# registry_requires_auth uses a port-forward the test cannot open; the forward
# is stubbed and curl answers with a fixed status.
registry_requires_auth_accepts_only_401() {
  local dir="$TEST_TMP/registry-auth"
  mkdir -p "$dir"
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$dir/curl.log"
printf '%s' "\${FAKE_HTTP_CODE:-401}"
EOF
  chmod +x "$dir/curl"
  (
    export PATH="$dir:$PATH"
    start_port_forward() { return 0; }
    stop_port_forward() { :; }
    registry_requires_auth || exit 1
    export FAKE_HTTP_CODE=200
    if registry_requires_auth; then exit 1; fi
    exit 0
  )
}

check "registry_requires_auth accepts only an unauthenticated 401" \
  registry_requires_auth_accepts_only_401

# ------------------------------------------------------- orchestrator registry

orchestrator_list_core() {
  local out
  out=$(E2E_TMP="$TEST_TMP/list-core" PROFILE=core \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2> /dev/null) || return 1
  [ "$out" = "install" ]
}

orchestrator_list_extended() {
  local out
  out=$(E2E_TMP="$TEST_TMP/list-extended" PROFILE=extended \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2> /dev/null) || return 1
  [ "$out" = "install" ]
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

scenario_install_mounts_rwx_only_after_platform_ready() {
  local dir="$TEST_TMP/install-order"
  local calls="$dir/calls"
  mkdir -p "$dir"
  sed '$d' "$SCRIPT_DIR/platform-e2e.sh" > "$dir/platform-e2e.sh"
  ln -sf "$LIB" "$dir/e2e_lib.sh"
  (
    export E2E_TMP="$dir/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0 E2E_ONLY=install
    export CLUSTER=drycc-platform-e2e-test KUBECONFIG="$dir/kubeconfig"
    # shellcheck source=/dev/null
    source "$dir/platform-e2e.sh"
    log() { :; }
    record() { printf '%s\n' "$1" >> "$calls"; }
    install_gateway_crds() { record install_gateway_crds; }
    install_envoy_gateway() { record install_envoy_gateway; }
    install_gateway_class() { record install_gateway_class; }
    add_passport_dns() { record add_passport_dns; }
    generate_umbrella() { record generate_umbrella; }
    install_umbrella() { record install_umbrella; }
    wait_platform_ready() { record wait_platform_ready; }
    install_rwx_storage() { record install_rwx_storage; }
    wait_for() { shift; "$@"; }
    gatewayclass_accepted() { record gatewayclass_accepted; }
    platform_gateway_programmed() { record platform_gateway_programmed; }
    platform_passport_creds_ok() { record platform_passport_creds_ok; }
    registry_requires_auth() { record registry_requires_auth; }
    assert_passport_name_resolves() { record assert_passport_name_resolves; }
    assert_passport_name_resolves_in_controller() { record assert_passport_name_resolves_in_controller; }
    storageclass_s3_rwx_present() { record storageclass_s3_rwx_present; }
    scenario_install
  ) || return 1
  [ "$(cat "$calls")" = "$(printf '%s\n' \
    install_gateway_crds \
    install_envoy_gateway \
    install_gateway_class \
    add_passport_dns \
    generate_umbrella \
    install_umbrella \
    wait_platform_ready \
    install_rwx_storage \
    gatewayclass_accepted \
    platform_gateway_programmed \
    platform_passport_creds_ok \
    registry_requires_auth \
    assert_passport_name_resolves \
    assert_passport_name_resolves_in_controller \
    storageclass_s3_rwx_present)" ]
}

check "platform-e2e.sh --list prints the core scenario registry" orchestrator_list_core
check "platform-e2e.sh --list prints the extended scenario registry" \
  orchestrator_list_extended
check "platform-e2e.sh splits E2E_ONLY on commas" \
  orchestrator_list_splits_e2e_only_on_commas
check "platform-e2e.sh rejects unknown scenarios before cluster work" \
  orchestrator_rejects_unknown_scenario_before_cluster_work
check "platform-e2e.sh rejects an unknown PROFILE" orchestrator_rejects_unknown_profile
check "scenario_install proves the FUSE mount after the platform is Ready" \
  scenario_install_mounts_rwx_only_after_platform_ready

# ------------------------------------------------------------------- summary

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]