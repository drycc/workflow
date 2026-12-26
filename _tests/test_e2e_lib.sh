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
#     proxy's node hostPort), NoNewKeyring for rootless podman, a run-scoped
#     PID limit, an idempotent CRI base spec with soft/hard nofile=65536
#     installed from the resolved node image on both create and reuse paths,
#     and a persistent inotify-instance production configuration that is
#     applied only below 1024 and is never restored or removed by cleanup.
#   - kind_load_image refreshes non-digest canary/latest/latest-* tags even
#     when they exist locally; versioned tags and every digest reference,
#     including one with a mutable tag, pull only when absent.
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
#   - strip_observability_dependencies drops exactly fluentbit/grafana/
#     victoriametrics and retains Quickwit; umbrella_image_list returns unique images.
#   - generate_install_values injects a runtime Passport password into a 0600
#     $E2E_TMP/values.yaml without touching the tracked file.
#   - generate_umbrella substitutes the OCI repository, drops the optional
#     observability entries AND their .tgz files for core, retains Quickwit,
#     keeps the complete set for extended, and records resolved chart versions.
#   - install_cert_manager preloads every rendered image and installs the full
#     chart with install.sh-compatible CRD/Gateway API settings.
#   - add_passport_dns inserts the rewrite immediately before the kubernetes
#     plugin line, restarts CoreDNS, and is idempotent on a second run.
#   - install_rwx_storage reads the RustFS credentials without logging them,
#     installs csi-s3 from its upstream chart with the pinned version after
#     preloading its images, waits for the provisioner and node plugin, verifies
#     (or applies) the s3-rwx StorageClass, binds and mounts a ReadWriteMany test
#     claim, writes and reads a marker through GeeseFS, and waits for PV cleanup.
#   - install_umbrella generates the runtime values, preloads every rendered
#     image plus the on-demand filer/imagebuilder images, and runs helm upgrade
#     --install with --wait; E2E_PRELOAD=0 skips the preload.
#   - platform_workloads_ready, platform_jobs_complete,
#     platform_gateway_programmed, platform_passport_creds_ok,
#     storageclass_s3_rwx_present and registry_requires_auth accept only a
#     healthy platform and reject each broken condition.
#   - acquire_cli honors CLI_BIN, builds a sibling checkout, or extracts the
#     published image and records the selected source and binary sha256.
#   - cli.sh supplies the headless locale/profile environment and fails clearly
#     when its binary or endpoint/token inputs are absent, and forwards
#     DRYCC_CA_CERT when the harness supplies the platform certificate.
#   - platform_cli_endpoint forwards the platform TLS data plane through the
#     public hostname, maps that hostname in the hosts file exactly once and
#     cleans it up, trusts Secret drycc-tls as DRYCC_CA_CERT, and fails without
#     an API answer or a CA certificate.
#   - seed_admin_token exports the Controller token without printing it, and
#     create_workspace is idempotent for reuse runs.
#   - pvc_csi_rwx_bound requires Bound, ReadWriteMany, and s3-rwx together.
#   - platform-e2e.sh --list matches the scenario registry for PROFILE=core
#     and PROFILE=extended, splits E2E_ONLY on commas, and unknown scenarios
#     fail before any cluster work; seed-cli/create-config drive the CLI journey.
#   - Quickwit polls URL-encode an optional query, require positive hits for
#     generic callers, and optionally require exact Pod/stripped-stdout hits.
#     fluentbit-logs server-filters by its marker Pod, rejects Quickwit's own
#     search-request hits, retains bounded matching-hit JSON before deletion,
#     and keeps successful nonmatching payloads out of failure diagnostics.
#   - Failure diagnostics collect bounded FluentBit current/previous logs,
#     termination-only Pod JSON, and Quickwit indexer/searcher logs without
#     exposing container environment values or failing on absent previous logs.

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

cluster_name_cleanup_uuid() {
  local name uuid="11111111-2222-3333-4444-555555555555"
  name=$(AGENT_CLEANUP_RUN_UUID="$uuid" E2E_REUSE=0 e2e_cluster_name)
  [ "$name" = "drycc-e2e-$uuid" ]
}

cluster_name_cleanup_uuid_never_reused() {
  # The fixed dev name must stay unchanged: a reused cluster is borrowed and
  # is never journaled for the host-side reaper, UUID or not.
  local name uuid="11111111-2222-3333-4444-555555555555"
  name=$(AGENT_CLEANUP_RUN_UUID="$uuid" E2E_REUSE=1 e2e_cluster_name)
  [ "$name" = "drycc-platform-e2e-dev" ]
}

check "e2e_cluster_name prints the fixed dev name when E2E_REUSE=1" cluster_name_reuse
check "e2e_cluster_name prints drycc-platform-e2e-<pid>-<epoch> otherwise" cluster_name_fresh
check "e2e_cluster_name embeds the agent-cleanup run UUID when journaled" cluster_name_cleanup_uuid
check "e2e_cluster_name keeps the fixed dev name for reuse runs even when journaled" cluster_name_cleanup_uuid_never_reused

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
  mkdir -p "$dir/node"
  printf '%s\n' "${FAKE_INOTIFY_INSTANCES:-128}" > "$dir/node/inotify-max-user-instances"
  : > "$kind_log"; : > "$kubectl_log"; : > "$podman_log"
  local tool
  for tool in awk bash cat curl env grep head mkdir nproc python3 rm tail; do
    ln -sf "$(command -v "$tool")" "$dir/$tool"
  done
  cat > "$dir/node/config.toml" << 'EOF'
version = 2

[plugins."io.containerd.grpc.v1.cri"]
  sandbox_image = "registry.k8s.io/pause:3.10"

[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options]
  NoNewKeyring = true

[plugins."io.containerd.grpc.v1.cri".registry.mirrors."127.0.0.1:5555"]
  endpoint = ["http://127.0.0.1:5555"]

[plugins."io.containerd.internal.v1.opt"]
  path = "/opt/containerd"
EOF
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$kind_log"
if [ "\$1" = "version" ]; then
  printf 'kind %s go1.26.3 linux/amd64\n' "\${FAKE_KIND_VERSION:-v0.32.0}"
fi
if [ "\$1" = "create" ]; then
  printf 'containers_conf=%s\n' "\${CONTAINERS_CONF:-}" >> "$kind_log"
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
if [ "\$1" = "inspect" ]; then
  case "\$2" in *-control-plane) ;; *) exit 1 ;; esac
  [ "\$3" = "--format" ] && [ "\$4" = '{{.ImageName}}' ] || exit 1
  printf '%s\n' "\${FAKE_KIND_NODE_IMAGE:-kind-node-under-test}"
fi
if [ "\$1" = "run" ]; then
  [ "\$2" = "--rm" ] && [ "\$3" = "--entrypoint" ] && [ "\$4" = "ctr" ] \
    && [ "\$5" = "\${FAKE_KIND_NODE_IMAGE:-kind-node-under-test}" ] \
    && [ "\$6" = "-n" ] && [ "\$7" = "k8s.io" ] \
    && [ "\$8" = "oci" ] && [ "\$9" = "spec" ] || exit 1
  cat << 'JSON'
{
  "ociVersion": "1.0.2",
  "process": {
    "terminal": true,
    "args": ["sh"],
    "rlimits": [
      {"type": "RLIMIT_NOFILE", "soft": 1024, "hard": 4096},
      {"type": "RLIMIT_CORE", "soft": 0, "hard": 0},
      {"type": "RLIMIT_NPROC", "soft": 1024, "hard": 1024}
    ]
  },
  "root": {"path": "rootfs"},
  "hostname": "kind"
}
JSON
fi
if [ "\$1" = "cp" ]; then
  case "\$3" in
    *:/etc/containerd/cri-base.json)
      cat "\$2" > "$dir/node/cri-base.json"
      ;;
    *:/etc/containerd/config.toml)
      cat "\$2" > "$dir/node/config.toml"
      ;;
    *) exit 1 ;;
  esac
fi
if [ "\$1" = "exec" ]; then
  if [ "\$3" = "cat" ] && [ "\$4" = "/etc/containerd/config.toml" ]; then
    cat "$dir/node/config.toml"
  elif [ "\$3" = "cat" ] \
    && [ "\$4" = "/proc/sys/fs/inotify/max_user_instances" ]; then
    cat "$dir/node/inotify-max-user-instances"
  elif [ "\$3" = "sh" ] && [ "\$4" = "-c" ]; then
    case "\$5" in
      *'/etc/sysctl.d/99-drycc-inotify.conf'*)
        printf 'fs.inotify.max_user_instances = 1024\n' \
          > "$dir/node/99-drycc-inotify.conf"
        ;;
      *) exit 1 ;;
    esac
  elif [ "\$3" = "sysctl" ] && [ "\$4" = "-w" ]; then
    [ "\$5" = "fs.inotify.max_user_instances=1024" ] || exit 1
    printf '1024\n' > "$dir/node/inotify-max-user-instances"
    printf 'fs.inotify.max_user_instances=1024\n' >> "$dir/node/sysctl-writes"
  elif [ "\$3" = "systemctl" ] && [ "\$4" = "restart" ] \
    && [ "\$5" = "containerd" ]; then
    printf 'restart\n' >> "$dir/node/restarts"
  elif [ "\$3" != "getent" ]; then
    exit 1
  fi
fi
exit 0
EOF
  chmod +x "$dir/kind" "$dir/kubectl" "$dir/helm" "$dir/podman"
}

ensure_node_registry_dns_pins_ip_only_when_node_dns_fails() {
  local dir="$TEST_TMP/node-dns"
  mkdir -p "$dir"
  cat > "$dir/podman" << 'EOF'
#!/usr/bin/env bash
printf 'podman %s\n' "$*" >> "$PODMAN_LOG"
case "$*" in
  *'getent hosts'*) [ "${FAKE_NODE_DNS:-ok}" = "ok" ] ;;
  *) exit 0 ;;
esac
EOF
  cat > "$dir/getent" << 'EOF'
#!/usr/bin/env bash
if [ "${FAKE_HOST_DNS:-ok}" = "ok" ]; then
  printf '47.242.187.224  STREAM %s\n' "${*: -1}"
else
  exit 2
fi
EOF
  chmod +x "$dir/podman" "$dir/getent"
  (
    export PATH="$dir:$PATH" PODMAN_LOG="$dir/podman.log"
    export CLUSTER=drycc-platform-e2e-dns
    log() { :; }
    # Node DNS works: no hosts pinning, no host lookup.
    ensure_node_registry_dns registry.drycc.dev || exit 1
    if grep -q 'sh -c' "$PODMAN_LOG"; then exit 1; fi
    : > "$PODMAN_LOG"
    # Node DNS fails, the host resolves: pin the host IPv4 in the node hosts.
    FAKE_NODE_DNS=fail ensure_node_registry_dns registry.drycc.dev || exit 1
    grep -q 'sh -c.*47.242.187.224 registry.drycc.dev' "$PODMAN_LOG" || exit 1
    : > "$PODMAN_LOG"
    # Neither resolves: warn and continue without pinning.
    if ! FAKE_NODE_DNS=fail FAKE_HOST_DNS=fail \
      ensure_node_registry_dns registry.drycc.dev 2> "$dir/warn.log"; then
      exit 1
    fi
    grep -q 'cannot resolve' "$dir/warn.log" || exit 1
    if grep -q 'sh -c' "$PODMAN_LOG"; then exit 1; fi
    exit 0
  )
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
  local cluster=drycc-platform-e2e-mirror
  local kind_log="$TEST_TMP/setup-mirror-kind.log"
  local kubectl_log="$TEST_TMP/setup-mirror-kubectl.log"
  local podman_log="$TEST_TMP/setup-mirror-podman.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  (
    export PATH="$dir"
    CLUSTER=$cluster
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
    "$kind_log" || return 1

  # Resolve the actual node image and use its ctr to generate the CRI base spec.
  grep -qx "podman inspect $cluster-control-plane --format {{.ImageName}}" \
    "$podman_log" || return 1
  grep -qx 'podman run --rm --entrypoint ctr kind-node-under-test -n k8s.io oci spec' \
    "$podman_log" || return 1
  grep -q "podman cp .* $cluster-control-plane:/etc/containerd/cri-base.json" \
    "$podman_log" || return 1
  [ -f "$dir/node/cri-base.json" ] || return 1
  python3 - "$dir/node/cri-base.json" << 'PY' || return 1
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    actual = json.load(stream)
expected = {
    "ociVersion": "1.0.2",
    "process": {
        "terminal": True,
        "args": ["sh"],
        "rlimits": [
            {"type": "RLIMIT_NOFILE", "soft": 65536, "hard": 65536},
            {"type": "RLIMIT_CORE", "soft": 0, "hard": 0},
            {"type": "RLIMIT_NPROC", "soft": 1024, "hard": 1024},
        ],
    },
    "root": {"path": "rootfs"},
    "hostname": "kind",
}
assert actual == expected
assert sum(
    item.get("type") == "RLIMIT_NOFILE"
    for item in actual["process"]["rlimits"]
) == 1
PY

  # The CRI table owns exactly one base spec entry; all unrelated tables survive.
  local expected_config="$dir/expected-config.toml"
  cat > "$expected_config" << 'EOF'
version = 2

[plugins."io.containerd.grpc.v1.cri"]
  base_runtime_spec = "/etc/containerd/cri-base.json"
  sandbox_image = "registry.k8s.io/pause:3.10"

[plugins."io.containerd.grpc.v1.cri".containerd.runtimes.runc.options]
  NoNewKeyring = true

[plugins."io.containerd.grpc.v1.cri".registry.mirrors."127.0.0.1:5555"]
  endpoint = ["http://127.0.0.1:5555"]

[plugins."io.containerd.internal.v1.opt"]
  path = "/opt/containerd"
EOF
  cmp -s "$expected_config" "$dir/node/config.toml" || return 1
  grep -q "podman cp .* $cluster-control-plane:/etc/containerd/config.toml" \
    "$podman_log" || return 1
  [ "$(wc -l < "$dir/node/restarts")" -eq 1 ] || return 1

  # Reuse repeats the installation without duplicating or changing the result.
  cp "$dir/node/config.toml" "$dir/config.after-first"
  cp "$dir/node/cri-base.json" "$dir/cri-base.after-first.json"
  (
    export PATH="$dir"
    export FAKE_KIND_CLUSTERS=$cluster
    CLUSTER=$cluster
    KUBECONFIG="$E2E_TMP/kubeconfig-mirror"
    E2E_REUSE=1
    setup_kind
  ) > /dev/null 2>&1 || return 1
  cmp -s "$dir/config.after-first" "$dir/node/config.toml" || return 1
  cmp -s "$dir/cri-base.after-first.json" "$dir/node/cri-base.json" || return 1
  [ "$(grep -c '^podman inspect ' "$podman_log")" -eq 2 ] || return 1
  [ "$(grep -c '^podman run ' "$podman_log")" -eq 2 ] || return 1
  [ "$(wc -l < "$dir/node/restarts")" -eq 2 ] || return 1
  [ "$(grep -c '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' \
    "$kubectl_log")" -eq 2 ] || return 1

  # Only the PID setting remains run-scoped; nofile is installed in the CRI spec.
  local containers_conf="$E2E_TMP/containers.conf"
  grep -qx "containers_conf=$containers_conf" "$kind_log" || return 1
  grep -qx '^\[containers\]$' "$containers_conf" || return 1
  grep -qx '^pids_limit = 65536$' "$containers_conf" || return 1
  ! grep -q '^default_ulimits' "$containers_conf"
}

setup_kind_reuse_waits_ready() {
  local dir="$TEST_TMP/setup-reuse"
  local kind_log="$TEST_TMP/setup-reuse-kind.log"
  local kubectl_log="$TEST_TMP/setup-reuse-kubectl.log"
  local podman_log="$TEST_TMP/setup-reuse-podman.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  (
    export PATH="$dir"
    export FAKE_KIND_CLUSTERS=drycc-platform-e2e-dev
    CLUSTER=drycc-platform-e2e-dev
    KUBECONFIG="$HOME/.cache/drycc-platform-e2e/kubeconfig-drycc-platform-e2e-dev"
    E2E_REUSE=1
    setup_kind
  ) || return 1
  # The existing cluster is reused, never recreated, and receives the same CRI
  # installation and post-restart Ready assertion as a newly created node.
  grep -q 'create cluster' "$kind_log" && return 1
  grep -q '^kind get clusters$' "$kind_log" || return 1
  grep -qx 'podman inspect drycc-platform-e2e-dev-control-plane --format {{.ImageName}}' \
    "$podman_log" || return 1
  grep -qx 'podman run --rm --entrypoint ctr kind-node-under-test -n k8s.io oci spec' \
    "$podman_log" || return 1
  grep -q 'podman cp .* drycc-platform-e2e-dev-control-plane:/etc/containerd/cri-base.json' \
    "$podman_log" || return 1
  grep -q 'podman cp .* drycc-platform-e2e-dev-control-plane:/etc/containerd/config.toml' \
    "$podman_log" || return 1
  grep -qx 'podman exec drycc-platform-e2e-dev-control-plane systemctl restart containerd' \
    "$podman_log" || return 1
  [ -f "$dir/node/cri-base.json" ] || return 1
  grep -qx '  base_runtime_spec = "/etc/containerd/cri-base.json"' \
    "$dir/node/config.toml" || return 1
  [ "$(wc -l < "$dir/node/restarts")" -eq 1 ] || return 1
  grep -q '^kubectl wait --for=condition=Ready nodes --all --timeout=180s$' "$kubectl_log"
}

assert_kind_inotify_production_config() {
  local dir=$1
  local expected="$dir/expected-inotify.conf"
  printf 'fs.inotify.max_user_instances = 1024\n' > "$expected"
  cmp -s "$expected" "$dir/node/99-drycc-inotify.conf" || return 1
  [ "$(cat "$dir/node/inotify-max-user-instances")" = "1024" ]
}

# A missing write or sysctl apply on a fresh low-limit node fails this test.
setup_kind_raises_low_inotify_instances() {
  local dir="$TEST_TMP/setup-inotify-low"
  local cluster=drycc-platform-e2e-inotify-low
  local kind_log="$TEST_TMP/setup-inotify-low-kind.log"
  local kubectl_log="$TEST_TMP/setup-inotify-low-kubectl.log"
  local podman_log="$TEST_TMP/setup-inotify-low-podman.log"
  local out status
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  mkdir -p "$dir/run"
  out=$(
    export PATH="$dir"
    CLUSTER=$cluster
    KUBECONFIG="$dir/run/kubeconfig"
    E2E_TMP="$dir/run"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  assert_kind_inotify_production_config "$dir" || return 1
  printf '%s\n' "$out" \
    | grep -q '/proc/sys/fs/inotify/max_user_instances=128' || return 1
  grep -qx "podman exec $cluster-control-plane cat /proc/sys/fs/inotify/max_user_instances" \
    "$podman_log" || return 1
  grep -qx "podman exec $cluster-control-plane sysctl -w fs.inotify.max_user_instances=1024" \
    "$podman_log"
}

# Writing at or above the required boundary, rather than leaving it unchanged,
# fails this test.
setup_kind_leaves_sufficient_inotify_instances_unchanged() {
  local dir="$TEST_TMP/setup-inotify-sufficient"
  local cluster=drycc-platform-e2e-inotify-sufficient
  local kind_log="$TEST_TMP/setup-inotify-sufficient-kind.log"
  local kubectl_log="$TEST_TMP/setup-inotify-sufficient-kubectl.log"
  local podman_log="$TEST_TMP/setup-inotify-sufficient-podman.log"
  local out status
  FAKE_INOTIFY_INSTANCES=1024 \
    make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  mkdir -p "$dir/run"
  out=$(
    export PATH="$dir"
    CLUSTER=$cluster
    KUBECONFIG="$dir/run/kubeconfig"
    E2E_TMP="$dir/run"
    E2E_REUSE=0
    setup_kind 2>&1
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  [ ! -e "$dir/node/99-drycc-inotify.conf" ] || return 1
  [ ! -e "$dir/node/sysctl-writes" ] || return 1
  [ "$(cat "$dir/node/inotify-max-user-instances")" = "1024" ] || return 1
  printf '%s\n' "$out" \
    | grep -q '/proc/sys/fs/inotify/max_user_instances=1024' || return 1
  grep -qx "podman exec $cluster-control-plane cat /proc/sys/fs/inotify/max_user_instances" \
    "$podman_log"
}

# Skipping reused nodes, or changing the formal file on repeated setup, fails
# this test. The second low value models a reused node whose kernel value reset.
setup_kind_inotify_configuration_is_idempotent_on_reuse() {
  local dir="$TEST_TMP/setup-inotify-reuse"
  local cluster=drycc-platform-e2e-inotify-reuse
  local kind_log="$TEST_TMP/setup-inotify-reuse-kind.log"
  local kubectl_log="$TEST_TMP/setup-inotify-reuse-kubectl.log"
  local podman_log="$TEST_TMP/setup-inotify-reuse-podman.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  mkdir -p "$dir/run"
  (
    export PATH="$dir"
    CLUSTER=$cluster
    KUBECONFIG="$dir/run/kubeconfig"
    E2E_TMP="$dir/run"
    E2E_REUSE=0
    setup_kind
  ) > "$dir/fresh.log" 2>&1 || return 1
  [ -f "$dir/node/99-drycc-inotify.conf" ] || return 1
  cp "$dir/node/99-drycc-inotify.conf" "$dir/inotify.after-first"
  printf '128\n' > "$dir/node/inotify-max-user-instances"
  (
    export PATH="$dir"
    export FAKE_KIND_CLUSTERS=$cluster
    CLUSTER=$cluster
    KUBECONFIG="$dir/run/kubeconfig"
    E2E_TMP="$dir/run"
    E2E_REUSE=1
    setup_kind
  ) > "$dir/reuse.log" 2>&1 || return 1
  cmp -s "$dir/inotify.after-first" "$dir/node/99-drycc-inotify.conf" || return 1
  assert_kind_inotify_production_config "$dir" || return 1
  [ "$(wc -l < "$dir/node/sysctl-writes")" -eq 2 ] || return 1
  grep -q '/proc/sys/fs/inotify/max_user_instances=128' "$dir/fresh.log" || return 1
  grep -q '/proc/sys/fs/inotify/max_user_instances=128' "$dir/reuse.log"
}

# Any cleanup-time restore, delete, or other node command fails this test.
cleanup_preserves_kind_inotify_production_config() {
  local dir="$TEST_TMP/cleanup-inotify-production"
  local cluster=drycc-platform-e2e-inotify-cleanup
  local kind_log="$TEST_TMP/cleanup-inotify-kind.log"
  local kubectl_log="$TEST_TMP/cleanup-inotify-kubectl.log"
  local podman_log="$TEST_TMP/cleanup-inotify-podman.log"
  make_setup_sandbox "$dir" "$kind_log" "$kubectl_log" "$podman_log"
  mkdir -p "$dir/run"
  (
    export PATH="$dir"
    CLUSTER=$cluster
    KUBECONFIG="$dir/run/kubeconfig"
    E2E_TMP="$dir/run"
    E2E_REUSE=0
    E2E_KEEP=0
    setup_kind
  ) > "$dir/setup.log" 2>&1 || return 1
  cp "$podman_log" "$dir/podman.before-cleanup"
  (
    export PATH="$dir"
    CLUSTER=$cluster
    KUBECONFIG="$dir/run/kubeconfig"
    E2E_TMP="$dir/run"
    E2E_REUSE=0
    E2E_KEEP=0
    cleanup
  ) || return 1
  cmp -s "$dir/podman.before-cleanup" "$podman_log" || return 1
  assert_kind_inotify_production_config "$dir"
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

check "ensure_node_registry_dns pins a host IP only when node DNS fails" \
  ensure_node_registry_dns_pins_ip_only_when_node_dns_fails
check "setup_kind creates the named cluster, waits Ready, selects podman" \
  setup_kind_creates_cluster_and_waits_ready
check "setup_kind installs an idempotent CRI nofile base spec" \
  setup_kind_config_writes_registry_mirror
check "setup_kind reuse installs the CRI base spec and waits Ready" \
  setup_kind_reuse_waits_ready
check "setup_kind raises and logs low inotify instances on a fresh node" \
  setup_kind_raises_low_inotify_instances
check "setup_kind leaves sufficient inotify instances unchanged" \
  setup_kind_leaves_sufficient_inotify_instances_unchanged
check "setup_kind inotify configuration is idempotent on reuse" \
  setup_kind_inotify_configuration_is_idempotent_on_reuse
check "cleanup preserves the kind inotify production configuration" \
  cleanup_preserves_kind_inotify_production_config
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
  : > "$dir/commands.log"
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
printf 'podman %s\n' "\$*" >> "$dir/commands.log"
if [ "\$1" = "image" ] && [ "\$2" = "exists" ]; then
  [ "\${FAKE_IMAGE_EXISTS:-0}" = "1" ] && exit 1
fi
exit 0
EOF
  cat > "$dir/kind" << EOF
#!/usr/bin/env bash
printf 'kind %s\n' "\$*" >> "$dir/kind.log"
printf 'kind %s\n' "\$*" >> "$dir/commands.log"
exit 0
EOF
  chmod +x "$dir/helm" "$dir/kubectl" "$dir/podman" "$dir/kind"
}

kind_load_image_refreshes_mutable_tag() {
  local tag=$1
  local image="registry.example.test/drycc/builder:$tag"
  local dir="$TEST_TMP/kind-load-$tag"
  local archive="$E2E_TMP/registry.example.test_drycc_builder_${tag}.tar"
  make_eg_sandbox "$dir"
  # The fake `podman image exists` succeeds: the mutable tag is already local.
  (
    export PATH="$dir"
    CLUSTER=drycc-platform-e2e-test
    kind_load_image "$image"
  ) > /dev/null 2>&1 || return 1
  cat > "$dir/expected-commands.log" << EOF
podman pull $image
podman save --format docker-archive -o $archive $image
kind load image-archive $archive --name drycc-platform-e2e-test
EOF
  diff -u "$dir/expected-commands.log" "$dir/commands.log"
}

kind_load_image_pulls_other_reference_only_when_absent() {
  local image=$1
  local label=$2
  local present="$TEST_TMP/kind-load-$label-present"
  local absent="$TEST_TMP/kind-load-$label-absent"
  make_eg_sandbox "$present"
  (
    export PATH="$present"
    CLUSTER=drycc-platform-e2e-test
    kind_load_image "$image"
  ) > /dev/null 2>&1 || return 1
  grep -qx "podman image exists $image" "$present/podman.log" || return 1
  ! grep -q '^podman pull ' "$present/podman.log" || return 1

  make_eg_sandbox "$absent"
  (
    export PATH="$absent"
    export FAKE_IMAGE_EXISTS=1
    CLUSTER=drycc-platform-e2e-test
    kind_load_image "$image"
  ) > /dev/null 2>&1 || return 1
  grep -qx "podman image exists $image" "$absent/podman.log" || return 1
  grep -qx "podman pull $image" "$absent/podman.log"
}

check "kind_load_image refreshes an existing canary tag" \
  kind_load_image_refreshes_mutable_tag canary
check "kind_load_image refreshes an existing latest tag" \
  kind_load_image_refreshes_mutable_tag latest
check "kind_load_image refreshes an existing latest-* tag" \
  kind_load_image_refreshes_mutable_tag latest-linux-amd64
check "kind_load_image pulls a versioned tag only when absent" \
  kind_load_image_pulls_other_reference_only_when_absent \
  registry.example.test/drycc/builder:1.2.3 versioned
check "kind_load_image pulls a digest reference only when absent" \
  kind_load_image_pulls_other_reference_only_when_absent \
  registry.example.test/drycc/builder@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef digest
check "kind_load_image pulls a canary digest reference only when absent" \
  kind_load_image_pulls_other_reference_only_when_absent \
  registry.example.test/drycc/builder:canary@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef canary-digest
check "kind_load_image pulls a latest digest reference only when absent" \
  kind_load_image_pulls_other_reference_only_when_absent \
  registry.example.test/drycc/builder:latest@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef latest-digest
check "kind_load_image pulls a latest-* digest reference only when absent" \
  kind_load_image_pulls_other_reference_only_when_absent \
  registry.example.test/drycc/builder:latest-linux-amd64@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef latest-suffix-digest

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
  grep -q '^        name: drycc-envoy$' "$manifest" || return 1
  grep -q '^        type: ClusterIP$' "$manifest" || return 1
  # App ResourceQuotas require limits for every container, including EG's
  # shutdown-manager sidecar; patch only that container and retain envoy's.
  grep -q '^        patch:$' "$manifest" || return 1
  grep -q -- '- name: shutdown-manager' "$manifest" || return 1
  grep -q 'limits: {cpu: 100m, memory: 64Mi}' "$manifest" || return 1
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

production_installer_names_envoy_and_limits_shutdown_manager() {
  local manifest="$TEST_TMP/production-envoyproxy.yaml"
  awk '
    /^kind: EnvoyProxy$/ { copying = 1 }
    /^kind: GatewayClass$/ { copying = 0 }
    copying { print }
  ' "$SCRIPT_DIR/../install.sh" > "$manifest"
  # GatewayNamespace mode otherwise names the data-plane Service after the app,
  # colliding with the Controller's backend Service/<app>. A fixed name is
  # unique per app namespace and shared by the one platform Gateway in drycc.
  grep -q '^      envoyService:$' "$manifest" || return 1
  grep -q '^        name: drycc-envoy$' "$manifest" || return 1
  grep -q -- '- name: shutdown-manager' "$manifest" || return 1
  grep -q 'limits: {cpu: 100m, memory: 64Mi}' "$manifest"
}

production_registry_mirrors_prefer_drycc_and_cover_ghcr() {
  local dir="$TEST_TMP/registry-mirrors"
  mkdir -p "$dir"
  awk '
    /^function configure_registry \{/ { copying = 1 }
    copying { print }
    copying && /^}$/ { exit }
  ' "$SCRIPT_DIR/../install.sh" > "$dir/configure-registry.sh"
  (
    export REGISTRY_CONFIG_PATH="$dir"
    export REGISTRY_CONFIG_FILE="$dir/registries.yaml"
    export INSTALL_DRYCC_MIRROR=cn
    source "$dir/configure-registry.sh"
    configure_registry
  ) || return 1
  python3 - "$dir/registries.yaml" << 'PY'
import sys
import yaml

with open(sys.argv[1]) as handle:
    config = yaml.safe_load(handle)
expected = {
    "docker.io": "docker.io/$1",
    "quay.io": "quay.io/$1",
    "gcr.io": "gcr.io/$1",
    "registry.k8s.io": "registry.k8s.io/$1",
    "ghcr.io": "ghcr.io/$1",
}
assert set(config["mirrors"]) == set(expected)
for registry, rewrite in expected.items():
    mirror = config["mirrors"][registry]
    assert mirror["endpoint"] == ["https://m.drycc.dev"]
    assert mirror["rewrite"] == {"^(.*)$": rewrite}
for forbidden in (
    "daocloud",
    "hub-mirror.c.163.com",
    "docker.m.drycc.dev",
    "quay.m.drycc.dev",
    "gcr.m.drycc.dev",
    "k8s.m.drycc.dev",
    "ghcr.m.drycc.dev",
):
    assert forbidden not in str(config)
PY
}

production_gateway_uses_drycc_chart_mirror() {
  local manifest="$TEST_TMP/install-gateway.sh"
  awk '
    /^function install_gateway\(\)/ { copying = 1 }
    copying { print }
    copying && /^}$/ { exit }
  ' "$SCRIPT_DIR/../install.sh" > "$manifest"
  grep -q 'eg_charts_url=oci://m.drycc.dev/docker.io/envoyproxy' "$manifest" || return 1
  grep -q 'eg_charts_url=oci://docker.io/envoyproxy' "$manifest" || return 1
  ! grep -q 'daocloud' "$manifest"
  ! grep -q 'daocloud' "$SCRIPT_DIR/../docs/specs/2026-12-01-envoy-gateway-migration-design.md"
}

production_imagebuilder_uses_drycc_build_mirror() {
  local manifest="$TEST_TMP/imagebuilder-mirror-values.yaml"
  awk '
    /cat << EOF > "\/tmp\/drycc-mirror-values.yaml"/ { copying = 1 }
    copying { print }
    copying && /^EOF$/ { exit }
  ' "$SCRIPT_DIR/../install.sh" > "$manifest"
  grep -q 'location = "registry-1.docker.io"' "$manifest" || return 1
  grep -q 'location = "m.drycc.dev/docker.io"' "$manifest" || return 1
  ! grep -Eq 'hub-mirror\.c\.163\.com|daocloud' "$manifest"
}

production_bucket_job_uses_rclone() {
  local manifest="$TEST_TMP/juicefs-bucket-job.yaml"
  awk '
    /^kind: Job$/ { copying = 1 }
    /^kind: Secret$/ { copying = 0 }
    copying { print }
  ' "$SCRIPT_DIR/../install.sh" > "$manifest"
  grep -q 'image: ghcr.io/rclone/rclone:1.76.1' "$manifest" || return 1
  grep -q 'rclone mkdir rustfs:' "$manifest" || return 1
  ! grep -q 'rclone mkdir rustfs/' "$manifest"
  ! grep -q 'minio/mc' "$SCRIPT_DIR/../docs/specs/2026-12-16-juicefs-app-storage-design.md"
  ! grep -q 'minio/mc' "$SCRIPT_DIR/../docs/plans/2026-12-16-juicefs-app-storage.md"
  local key
  for key in TYPE PROVIDER ENV_AUTH ACCESS_KEY_ID SECRET_ACCESS_KEY ENDPOINT FORCE_PATH_STYLE; do
    grep -q "RCLONE_CONFIG_RUSTFS_${key}" "$manifest" || return 1
  done
  ! grep -Eq 'minio/mc|MC_HOST_|hostPath|curl -fsSL|sha256sum' "$manifest"
}

load_release_lookup() {
  local dir=$1
  awk '
    /^function get_latest_github_release \{/ { copying = 1 }
    copying { print }
    copying && /^}$/ { exit }
  ' "$SCRIPT_DIR/../install.sh" > "$dir/release-lookup.sh"
  # shellcheck source=/dev/null
  source "$dir/release-lookup.sh"
}

make_release_lookup_sandbox() {
  local dir=$1 mode=$2
  mkdir -p "$dir"
  : > "$dir/calls"
  cat > "$dir/curl" << 'EOF'
#!/usr/bin/env bash
url="${@: -1}"
printf '%s\n' "$url" >> "$FAKE_RELEASE_CALLS"
if [ "$FAKE_RELEASE_MODE" = failure ]; then
  exit 22
fi
case "$url" in
  */releases\?page=*) page=${url##*page=} ;;
  */releases) page=1 ;;
  *) exit 64 ;;
esac
tag() {
  printf 'href="/pingcap/tidb-operator/releases/tag/%s"\n' "$1"
}
case "$FAKE_RELEASE_MODE:$page" in
  paginate:1)
    tag v2.2.0-alpha.14
    tag v1.6.6
    ;;
  paginate:2)
    tag v2.2.0-alpha.6
    ;;
  paginate:3)
    tag v2.0.1
    ;;
  first:1)
    tag v3.9.10
    tag v3.10.0
    tag v3.9.11
    ;;
  empty:1)
    tag v2.2.0-alpha.14
    ;;
  empty:2)
    ;;
  repeated:*)
    tag v2.2.0-alpha.14
    ;;
  reordered:1)
    tag v2.2.0-alpha.14
    tag v2.2.0-alpha.13
    ;;
  reordered:2)
    tag v2.2.0-alpha.13
    tag v2.2.0-alpha.14
    ;;
  nonconsecutive:1)
    tag v2.2.0-alpha.14
    ;;
  nonconsecutive:2)
    tag v2.2.0-alpha.13
    ;;
  nonconsecutive:3)
    tag v2.2.0-alpha.14
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$dir/curl"
}

production_release_lookup_paginates_to_stable_v2() {
  local dir="$TEST_TMP/release-paginate" out status
  make_release_lookup_sandbox "$dir" paginate
  out=$(
    export PATH="$dir:$PATH" INSTALL_DRYCC_MIRROR=""
    export FAKE_RELEASE_MODE=paginate FAKE_RELEASE_CALLS="$dir/calls"
    load_release_lookup "$dir"
    get_latest_github_release "pingcap/tidb-operator" "^v2\.[0-9]+\.[0-9]+$"
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  [ "$out" = v2.0.1 ] || return 1
  [ "$(wc -l < "$dir/calls")" -eq 3 ] || return 1
  local page
  for page in 1 2 3; do
    grep -Fxq "https://github.com/pingcap/tidb-operator/releases?page=$page" "$dir/calls" || return 1
  done
}

production_release_lookup_keeps_first_page_match() {
  local dir="$TEST_TMP/release-first" out status
  make_release_lookup_sandbox "$dir" first
  out=$(
    export PATH="$dir:$PATH" INSTALL_DRYCC_MIRROR=""
    export FAKE_RELEASE_MODE=first FAKE_RELEASE_CALLS="$dir/calls"
    load_release_lookup "$dir"
    get_latest_github_release "pingcap/tidb-operator" "^v[0-9]+\.[0-9]+\.[0-9]+$"
  )
  status=$?
  [ "$status" -eq 0 ] || return 1
  [ "$out" = v3.10.0 ] || return 1
  [ "$(wc -l < "$dir/calls")" -eq 1 ]
}

production_release_lookup_stops_without_a_match() {
  local mode dir out status expected
  for mode in empty repeated failure; do
    dir="$TEST_TMP/release-stop-$mode"
    make_release_lookup_sandbox "$dir" "$mode"
    out=$(
      export PATH="$dir:$PATH" INSTALL_DRYCC_MIRROR=""
      export FAKE_RELEASE_MODE="$mode" FAKE_RELEASE_CALLS="$dir/calls"
      load_release_lookup "$dir"
      get_latest_github_release "pingcap/tidb-operator" "^v2\.[0-9]+\.[0-9]+$"
    )
    status=$?
    [ "$status" -ne 0 ] || return 1
    [ -z "$out" ] || return 1
    expected=2
    if [ "$mode" = failure ]; then
      expected=1
    fi
    [ "$(wc -l < "$dir/calls")" -eq "$expected" ] || return 1
  done
}

production_release_lookup_stops_on_reordered_tags() {
  local dir="$TEST_TMP/release-stop-reordered" out status
  make_release_lookup_sandbox "$dir" reordered
  out=$(
    export PATH="$dir:$PATH" INSTALL_DRYCC_MIRROR=""
    export FAKE_RELEASE_MODE=reordered FAKE_RELEASE_CALLS="$dir/calls"
    load_release_lookup "$dir"
    get_latest_github_release "pingcap/tidb-operator" "^v2\.[0-9]+\.[0-9]+$"
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  [ -z "$out" ] || return 1
  [ "$(wc -l < "$dir/calls")" -eq 2 ]
}

production_release_lookup_stops_on_nonconsecutive_repeat() {
  local dir="$TEST_TMP/release-stop-nonconsecutive" out status
  make_release_lookup_sandbox "$dir" nonconsecutive
  out=$(
    export PATH="$dir:$PATH" INSTALL_DRYCC_MIRROR=""
    export FAKE_RELEASE_MODE=nonconsecutive FAKE_RELEASE_CALLS="$dir/calls"
    load_release_lookup "$dir"
    get_latest_github_release "pingcap/tidb-operator" "^v2\.[0-9]+\.[0-9]+$"
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  [ -z "$out" ] || return 1
  [ "$(wc -l < "$dir/calls")" -eq 3 ]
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
production_installer_supports_external_certificate() {
  grep -q 'CERTIFICATE_ISSUER must be acme, selfSigned, or external' \
    "$SCRIPT_DIR/../install.sh" || return 1
  grep -q 'certificateIssuer: ${CERTIFICATE_ISSUER}' \
    "$SCRIPT_DIR/../install.sh" || return 1
  grep -q 'Secret/drycc-tls' "$SCRIPT_DIR/../install.sh" || return 1
  grep -q 'create secret tls drycc-tls' \
    "$SCRIPT_DIR/../install.sh"
}

check "the installer validates the issuer and preflights the external Secret" \
  production_installer_supports_external_certificate
check "production installer avoids app Service collisions and quota failures" \
  production_installer_names_envoy_and_limits_shutdown_manager
check "registry mirrors prefer Drycc and include GHCR" \
  production_registry_mirrors_prefer_drycc_and_cover_ghcr
check "production Gateway uses the Drycc chart mirror" \
  production_gateway_uses_drycc_chart_mirror
check "imagebuilder uses the Drycc build mirror" \
  production_imagebuilder_uses_drycc_build_mirror
check "JuiceFS bucket Job uses rclone" \
  production_bucket_job_uses_rclone
check "release lookup paginates to a stable v2" \
  production_release_lookup_paginates_to_stable_v2
check "release lookup keeps first-page matching and version sorting" \
  production_release_lookup_keeps_first_page_match
check "release lookup stops on empty, repeated, and failed pages" \
  production_release_lookup_stops_without_a_match
check "release lookup stops when page tags are reordered" \
  production_release_lookup_stops_on_reordered_tags
check "release lookup stops on a nonconsecutive repeated page" \
  production_release_lookup_stops_on_nonconsecutive_repeat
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
    image: registry.drycc.dev/drycc/controller:canary
---
      image: "registry.drycc.dev/drycc/builder:canary"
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
  grep -qx '  certificateIssuer: selfSigned' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  certificateIssuer: selfSigned' "$SCRIPT_DIR/values-extended.yaml" || return 1
  grep -qx '  appStorageClass: s3-rwx' "$SCRIPT_DIR/values-extended.yaml" || return 1
  grep -qx '  filerImage: registry.drycc.dev/drycc/filer:canary' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  adminPassword: ""' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  adminPassword: ""' "$SCRIPT_DIR/values-extended.yaml" || return 1
  grep -qx '  password: ""' "$SCRIPT_DIR/values-core.yaml" || return 1
  grep -qx '  password: ""' "$SCRIPT_DIR/values-extended.yaml" || return 1
  sed -n '/^valkey:$/,/^$/p' "$SCRIPT_DIR/values-core.yaml" | grep -qx '  replicas: 3' || return 1
  sed -n '/^valkey:$/,/^$/p' "$SCRIPT_DIR/values-extended.yaml" | grep -qx '  replicas: 3' || return 1
  local profile
  for profile in core extended; do
    sed -n '/^quickwit:$/,/^$/p' "$SCRIPT_DIR/values-$profile.yaml" | grep -qx '  imagePullPolicy: IfNotPresent' || return 1
    [ "$(sed -n '/^quickwit:$/,/^$/p' "$SCRIPT_DIR/values-$profile.yaml" | grep -c '    enabled: false')" -eq 2 ] || return 1
  done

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
  for name in builder imagebuilder controller gateway quickwit valkey storage database registry passport; do
    printf '%s\n' "$out" | grep -qx -- "- name: $name" || return 1
  done
  for name in fluentbit grafana victoriametrics; do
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
    image: registry.drycc.dev/drycc/builder:canary
  - name: b
    image: "registry.drycc.dev/drycc/controller:canary"
---
      image: registry.drycc.dev/drycc/builder:canary
EOF
  local out
  out=$(umbrella_image_list "$file") || return 1
  [ "$out" = "$(printf '%s\n' \
    registry.drycc.dev/drycc/builder:canary \
    registry.drycc.dev/drycc/controller:canary)" ]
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
  # Three-replica kind wiring retains the chart-generated password and proxy.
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
  grep -q 'repository: oci://registry.drycc.dev/drycc/charts-testing' "$chart" || return 1
  if grep -q '{{repository}}' "$chart"; then
    return 1
  fi
  local name
  for name in fluentbit grafana victoriametrics; do
    if grep -qx -- "- name: $name" "$chart"; then
      return 1
    fi
    if ls "$tmp/umbrella/charts/$name"-*.tgz > /dev/null 2>&1; then
      return 1
    fi
  done
  grep -qx -- '- name: quickwit' "$chart" || return 1
  ls "$tmp/umbrella/charts/quickwit"-*.tgz > /dev/null 2>&1 || return 1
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
rewrite = "rewrite name exact drycc-passport.example.test drycc-envoy.drycc.svc.cluster.local"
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
  grep -q '^kind load image-archive .*registry.drycc.dev_drycc_controller_canary.* --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*registry.drycc.dev_drycc_builder_canary.* --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*registry.drycc.dev_drycc_filer_canary.* --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -q '^kind load image-archive .*registry.drycc.dev_drycc_imagebuilder_canary.* --name drycc-platform-e2e-test$' "$dir/kind.log" || return 1
  grep -qx 'registry.drycc.dev/drycc/filer:canary' "$tmp/images.txt" || return 1
  grep -qx 'registry.drycc.dev/drycc/imagebuilder:canary' "$tmp/images.txt" || return 1
  # The resolution and release records are kept for the report.
  [ -f "$tmp/dependency-list.txt" ] || return 1
  [ -f "$tmp/helm-list.txt" ]
}

install_umbrella_honors_controller_image_override() {
  local dir="$TEST_TMP/umbrella-controller-image-sandbox"
  local tmp="$TEST_TMP/umbrella-controller-image-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp/umbrella"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    export PROFILE=core
    export E2E_PASSPORT_ADMIN_PASSWORD='e2e-runtime-Passw0rd'
    export CONTROLLER_IMAGE=registry.example.test/custom/controller:git-de56560b
    CLUSTER=drycc-platform-e2e-test
    install_umbrella
  ) > /dev/null 2>&1 || return 1
  local override="$tmp/controller-image-values.yaml"
  [ -f "$override" ] || return 1
  grep -qx '  imageRegistry: registry.example.test' "$override" || return 1
  grep -qx '  imageOrg: custom' "$override" || return 1
  grep -qx '  imageTag: git-de56560b' "$override" || return 1
  grep -q "^helm template drycc $tmp/umbrella -n drycc --values $tmp/values.yaml --values $override$" "$dir/helm.log" || return 1
  grep -q "^helm upgrade --install drycc $tmp/umbrella -n drycc --create-namespace --values $tmp/values.yaml --values $override --wait --timeout 30m$" "$dir/helm.log" || return 1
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

install_cert_manager_preloads_full_chart() {
  local dir="$TEST_TMP/cert-manager-sandbox"
  local tmp="$TEST_TMP/cert-manager-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp"
  cat > "$dir/helm" << EOF
#!/usr/bin/env bash
printf 'helm %s\n' "\$*" >> "$dir/helm.log"
if [ "\$1" = template ]; then
  cat <<'YAML'
      image: quay.io/jetstack/cert-manager-controller:v1.22.0
      image: quay.io/jetstack/cert-manager-webhook:v1.22.0
      image: quay.io/jetstack/cert-manager-cainjector:v1.22.0
      image: quay.io/jetstack/cert-manager-startupapicheck:v1.22.0
YAML
fi
EOF
  chmod +x "$dir/helm"
  (
    export PATH="$dir"
    export E2E_TMP="$tmp"
    CLUSTER=drycc-platform-e2e-test
    install_cert_manager
  ) > /dev/null 2>&1 || return 1
  local chart=oci://quay.io/jetstack/charts/cert-manager
  grep -q "^helm template cert-manager $chart --version v1.22.0 --namespace cert-manager --set clusterResourceNamespace=drycc --set config.gatewayAPI.enabled=true --set crds.enabled=true$" "$dir/helm.log" || return 1
  grep -q "^helm upgrade --install cert-manager $chart --version v1.22.0 --namespace cert-manager --create-namespace --set clusterResourceNamespace=drycc --set config.gatewayAPI.enabled=true --set crds.enabled=true --wait$" "$dir/helm.log" || return 1
  local image
  for image in cert-manager-controller cert-manager-webhook cert-manager-cainjector cert-manager-startupapicheck; do
    grep -qx "quay.io/jetstack/$image:v1.22.0" "$tmp/cert-manager-images.txt" || return 1
    grep -q "^kind load image-archive .*quay.io_jetstack_${image}_v1.22.0.tar --name drycc-platform-e2e-test$" "$dir/kind.log" || return 1
  done
}

check "install_umbrella preloads the rendered images then installs" \
  install_umbrella_preloads_then_installs
check "install_umbrella forwards an optional local Controller image" \
  install_umbrella_honors_controller_image_override
check "install_umbrella skips the preload with E2E_PRELOAD=0" \
  install_umbrella_skips_preload_when_disabled
check "install_cert_manager preloads and installs the full core chart" \
  install_cert_manager_preloads_full_chart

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

platform_jobs_accept_reaped_controller_hook_after_upgrade() {
  local dir="$TEST_TMP/status-platform-reaped-controller"
  make_status_platform_sandbox "$dir"
  # The Controller chart's post-upgrade hook has hook-succeeded deletion, so a
  # successful Helm upgrade leaves no Controller Job behind. Install remains
  # strict: the default predicate must still reject the absent initial Job.
  python3 - "$dir/jobs.json" << 'PY'
import json
import sys

path = sys.argv[1]
data = json.load(open(path))
data["items"] = [item for item in data["items"]
                 if item["metadata"]["name"] != "drycc-controller-job-upgrade"]
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if platform_jobs_complete; then exit 1; fi
    platform_jobs_complete --allow-missing-controller-job || exit 1
    wait_for() { shift; "$@"; }
    PLATFORM_READY_TIMEOUT=5 wait_platform_ready \
      --allow-missing-controller-job > /dev/null 2>&1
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
check "upgrade readiness accepts the reaped Controller hook Job" \
  platform_jobs_accept_reaped_controller_hook_after_upgrade
check "platform assertions reject each broken condition" \
  platform_assertions_reject_broken_platform

# registry_requires_auth uses a port-forward the test cannot open; the forward
# is stubbed and curl answers with a fixed status. The direct Registry endpoint
# requires HTTPS; the kind-only probe skips the generated certificate's verification.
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
    start_port_forward() { printf 'forward %s\n' "$*" >> "$dir/forward.log"; }
    stop_port_forward() { :; }
    registry_requires_auth || exit 1
    export FAKE_HTTP_CODE=200
    if registry_requires_auth; then exit 1; fi
    exit 0
  ) || return 1
  # Local 5000 is a common host development port; the probe must use the
  # harness's non-conflicting registry probe port instead.
  grep -qx 'forward drycc deployment/drycc-registry 5002 5000' "$dir/forward.log" || return 1
  grep -qx 'curl -k -s -o /dev/null -w %{http_code} --max-time 5 https://127.0.0.1:5002/v2/' "$dir/curl.log"
}

check "registry_requires_auth accepts only an unauthenticated 401" \
  registry_requires_auth_accepts_only_401

# ------------------------------------------------------- orchestrator registry

orchestrator_list_core() {
  local out
  out=$(E2E_TMP="$TEST_TMP/list-core" PROFILE=core \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2> /dev/null) || return 1
  [ "$out" = "$(printf '%s\n' install seed-cli create-config git-push-build ps-route redeploy logs scale-destroy-rwx)" ]
}

orchestrator_list_extended() {
  local out
  out=$(E2E_TMP="$TEST_TMP/list-extended" PROFILE=extended \
    bash "$SCRIPT_DIR/platform-e2e.sh" --list 2> /dev/null) || return 1
  [ "$out" = "$(printf '%s\n' install seed-cli create-config git-push-build ps-route redeploy logs scale-destroy-rwx full-umbrella fluentbit-logs upgrade tls failure addons)" ]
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
  ln -sf "$SCRIPT_DIR/addons-e2e.sh" "$dir/addons-e2e.sh"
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
    install_cert_manager() { record install_cert_manager; }
    add_passport_dns() { record add_passport_dns; }
    generate_umbrella() { record "generate_umbrella ${E2E_UMBRELLA_DEPENDENCY_PROFILE:-$PROFILE}"; }
    install_umbrella() { record install_umbrella; }
    wait_platform_ready() { record wait_platform_ready; }
    install_rwx_storage() { record install_rwx_storage; }
    wait_for() { shift; "$@"; }
    gatewayclass_accepted() { record gatewayclass_accepted; }
    platform_gateway_programmed() { record platform_gateway_programmed; }
    certificate_ready() { record certificate_ready; }
    tls_secret_present() { record tls_secret_present; }
    gateway_https_listener_programmed() { record gateway_https_listener_programmed; }
    assert_platform_https_endpoints() { record assert_platform_https_endpoints; }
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
    install_cert_manager \
    add_passport_dns \
    'generate_umbrella core' \
    install_umbrella \
    wait_platform_ready \
    install_rwx_storage \
    gatewayclass_accepted \
    platform_gateway_programmed \
    certificate_ready \
    tls_secret_present \
    gateway_https_listener_programmed \
    assert_platform_https_endpoints \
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

# ------------------------------------------------------------- CLI acquisition

acquire_cli_prefers_cli_bin_and_records_hash() {
  local root="$TEST_TMP/cli-bin-root"
  local tmp="$TEST_TMP/cli-bin-tmp"
  local source="$TEST_TMP/cli-bin-source"
  mkdir -p "$root" "$tmp"
  printf 'fake-cli-from-CLI_BIN\n' > "$source"
  chmod +x "$source"
  (
    export E2E_REPO_ROOT="$root" E2E_TMP="$tmp" CLI_BIN="$source"
    acquire_cli > "$tmp/acquire.log"
  ) || return 1
  [ -x "$tmp/bin/drycc" ] || return 1
  [ "$(cat "$tmp/bin/drycc")" = "fake-cli-from-CLI_BIN" ] || return 1
  grep -qx "source=CLI_BIN:$source" "$tmp/cli-report.txt" || return 1
  local expected
  expected=$(sha256sum "$source" | awk '{print $1}')
  grep -qx "sha256=$expected" "$tmp/cli-report.txt"
}

acquire_cli_builds_sibling_checkout() {
  local parent="$TEST_TMP/cli-local"
  local root="$parent/workflow"
  local src="$parent/workflow-cli"
  local tmp="$TEST_TMP/cli-local-tmp"
  local fakebin="$TEST_TMP/cli-local-bin"
  mkdir -p "$root" "$src" "$tmp" "$fakebin"
  : > "$src/drycc.go"
  cat > "$fakebin/go" << 'EOF'
#!/usr/bin/env bash
printf 'cwd=%s\nCGO_ENABLED=%s\nargs=%s\n' "$PWD" "${CGO_ENABLED:-}" "$*" >> "$GO_LOG"
[ "$1" = "build" ] || exit 64
shift
output=
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then
    output=$2
    shift 2
  else
    shift
  fi
done
[ -n "$output" ] || exit 65
printf 'fake-cli-from-local-build\n' > "$output"
EOF
  chmod +x "$fakebin/go"
  (
    export PATH="$fakebin:$PATH" GO_LOG="$TEST_TMP/cli-local-go.log"
    export E2E_REPO_ROOT="$root" E2E_TMP="$tmp"
    unset CLI_BIN
    acquire_cli > "$tmp/acquire.log"
  ) || return 1
  [ "$(cat "$tmp/bin/drycc")" = "fake-cli-from-local-build" ] || return 1
  grep -qx "cwd=$src" "$TEST_TMP/cli-local-go.log" || return 1
  grep -qx 'CGO_ENABLED=0' "$TEST_TMP/cli-local-go.log" || return 1
  grep -qx "args=build -o $tmp/bin/drycc drycc.go" "$TEST_TMP/cli-local-go.log" || return 1
  grep -q '^source=local:' "$tmp/cli-report.txt" || return 1
  local expected
  expected=$(sha256sum "$tmp/bin/drycc" | awk '{print $1}')
  grep -qx "sha256=$expected" "$tmp/cli-report.txt"
}

acquire_cli_extracts_published_image() {
  local root="$TEST_TMP/cli-image-root"
  local tmp="$TEST_TMP/cli-image-tmp"
  local fakebin="$TEST_TMP/cli-image-bin"
  mkdir -p "$root" "$tmp" "$fakebin"
  cat > "$fakebin/podman" << 'EOF'
#!/usr/bin/env bash
printf 'podman %s\n' "$*" >> "$PODMAN_LOG"
case "$1" in
  create)
    [ "$2" = "registry.drycc.dev/drycc/workflow-cli:latest-linux-amd64" ] || exit 64
    printf 'e2e-cli-container\n'
    ;;
  cp)
    [ "$2" = "e2e-cli-container:/usr/local/bin/drycc" ] || exit 65
    printf 'fake-cli-from-published-image\n' > "$3"
    ;;
  rm) [ "$2" = "e2e-cli-container" ] || exit 66 ;;
  pull) ;;
  *) exit 67 ;;
esac
EOF
  chmod +x "$fakebin/podman"
  (
    export PATH="$fakebin:$PATH" PODMAN_LOG="$TEST_TMP/cli-image-podman.log"
    export E2E_REPO_ROOT="$root" E2E_TMP="$tmp"
    unset CLI_BIN
    acquire_cli > "$tmp/acquire.log"
  ) || return 1
  [ -x "$tmp/bin/drycc" ] || return 1
  [ "$(cat "$tmp/bin/drycc")" = "fake-cli-from-published-image" ] || return 1
  grep -qx 'podman create registry.drycc.dev/drycc/workflow-cli:latest-linux-amd64' "$TEST_TMP/cli-image-podman.log" || return 1
  grep -qx "podman cp e2e-cli-container:/usr/local/bin/drycc $tmp/bin/drycc" "$TEST_TMP/cli-image-podman.log" || return 1
  grep -qx 'podman rm e2e-cli-container' "$TEST_TMP/cli-image-podman.log" || return 1
  grep -qx 'source=image:registry.drycc.dev/drycc/workflow-cli:latest-linux-amd64' "$tmp/cli-report.txt" || return 1
  local expected
  expected=$(sha256sum "$tmp/bin/drycc" | awk '{print $1}')
  grep -qx "sha256=$expected" "$tmp/cli-report.txt"
}

check "acquire_cli prefers CLI_BIN and records its source and sha256" \
  acquire_cli_prefers_cli_bin_and_records_hash
check "acquire_cli builds a sibling checkout with CGO_ENABLED=0" \
  acquire_cli_builds_sibling_checkout
check "acquire_cli extracts and records the published CLI image" \
  acquire_cli_extracts_published_image

# ---------------------------------------------------------------- CLI wrapper

cli_wrapper_sets_headless_environment() {
  local tmp="$TEST_TMP/cli-wrapper-tmp"
  mkdir -p "$tmp/bin"
  cat > "$tmp/bin/drycc" << 'CLI_FAKE'
#!/usr/bin/env bash
[ "$DRYCC_TOKEN" = "unit-token" ] || exit 90
cat > "$E2E_TMP/cli-invocation" << EOF
args=$*
LANG=$LANG
LC_ALL=$LC_ALL
DRYCC_PROFILE=$DRYCC_PROFILE
DRYCC_ENDPOINT=$DRYCC_ENDPOINT
DRYCC_CA_CERT=${DRYCC_CA_CERT:-}
DRYCC_WORKSPACE=$DRYCC_WORKSPACE
EOF
CLI_FAKE
  chmod +x "$tmp/bin/drycc"
  (
    export E2E_TMP="$tmp" DRYCC_ENDPOINT=http://127.0.0.1:38080
    export DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    export DRYCC_CA_CERT="$tmp/platform-ca.crt"
    bash "$SCRIPT_DIR/cli.sh" whoami
  ) > /dev/null 2>&1 || return 1
  [ "$(cat "$tmp/cli-invocation")" = "$(printf '%s\n' \
    'args=whoami' \
    'LANG=C' \
    'LC_ALL=C' \
    "DRYCC_PROFILE=$tmp/client.json" \
    'DRYCC_ENDPOINT=http://127.0.0.1:38080' \
    "DRYCC_CA_CERT=$tmp/platform-ca.crt" \
    'DRYCC_WORKSPACE=e2e01')" ]
}

cli_wrapper_rejects_missing_binary_or_auth_env() {
  local tmp="$TEST_TMP/cli-wrapper-missing"
  local out status
  mkdir -p "$tmp/bin"
  out=$(
    export E2E_TMP="$tmp" DRYCC_ENDPOINT=http://127.0.0.1:38080
    export DRYCC_TOKEN=unit-token
    bash "$SCRIPT_DIR/cli.sh" whoami 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'CLI binary' || return 1

  printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/drycc"
  chmod +x "$tmp/bin/drycc"
  out=$(
    export E2E_TMP="$tmp" DRYCC_TOKEN=unit-token
    unset DRYCC_ENDPOINT
    bash "$SCRIPT_DIR/cli.sh" whoami 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'DRYCC_ENDPOINT' || return 1

  out=$(
    export E2E_TMP="$tmp" DRYCC_ENDPOINT=http://127.0.0.1:38080
    unset DRYCC_TOKEN
    bash "$SCRIPT_DIR/cli.sh" whoami 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'DRYCC_TOKEN'
}

check "cli.sh exports locale, profile, endpoint, token, and workspace" \
  cli_wrapper_sets_headless_environment
check "cli.sh fails clearly without its binary or endpoint/token" \
  cli_wrapper_rejects_missing_binary_or_auth_env

# ------------------------------------------------- CLI platform endpoint

# make_platform_endpoint_sandbox <dir>: fake kubectl/curl for the CLI endpoint
# helpers. kubectl serves the platform certificate Secret; curl answers the
# Controller API status the assertions accept unless FAKE_API_STATUS overrides.
make_platform_endpoint_sandbox() {
  local dir=$1
  mkdir -p "$dir/bin"
  cat > "$dir/bin/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n drycc get secret drycc-tls -o jsonpath={.data.tls\.crt}')
    printf '%s' "\${FAKE_TLS_CRT-dGVzdC1jcnQ=}" ;;
  *) exit 64 ;;
esac
EOF
  cat > "$dir/bin/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$dir/curl.log"
printf '%s' "\${FAKE_API_STATUS:-401}"
EOF
  chmod +x "$dir/bin/kubectl" "$dir/bin/curl"
}

platform_hostname_is_added_once_and_removed_again() {
  local dir="$TEST_TMP/platform-hosts"
  mkdir -p "$dir"
  printf '127.0.0.1 localhost\n' > "$dir/hosts"
  (
    export PATH="$dir/bin:$PATH" PLATFORM_HOSTS_FILE="$dir/hosts"
    export PLATFORM_HOSTNAME_ADDED=
    log() { :; }
    ensure_platform_hostname drycc.example.test || exit 1
    ensure_platform_hostname drycc.example.test || exit 1
    [ -n "$PLATFORM_HOSTNAME_ADDED" ] || exit 1
    remove_platform_hostnames
    [ -z "$PLATFORM_HOSTNAME_ADDED" ]
  ) || return 1
  grep -qx '127.0.0.1 localhost' "$dir/hosts" || return 1
  ! grep -q 'drycc.example.test' "$dir/hosts"
}

platform_hostname_reuses_an_existing_mapping() {
  local dir="$TEST_TMP/platform-hosts-existing"
  mkdir -p "$dir"
  printf '127.0.0.1 localhost drycc.example.test\n' > "$dir/hosts"
  cp "$dir/hosts" "$dir/before"
  (
    export PATH="$dir/bin:$PATH" PLATFORM_HOSTS_FILE="$dir/hosts"
    export PLATFORM_HOSTNAME_ADDED=
    log() { :; }
    ensure_platform_hostname drycc.example.test || exit 1
    [ -z "$PLATFORM_HOSTNAME_ADDED" ] || exit 1
    remove_platform_hostnames
    [ -z "$PLATFORM_HOSTNAME_ADDED" ]
  ) || return 1
  cmp -s "$dir/hosts" "$dir/before"
}

platform_cli_endpoint_wires_forward_hostname_and_ca() {
  local dir="$TEST_TMP/platform-endpoint"
  local hosts="$dir/hosts"
  make_platform_endpoint_sandbox "$dir"
  mkdir -p "$dir/e2e"
  printf '127.0.0.1 localhost\n' > "$hosts"
  (
    export PATH="$dir/bin:$PATH" E2E_TMP="$dir/e2e"
    export PLATFORM_HOSTS_FILE="$hosts" PLATFORM_HOSTNAME_ADDED=
    export DRYCC_CA_CERT=
    export DRYCC_ENDPOINT=
    log() { :; }
    start_tcp_port_forward() { printf 'forward %s\n' "$*" >> "$dir/calls"; }
    platform_cli_endpoint || exit 1
    [ "$DRYCC_ENDPOINT" = "https://drycc.example.test:18443" ] || exit 1
    [ "$DRYCC_CA_CERT" = "$dir/e2e/platform-ca.crt" ] || exit 1
  ) || return 1
  grep -qx 'forward drycc service/drycc-envoy 18443 443' "$dir/calls" || return 1
  grep -qx '127.0.0.1 drycc.example.test # drycc-platform-e2e' "$hosts" || return 1
  grep -qx 'test-crt' "$dir/e2e/platform-ca.crt" || return 1
  grep -q -- '--cacert .*platform-ca.crt https://drycc.example.test:18443/v2/' "$dir/curl.log"
}

platform_cli_endpoint_requires_the_api_and_the_ca() {
  local dir="$TEST_TMP/platform-endpoint-failures"
  make_platform_endpoint_sandbox "$dir"
  mkdir -p "$dir/e2e"
  printf '127.0.0.1 localhost\n' > "$dir/hosts"
  local out status
  out=$(
    export PATH="$dir/bin:$PATH" E2E_TMP="$dir/e2e"
    export PLATFORM_HOSTS_FILE="$dir/hosts" PLATFORM_HOSTNAME_ADDED=
    export DRYCC_CA_CERT=
    export DRYCC_ENDPOINT=
    log() { :; }
    fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
    wait_for() { shift; "$@"; }
    start_tcp_port_forward() { :; }
    FAKE_API_STATUS=404 platform_cli_endpoint 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'did not answer the Controller API' || return 1

  out=$(
    export PATH="$dir/bin:$PATH" E2E_TMP="$dir/e2e"
    export PLATFORM_HOSTS_FILE="$dir/hosts" PLATFORM_HOSTNAME_ADDED=
    export DRYCC_CA_CERT=
    export DRYCC_ENDPOINT=
    log() { :; }
    fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
    start_tcp_port_forward() { :; }
    FAKE_TLS_CRT='' trust_platform_ca 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'no tls.crt' 
}

platform_hostname_write_failure_is_actionable() {
  local dir="$TEST_TMP/platform-hosts-blocked"
  mkdir -p "$dir"
  local out status
  out=$(
    export PLATFORM_HOSTS_FILE="$dir/missing/hosts" PLATFORM_HOSTNAME_ADDED=
    log() { :; }
    fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
    ensure_platform_hostname drycc.example.test 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'could not map drycc.example.test'
}

check "ensure_platform_hostname maps once and cleanup removes only its line" \
  platform_hostname_is_added_once_and_removed_again
check "ensure_platform_hostname fails with guidance when the hosts file is unwritable" \
  platform_hostname_write_failure_is_actionable
check "ensure_platform_hostname keeps an existing mapping untouched" \
  platform_hostname_reuses_an_existing_mapping
check "platform_cli_endpoint forwards the TLS data plane and trusts the platform CA" \
  platform_cli_endpoint_wires_forward_hostname_and_ca
check "platform_cli_endpoint fails without an API answer or a platform CA" \
  platform_cli_endpoint_requires_the_api_and_the_ca

# ------------------------------------------------------- CLI token/workspace

seed_admin_token_exports_token_without_printing_it() {
  local dir="$TEST_TMP/seed-token-bin"
  local tmp="$TEST_TMP/seed-token-tmp"
  local token=unit-secret-token
  mkdir -p "$dir" "$tmp"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n drycc exec deployment/drycc-controller-api -- env LD_LIBRARY_PATH=/opt/drycc/python/lib /workspace/.venv/bin/python /workspace/manage.py shell -c '*)
    printf '%s\n' '$token'
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$dir/kubectl"
  local out status
  out=$(
    export PATH="$dir:$PATH" E2E_TMP="$tmp"
    seed_admin_token || exit 1
    [ "$DRYCC_TOKEN" = "$token" ] || exit 1
    bash -c '[ "$DRYCC_TOKEN" = "unit-secret-token" ]' || exit 1
  ) 2>&1
  status=$?
  [ "$status" -eq 0 ] || return 1
  case "$out" in
    *"$token"*) return 1 ;;
  esac
  grep -q 'from django.contrib.auth import get_user_model' "$dir/kubectl.log" || return 1
  grep -q 'from api.models.base import Token' "$dir/kubectl.log" || return 1
  grep -q 'username="e2e"' "$dir/kubectl.log" || return 1
  grep -q 'print(token.key)' "$dir/kubectl.log" || return 1
  ! grep -q "$token" "$dir/kubectl.log"
}

create_workspace_creates_once_and_exports_selection() {
  local root="$TEST_TMP/workspace-root"
  local tmp="$TEST_TMP/workspace-tmp"
  mkdir -p "$root/_tests" "$tmp"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'workspaces info e2e01') [ -f "$WORKSPACE_STATE" ] ;;
  'workspaces create e2e01 --email e2e@example.test')
    : > "$WORKSPACE_STATE"
    printf 'done, created e2e01\n'
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh"
  (
    export E2E_REPO_ROOT="$root" E2E_TMP="$tmp"
    export CALL_LOG="$tmp/calls" WORKSPACE_STATE="$tmp/exists"
    platform_cli_endpoint() { :; }
    create_workspace e2e01 || exit 1
    [ "$DRYCC_WORKSPACE" = e2e01 ] || exit 1
    create_workspace e2e01 || exit 1
    [ "$DRYCC_WORKSPACE" = e2e01 ] || exit 1
  ) > /dev/null 2>&1 || return 1
  [ "$(grep -c '^cli workspaces info e2e01$' "$tmp/calls")" -eq 2 ] || return 1
  [ "$(grep -c '^cli workspaces create e2e01 --email e2e@example.test$' "$tmp/calls")" -eq 1 ]
}

create_workspace_reconnects_endpoint_before_creating() {
  local root="$TEST_TMP/workspace-reconnect-root"
  local tmp="$TEST_TMP/workspace-reconnect-tmp"
  mkdir -p "$root/_tests" "$tmp"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'workspaces info e2e01') [ -f "$WORKSPACE_STATE" ] ;;
  'workspaces create e2e01 --email e2e@example.test')
    : > "$WORKSPACE_STATE"
    printf 'done, created e2e01\n'
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh"
  (
    export E2E_REPO_ROOT="$root" E2E_TMP="$tmp"
    export CALL_LOG="$tmp/calls" WORKSPACE_STATE="$tmp/exists"
    export ENDPOINT_CALLS=0
    platform_cli_endpoint() { ENDPOINT_CALLS=$((ENDPOINT_CALLS + 1)); }
    create_workspace e2e01 || exit 1
    [ "$ENDPOINT_CALLS" -ge 1 ] || exit 1
  ) > /dev/null 2>&1 || return 1
}

check "seed_admin_token exports but never logs the Controller token" \
  seed_admin_token_exports_token_without_printing_it
check "create_workspace reconnects the endpoint before creating" \
  create_workspace_reconnects_endpoint_before_creating
check "create_workspace creates an absent workspace once and exports it" \
  create_workspace_creates_once_and_exports_selection

# ------------------------------------------------------------- app PVC status

pvc_csi_rwx_bound_requires_all_properties() {
  local dir="$TEST_TMP/app-pvc-bin"
  mkdir -p "$dir"
  cat > "$dir/pvc.json" << 'EOF'
{"metadata":{"name":"data","namespace":"e2eapp"},
 "spec":{"accessModes":["ReadWriteMany"],"storageClassName":"s3-rwx",
         "resources":{"requests":{"storage":"1G"}},"volumeName":"pvc-unit"},
 "status":{"phase":"Bound"}}
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
[ "\$*" = '-n e2eapp get pvc data -o json' ] || exit 64
cat "$dir/pvc.json"
EOF
  chmod +x "$dir/kubectl"
  (
    export PATH="$dir:$PATH"
    pvc_csi_rwx_bound e2eapp data || exit 1
  ) || return 1

  local property
  for property in phase access class; do
    python3 - "$dir/pvc.json" "$property" << 'PY'
import json
import sys

path, prop = sys.argv[1], sys.argv[2]
data = {
    "metadata": {"name": "data", "namespace": "e2eapp"},
    "spec": {"accessModes": ["ReadWriteMany"], "storageClassName": "s3-rwx",
             "resources": {"requests": {"storage": "1G"}}, "volumeName": "pvc-unit"},
    "status": {"phase": "Bound"},
}
if prop == "phase":
    data["status"]["phase"] = "Pending"
elif prop == "access":
    data["spec"]["accessModes"] = ["ReadWriteOnce"]
else:
    data["spec"]["storageClassName"] = "standard"
json.dump(data, open(path, "w"))
PY
    (
      export PATH="$dir:$PATH"
      if pvc_csi_rwx_bound e2eapp data; then exit 1; fi
      exit 0
    ) || return 1
  done
}

check "pvc_csi_rwx_bound requires Bound, ReadWriteMany, and s3-rwx" \
  pvc_csi_rwx_bound_requires_all_properties

# ---------------------------------------------------------- CLI scenario flow

make_cli_scenario_sandbox() {
  local root=$1
  mkdir -p "$root/_tests" "$root/e2e/bin"
  sed '$d' "$SCRIPT_DIR/platform-e2e.sh" > "$root/_tests/platform-e2e.sh"
  cp "$LIB" "$root/_tests/e2e_lib.sh"
  cp "$SCRIPT_DIR/addons-e2e.sh" "$root/_tests/addons-e2e.sh"
}

scenario_seed_cli_acquires_seeds_and_selects_workspace() {
  local root="$TEST_TMP/scenario-seed"
  make_cli_scenario_sandbox "$root"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
if [ "${E2E_TMP:-missing}" != "$EXPECTED_E2E_TMP" ]; then
  printf 'E2E_TMP was not exported to the CLI wrapper\n' >&2
  exit 90
fi
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  whoami) printf 'You are e2e at https://drycc.example.test:18443\n' ;;
  'workspaces info e2e01') [ -f "$WORKSPACE_STATE" ] ;;
  'workspaces create e2e01 --email e2e@example.test')
    : > "$WORKSPACE_STATE"
    printf 'done, created e2e01\n'
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh"
  (
    export PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=seed-cli CLUSTER=drycc-platform-e2e-test
    export KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" WORKSPACE_STATE="$root/workspace-exists"
    unset E2E_TMP
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    EXPECTED_E2E_TMP="$E2E_TMP"
    export EXPECTED_E2E_TMP
    trap 'rm -rf "$E2E_TMP"' EXIT
    log() { :; }
    record() { printf '%s\n' "$1" >> "$CALL_LOG"; }
    acquire_cli() { record acquire_cli; }
    platform_cli_endpoint() {
      record platform_cli_endpoint
      DRYCC_ENDPOINT=https://drycc.example.test:18443
      export DRYCC_ENDPOINT
    }
    seed_admin_token() {
      record seed_admin_token
      DRYCC_TOKEN=unit-token
      export DRYCC_TOKEN
    }
    scenario_seed_cli
    [ "$DRYCC_ENDPOINT" = https://drycc.example.test:18443 ] || exit 1
    [ "$DRYCC_TOKEN" = unit-token ] || exit 1
    [ "$DRYCC_WORKSPACE" = e2e01 ] || exit 1
    [ "$DRYCC_PROFILE" = "$E2E_TMP/client.json" ] || exit 1
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    acquire_cli \
    platform_cli_endpoint \
    seed_admin_token \
    'cli whoami' \
    platform_cli_endpoint \
    'cli workspaces info e2e01' \
    'cli workspaces create e2e01 --email e2e@example.test')" ]
}

scenario_create_config_drives_cli_and_is_reusable() {
  local root="$TEST_TMP/scenario-create"
  make_cli_scenario_sandbox "$root"
  cat > "$root/pvc.json" << 'EOF'
{"metadata":{"name":"data","namespace":"e2eapp"},
 "spec":{"accessModes":["ReadWriteMany"],"storageClassName":"s3-rwx",
         "resources":{"requests":{"storage":"1G"}},"volumeName":"pvc-unit"},
 "status":{"phase":"Bound"}}
EOF
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CLI_LOG"
case "$*" in
  'create e2eapp --no-remote') : > "$SANDBOX/namespace" ;;
  'config set E2E_PROBE=platform -a e2eapp') ;;
  'config -a e2eapp') printf '%s\n' '---' '# Group: global' 'E2E_PROBE=platform' ;;
  'volumes add data 1G -a e2eapp') : > "$SANDBOX/pvc" ;;
  'volumes info data -a e2eapp') printf '%s\n' 'Name:          data    ' 'Type:          csi     ' 'Path:' ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/kubectl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  'get namespace e2eapp') [ -f "$SANDBOX/namespace" ] ;;
  '-n e2eapp get pvc data') [ -f "$SANDBOX/pvc" ] ;;
  '-n e2eapp get pvc data -o json')
    [ -f "$SANDBOX/pvc" ] || exit 1
    cat "$SANDBOX/pvc.json"
    ;;
  *) exit 65 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh" "$root/kubectl"
  (
    export PATH="$root:$PATH"
    export E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=1 E2E_KEEP=0
    export E2E_ONLY=create-config CLUSTER=drycc-platform-e2e-test
    export KUBECONFIG="$root/kubeconfig"
    export SANDBOX="$root" CLI_LOG="$root/cli-calls"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token
    export DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    scenario_create_config
    scenario_create_config
  ) || return 1
  [ "$(grep -c '^create e2eapp --no-remote$' "$root/cli-calls")" -eq 1 ] || return 1
  [ "$(grep -c '^config set E2E_PROBE=platform -a e2eapp$' "$root/cli-calls")" -eq 2 ] || return 1
  [ "$(grep -c '^config -a e2eapp$' "$root/cli-calls")" -eq 2 ] || return 1
  [ "$(grep -c '^volumes add data 1G -a e2eapp$' "$root/cli-calls")" -eq 1 ] || return 1
  ! grep -q '^volumes mount ' "$root/cli-calls" || return 1
  [ "$(grep -c '^volumes info data -a e2eapp$' "$root/cli-calls")" -eq 2 ] || return 1
  ! grep -q 'destroy' "$root/cli-calls" || return 1
  grep -qx 'E2E_PROBE=platform' "$root/e2e/create-config-config.txt" || return 1
  grep -q '^Name:[[:space:]]*data[[:space:]]*$' "$root/e2e/create-config-volume.txt" || return 1
  grep -q '^Type:[[:space:]]*csi[[:space:]]*$' "$root/e2e/create-config-volume.txt" || return 1
  python3 - "$root/e2e/create-config-pvc.json" << 'PY'
import json
import sys

pvc = json.load(open(sys.argv[1]))
assert pvc["status"]["phase"] == "Bound"
assert "ReadWriteMany" in pvc["spec"]["accessModes"]
assert pvc["spec"]["storageClassName"] == "s3-rwx"
PY
}

check "scenario_seed_cli acquires the CLI, seeds auth, and selects e2e01" \
  scenario_seed_cli_acquires_seeds_and_selects_workspace
check "scenario_create_config drives the CLI and supports reuse" \
  scenario_create_config_drives_cli_and_is_reusable

# ---------------------------------------------------------- git push and build

start_tcp_port_forward_uses_tcp_probe_without_curl() {
  local dir="$TEST_TMP/builder-forward"
  mkdir -p "$dir"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/calls"
EOF
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$dir/calls"
exit 99
EOF
  chmod +x "$dir/kubectl" "$dir/curl"
  (
    export PATH="$dir:$PATH" E2E_TMP="$dir/e2e"
    mkdir -p "$E2E_TMP"
    log() { :; }
    tcp_port_open() { [ "$1" = 32222 ] && [ -s "$dir/calls" ]; }
    start_tcp_port_forward drycc service/drycc-builder 32222 2222 || exit 1
    stop_port_forward
  ) || return 1
  grep -qx 'kubectl -n drycc port-forward service/drycc-builder 32222:2222' "$dir/calls" || return 1
  ! grep -q '^curl ' "$dir/calls"
}

push_base_image_uses_registry_credentials_without_logging_password() {
  local dir="$TEST_TMP/push-base"
  local tmp="$TEST_TMP/push-base-tmp"
  mkdir -p "$dir" "$tmp"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  '-n drycc get secret registry-secret -o jsonpath={.data.username}') printf 'dW5pdC11c2Vy' ;;
  '-n drycc get secret registry-secret -o jsonpath={.data.password}') printf 'dW5pdC1wYXNz' ;;
  *) exit 64 ;;
esac
EOF
  cat > "$dir/podman" << EOF
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$dir/calls"
if [ "\$1" = login ]; then cat > /dev/null; fi
EOF
  chmod +x "$dir/kubectl" "$dir/podman"
  local out status
  out=$(
    export PATH="$dir:$PATH" E2E_TMP="$tmp"
    start_port_forward() { printf 'start %s\n' "$*" >> "$dir/calls"; }
    stop_port_forward() { printf 'stop\n' >> "$dir/calls"; }
    log() { :; }
    push_base_image e2eapp
  ) 2>&1
  status=$?
  [ "$status" -eq 0 ] || return 1
  grep -qx 'start drycc deployment/drycc-registry 5001 5000' "$dir/calls" || return 1
  grep -qx 'podman pull docker.io/library/busybox:1.37' "$dir/calls" || return 1
  grep -qx 'podman tag docker.io/library/busybox:1.37 127.0.0.1:5001/e2eapp/e2eapp:base' "$dir/calls" || return 1
  grep -qx 'podman login --tls-verify=false --username unit-user --password-stdin 127.0.0.1:5001' "$dir/calls" || return 1
  grep -qx 'podman push --tls-verify=false 127.0.0.1:5001/e2eapp/e2eapp:base' "$dir/calls" || return 1
  [ "$(tail -n 1 "$dir/calls")" = stop ] || return 1
  case "$out" in *unit-pass*) return 1 ;; esac
  ! grep -q 'unit-pass' "$dir/calls"
}

configure_git_remote_registers_key_and_prepares_container_app() {
  local root="$TEST_TMP/git-remote-root"
  local tmp="$TEST_TMP/git-remote-tmp"
  local fakebin="$TEST_TMP/git-remote-bin"
  mkdir -p "$root/_tests" "$tmp" "$fakebin"
  cp -R "$SCRIPT_DIR/sample-app" "$root/_tests/sample-app"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
[ "$*" = "keys add e2e $E2E_TMP/id_ed25519.pub" ]
EOF
  cat > "$fakebin/ssh-keygen" << 'EOF'
#!/usr/bin/env bash
printf 'generated-key\n' >> "$CALL_LOG"
while [ "$#" -gt 0 ]; do
  if [ "$1" = -f ]; then key=$2; shift 2; else shift; fi
done
[ -n "$key" ] || exit 64
printf 'fake-private-key\n' > "$key"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE2E e2e\n' > "$key.pub"
EOF
  chmod +x "$root/_tests/cli.sh" "$fakebin/ssh-keygen"
  (
    export PATH="$fakebin:$PATH" E2E_REPO_ROOT="$root" E2E_TMP="$tmp"
    export E2E_CLI_APP=e2eapp CALL_LOG="$tmp/calls"
    log() { :; }
    configure_git_remote || exit 1
    [ "$(git -C "$tmp/app" remote get-url drycc)" = ssh://git@127.0.0.1:32222/e2eapp.git ] || exit 1
    [ "$(git -C "$tmp/app" rev-parse --abbrev-ref HEAD)" = master ] || exit 1
    git -C "$tmp/app" diff --exit-code HEAD -- Dockerfile index.html > /dev/null || exit 1
    cp "$tmp/app/Dockerfile" "$tmp/Dockerfile.e2eapp" || exit 1
    E2E_CLI_APP=e2ebad configure_git_remote || exit 1
    [ "$(git -C "$tmp/app" remote get-url drycc)" = ssh://git@127.0.0.1:32222/e2ebad.git ] || exit 1
  ) || return 1
  [ "$(grep -c '^generated-key$' "$tmp/calls")" -eq 1 ] || return 1
  [ "$(grep -c "^cli keys add e2e $tmp/id_ed25519.pub$" "$tmp/calls")" -eq 1 ] || return 1
  grep -qx 'FROM 127.0.0.1:5555/e2eapp/e2eapp:base' "$tmp/Dockerfile.e2eapp" || return 1
  grep -qx 'FROM 127.0.0.1:5555/e2ebad/e2ebad:base' "$tmp/app/Dockerfile" || return 1
  grep -q 'drycc platform e2e e2eapp' "$tmp/app/index.html"
}

imagebuild_job_helpers_match_sha_and_require_completion() {
  local dir="$TEST_TMP/imagebuild-job"
  mkdir -p "$dir"
  cat > "$dir/jobs.json" << 'EOF'
{"items":[
 {"metadata":{"name":"imagebuild-e2eapp-abc12345-deadbeef","labels":{"heritage":"drycc"}},
  "status":{"conditions":[{"type":"Complete","status":"True"}]}},
 {"metadata":{"name":"imagebuild-e2eapp-fffffff-cafebabe","labels":{"heritage":"drycc"}},
  "status":{"conditions":[{"type":"Failed","status":"True"}]}}
]}
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
[ "\$*" = '-n drycc get jobs -l heritage=drycc -o json' ] || exit 64
cat "$dir/jobs.json"
EOF
  chmod +x "$dir/kubectl"
  (
    export PATH="$dir:$PATH"
    [ "$(imagebuild_job_name e2eapp abc12345)" = imagebuild-e2eapp-abc12345-deadbeef ] || exit 1
    imagebuild_job_complete e2eapp abc12345 || exit 1
  ) || return 1
  python3 - "$dir/jobs.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"][0]["status"]["conditions"] = []
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir:$PATH"
    if imagebuild_job_complete e2eapp abc12345; then exit 1; fi
    if imagebuild_job_complete e2eapp 0000000; then exit 1; fi
    exit 0
  )
}

dump_imagebuild_pod_logs_never_exposes_job_environment() {
  local dir="$TEST_TMP/imagebuild-logs"
  mkdir -p "$dir"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/calls"
case "\$*" in
  '-n drycc get pods -l job-name=imagebuild-e2eapp-abc12345-deadbeef -o name')
    printf 'pod/imagebuild-e2eapp-abc12345-deadbeef-nql4t\n'
    ;;
  *'logs pod/imagebuild-e2eapp-abc12345-deadbeef-nql4t'*) printf 'nested build error\n' ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$dir/kubectl"
  (
    export PATH="$dir:$PATH"
    imagebuild_job_name() { printf 'imagebuild-e2eapp-abc12345-deadbeef\n'; }
    dump_imagebuild_pod_logs e2eapp abc12345 > /dev/null 2>&1 || exit 1
  ) || return 1
  ! grep -q 'describe job' "$dir/calls" || return 1
  grep -q 'logs pod/imagebuild-e2eapp-abc12345-deadbeef-nql4t --all-containers=true --prefix=true' "$dir/calls"
}

assert_registry_tag_checks_authenticated_repository_tag() {
  local dir="$TEST_TMP/registry-tag"
  local tmp="$TEST_TMP/registry-tag-tmp"
  mkdir -p "$dir" "$tmp"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  '-n drycc get secret registry-secret -o jsonpath={.data.username}') printf 'dW5pdC11c2Vy' ;;
  '-n drycc get secret registry-secret -o jsonpath={.data.password}') printf 'dW5pdC1wYXNz' ;;
  *) exit 64 ;;
esac
EOF
  cat > "$dir/curl" << EOF
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >> "$dir/curl.log"
if [ "\${FAKE_TAG_MISSING:-0}" = 1 ]; then
  printf '{"name":"e2eapp/e2eapp","tags":["git-other"]}\n'
else
  printf '{"name":"e2eapp/e2eapp","tags":["git-abc12345"]}\n'
fi
EOF
  chmod +x "$dir/kubectl" "$dir/curl"
  (
    export PATH="$dir:$PATH" E2E_TMP="$tmp"
    start_port_forward() { printf 'start %s\n' "$*" >> "$tmp/calls"; }
    stop_port_forward() { printf 'stop\n' >> "$tmp/calls"; }
    log() { :; }
    assert_registry_tag e2eapp abc12345 || exit 1
    export FAKE_TAG_MISSING=1
    if assert_registry_tag e2eapp abc12345; then exit 1; fi
    exit 0
  ) || return 1
  grep -qx 'start drycc deployment/drycc-registry 5001 5000' "$tmp/calls" || return 1
  [ "$(grep -c '^stop$' "$tmp/calls")" -eq 2 ] || return 1
  grep -qx 'curl -k -fsS --max-time 30 --user unit-user:unit-pass https://127.0.0.1:5001/v2/e2eapp/e2eapp/tags/list' "$dir/curl.log" || return 1
  python3 - "$tmp/git-push-build-registry.json" << 'PY'
import json
import sys
payload = json.load(open(sys.argv[1]))
assert payload["name"] == "e2eapp/e2eapp"
assert "git-abc12345" in payload["tags"]
PY
}

app_release_ready_requires_available_deployment_and_ready_pod_image() {
  local dir="$TEST_TMP/app-release"
  mkdir -p "$dir"
  cat > "$dir/deployment.json" << 'EOF'
{"metadata":{"name":"e2eapp-web","generation":2},
 "spec":{"replicas":1,"template":{"spec":{"containers":[
   {"name":"web","image":"127.0.0.1:5555/e2eapp/e2eapp:git-abc12345"}]}}},
 "status":{"observedGeneration":2,"updatedReplicas":1,"availableReplicas":1}}
EOF
  cat > "$dir/pods.json" << 'EOF'
{"items":[{"metadata":{"name":"e2eapp-web-1"},
 "spec":{"containers":[{"name":"web","image":"127.0.0.1:5555/e2eapp/e2eapp:git-abc12345"}]},
 "status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
case "\$*" in
  '-n e2eapp get deployment e2eapp-web -o json') cat "$dir/deployment.json" ;;
  '-n e2eapp get pods -o json') cat "$dir/pods.json" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$dir/kubectl"
  (
    export PATH="$dir:$PATH"
    app_release_ready e2eapp abc12345 || exit 1
  ) || return 1
  python3 - "$dir/pods.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"][0]["spec"]["containers"][0]["image"] = "127.0.0.1:5555/e2eapp/e2eapp:git-old"
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir:$PATH"
    if app_release_ready e2eapp abc12345; then exit 1; fi
    exit 0
  )
}

wait_build_and_release_asserts_cli_and_runtime_evidence() {
  local root="$TEST_TMP/wait-release-root"
  local tmp="$TEST_TMP/wait-release-tmp"
  mkdir -p "$root/_tests" "$tmp"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'builds -a e2eapp')
    printf '%s\n' 'App: e2eapp' 'Sha: abc12345' 'Image: 127.0.0.1:5555/e2eapp/e2eapp:git-abc12345'
    ;;
  'releases -a e2eapp') printf '%s\n' 'succeed v2 today e2e01 deployed abc1234' ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/kubectl" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  '-n e2eapp get deployment e2eapp-web -o json')
    printf '%s\n' '{"spec":{"template":{"spec":{"containers":[{"image":"127.0.0.1:5555/e2eapp/e2eapp:git-abc12345"}]}}}}'
    ;;
  '-n e2eapp get pods -o json') printf '{"items":[]}\n' ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh" "$root/kubectl"
  (
    export PATH="$root:$PATH" E2E_REPO_ROOT="$root" E2E_TMP="$tmp"
    export CALL_LOG="$tmp/calls"
    log() { :; }
    wait_for() { printf 'wait %s\n' "$2" >> "$CALL_LOG"; return 0; }
    imagebuild_job_name() { printf 'imagebuild-e2eapp-abc12345-deadbeef\n'; }
    dump_imagebuild_pod_logs() { return 1; }
    assert_registry_tag() { printf 'registry %s\n' "$*" >> "$CALL_LOG"; }
    platform_cli_endpoint() { printf 'platform_cli_endpoint\n' >> "$CALL_LOG"; }
    wait_build_and_release e2eapp abc12345 || exit 1
  ) || return 1
  grep -qx 'wait imagebuild_job_complete' "$tmp/calls" || return 1
  grep -qx 'registry e2eapp abc12345' "$tmp/calls" || return 1
  grep -qx 'platform_cli_endpoint' "$tmp/calls" || return 1
  grep -qx 'cli builds -a e2eapp' "$tmp/calls" || return 1
  grep -qx 'cli releases -a e2eapp' "$tmp/calls" || return 1
  grep -qx 'wait app_release_ready' "$tmp/calls" || return 1
  grep -q 'Image: 127.0.0.1:5555/e2eapp/e2eapp:git-abc12345' "$tmp/git-push-build-builds.txt" || return 1
  grep -q 'e2e01 deployed abc1234' "$tmp/git-push-build-releases.txt" || return 1
  [ -f "$tmp/git-push-build-job.json" ] || return 1
  [ -f "$tmp/git-push-build-deployment.json" ] || return 1
  [ -f "$tmp/git-push-build-pods.json" ]
}

scenario_git_push_build_pushes_then_mounts_after_release() {
  local root="$TEST_TMP/scenario-build"
  make_cli_scenario_sandbox "$root"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'volumes mount data web=/data -a e2eapp') printf 'Mounting volume... done\n' ;;
  'volumes info data -a e2eapp')
    if [ ! -f "$E2E_TMP/volume-mounted" ]; then
      touch "$E2E_TMP/volume-mounted"
      printf 'Path:\n'
    else
      printf 'Path:\nweb = "/data"\n'
    fi
    ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/git" << 'EOF'
#!/usr/bin/env bash
case "$*" in
  *'rev-parse --short=8 HEAD') printf 'abc12345\n' ;;
  *'push drycc HEAD:master')
    printf 'git %s\n' "$*" >> "$CALL_LOG"
    printf 'GIT_SSH_COMMAND=%s\n' "$GIT_SSH_COMMAND" >> "$CALL_LOG"
    printf 'remote: build complete\n'
    ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/timeout" << 'EOF'
#!/usr/bin/env bash
[ "$1" = 900 ] || exit 64
shift
"$@"
EOF
  chmod +x "$root/_tests/cli.sh" "$root/git" "$root/timeout"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=git-push-build CLUSTER=drycc-platform-e2e-test
    export KUBECONFIG="$root/kubeconfig" CALL_LOG="$root/calls"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    push_base_image() { printf 'push_base_image %s\n' "$*" >> "$CALL_LOG"; }
    configure_git_remote() { printf 'configure_git_remote\n' >> "$CALL_LOG"; }
    platform_cli_endpoint() { printf 'platform_cli_endpoint\n' >> "$CALL_LOG"; }
    start_tcp_port_forward() { printf 'tcp_forward %s\n' "$*" >> "$CALL_LOG"; }
    stop_port_forward() { printf 'stop_forward\n' >> "$CALL_LOG"; }
    wait_build_and_release() { printf 'wait_build_and_release %s\n' "$*" >> "$CALL_LOG"; }
    scenario_git_push_build || exit 1
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    'push_base_image e2eapp' \
    platform_cli_endpoint \
    configure_git_remote \
    'tcp_forward drycc service/drycc-builder 32222 2222' \
    "git -C $root/e2e/app push drycc HEAD:master" \
    "GIT_SSH_COMMAND=ssh -i $root/e2e/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
    stop_forward \
    'wait_build_and_release e2eapp abc12345' \
    'cli volumes mount data web=/data -a e2eapp' \
    'cli volumes info data -a e2eapp' \
    'cli volumes info data -a e2eapp')" ] || return 1
  grep -q 'remote: build complete' "$root/e2e/git-push-build.log" || return 1
  grep -q 'web = "/data"' "$root/e2e/git-push-build-volume.txt"
}

check "start_tcp_port_forward probes the Builder without curl" \
  start_tcp_port_forward_uses_tcp_probe_without_curl
check "push_base_image uses the in-cluster base without exposing its password" \
  push_base_image_uses_registry_credentials_without_logging_password
check "configure_git_remote registers SSH and commits the container sample" \
  configure_git_remote_registers_key_and_prepares_container_app
check "imagebuild Job helpers match the pushed sha and require Complete" \
  imagebuild_job_helpers_match_sha_and_require_completion
check "imagebuild diagnostics capture Pod logs without exposing Job environment" \
  dump_imagebuild_pod_logs_never_exposes_job_environment
check "assert_registry_tag requires the authenticated app image tag" \
  assert_registry_tag_checks_authenticated_repository_tag
check "app_release_ready requires Deployment availability and a Ready tagged Pod" \
  app_release_ready_requires_available_deployment_and_ready_pod_image
check "wait_build_and_release records build, release, Registry, and runtime evidence" \
  wait_build_and_release_asserts_cli_and_runtime_evidence
check "scenario_git_push_build mounts data only after the first Release" \
  scenario_git_push_build_pushes_then_mounts_after_release

# ------------------------------------------------------------- ps and routing

make_app_routing_sandbox() {
  local dir=$1
  mkdir -p "$dir"
  cat > "$dir/pods.json" << 'EOF'
{"items":[{"metadata":{"name":"e2eapp-web-1","labels":{"app":"e2eapp","type":"web"}},
 "spec":{"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"data"}}],
 "containers":[{"name":"e2eapp-web","volumeMounts":[{"name":"data","mountPath":"/data"}]}]},
 "status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
EOF
  cat > "$dir/listenerset.json" << 'EOF'
{"metadata":{"name":"e2eapp-http-80"},
 "spec":{"listeners":[{"name":"e2eapp-example-test","hostname":"e2eapp.example.test","port":80,"protocol":"HTTP"}]}}
EOF
  cat > "$dir/httproute.json" << 'EOF'
{"metadata":{"name":"e2eapp"},
 "spec":{"parentRefs":[{"group":"gateway.networking.k8s.io","kind":"ListenerSet",
 "name":"e2eapp-http-80","sectionName":"e2eapp-example-test"}],
 "rules":[{"backendRefs":[{"kind":"Service","name":"e2eapp","port":80,"weight":100}]}]}}
EOF
  cat > "$dir/services.json" << 'EOF'
{"items":[{"metadata":{"name":"envoy-e2eapp"},
 "spec":{"type":"ClusterIP","ports":[{"name":"http-80","port":80,"targetPort":10080}]}}]}
EOF
  cat > "$dir/deployments.json" << 'EOF'
{"items":[{"metadata":{"name":"envoy-e2eapp"},"spec":{"replicas":1},
 "status":{"observedGeneration":1,"availableReplicas":1,"updatedReplicas":1}}]}
EOF
  cat > "$dir/endpoints.json" << 'EOF'
{"items":[{"metadata":{"name":"envoy-e2eapp"},
 "subsets":[{"addresses":[{"ip":"10.244.0.10"}],"ports":[{"port":10080}]}]}]}
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n e2eapp get pods -l app=e2eapp,type=web -o json') cat "$dir/pods.json" ;;
  '-n e2eapp get listenerset e2eapp-http-80 -o json') cat "$dir/listenerset.json" ;;
  '-n e2eapp get httproute e2eapp -o json') cat "$dir/httproute.json" ;;
  '-n e2eapp get gateway e2eapp -o jsonpath='*'Accepted'*) printf '%s' "\${FAKE_GATEWAY_ACCEPTED:-True}" ;;
  '-n e2eapp get gateway e2eapp -o jsonpath='*'Programmed'*) printf '%s' "\${FAKE_GATEWAY_PROGRAMMED:-True}" ;;
  '-n e2eapp get service -l gateway.envoyproxy.io/owning-gateway-name=e2eapp -o json') cat "$dir/services.json" ;;
  '-n e2eapp get deployment -l gateway.envoyproxy.io/owning-gateway-name=e2eapp -o json') cat "$dir/deployments.json" ;;
  '-n e2eapp get endpoints -l gateway.envoyproxy.io/owning-gateway-name=e2eapp -o json') cat "$dir/endpoints.json" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$dir/kubectl"
}

app_routing_predicates_require_live_attachment_and_mount() {
  local dir="$TEST_TMP/app-routing-predicates"
  make_app_routing_sandbox "$dir"
  (
    export PATH="$dir:$PATH"
    app_web_pod_data_ready e2eapp || exit 1
    app_domain_route_ready e2eapp e2eapp.example.test || exit 1
    app_gateway_accepted_programmed e2eapp || exit 1
    app_envoy_dataplane_ready e2eapp || exit 1
  ) || return 1

  python3 - "$dir/pods.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"][0]["spec"]["containers"][0]["volumeMounts"][0]["mountPath"] = "/elsewhere"
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir:$PATH"
    if app_web_pod_data_ready e2eapp; then exit 1; fi
    exit 0
  ) || return 1

  make_app_routing_sandbox "$dir"
  python3 - "$dir/listenerset.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["spec"]["listeners"][0]["hostname"] = "other.example.test"
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir:$PATH"
    if app_domain_route_ready e2eapp e2eapp.example.test; then exit 1; fi
    exit 0
  ) || return 1

  make_app_routing_sandbox "$dir"
  python3 - "$dir/services.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"][0]["spec"]["type"] = "LoadBalancer"
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir:$PATH"
    if app_envoy_dataplane_ready e2eapp; then exit 1; fi
    export FAKE_GATEWAY_PROGRAMMED=False
    if app_gateway_accepted_programmed e2eapp; then exit 1; fi
    exit 0
  )
}

envoy_service_for_app_uses_owner_label_and_rejects_ambiguity() {
  local dir="$TEST_TMP/app-envoy-service"
  mkdir -p "$dir"
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n e2eapp get service -l gateway.envoyproxy.io/owning-gateway-name=e2eapp -o jsonpath='*)
    printf '%s' "\${FAKE_SERVICES:-envoy-e2eapp}" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$dir/kubectl"
  (
    export PATH="$dir:$PATH" E2E_TMP="$dir/e2e"
    mkdir -p "$E2E_TMP"
    log() { :; }
    [ "$(envoy_service_for_app e2eapp)" = envoy-e2eapp ] || exit 1
    start_port_forward() { printf 'forward %s\n' "$*" >> "$dir/forward.log"; }
    port_forward_envoy e2eapp 18080 || exit 1
  ) || return 1
  grep -qx 'forward e2eapp service/envoy-e2eapp 18080 80' "$dir/forward.log" || return 1
  local out status
  out=$(
    export PATH="$dir:$PATH" E2E_TMP="$dir/e2e"
    export FAKE_SERVICES=$'envoy-one\nenvoy-two'
    envoy_service_for_app e2eapp 2>&1
  )
  status=$?
  [ "$status" -ne 0 ] || return 1
  printf '%s' "$out" | grep -q 'multiple Envoy data-plane Services'
}

scenario_ps_route_drives_cli_and_http_assertion() {
  local root="$TEST_TMP/scenario-ps-route"
  make_cli_scenario_sandbox "$root"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'ps -a e2eapp')
    printf '%s\n' 'NAME RELEASE STATE PTYPE READY RESTARTS STARTED' \
      'e2eapp-web-1 v2 up web 1/1 0 2026-12-07T00:00:00Z'
    ;;
  'domains add e2eapp.example.test -a e2eapp --ptype web')
    printf 'Adding e2eapp.example.test to e2eapp... done\n'
    ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$KUBECTL_LOG"
case "$*" in
  '-n e2eapp get service envoy-e2eapp -o jsonpath={.spec.type}') printf 'ClusterIP' ;;
  *) printf '{}\n' ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh" "$root/kubectl"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=ps-route CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" KUBECTL_LOG="$root/kubectl-calls"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    record() { printf '%s\n' "$1" >> "$CALL_LOG"; }
    platform_cli_endpoint() { record platform_cli_endpoint; }
    stop_port_forward() { record stop_forward; }
    wait_for() { shift; "$@"; }
    app_web_pod_data_ready() { record "mounted $*"; }
    app_domain_route_ready() { record "domain $*"; }
    app_gateway_accepted_programmed() { record "gateway $*"; }
    app_envoy_dataplane_ready() { record "dataplane $*"; }
    envoy_service_for_app() { printf 'envoy-e2eapp\n'; }
    port_forward_envoy() { record "envoy_forward $*"; }
    app_http_marker_responding() { record "http_probe $*"; }
    curl() {
      printf 'curl %s\n' "$*" >> "$CALL_LOG"
      printf '<body>drycc platform e2e e2eapp</body>\n'
    }
    scenario_ps_route || exit 1
  ) || return 1
  grep -qx 'cli ps -a e2eapp' "$root/calls" || return 1
  grep -qx 'mounted e2eapp' "$root/calls" || return 1
  grep -qx 'cli domains add e2eapp.example.test -a e2eapp --ptype web' "$root/calls" || return 1
  grep -qx 'domain e2eapp e2eapp.example.test' "$root/calls" || return 1
  grep -qx 'gateway e2eapp' "$root/calls" || return 1
  grep -qx 'dataplane e2eapp' "$root/calls" || return 1
  grep -qx 'envoy_forward e2eapp 18080' "$root/calls" || return 1
  grep -qx 'http_probe e2eapp.example.test drycc platform e2e e2eapp' "$root/calls" || return 1
  grep -q 'curl .*Host: e2eapp.example.test' "$root/calls" || return 1
  grep -q 'drycc platform e2e e2eapp' "$root/e2e/ps-route-http.html" || return 1
  grep -q 'up web 1/1' "$root/e2e/ps-route-ps.txt"
}

check "app routing predicates require a mounted pod and attached hostname" \
  app_routing_predicates_require_live_attachment_and_mount
check "Envoy Service discovery uses the app Gateway owner label" \
  envoy_service_for_app_uses_owner_label_and_rejects_ambiguity
check "scenario_ps_route proves ps, mount, domain, Gateway, and HTTP response" \
  scenario_ps_route_drives_cli_and_http_assertion

scenario_redeploy_drives_second_push() {
  local root="$TEST_TMP/scenario-redeploy"
  make_cli_scenario_sandbox "$root"
  mkdir -p "$root/e2e/app"
  cat > "$root/e2e/app/index.html" << 'EOF'
<body>drycc platform e2e e2eapp</body>
EOF
  cat > "$root/git" << 'EOF'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  *'rev-parse --short=8 HEAD')
    # The pre-edit and post-edit resolutions must differ so the scenario can
    # prove a new commit exists. Keep the counter in a file: each rev-parse
    # runs inside its own command-substitution subshell.
    n=0
    [ -f "$REV_COUNT" ] && n=$(cat "$REV_COUNT")
    n=$((n + 1))
    printf '%s\n' "$n" > "$REV_COUNT"
    if [ "$n" -eq 1 ]; then printf 'aaaa0000\n'; else printf 'bbbb1111\n'; fi
    ;;
  *'push drycc HEAD:master')
    printf 'GIT_SSH_COMMAND=%s\n' "$GIT_SSH_COMMAND" >> "$CALL_LOG"
    printf 'remote: redeploy build complete\n'
    ;;
  *'add index.html' | *'commit -m'*) ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/timeout" << 'EOF'
#!/usr/bin/env bash
[ "$1" = 900 ] || exit 64
shift
"$@"
EOF
  chmod +x "$root/git" "$root/timeout"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=redeploy CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" REV_COUNT="$root/rev-count"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    record() { printf '%s\n' "$1" >> "$CALL_LOG"; }
    configure_git_remote() { record configure_git_remote; }
    start_tcp_port_forward() { record "tcp_forward $*"; }
    stop_port_forward() { record stop_forward; }
    wait_for() { shift; "$@"; }
    wait_build_and_release() { record "wait_build_and_release $*"; }
    dump_imagebuild_pod_logs() { record "dump_imagebuild_pod_logs $*"; }
    port_forward_envoy() { record "envoy_forward $*"; }
    app_http_marker_responding() { record "http_probe $*"; }
    curl() {
      record "curl $*"
      printf '<body>drycc platform e2e e2eapp redeployed</body>\n'
    }
    scenario_redeploy || exit 1
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    "git -C $root/e2e/app rev-parse --short=8 HEAD" \
    "git -C $root/e2e/app add index.html" \
    "git -C $root/e2e/app commit -m Platform E2E redeploy" \
    "git -C $root/e2e/app rev-parse --short=8 HEAD" \
    'tcp_forward drycc service/drycc-builder 32222 2222' \
    "git -C $root/e2e/app push drycc HEAD:master" \
    "GIT_SSH_COMMAND=ssh -i $root/e2e/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
    stop_forward \
    'wait_build_and_release e2eapp bbbb1111' \
    'envoy_forward e2eapp 18080' \
    'http_probe e2eapp.example.test drycc platform e2e e2eapp redeployed' \
    'curl -fsS --max-time 10 -H Host: e2eapp.example.test http://127.0.0.1:18080/' \
    stop_forward)" ] || return 1
  # The rewritten sample must carry the new marker; the scenario never rebuilds
  # the repository through configure_git_remote.
  grep -q '<body>drycc platform e2e e2eapp redeployed</body>' "$root/e2e/app/index.html" || return 1
  grep -q 'remote: redeploy build complete' "$root/e2e/redeploy-git-push.log" || return 1
  grep -q 'drycc platform e2e e2eapp redeployed' "$root/e2e/redeploy-http.html"
}

check "scenario_redeploy pushes a second commit and proves the new HTTP marker" \
  scenario_redeploy_drives_second_push

scenario_redeploy_retries_executing_pipeline_lock() {
  local root="$TEST_TMP/scenario-redeploy-retry"
  make_cli_scenario_sandbox "$root"
  mkdir -p "$root/e2e/app"
  printf '<body>drycc platform e2e e2eapp</body>\n' > "$root/e2e/app/index.html"
  cat > "$root/git" << 'EOF'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  *'rev-parse --short=8 HEAD')
    n=0
    [ -f "$REV_COUNT" ] && n=$(cat "$REV_COUNT")
    n=$((n + 1))
    printf '%s\n' "$n" > "$REV_COUNT"
    if [ "$n" -eq 1 ]; then printf 'aaaa0000\n'; else printf 'bbbb1111\n'; fi
    ;;
  *'push drycc HEAD:master')
    # The first attempt hits the previous deploy's pipeline lock; the retry
    # succeeds. Push attempts are counted in a file across subshells.
    p=0
    [ -f "$PUSH_COUNT" ] && p=$(cat "$PUSH_COUNT")
    p=$((p + 1))
    printf '%s\n' "$p" > "$PUSH_COUNT"
    if [ "$p" -eq 1 ]; then
      printf 'remote: error running git receive hook [the controller returned an error when publishing the release: unknown error (400): {"error":{"message":"there is an executing pipeline, please wait or force deploy: [web]"}}]\n' >&2
      printf 'error: failed to push some refs\n' >&2
      exit 1
    fi
    printf 'remote: redeploy build complete\n'
    ;;
  *'add index.html' | *'commit -m'*) ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/timeout" << 'EOF'
#!/usr/bin/env bash
[ "$1" = 900 ] || exit 64
shift
"$@"
EOF
  cat > "$root/sleep" << 'EOF'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >> "$CALL_LOG"
EOF
  chmod +x "$root/git" "$root/timeout" "$root/sleep"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=redeploy CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" REV_COUNT="$root/rev-count" PUSH_COUNT="$root/push-count"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    record() { printf '%s\n' "$1" >> "$CALL_LOG"; }
    start_tcp_port_forward() { record "tcp_forward $*"; }
    stop_port_forward() { record stop_forward; }
    wait_for() { shift; "$@"; }
    wait_build_and_release() { record "wait_build_and_release $*"; }
    dump_imagebuild_pod_logs() { record "dump_imagebuild_pod_logs $*"; }
    port_forward_envoy() { record "envoy_forward $*"; }
    app_http_marker_responding() { record "http_probe $*"; }
    curl() { record "curl $*"; printf '<body>drycc platform e2e e2eapp redeployed</body>\n'; }
    scenario_redeploy || exit 1
  ) || return 1
  [ "$(cat "$root/push-count")" = "2" ] || return 1
  grep -qx 'sleep 30' "$root/calls" || return 1
  grep -c 'git .* push drycc HEAD:master' "$root/calls" | grep -qx 2 || return 1
  grep -qx 'wait_build_and_release e2eapp bbbb1111' "$root/calls" || return 1
  if grep -q dump_imagebuild_pod_logs "$root/calls"; then return 1; fi
  grep -q 'drycc platform e2e e2eapp redeployed' "$root/e2e/redeploy-http.html"
}

check "scenario_redeploy retries while the previous deploy pipeline holds the lock" \
  scenario_redeploy_retries_executing_pipeline_lock

make_quickwit_sandbox() {
  local dir=$1
  mkdir -p "$dir/e2e"
  cat > "$dir/curl" << 'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$CURL_LOG"
output=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) output=$2; shift 2 ;;
    --data-urlencode) shift 2 ;;
    -w) shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$output" ]; then
  if [ -n "${FAKE_QW_BODY_FILE:-}" ]; then
    cat "$FAKE_QW_BODY_FILE" > "$output"
  else
    printf '%s\n' "${FAKE_QW_BODY:-{\}}" > "$output"
  fi
elif [ -n "${FAKE_QW_BODY_FILE:-}" ]; then
  cat "$FAKE_QW_BODY_FILE"
else
  printf '%s\n' "${FAKE_QW_BODY:-{\}}"
fi
[ -z "${FAKE_QW_STDERR:-}" ] || printf '%s\n' "$FAKE_QW_STDERR" >&2
printf '%s' "${FAKE_QW_HTTP:-200}"
exit "${FAKE_QW_EXIT:-0}"
EOF
  chmod +x "$dir/curl"
}

quickwit_index_has_hits_encodes_query_and_accepts_only_positive_num_hits() {
  local dir="$TEST_TMP/quickwit-hits"
  make_quickwit_sandbox "$dir"
  (
    export PATH="$dir:$PATH" CURL_LOG="$dir/curl.log" E2E_TMP="$dir/e2e"
    # A positive hit count opens the index with the default wildcard query.
    FAKE_QW_BODY='{"num_hits": 2, "hits": [{"log": "INFO release"}]}' \
      quickwit_index_has_hits logs-e2eapp || exit 1
    # The optional current-run query crosses curl's URL-encoding boundary.
    local query='drycc run & 100% /?'
    FAKE_QW_BODY='{"num_hits": 1, "hits": [{"log": "drycc run"}]}' \
      quickwit_index_has_hits logs-drycc "$query" || exit 1
    # An empty index, an HTTP error (missing index), and a non-JSON body all
    # keep polling instead of passing or aborting.
    if FAKE_QW_BODY='{"num_hits": 0, "hits": []}' quickwit_index_has_hits logs-e2eapp; then
      exit 1
    fi
    [ ! -s "$E2E_TMP/quickwit-last-search-error.txt" ] || exit 1
    quickwit_last_search_diagnostic > "$dir/empty-diagnostic.out" 2>&1 || exit 1
    if grep -Fq '"num_hits"' "$dir/empty-diagnostic.out"; then exit 1; fi
    if FAKE_QW_HTTP=404 FAKE_QW_BODY='{"error":"index not found"}' \
      quickwit_index_has_hits logs-e2eapp; then
      exit 1
    fi
    if FAKE_QW_EXIT=28 FAKE_QW_HTTP=000 quickwit_index_has_hits logs-e2eapp; then
      exit 1
    fi
    if FAKE_QW_BODY='not-json' quickwit_index_has_hits logs-e2eapp; then exit 1; fi
    exit 0
  ) || return 1
  grep -q -- '--data-urlencode query=\*' "$dir/curl.log" || return 1
  grep -Fq -- '--data-urlencode query=drycc run & 100% /?' "$dir/curl.log" || return 1
  grep -q 'http://127.0.0.1:17280/api/v1/logs-drycc/search' "$dir/curl.log"
}

quickwit_marker_predicate_rejects_search_request_hit() {
  local dir="$TEST_TMP/quickwit-marker-search-request"
  local marker=6575d28a-8900-4a7f-90d5-908f5ae6629e
  local pod="drycc-fluentbit-marker-$marker"
  local query="kubernetes.pod_name:\"$pod\" AND \"$marker\""
  make_quickwit_sandbox "$dir"
  python3 - "$dir/response.json" "$marker" << 'PY'
import json
import sys

path, marker = sys.argv[1:]
with open(path, "w") as handle:
    json.dump({
        "num_hits": 1,
        "hits": [{
            "_p": "F",
            "kubernetes": {
                "container_name": "drycc-quickwit-searcher",
                "docker_id": "c0ffac755ec081e83b6b9855efa380e4e5f323ea43b29efe254b9e3c7db1d2e3",
                "namespace_name": "drycc",
                "pod_name": "drycc-quickwit-searcher-0",
            },
            "log": 'INFO root_search query_ast="{\\"field\\":\\"log\\",\\"text\\":\\"' + marker + '\\"}"',
            "offset": 44059,
            "stream": "stdout",
            "time": "2026-12-12T06:18:42.107562355Z",
            "timestamp": 1797056322,
        }],
        "elapsed_time_micros": 1000,
        "errors": [],
    }, handle)
PY
  (
    export PATH="$dir:$PATH" CURL_LOG="$dir/curl.log" E2E_TMP="$dir/e2e"
    if FAKE_QW_BODY_FILE="$dir/response.json" \
      quickwit_index_has_hits logs-drycc "$query" "$pod" "$marker"; then
      exit 1
    fi
    exit 0
  )
}

quickwit_marker_predicate_accepts_exact_pod_and_stripped_stdout() {
  local dir="$TEST_TMP/quickwit-marker-positive"
  local marker=94ed5cbf-eabd-409f-b51b-5908498c8b6d
  local pod="drycc-fluentbit-marker-$marker"
  local query="kubernetes.pod_name:\"$pod\" AND \"$marker\""
  make_quickwit_sandbox "$dir"
  python3 - "$dir/response.json" "$marker" "$pod" << 'PY'
import json
import sys

path, marker, pod = sys.argv[1:]
search_hit = {
    "_p": "F",
    "kubernetes": {
        "container_name": "drycc-quickwit-searcher",
        "docker_id": "c0ffac755ec081e83b6b9855efa380e4e5f323ea43b29efe254b9e3c7db1d2e3",
        "namespace_name": "drycc",
        "pod_name": "drycc-quickwit-searcher-0",
    },
    "log": 'INFO root_search query_ast="' + marker + '"',
    "offset": 44059,
    "stream": "stdout",
    "time": "2026-12-12T06:18:42.107562355Z",
    "timestamp": 1797056322,
    "padding": "x" * 20000,
}
marker_hit = {
    "_p": "F",
    "kubernetes": {
        "container_name": pod,
        "docker_id": "470b81b6ef0212e721e4ac181be7e9a0b8eea7826564d8c7d4e196cf27be55bf",
        "namespace_name": "drycc",
        "pod_name": pod,
    },
    "log": " \n" + marker + "\n",
    "offset": 0,
    "stream": "stdout",
    "time": "2026-12-12T06:15:22.707577818Z",
    "timestamp": 1797056122,
}
with open(path, "w") as handle:
    json.dump({
        "num_hits": 2,
        "hits": [search_hit, marker_hit],
        "elapsed_time_micros": 1000,
        "errors": [],
    }, handle)
PY
  (
    export PATH="$dir:$PATH" CURL_LOG="$dir/curl.log" E2E_TMP="$dir/e2e"
    FAKE_QW_BODY_FILE="$dir/response.json" \
      quickwit_index_has_hits logs-drycc "$query" "$pod" "$marker" || exit 1
    [ "$(wc -c < "$E2E_TMP/quickwit-last-search-response.json")" -le 16384 ] || exit 1
    python3 - "$E2E_TMP/quickwit-last-search-response.json" "$pod" "$marker" << 'PY' || exit 1
import json
import sys

path, pod, marker = sys.argv[1:]
with open(path) as handle:
    data = json.load(handle)
if set(data) != {"num_hits", "hits"} or data["num_hits"] != 2:
    sys.exit(1)
if len(data["hits"]) != 1:
    sys.exit(1)
hit = data["hits"][0]
if set(hit) != {"kubernetes", "log"}:
    sys.exit(1)
if hit["kubernetes"] != {"pod_name": pod}:
    sys.exit(1)
if not isinstance(hit["log"], str) or hit["log"].strip() != marker:
    sys.exit(1)
PY
    exit 0
  ) || return 1
  # Exact matching examines all returned hits rather than trusting the first
  # self-generated search-request record or the aggregate count.
  grep -q -- '--data-urlencode max_hits=100' "$dir/curl.log"
}

quickwit_marker_predicate_rejects_wrong_pod() {
  local dir="$TEST_TMP/quickwit-marker-wrong-pod"
  local marker=11112222-3333-4444-5555-666677778888
  local pod="drycc-fluentbit-marker-$marker"
  local query="kubernetes.pod_name:\"$pod\" AND \"$marker\""
  make_quickwit_sandbox "$dir"
  python3 - "$dir/response.json" "$marker" << 'PY'
import json
import sys

path, marker = sys.argv[1:]
with open(path, "w") as handle:
    json.dump({
        "num_hits": 1,
        "hits": [{
            "_p": "F",
            "kubernetes": {
                "container_name": "drycc-fluentbit-marker-other",
                "docker_id": "470b81b6ef0212e721e4ac181be7e9a0b8eea7826564d8c7d4e196cf27be55bf",
                "namespace_name": "drycc",
                "pod_name": "drycc-fluentbit-marker-other",
            },
            "log": marker,
            "offset": 0,
            "stream": "stdout",
            "time": "2026-12-12T06:15:22.707577818Z",
            "timestamp": 1797056122,
        }],
        "elapsed_time_micros": 1000,
        "errors": [],
    }, handle)
PY
  (
    export PATH="$dir:$PATH" CURL_LOG="$dir/curl.log" E2E_TMP="$dir/e2e"
    if FAKE_QW_BODY_FILE="$dir/response.json" \
      quickwit_index_has_hits logs-drycc "$query" "$pod" "$marker"; then
      exit 1
    fi
    exit 0
  ) || return 1
  [ ! -s "$dir/e2e/quickwit-last-search-error.txt" ] || return 1
  (
    export E2E_TMP="$dir/e2e"
    quickwit_last_search_diagnostic
  ) > "$dir/diagnostic.out" 2>&1 || return 1
  if grep -Fq "$marker" "$dir/diagnostic.out"; then return 1; fi
}

quickwit_marker_predicate_rejects_wrong_log() {
  local dir="$TEST_TMP/quickwit-marker-wrong-log"
  local marker=9999aaaa-bbbb-cccc-dddd-eeeeffff0000
  local pod="drycc-fluentbit-marker-$marker"
  local query="kubernetes.pod_name:\"$pod\" AND \"$marker\""
  make_quickwit_sandbox "$dir"
  python3 - "$dir/response.json" "$marker" "$pod" << 'PY'
import json
import sys

path, marker, pod = sys.argv[1:]
with open(path, "w") as handle:
    json.dump({
        "num_hits": 1,
        "hits": [{
            "_p": "F",
            "kubernetes": {
                "container_name": pod,
                "docker_id": "470b81b6ef0212e721e4ac181be7e9a0b8eea7826564d8c7d4e196cf27be55bf",
                "namespace_name": "drycc",
                "pod_name": pod,
            },
            "log": "marker stdout was " + marker,
            "offset": 0,
            "stream": "stdout",
            "time": "2026-12-12T06:15:22.707577818Z",
            "timestamp": 1797056122,
        }],
        "elapsed_time_micros": 1000,
        "errors": [],
    }, handle)
PY
  (
    export PATH="$dir:$PATH" CURL_LOG="$dir/curl.log" E2E_TMP="$dir/e2e"
    if FAKE_QW_BODY_FILE="$dir/response.json" \
      quickwit_index_has_hits logs-drycc "$query" "$pod" "$marker"; then
      exit 1
    fi
    exit 0
  ) || return 1
  [ ! -s "$dir/e2e/quickwit-last-search-error.txt" ] || return 1
  (
    export E2E_TMP="$dir/e2e"
    quickwit_last_search_diagnostic
  ) > "$dir/diagnostic.out" 2>&1 || return 1
  if grep -Fq "marker stdout was $marker" "$dir/diagnostic.out"; then return 1; fi
}

quickwit_last_search_diagnostic_retains_bounded_failure_outcome() {
  local dir="$TEST_TMP/quickwit-diagnostic"
  make_quickwit_sandbox "$dir"
  python3 - "$dir/long-error.json" << 'PY'
import sys

with open(sys.argv[1], "w") as handle:
    handle.write('{"error":"' + "x" * 20000 + 'UNBOUNDED-END"}')
PY
  (
    export PATH="$dir:$PATH" CURL_LOG="$dir/curl.log" E2E_TMP="$dir/e2e"
    if FAKE_QW_HTTP=500 FAKE_QW_BODY_FILE="$dir/long-error.json" \
      quickwit_index_has_hits logs-drycc current-run-marker; then
      exit 1
    fi
    grep -qx 'curl_exit=0' "$E2E_TMP/quickwit-last-search-outcome.txt" || exit 1
    grep -qx 'http_status=500' "$E2E_TMP/quickwit-last-search-outcome.txt" || exit 1
    [ "$(wc -c < "$E2E_TMP/quickwit-last-search-response.json")" -le 16384 ] || exit 1
    [ "$(wc -c < "$E2E_TMP/quickwit-last-search-error.txt")" -le 4096 ] || exit 1
    quickwit_last_search_diagnostic > "$dir/http-diagnostic.out" 2>&1 || exit 1
    # A later transport failure replaces both the status and prior error body.
    if FAKE_QW_EXIT=28 FAKE_QW_HTTP=000 FAKE_QW_BODY='' \
      FAKE_QW_STDERR='operation timed out' \
      quickwit_index_has_hits logs-drycc current-run-marker; then
      exit 1
    fi
    grep -qx 'curl_exit=28' "$E2E_TMP/quickwit-last-search-outcome.txt" || exit 1
    grep -qx 'http_status=000' "$E2E_TMP/quickwit-last-search-outcome.txt" || exit 1
    quickwit_last_search_diagnostic > "$dir/transport-diagnostic.out" 2>&1 || exit 1
    # Malformed successful responses retain bounded body diagnostics.
    if FAKE_QW_BODY='not-json: malformed-response-body' \
      quickwit_index_has_hits logs-drycc current-run-marker; then
      exit 1
    fi
    quickwit_last_search_diagnostic > "$dir/malformed-diagnostic.out" 2>&1 || exit 1
    exit 0
  ) || return 1
  grep -q 'http_status=500' "$dir/http-diagnostic.out" || return 1
  grep -q 'curl_exit=0' "$dir/http-diagnostic.out" || return 1
  grep -q 'xxxx' "$dir/http-diagnostic.out" || return 1
  if grep -q 'UNBOUNDED-END' "$dir/http-diagnostic.out"; then return 1; fi
  if grep -q 'current-run-marker' "$dir/http-diagnostic.out"; then return 1; fi
  grep -q 'curl_exit=28' "$dir/transport-diagnostic.out" || return 1
  grep -q 'http_status=000' "$dir/transport-diagnostic.out" || return 1
  grep -q 'operation timed out' "$dir/transport-diagnostic.out" || return 1
  if grep -q 'xxxx' "$dir/transport-diagnostic.out"; then return 1; fi
  grep -q 'http_status=200' "$dir/malformed-diagnostic.out" || return 1
  grep -q 'malformed-response-body' "$dir/malformed-diagnostic.out" || return 1
  if grep -q 'current-run-marker' "$dir/malformed-diagnostic.out"; then return 1; fi
  [ "$(wc -c < "$dir/http-diagnostic.out")" -le 4400 ]
}

app_ready_web_pod_name_selects_only_ready_pods() {
  local dir="$TEST_TMP/ready-web-pod"
  mkdir -p "$dir"
  cat > "$dir/kubectl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$PODS_JSON"
EOF
  chmod +x "$dir/kubectl"
  local fixture='{"items":[
    {"metadata":{"name":"e2eapp-web-old","deletionTimestamp":"2026-12-10T00:00:00Z"},
     "status":{"conditions":[{"type":"Ready","status":"True"}]}},
    {"metadata":{"name":"e2eapp-web-pending"},"status":{"conditions":[]}},
    {"metadata":{"name":"e2eapp-web-1"},
     "status":{"conditions":[{"type":"Ready","status":"True"}]}}
  ]}'
  (
    export PATH="$dir:$PATH"
    PODS_JSON="$fixture" app_ready_web_pod_name e2eapp
  ) > "$dir/out" || return 1
  [ "$(cat "$dir/out")" = "e2eapp-web-1" ] || return 1
  (
    export PATH="$dir:$PATH"
    if PODS_JSON='{"items":[]}' app_ready_web_pod_name e2eapp; then exit 1; fi
    if PODS_JSON='invalid' app_ready_web_pod_name e2eapp; then exit 1; fi
    exit 0
  )
}

scenario_logs_queries_searcher() {
  local root="$TEST_TMP/scenario-logs"
  make_cli_scenario_sandbox "$root"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'ps logs e2eapp-web-1 --lines 50 -a e2eapp') printf 'sample pod log line\n' ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=logs CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    record() { printf '%s\n' "$1" >> "$CALL_LOG"; }
    app_ready_web_pod_name() { printf 'e2eapp-web-1\n'; }
    platform_cli_endpoint() { record platform_cli_endpoint; }
    start_port_forward() { record "http_forward $*"; }
    stop_port_forward() { record stop_forward; }
    wait_for() { shift; "$@"; }
    quickwit_index_has_hits() { record "quickwit_poll $*"; }
    curl() {
      record "curl $*"
      printf '{"num_hits": 1, "hits": [{"log": "INFO release"}]}\n'
    }
    scenario_logs || exit 1
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    platform_cli_endpoint \
    'cli ps logs e2eapp-web-1 --lines 50 -a e2eapp' \
    'http_forward drycc service/drycc-quickwit-searcher 17280 7280' \
    'quickwit_poll logs-e2eapp' \
    'curl -fsS --max-time 10 --get --data-urlencode query=* --data-urlencode max_hits=1 http://127.0.0.1:17280/api/v1/logs-e2eapp/search' \
    stop_forward)" ] || return 1
  grep -q 'sample pod log line' "$root/e2e/logs-ps-logs.txt" || return 1
  grep -q '"num_hits": 1' "$root/e2e/logs-quickwit-search.json"
}

check "quickwit_index_has_hits URL-encodes its query and requires positive hits" \
  quickwit_index_has_hits_encodes_query_and_accepts_only_positive_num_hits
check "Quickwit marker predicate rejects a self-generated search-request hit" \
  quickwit_marker_predicate_rejects_search_request_hit
check "Quickwit marker predicate accepts exact Pod and stripped stdout beyond the first hit" \
  quickwit_marker_predicate_accepts_exact_pod_and_stripped_stdout
check "Quickwit marker predicate rejects an exact marker from the wrong Pod" \
  quickwit_marker_predicate_rejects_wrong_pod
check "Quickwit marker predicate rejects non-exact stdout from the marker Pod" \
  quickwit_marker_predicate_rejects_wrong_log
check "quickwit_last_search_diagnostic retains only the bounded last failure" \
  quickwit_last_search_diagnostic_retains_bounded_failure_outcome
check "app_ready_web_pod_name skips unready and deleting Pods" \
  app_ready_web_pod_name_selects_only_ready_pods
check "scenario_logs streams pod logs and queries the Quickwit searcher" \
  scenario_logs_queries_searcher

make_fluentbit_scenario_sandbox() {
  local root=$1
  make_cli_scenario_sandbox "$root"
  cat > "$root/kubectl" << 'EOF'
#!/usr/bin/env bash
expected_pod="drycc-fluentbit-marker-$EXPECTED_MARKER"
case "$3" in
  run)
    [ "$1" = -n ] && [ "$2" = drycc ] || exit 64
    [ "$4" = "$expected_pod" ] || exit 64
    [ "$5" = --image=docker.io/library/busybox:1.37 ] || exit 64
    [ "$6" = --restart=Never ] || exit 64
    [ "$7" = --image-pull-policy=IfNotPresent ] || exit 64
    [ "$8" = --command ] && [ "$9" = -- ] || exit 64
    [ "${10}" = sh ] && [ "${11}" = -c ] || exit 64
    [ "${12}" = "printf '%s\\n' '$EXPECTED_MARKER'" ] || exit 64
    [ "$#" -eq 12 ] || exit 64
    printf 'kubectl_run %s\n' "$4" >> "$CALL_LOG"
    ;;
  delete)
    [ "$1" = -n ] && [ "$2" = drycc ] || exit 64
    [ "$4" = pod ] && [ "$5" = "$expected_pod" ] || exit 64
    [ "$6" = --ignore-not-found ] || exit 64
    [ "$7" = --wait=true ] && [ "$8" = --timeout=180s ] || exit 64
    [ "$#" -eq 8 ] || exit 64
    printf 'kubectl_delete %s\n' "$5" >> "$CALL_LOG"
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/kubectl"
}

scenario_fluentbit_logs_queries_current_marker() {
  local root="$TEST_TMP/scenario-fluentbit-logs"
  local marker=00112233-4455-6677-8899-aabbccddeeff
  local pod="drycc-fluentbit-marker-$marker"
  local query="kubernetes.pod_name:\"$pod\" AND \"$marker\""
  make_fluentbit_scenario_sandbox "$root"
  printf '{"num_hits": 1, "hits": [{"kubernetes": {"pod_name": "%s"}, "log": "%s"}], "errors": []}\n' \
    "$pod" "$marker" > "$root/validated-response.json"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=extended E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=fluentbit-logs CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" EXPECTED_MARKER="$marker"
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    python3() {
      case "$*" in
        *uuid.uuid4*) printf '%s\n' "$EXPECTED_MARKER" ;;
        *) command python3 "$@" ;;
      esac
    }
    log() { :; }
    record() { printf '%s\n' "$1" >> "$CALL_LOG"; }
    start_port_forward() { record "http_forward $*"; }
    stop_port_forward() { record stop_forward; }
    wait_for() { record "wait_for $*"; shift; "$@"; }
    quickwit_index_has_hits() {
      record "quickwit_poll $*"
      cat "$root/validated-response.json" > "$E2E_TMP/quickwit-last-search-response.json"
    }
    # A post-poll search must not happen or replace the validated response.
    curl() {
      record "unexpected_curl $*"
      printf 'malformed-follow-up-response\n'
    }
    scenario_fluentbit_logs || exit 1
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    "kubectl_run drycc-fluentbit-marker-$marker" \
    'http_forward drycc service/drycc-quickwit-searcher 17280 7280' \
    "wait_for 600 quickwit_index_has_hits logs-drycc $query $pod $marker" \
    "quickwit_poll logs-drycc $query $pod $marker" \
    "kubectl_delete drycc-fluentbit-marker-$marker" \
    stop_forward)" ] || return 1
  cmp -s "$root/e2e/fluentbit-logs-search.json" "$root/validated-response.json"
}

scenario_fluentbit_logs_reports_last_search_before_timeout() {
  local root="$TEST_TMP/scenario-fluentbit-timeout"
  local marker=ffeeddcc-bbaa-9988-7766-554433221100
  local pod="drycc-fluentbit-marker-$marker"
  local query="kubernetes.pod_name:\"$pod\" AND \"$marker\""
  make_fluentbit_scenario_sandbox "$root"
  local status=0
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=extended E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=fluentbit-logs CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" EXPECTED_MARKER="$marker"
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    python3() { printf '%s\n' "$EXPECTED_MARKER"; }
    log() { :; }
    record() { printf '%s\n' "$1" >> "$CALL_LOG"; }
    start_port_forward() { record "http_forward $*"; }
    stop_port_forward() { record stop_forward; }
    wait_for() { record "wait_for $*"; return 1; }
    quickwit_last_search_diagnostic() { record quickwit_last_search_diagnostic; }
    fail() { record "fail $*"; exit 1; }
    scenario_fluentbit_logs
  ) || status=$?
  [ "$status" -ne 0 ] || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    "kubectl_run drycc-fluentbit-marker-$marker" \
    'http_forward drycc service/drycc-quickwit-searcher 17280 7280' \
    "wait_for 600 quickwit_index_has_hits logs-drycc $query $pod $marker" \
    quickwit_last_search_diagnostic \
    "fail Quickwit index logs-drycc had no FluentBit-delivered record for marker $marker within 600s")" ]
}

dump_diagnostics_collects_bounded_log_delivery_evidence() {
  local dir="$TEST_TMP/dump-log-diagnostics"
  mkdir -p "$dir/e2e"
  : > "$dir/kubeconfig"
  cat > "$dir/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$KUBECTL_LOG"
case "$*" in
  '-n drycc logs -l app=drycc-fluentbit --tail=100 --prefix=true')
    printf 'fluentbit current line\n'
    ;;
  '-n drycc logs -l app=drycc-fluentbit --previous --tail=100 --prefix=true')
    printf 'previous container is not found\n' >&2
    exit 1
    ;;
  '-n drycc get pods -l app=drycc-fluentbit -o json')
    cat << 'JSON'
{"items":[{"metadata":{"name":"drycc-fluentbit-node","namespace":"drycc"},"spec":{"containers":[{"name":"drycc-fluentbit","env":[{"name":"SECRET","value":"credential-must-not-be-printed"}]}]},"status":{"containerStatuses":[{"name":"drycc-fluentbit","ready":false,"restartCount":3,"state":{"waiting":{"reason":"CrashLoopBackOff"}},"lastState":{"terminated":{"reason":"OOMKilled","exitCode":137}}}]}}]}
JSON
    ;;
  '-n drycc logs -l app=drycc-quickwit-indexer --tail=100 --prefix=true')
    printf 'quickwit indexer line\n'
    ;;
  '-n drycc logs -l app=drycc-quickwit-searcher --tail=100 --prefix=true')
    printf 'quickwit searcher line\n'
    ;;
  *) exit 0 ;;
esac
EOF
  cat > "$dir/helm" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$dir/kubectl" "$dir/helm"
  (
    export PATH="$dir:$PATH" E2E_TMP="$dir/e2e" KUBECTL_LOG="$dir/kubectl.log"
    export CLUSTER=drycc-platform-e2e-test KUBECONFIG="$dir/kubeconfig"
    dump_diagnostics > "$dir/ci.out" 2>&1
  ) || return 1
  local artifacts="$dir/e2e/diagnostics"
  grep -q 'logs -l app=drycc-fluentbit --tail=100' "$dir/kubectl.log" || return 1
  grep -q 'logs -l app=drycc-fluentbit --previous --tail=100' "$dir/kubectl.log" || return 1
  grep -q 'get pods -l app=drycc-fluentbit -o json' "$dir/kubectl.log" || return 1
  grep -q 'logs -l app=drycc-quickwit-indexer --tail=100' "$dir/kubectl.log" || return 1
  grep -q 'logs -l app=drycc-quickwit-searcher --tail=100' "$dir/kubectl.log" || return 1
  grep -q 'fluentbit current line' "$artifacts/fluentbit-current.log" || return 1
  grep -q 'previous container is not found' "$artifacts/fluentbit-previous.log" || return 1
  grep -q 'OOMKilled' "$artifacts/fluentbit-pods.json" || return 1
  grep -q 'quickwit indexer line' "$artifacts/quickwit-indexer.log" || return 1
  grep -q 'quickwit searcher line' "$artifacts/quickwit-searcher.log" || return 1
  grep -q 'fluentbit current line' "$dir/ci.out" || return 1
  grep -q 'OOMKilled' "$dir/ci.out" || return 1
  grep -q 'quickwit indexer line' "$dir/ci.out" || return 1
  grep -q 'quickwit searcher line' "$dir/ci.out" || return 1
  if grep -q 'credential-must-not-be-printed' "$dir/ci.out" "$artifacts/fluentbit-pods.json"; then
    return 1
  fi
}

check "scenario_fluentbit_logs requires a UUID from a real BusyBox Pod log" \
  scenario_fluentbit_logs_queries_current_marker
check "scenario_fluentbit_logs prints the last Quickwit outcome before timeout" \
  scenario_fluentbit_logs_reports_last_search_before_timeout
check "dump_diagnostics collects bounded FluentBit and Quickwit failure evidence" \
  dump_diagnostics_collects_bounded_log_delivery_evidence

# ------------------------------------------------------ scale, RWX, and destroy

make_scale_destroy_sandbox() {
  local root=$1
  make_cli_scenario_sandbox "$root"
  cat > "$root/deployment.json" << 'EOF'
{"metadata":{"name":"e2eapp-web","generation":3},"spec":{"replicas":2},
 "status":{"observedGeneration":3,"updatedReplicas":2,"availableReplicas":2,"readyReplicas":2}}
EOF
  cat > "$root/pods.json" << 'EOF'
{"items":[
 {"metadata":{"name":"e2eapp-web-1","labels":{"app":"e2eapp","type":"web"}},
  "spec":{"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"data"}}],
  "containers":[{"name":"e2eapp-web","volumeMounts":[{"name":"data","mountPath":"/data"}]}]},
  "status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"e2eapp-web-2","labels":{"app":"e2eapp","type":"web"}},
  "spec":{"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"data"}}],
  "containers":[{"name":"e2eapp-web","volumeMounts":[{"name":"data","mountPath":"/data"}]}]},
  "status":{"conditions":[{"type":"Ready","status":"True"}]}}
]}
EOF
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'scale web=2 -a e2eapp') : > "$SANDBOX/scaled"; printf 'Scaling process types... done\n' ;;
  'destroy -a e2eapp --confirm e2eapp') : > "$SANDBOX/destroyed"; printf 'Destroying e2eapp... done\n' ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$KUBECTL_LOG"
case "$*" in
  '-n e2eapp get deployment e2eapp-web -o json')
    [ -f "$SANDBOX/scaled" ] || exit 1
    cat "$SANDBOX/deployment.json"
    ;;
  '-n e2eapp get pods -l app=e2eapp,type=web -o json')
    [ -f "$SANDBOX/scaled" ] || exit 1
    cat "$SANDBOX/pods.json"
    ;;
  '-n e2eapp get httproute e2eapp') [ ! -f "$SANDBOX/destroyed" ] ;;
  '-n e2eapp get gateway e2eapp') [ ! -f "$SANDBOX/destroyed" ] ;;
  'get namespace e2eapp') [ ! -f "$SANDBOX/destroyed" ] ;;
  '-n e2eapp exec e2eapp-web-1 -- sh -c '*) : > "$SANDBOX/written" ;;
  '-n e2eapp exec e2eapp-web-2 -- cat /data/drycc-platform-e2e-rwx-cross-pod')
    [ -f "$SANDBOX/written" ] || exit 1
    printf 'drycc-platform-e2e-rwx-cross-pod\n'
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh" "$root/kubectl"
}

app_web_replicas_ready_requires_two_ready_mounted_pods() {
  local root="$TEST_TMP/scale-ready"
  make_scale_destroy_sandbox "$root"
  export SANDBOX="$root" KUBECTL_LOG="$root/kubectl-calls"
  : > "$root/scaled"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=scale-destroy-rwx CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    app_web_replicas_ready e2eapp 2 || exit 1
  ) || return 1

  python3 - "$root/pods.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"] = data["items"][:1]
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=scale-destroy-rwx CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    if app_web_replicas_ready e2eapp 2; then exit 1; fi
    exit 0
  ) || return 1

  make_scale_destroy_sandbox "$root"
  export SANDBOX="$root" KUBECTL_LOG="$root/kubectl-calls"
  : > "$root/scaled"
  python3 - "$root/pods.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"][1]["spec"]["containers"][0]["volumeMounts"][0]["mountPath"] = "/elsewhere"
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=scale-destroy-rwx CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    if app_web_replicas_ready e2eapp 2; then exit 1; fi
    exit 0
  )
}

scenario_scale_destroy_rwx_proves_cross_pod_io_and_cleanup() {
  local root="$TEST_TMP/scenario-scale-destroy"
  make_scale_destroy_sandbox "$root"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=core E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=scale-destroy-rwx CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" KUBECTL_LOG="$root/kubectl-calls" SANDBOX="$root"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    platform_cli_endpoint() { printf 'platform_cli_endpoint\n' >> "$CALL_LOG"; }
    stop_port_forward() { printf 'stop_forward\n' >> "$CALL_LOG"; }
    scenario_scale_destroy_rwx || exit 1
  ) || return 1
  grep -qx 'cli scale web=2 -a e2eapp' "$root/calls" || return 1
  grep -qx 'cli destroy -a e2eapp --confirm e2eapp' "$root/calls" || return 1
  local write_line read_line
  write_line=$(grep -n 'exec e2eapp-web-1 -- sh -c' "$root/kubectl-calls" | cut -d: -f1)
  read_line=$(grep -n 'exec e2eapp-web-2 -- cat /data/drycc-platform-e2e-rwx-cross-pod' "$root/kubectl-calls" | cut -d: -f1)
  [ -n "$write_line" ] && [ -n "$read_line" ] || return 1
  [ "$write_line" -lt "$read_line" ] || return 1
  grep -qx 'writer=e2eapp-web-1' "$root/e2e/scale-destroy-rwx-rwx.txt" || return 1
  grep -qx 'reader=e2eapp-web-2' "$root/e2e/scale-destroy-rwx-rwx.txt" || return 1
  grep -qx 'marker=drycc-platform-e2e-rwx-cross-pod' "$root/e2e/scale-destroy-rwx-rwx.txt" || return 1
  [ -f "$root/destroyed" ]
}

check "app_web_replicas_ready requires exactly two Ready Pods with /data mounts" \
  app_web_replicas_ready_requires_two_ready_mounted_pods
check "scenario_scale_destroy_rwx writes across Pods and removes app routing" \
  scenario_scale_destroy_rwx_proves_cross_pod_io_and_cleanup

# ------------------------------------------------ extended umbrella and upgrade

generate_full_umbrella_retains_every_dependency_and_records_versions() {
  local dir="$TEST_TMP/gen-full-sandbox"
  local tmp="$TEST_TMP/gen-full-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp"
  (
    export PATH="$dir" E2E_TMP="$tmp" PROFILE=core
    generate_full_umbrella
  ) > /dev/null 2>&1 || return 1
  local name
  for name in builder imagebuilder controller fluentbit gateway quickwit valkey storage grafana database registry passport victoriametrics; do
    grep -qx -- "- name: $name" "$tmp/umbrella/Chart.yaml" || return 1
    ls "$tmp/umbrella/charts/$name"-*.tgz > /dev/null 2>&1 || return 1
  done
  grep -qx 'fluentbit-1.0.0.tgz' "$tmp/full-umbrella-resolved-charts.txt" || return 1
  grep -qx 'grafana-1.0.0.tgz' "$tmp/full-umbrella-resolved-charts.txt" || return 1
  grep -qx 'victoriametrics-1.0.0.tgz' "$tmp/full-umbrella-resolved-charts.txt" || return 1
  [ -f "$tmp/full-umbrella-dependency-list.txt" ]
}

upgrade_umbrella_reuses_the_generated_chart_and_runtime_values() {
  local dir="$TEST_TMP/umbrella-upgrade-sandbox"
  local tmp="$TEST_TMP/umbrella-upgrade-tmp"
  make_platform_sandbox "$dir"
  mkdir -p "$tmp/umbrella"
  : > "$tmp/umbrella/Chart.yaml"
  printf 'global:\n  certificateIssuer: selfSigned\npassport:\n  adminPassword: "unit-runtime-password"\n' \
    > "$tmp/values.yaml"
  chmod 600 "$tmp/values.yaml"
  (
    export PATH="$dir" E2E_TMP="$tmp" PROFILE=extended
    upgrade_umbrella
  ) > /dev/null 2>&1 || return 1
  grep -q "^helm upgrade drycc $tmp/umbrella -n drycc --values $tmp/values.yaml --wait --timeout 30m$" "$dir/helm.log" || return 1
  ! grep -q '^helm upgrade --install drycc ' "$dir/helm.log" || return 1
  ! grep -q '^helm template drycc ' "$dir/helm.log" || return 1
  [ ! -e "$tmp/images.txt" ] || return 1
  grep -qx '  adminPassword: "unit-runtime-password"' "$tmp/values.yaml" || return 1
  [ "$(stat -c %a "$tmp/values.yaml")" = 600 ] || return 1
  [ -f "$tmp/upgrade-helm-list.txt" ]
}

make_observability_sandbox() {
  local dir=$1
  make_platform_sandbox "$dir"
  cat > "$dir/workloads.json" << 'EOF'
{"items":[
 {"kind":"StatefulSet","metadata":{"name":"drycc-grafana","generation":1},
  "spec":{"replicas":1},"status":{"readyReplicas":1,"currentRevision":"rev-1","updateRevision":"rev-1"}},
 {"kind":"DaemonSet","metadata":{"name":"drycc-fluentbit"},
  "status":{"desiredNumberScheduled":1,"updatedNumberScheduled":1,"numberReady":1,"numberAvailable":1}},
 {"kind":"StatefulSet","metadata":{"name":"drycc-victoriametrics-vmagent"},
  "spec":{"replicas":1},"status":{"readyReplicas":1,"currentRevision":"rev-1","updateRevision":"rev-1"}},
 {"kind":"Deployment","metadata":{"name":"drycc-victoriametrics-vminsert","generation":1},
  "spec":{"replicas":1},"status":{"observedGeneration":1,"updatedReplicas":1,"availableReplicas":1}},
 {"kind":"Deployment","metadata":{"name":"drycc-victoriametrics-vmselect","generation":1},
  "spec":{"replicas":1},"status":{"observedGeneration":1,"updatedReplicas":1,"availableReplicas":1}},
 {"kind":"StatefulSet","metadata":{"name":"drycc-victoriametrics-vmstorage"},
  "spec":{"replicas":1},"status":{"readyReplicas":1,"currentRevision":"rev-1","updateRevision":"rev-1"}},
 {"kind":"DaemonSet","metadata":{"name":"drycc-node-exporter"},
  "status":{"desiredNumberScheduled":1,"updatedNumberScheduled":1,"numberReady":1,"numberAvailable":1}}
]}
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
[ "\$*" = '-n drycc get deployment,statefulset,daemonset -o json' ] || exit 64
cat "$dir/workloads.json"
EOF
  chmod +x "$dir/kubectl"
}

observability_components_ready_requires_named_and_healthy_workloads() {
  local dir="$TEST_TMP/observability-ready"
  make_observability_sandbox "$dir"
  (
    export PATH="$dir"
    observability_components_ready
  ) || return 1

  python3 - "$dir/workloads.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"] = [item for item in data["items"]
                 if item["metadata"]["name"] != "drycc-grafana"]
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if observability_components_ready; then exit 1; fi
    exit 0
  ) || return 1

  make_observability_sandbox "$dir"
  python3 - "$dir/workloads.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
for item in data["items"]:
    if item["metadata"]["name"] == "drycc-fluentbit":
        item["status"]["numberReady"] = 0
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if observability_components_ready; then exit 1; fi
    exit 0
  ) || return 1

  make_observability_sandbox "$dir"
  python3 - "$dir/workloads.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
for item in data["items"]:
    if item["metadata"]["name"] == "drycc-victoriametrics-vminsert":
        item["status"]["availableReplicas"] = 0
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if observability_components_ready; then exit 1; fi
    exit 0
  )
}

scenario_full_umbrella_upgrades_and_waits_for_observability() {
  local root="$TEST_TMP/scenario-full-umbrella"
  make_cli_scenario_sandbox "$root"
  (
    export E2E_TMP="$root/e2e" PROFILE=extended E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=full-umbrella CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    record() { printf '%s\n' "$1" >> "$root/calls"; }
    generate_full_umbrella() { record generate_full_umbrella; }
    preload_umbrella_images() { record preload_umbrella_images; }
    upgrade_umbrella() { record upgrade_umbrella; }
    wait_platform_ready() { record "wait_platform_ready $*"; }
    wait_for() { shift; "$@"; }
    observability_components_ready() { record observability_components_ready; }
    scenario_full_umbrella
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    generate_full_umbrella preload_umbrella_images upgrade_umbrella \
    'wait_platform_ready --allow-missing-controller-job' observability_components_ready)" ]
}

scenario_upgrade_preserves_readiness_and_cli_access_without_an_app() {
  local root="$TEST_TMP/scenario-upgrade"
  make_cli_scenario_sandbox "$root"
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  whoami) printf 'You are e2e at http://127.0.0.1:38080\n' ;;
  'apps list') printf 'ID WORKSPACE CREATED UPDATED\n' ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh"
  (
    export E2E_TMP="$root/e2e" PROFILE=extended E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=upgrade CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" DRYCC_ENDPOINT=http://127.0.0.1:38080
    export DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    upgrade_umbrella() { printf 'upgrade_umbrella\n' >> "$CALL_LOG"; }
    wait_platform_ready() { printf 'wait_platform_ready %s\n' "$*" >> "$CALL_LOG"; }
    platform_cli_endpoint() { printf 'platform_cli_endpoint\n' >> "$CALL_LOG"; }
    scenario_upgrade
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    upgrade_umbrella 'wait_platform_ready --allow-missing-controller-job' \
    platform_cli_endpoint \
    'cli whoami' 'cli apps list')" ] || return 1
  grep -q 'You are e2e ' "$root/e2e/upgrade-whoami.txt" || return 1
  grep -q 'ID WORKSPACE' "$root/e2e/upgrade-apps.txt"
}

check "generate_full_umbrella keeps every chart and records resolved versions" \
  generate_full_umbrella_retains_every_dependency_and_records_versions
check "upgrade_umbrella reuses the same chart and runtime values" \
  upgrade_umbrella_reuses_the_generated_chart_and_runtime_values
check "observability readiness requires every named component to be healthy" \
  observability_components_ready_requires_named_and_healthy_workloads
check "scenario_full_umbrella preloads, upgrades, and asserts observability" \
  scenario_full_umbrella_upgrades_and_waits_for_observability
check "scenario_upgrade checks readiness and CLI access without requiring an app" \
  scenario_upgrade_preserves_readiness_and_cli_access_without_an_app

# --------------------------------------------------------------- extended TLS

make_tls_sandbox() {
  local dir=$1
  make_platform_sandbox "$dir"
  cat > "$dir/gateway.json" << 'EOF'
{"metadata":{"name":"drycc-gateway"},
 "status":{"listeners":[{"name":"https-443","conditions":[
  {"type":"Accepted","status":"True"},{"type":"Programmed","status":"True"}]}]}}
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
printf 'kubectl %s\n' "\$*" >> "$dir/kubectl.log"
case "\$*" in
  '-n drycc get certificate drycc-tls -o jsonpath='*'Ready'*)
    printf '%s' "\${FAKE_CERTIFICATE_READY:-True}" ;;
  '-n drycc get secret drycc-tls -o jsonpath={.data.tls\.crt}')
    printf '%s' "\${FAKE_TLS_CRT-dGVzdC1jcnQ=}" ;;
  '-n drycc get secret drycc-tls -o jsonpath={.data.tls\.key}')
    printf '%s' "\${FAKE_TLS_KEY-dGVzdC1rZXk=}" ;;
  '-n drycc get gateway drycc-gateway -o json') cat "$dir/gateway.json" ;;
  'apply -f -') cat > "$dir/issuer.yaml" ;;
esac
exit 0
EOF
  chmod +x "$dir/kubectl"
}

enable_tls_preserves_credentials_and_uses_the_chart_issuer_wiring() {
  local dir="$TEST_TMP/tls-enable"
  local tmp="$TEST_TMP/tls-enable-tmp"
  make_tls_sandbox "$dir"
  mkdir -p "$tmp/umbrella"
  : > "$tmp/umbrella/Chart.yaml"
  printf 'global:\n  certificateIssuer: selfSigned\npassport:\n  adminPassword: "unit-runtime-password"\n' \
    > "$tmp/values.yaml"
  chmod 600 "$tmp/values.yaml"
  (
    export PATH="$dir" E2E_TMP="$tmp" PROFILE=extended
    enable_tls
  ) > /dev/null 2>&1 || return 1
  grep -qx '  certificateIssuer: acme' "$tmp/values.yaml" || return 1
  ! grep -q 'certificateIssuer: selfSigned' "$tmp/values.yaml" || return 1
  grep -qx '  adminPassword: "unit-runtime-password"' "$tmp/values.yaml" || return 1
  [ "$(stat -c %a "$tmp/values.yaml")" = 600 ] || return 1
  # Public ACME cannot become Ready on kind. The TLS upgrade must return after
  # applying the chart and running hooks so the test issuer can replace it.
  grep -q "^helm upgrade drycc $tmp/umbrella -n drycc --values $tmp/values.yaml --timeout 30m$" "$dir/helm.log" || return 1
  grep -qx 'kubectl -n drycc delete issuer drycc-issuer --ignore-not-found' "$dir/kubectl.log" || return 1
  grep -qx 'kubectl -n drycc delete certificaterequest,order -l cert-manager.io/certificate-name=drycc-tls --ignore-not-found' "$dir/kubectl.log" || return 1
  grep -qx 'kind: Issuer' "$dir/issuer.yaml" || return 1
  grep -qx '  name: drycc-issuer' "$dir/issuer.yaml" || return 1
  grep -qx '  selfSigned: {}' "$dir/issuer.yaml"
}

tls_assertions_require_certificate_secret_and_programmed_https() {
  local dir="$TEST_TMP/tls-status"
  make_tls_sandbox "$dir"
  (
    export PATH="$dir"
    certificate_ready || exit 1
    tls_secret_present || exit 1
    gateway_https_listener_programmed || exit 1
  ) || return 1
  (
    export PATH="$dir" FAKE_CERTIFICATE_READY=False
    if certificate_ready; then exit 1; fi
    exit 0
  ) || return 1
  (
    export PATH="$dir" FAKE_TLS_CRT=
    if tls_secret_present; then exit 1; fi
    exit 0
  ) || return 1
  python3 - "$dir/gateway.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["status"]["listeners"][0]["conditions"][1]["status"] = "False"
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir"
    if gateway_https_listener_programmed; then exit 1; fi
    exit 0
  )
}

scenario_tls_waits_for_certificate_secret_and_https_listener() {
  local root="$TEST_TMP/scenario-tls"
  make_cli_scenario_sandbox "$root"
  (
    export E2E_TMP="$root/e2e" PROFILE=extended E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=tls CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    record() { printf '%s\n' "$1" >> "$root/calls"; }
    enable_tls() { record enable_tls; }
    wait_for() { shift; "$@"; }
    certificate_ready() { record certificate_ready; }
    tls_secret_present() { record tls_secret_present; }
    platform_gateway_programmed() { record platform_gateway_programmed; }
    gateway_https_listener_programmed() { record gateway_https_listener_programmed; }
    kubectl() { :; }
    scenario_tls
  ) || return 1
  [ "$(cat "$root/calls")" = "$(printf '%s\n' \
    enable_tls certificate_ready tls_secret_present platform_gateway_programmed \
    gateway_https_listener_programmed)" ]
}

# ----------------------------------------------------------- extended failures

imagebuild_job_failed_requires_a_terminal_failed_condition() {
  local dir="$TEST_TMP/imagebuild-failed"
  mkdir -p "$dir"
  cat > "$dir/jobs.json" << 'EOF'
{"items":[
 {"metadata":{"name":"imagebuild-e2ebad-abc12345-deadbeef"},
  "status":{"conditions":[{"type":"Failed","status":"True"}],"failed":1}},
 {"metadata":{"name":"imagebuild-e2ebad-ffffffff-cafebabe"},
  "status":{"conditions":[{"type":"Complete","status":"True"}]}}
]}
EOF
  cat > "$dir/kubectl" << EOF
#!/usr/bin/env bash
[ "\$*" = '-n drycc get jobs -l heritage=drycc -o json' ] || exit 64
cat "$dir/jobs.json"
EOF
  chmod +x "$dir/kubectl"
  (
    export PATH="$dir:$PATH"
    imagebuild_job_failed e2ebad abc12345 || exit 1
    if imagebuild_job_failed e2ebad ffffffff; then exit 1; fi
    if imagebuild_job_failed e2ebad 00000000; then exit 1; fi
    exit 0
  ) || return 1
  python3 - "$dir/jobs.json" << 'PY'
import json
import sys
path = sys.argv[1]
data = json.load(open(path))
data["items"][0]["status"]["conditions"] = []
json.dump(data, open(path, "w"))
PY
  (
    export PATH="$dir:$PATH"
    if imagebuild_job_failed e2ebad abc12345; then exit 1; fi
    exit 0
  )
}

scenario_failure_rejects_bad_names_and_cleans_up_failed_build_app() {
  local root="$TEST_TMP/scenario-failure"
  make_cli_scenario_sandbox "$root"
  cp -R "$SCRIPT_DIR/sample-app" "$root/_tests/sample-app"
  local real_git
  real_git=$(command -v git)
  cat > "$root/_tests/cli.sh" << 'EOF'
#!/usr/bin/env bash
printf 'cli %s\n' "$*" >> "$CALL_LOG"
case "$*" in
  'create Invalid_App --no-remote')
    printf 'Error: unknown error (400): App name must start with an alphabetic character\n' >&2
    exit 1
    ;;
  'create e2ebad --no-remote') : > "$SANDBOX/namespace" ;;
  'keys add e2e '*) ;;
  'releases -a e2ebad')
    printf '%s\n' 'STATE VERSION CREATED SUMMARY' 'created v1 2026-12-07T13:13:42+08:00 e2e01 created initial release'
    ;;
  'destroy -a e2ebad --confirm e2ebad') : > "$SANDBOX/destroyed" ;;
  *) exit 64 ;;
esac
EOF
  cat > "$root/git" << EOF
#!/usr/bin/env bash
if [ "\${3:-}" = push ]; then
  printf 'git %s\n' "\$*" >> "\$CALL_LOG"
  shortsha=\$("$real_git" -C "\$2" rev-parse --short=8 HEAD) || exit 65
  printf '{"items":[{"metadata":{"name":"imagebuild-e2ebad-%s-deadbeef"},"status":{"conditions":[{"type":"Failed","status":"True"}],"failed":1}}]}\n' \
    "\$shortsha" > "$root/jobs.json"
  printf 'remote: build pod exited with code 1, stopping build\n' >&2
  printf 'error: failed to push some refs to ssh://git@127.0.0.1:32222/e2ebad.git\n' >&2
  exit 1
fi
exec "$real_git" "\$@"
EOF
  cat > "$root/timeout" << 'EOF'
#!/usr/bin/env bash
[ "$1" = 900 ] || exit 64
shift
"$@"
EOF
  cat > "$root/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$KUBECTL_LOG"
case "$*" in
  'get namespace e2ebad') [ -f "$SANDBOX/namespace" ] ;;
  '-n drycc get jobs -l heritage=drycc -o json') cat "$SANDBOX/jobs.json" ;;
  '-n drycc get job imagebuild-e2ebad-'*' -o jsonpath='*)
    printf 'True'
    ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$root/_tests/cli.sh" "$root/git" "$root/timeout" "$root/kubectl"
  (
    export PATH="$root:$PATH" E2E_TMP="$root/e2e" PROFILE=extended E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=failure CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" KUBECTL_LOG="$root/kubectl-calls" SANDBOX="$root"
    export DRYCC_ENDPOINT=http://127.0.0.1:38080 DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    push_base_image() { printf 'push_base_image %s\n' "$*" >> "$CALL_LOG"; }
    platform_cli_endpoint() { printf 'platform_cli_endpoint\n' >> "$CALL_LOG"; }
    start_tcp_port_forward() { printf 'tcp_forward %s\n' "$*" >> "$CALL_LOG"; }
    stop_port_forward() { printf 'stop_forward\n' >> "$CALL_LOG"; }
    dump_imagebuild_pod_logs() { printf 'dump_logs %s\n' "$*" >> "$CALL_LOG"; }
    app_destroyed() { [ -f "$root/destroyed" ]; }
    wait_for() { shift; "$@"; }
    scenario_failure
  ) || return 1
  grep -qx 'cli create Invalid_App --no-remote' "$root/calls" || return 1
  grep -qx 'cli create e2ebad --no-remote' "$root/calls" || return 1
  grep -qx 'push_base_image e2ebad' "$root/calls" || return 1
  [ "$(grep -c '^cli releases -a e2ebad$' "$root/calls")" -eq 2 ] || return 1
  grep -qx 'cli destroy -a e2ebad --confirm e2ebad' "$root/calls" || return 1
  grep -q '400' "$root/e2e/failure-invalid-create.txt" || return 1
  grep -q 'App name' "$root/e2e/failure-invalid-create.txt" || return 1
  grep -qx 'FROM 127.0.0.1:5555/e2ebad/e2ebad:base' "$root/e2e/app/Dockerfile" || return 1
  grep -qx 'RUN exit 1' "$root/e2e/app/Dockerfile" || return 1
  grep -q 'error: failed to push some refs' "$root/e2e/failure-git-push.log" || return 1
  grep -q 'build pod exited with code 1' "$root/e2e/failure-git-push.log" || return 1
  grep -Eq '^job=imagebuild-e2ebad-[0-9a-f]{8}-deadbeef failed=True$' "$root/e2e/failure-job.txt" || return 1
  cmp -s "$root/e2e/failure-releases-before.txt" "$root/e2e/failure-releases.txt" || return 1
  grep -Eq '^created[[:space:]]+v1[[:space:]]' "$root/e2e/failure-releases-before.txt" || return 1
  [ -f "$root/destroyed" ]
}

check "enable_tls preserves values and uses the chart issuer before test substitution" \
  enable_tls_preserves_credentials_and_uses_the_chart_issuer_wiring
check "TLS assertions require Certificate, Secret, and Programmed HTTPS listener" \
  tls_assertions_require_certificate_secret_and_programmed_https
check "scenario_tls waits for the complete certificate and HTTPS contract" \
  scenario_tls_waits_for_certificate_secret_and_https_listener
check "imagebuild_job_failed requires a terminal Failed condition" \
  imagebuild_job_failed_requires_a_terminal_failed_condition
check "scenario_failure covers API validation, build failure, no Release, and cleanup" \
  scenario_failure_rejects_bad_names_and_cleans_up_failed_build_app

# ------------------------------------------------------------- addons acceptance

scenario_addons_runs_isolated_install_and_cli_client() {
  local root="$TEST_TMP/scenario-addons"
  mkdir -p "$root/_tests" "$root/e2e"
  sed '$d' "$SCRIPT_DIR/platform-e2e.sh" > "$root/_tests/platform-e2e.sh"
  cp "$LIB" "$root/_tests/e2e_lib.sh"
  if [ -f "$SCRIPT_DIR/addons-e2e.sh" ]; then
    cp "$SCRIPT_DIR/addons-e2e.sh" "$root/_tests/addons-e2e.sh"
  fi
  (
    export E2E_TMP="$root/e2e" PROFILE=extended E2E_REUSE=0 E2E_KEEP=0
    export E2E_ONLY=addons CLUSTER=drycc-platform-e2e-test KUBECONFIG="$root/kubeconfig"
    export CALL_LOG="$root/calls" DRYCC_ENDPOINT=https://drycc.example.test:18443
    export DRYCC_TOKEN=unit-token DRYCC_WORKSPACE=e2e01
    export ADDONS_E2E_REGISTRY_NAMESPACE=tenant-registry
    export ADDONS_E2E_CHANNEL=tenant-addons/charts-preview
    # shellcheck source=/dev/null
    source "$root/_tests/platform-e2e.sh"
    log() { :; }
    cli_env() { printf 'cli_env\n' >> "$CALL_LOG"; }
    addons_e2e_start_registry() { printf 'start_registry\n' >> "$CALL_LOG"; }
    addons_e2e_build_and_push_charts() { printf 'build_push %s\n' "$*" >> "$CALL_LOG"; }
    addons_e2e_install_chart_stack() { printf 'install %s\n' "$*" >> "$CALL_LOG"; }
    platform_cli_endpoint() { printf 'platform_cli_endpoint\n' >> "$CALL_LOG"; }
    python3() { printf 'python3 %s\n' "$*" >> "$CALL_LOG"; }
    stop_port_forward() { printf 'stop_port_forward\n' >> "$CALL_LOG"; }
    scenario_addons
  ) || return 1
  cat > "$root/expected" << EOF
cli_env
start_registry
build_push oci://127.0.0.1:15000/tenant-addons/charts-preview
install oci://127.0.0.1:15000/tenant-addons/charts-preview oci://chart-registry.tenant-registry.svc:5000/tenant-addons/charts-preview
platform_cli_endpoint
python3 $root/_tests/addons_e2e_client.py --app e2eaddons --addon generic-e2e --workdir $root/e2e/addons-client --provider-repository oci://chart-registry.tenant-registry.svc:5000/tenant-addons/charts-preview
stop_port_forward
EOF
  diff -u "$root/expected" "$root/calls"
}

addons_e2e_client_toml_supports_complete_parameter_replacement() {
  PYTHONDONTWRITEBYTECODE=1 python3 - "$SCRIPT_DIR/addons_e2e_client.py" << 'PY'
import importlib.util
from pathlib import Path
import re
import sys
import tempfile
import tomllib

spec = importlib.util.spec_from_file_location("addons_e2e_client", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
journey = module.AddonJourney(
    "e2eaddons", "generic-e2e", Path(tempfile.mkdtemp()),
    provider_repository=(
        "oci://chart-registry.addons-e2e.svc:5000/"
        "drycc-addons/charts-testing"
    ),
)
assert journey.initial_public["env"] == {"e2eaddon": "present"}
assert journey.updated_public["replicas"] == 1
assert "env" not in journey.updated_public
assert journey.updated_xr["replicas"] == 1
assert "env" not in journey.updated_xr
initial = tomllib.loads(module.render_addon_toml(
    "generic-e2e", "docker.io/library/busybox", "1.37",
    replicas=2, env={"e2eaddon": "present"}, persistence_enabled=False))
parameters = initial["parameters"]
assert parameters["replicas"] == 2
assert parameters["env"] == {"e2eaddon": "present"}

def snake_to_camel(value):
    parts = value.split("_")
    return parts[0] + "".join(part.title() for part in parts[1:])

def camel_to_snake(value):
    value = re.sub(r"(.)([A-Z][a-z]+)", r"\1_\2", value)
    return re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", value).lower()

for key in parameters["env"]:
    assert camel_to_snake(snake_to_camel(key)) == key, key
assert parameters["command"] == ["sh", "-c", "sleep 3600"]
assert parameters["ports"][0]["container_port"] == 8080
assert parameters["service"]["ports"][0]["port"] == 8080
updated = tomllib.loads(module.render_addon_toml(
    "generic-e2e", "docker.io/library/busybox", "1.37",
    replicas=1, env=None, persistence_enabled=False))
parameters = updated["parameters"]
assert parameters["replicas"] == 1
assert "env" not in parameters
assert parameters["command"] == ["sh", "-c", "sleep 3600"]
assert parameters["image"] == {
    "repository": "docker.io/library/busybox", "tag": "1.37",
}
assert parameters["persistence"] == {"enabled": False}
assert parameters["service"]["ports"][0]["target_port"] == 8080
PY
}

addons_e2e_client_update_rejects_old_revision_and_workload() {
  PYTHONDONTWRITEBYTECODE=1 python3 - "$SCRIPT_DIR/addons_e2e_client.py" << 'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("addons_e2e_client", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
journey = object.__new__(module.AddonJourney)
journey.app = "e2eaddons"
journey.addon = "generic-e2e"
release = {
    "metadata": {"generation": 4},
    "spec": {"forProvider": {"values": {"instance": {"replicas": 1}}}},
    "status": {"atProvider": {"state": "deployed"}},
}
statefulset = {
    "metadata": {"generation": 2},
    "spec": {
        "replicas": 2,
        "template": {"spec": {"containers": [{
            "name": "generic",
            "env": [{"name": "e2eaddon", "value": "present"}],
        }]}},
    },
    "status": {
        "observedGeneration": 1,
        "replicas": 2,
        "currentReplicas": 2,
        "readyReplicas": 2,
    },
}
resources = {
    "releases.helm.m.crossplane.io": release,
    "statefulset": statefulset,
}
journey.resource_if_present = lambda resource, name, namespace=None: resources[resource]
revision = [3]
journey.deployed_helm_revision = lambda: revision[0]

class StaleTimeout(RuntimeError):
    pass

ready_calls = []
def wait_once(description, callback, timeout=600):
    if not callback():
        raise StaleTimeout(description)
    return True

journey.wait_until = wait_once
journey.wait_ready = lambda: ready_calls.append(True)
def wait_result():
    try:
        journey.wait_release_update(3)
    except StaleTimeout:
        return False
    return True

# Desired Release values and a deployed status are not a new deployment.
assert wait_result() is False
assert not ready_calls
# A new Helm revision still cannot succeed while the old workload is current.
revision[0] = 4
assert wait_result() is False
assert not ready_calls
statefulset["metadata"]["generation"] = 3
statefulset["spec"]["replicas"] = 1
statefulset["status"] = {
    "observedGeneration": 3,
    "replicas": 1,
    "currentReplicas": 1,
    "readyReplicas": 1,
}
# The removed value must also be absent from the new pod template.
assert wait_result() is False
assert not ready_calls
statefulset["spec"]["template"]["spec"]["containers"][0].pop("env")
assert wait_result() is True
assert ready_calls == [True]
PY
}

addons_e2e_client_honors_nondefault_provider_repository() {
  PYTHONDONTWRITEBYTECODE=1 python3 - "$SCRIPT_DIR/addons_e2e_client.py" << 'PY'
import importlib.util
from pathlib import Path
import sys
import tempfile

spec = importlib.util.spec_from_file_location("addons_e2e_client", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
repository = "oci://chart-registry.tenant-registry.svc:5000/tenant-addons/charts-preview"
journey = module.AddonJourney(
    "e2eaddons", "generic-e2e", Path(tempfile.mkdtemp()),
    provider_repository=repository,
)
instance = {
    "replicas": 2,
    "image": {"repository": "docker.io/library/busybox", "tag": "1.37"},
    "command": ["sh", "-c", "sleep 3600"],
    "imagePullPolicy": "IfNotPresent",
    "resources": module.PLAN_OVERRIDES["resources"],
    "persistence": {"enabled": False},
    "env": {"e2eaddon": "present"},
    "ports": [{"containerPort": 8080, "name": "http", "protocol": "TCP"}],
    "service": {
        "enabled": True,
        "type": "ClusterIP",
        "ports": [{
            "port": 8080, "targetPort": 8080,
            "name": "http", "protocol": "TCP",
        }],
    },
}
release = {
    "spec": {"forProvider": {
        "chart": {"name": "provider-helm", "repository": repository},
        "plainHTTP": True,
        "values": {"addon": "generic", "instance": instance},
    }},
    "status": {"atProvider": {"state": "deployed"}},
}
journey.kubectl_json = lambda *args: release
journey.assert_release(initial=True)
release["spec"]["forProvider"]["chart"]["repository"] = (
    "oci://chart-registry.addons-e2e.svc:5000/drycc-addons/charts-testing"
)
try:
    journey.assert_release(initial=True)
except AssertionError:
    pass
else:
    raise AssertionError("the default registry replaced the constructed override")
PY
}

addons_e2e_make_target_uses_platform_harness() {
  local out
  out=$(make -s -n -C "$SCRIPT_DIR/.." test-addons-e2e 2> /dev/null) || return 1
  [ "$out" = 'PROFILE=extended E2E_ONLY=install,seed-cli,addons _tests/platform-e2e.sh' ]
}

addons_e2e_packages_only_local_helm_charts_with_exact_versions() {
  local dir="$TEST_TMP/addons-packages"
  mkdir -p "$dir/bin" "$dir/e2e" \
    "$dir/api/_dist" "$dir/runtime/_dist" "$dir/provider-helm/_dist"
  cat > "$dir/versions.env" << 'EOF'
RUNTIME_VERSION=1.2.3-testing.7
API_VERSION=2.3.4-testing.8
PROVIDER_HELM_VERSION=3.4.5-testing.9
PROVIDER_AWS_VERSION=4.5.6-testing.10
PROVIDER_ALIYUN_VERSION=5.6.7-testing.11
EOF
  cat > "$dir/make" << 'EOF'
#!/usr/bin/env bash
printf 'make' >> "$CALL_LOG"
printf ' %s' "$@" >> "$CALL_LOG"
printf '\n' >> "$CALL_LOG"
[ "$1" = -C ] && [ "$3" = build ] || exit 64
case "$4" in CHART_VERSION=*) version=${4#CHART_VERSION=} ;; *) exit 65 ;; esac
name=${2##*/}
printf 'chart\n' > "$2/_dist/$name-$version.tgz"
EOF
  cat > "$dir/helm" << 'EOF'
#!/usr/bin/env bash
printf 'helm' >> "$CALL_LOG"
printf ' %s' "$@" >> "$CALL_LOG"
printf '\n' >> "$CALL_LOG"
[ "$1" = push ]
EOF
  chmod +x "$dir/make" "$dir/helm"
  (
    export PATH="$dir:$PATH" CALL_LOG="$dir/calls"
    export E2E_TMP="$dir/e2e" ADDONS_E2E_VERSIONS_FILE="$dir/versions.env"
    export ADDON_API_ROOT="$dir/api" ADDON_RUNTIME_ROOT="$dir/runtime"
    export ADDON_PROVIDER_HELM_ROOT="$dir/provider-helm"
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/addons-e2e.sh"
    addons_e2e_build_runtime_chart() {
      printf 'offline-runtime %s\n' "$1" >> "$CALL_LOG"
      ADDONS_E2E_RUNTIME_PACKAGE="$ADDON_RUNTIME_ROOT/_dist/runtime-$1.tgz"
      printf 'chart\n' > "$ADDONS_E2E_RUNTIME_PACKAGE"
    }
    addons_e2e_build_and_push_charts \
      oci://127.0.0.1:15000/drycc-addons/charts-testing
  ) || return 1
  cat > "$dir/expected" << EOF
offline-runtime 1.2.3-testing.7
make -C $dir/api build CHART_VERSION=2.3.4-testing.8
make -C $dir/provider-helm build CHART_VERSION=3.4.5-testing.9
helm push $dir/runtime/_dist/runtime-1.2.3-testing.7.tgz oci://127.0.0.1:15000/drycc-addons/charts-testing --plain-http
helm push $dir/api/_dist/api-2.3.4-testing.8.tgz oci://127.0.0.1:15000/drycc-addons/charts-testing --plain-http
helm push $dir/provider-helm/_dist/provider-helm-3.4.5-testing.9.tgz oci://127.0.0.1:15000/drycc-addons/charts-testing --plain-http
EOF
  diff -u "$dir/expected" "$dir/calls" || return 1
  if grep -Eq 'provider-(aws|aliyun)' "$dir/calls"; then
    return 1
  fi
}

make_addons_e2e_real_runtime_sandbox() {
  local dir=$1 pristine=$2 real_helm real_curl
  real_helm=$(command -v helm) || return 1
  real_curl=$(command -v curl) || return 1
  mkdir -p "$dir" "$dir/e2e" "$dir/home"
  : > "$dir/podman.log"
  : > "$dir/network.log"
  : > "$dir/upstream-proxy.log"
  cat > "$dir/podman" << 'EOF'
#!/usr/bin/env bash
printf 'podman %s\n' "$*" >> "$PODMAN_CALL_LOG"
case "$1" in
  image) [ "$2" = exists ] ;;
  run) tar -C "$PRISTINE_FIXTURES" -cf - . ;;
  *) exit 64 ;;
esac
EOF
  cat > "$dir/helm" << 'EOF'
#!/usr/bin/env bash
for argument in "$@"; do
  case "$argument" in
    http://*|https://*)
      printf '%s\n' "$argument" >> "$NETWORK_LOG"
      case "$argument" in
        http://127.0.0.1:*) ;;
        *) exit 97 ;;
      esac
      ;;
  esac
done
exec "$REAL_HELM" "$@"
EOF
  cat > "$dir/curl" << 'EOF'
#!/usr/bin/env bash
for argument in "$@"; do
  case "$argument" in
    http://*|https://*)
      printf '%s\n' "$argument" >> "$NETWORK_LOG"
      case "$argument" in
        http://127.0.0.1:*) ;;
        *) exit 97 ;;
      esac
      ;;
  esac
done
exec "$REAL_CURL" "$@"
EOF
  chmod +x "$dir/podman" "$dir/helm" "$dir/curl"
  printf '%s\n' "$real_helm" > "$dir/real-helm"
  printf '%s\n' "$real_curl" > "$dir/real-curl"
  printf '%s\n' "$pristine" > "$dir/pristine-fixtures"
}

run_addons_e2e_real_runtime_build() {
  local dir=$1 fixtures=$2
  (
    export PATH="$dir:$PATH" HOME="$dir/home"
    REAL_HELM="$(< "$dir/real-helm")"
    REAL_CURL="$(< "$dir/real-curl")"
    export REAL_HELM REAL_CURL
    export PODMAN_CALL_LOG="$dir/podman.log" NETWORK_LOG="$dir/network.log"
    PRISTINE_FIXTURES="$(< "$dir/pristine-fixtures")"
    export PRISTINE_FIXTURES
    export E2E_REPO_ROOT="$SCRIPT_DIR/.." E2E_TMP="$dir/e2e"
    export ADDON_RUNTIME_ROOT="$E2E_REPO_ROOT/../runtime"
    export ADDONS_E2E_RUNTIME_DEPENDENCIES="$fixtures"
    rm -f "$dir/upstream-proxy.port"
    python3 - "$dir/upstream-proxy.port" "$dir/upstream-proxy.log" << 'PY' &
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys

port_file, log_file = sys.argv[1:]
class BlockedProxy(BaseHTTPRequestHandler):
    def block(self):
        with open(log_file, "a", encoding="utf-8") as stream:
            stream.write(f"{self.command} {self.path}\n")
        self.send_error(599, "upstream network access is forbidden")
    do_CONNECT = block
    do_GET = block
    do_HEAD = block
    do_POST = block
    do_PUT = block
    do_DELETE = block
    do_PATCH = block
    do_OPTIONS = block
    def log_message(self, *args):
        pass

with ThreadingHTTPServer(("127.0.0.1", 0), BlockedProxy) as server:
    Path(port_file).write_text(str(server.server_port), encoding="utf-8")
    server.serve_forever()
PY
    upstream_proxy_pid=$!
    trap 'kill "$upstream_proxy_pid" 2> /dev/null || true
      wait "$upstream_proxy_pid" 2> /dev/null || true' EXIT
    wait_for 30 test -s "$dir/upstream-proxy.port" || return 1
    upstream_proxy="http://127.0.0.1:$(< "$dir/upstream-proxy.port")"
    export HTTP_PROXY="$upstream_proxy" HTTPS_PROXY="$upstream_proxy"
    export http_proxy="$upstream_proxy" https_proxy="$upstream_proxy"
    export NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost
    if "$REAL_CURL" -fsS --max-time 5 https://upstream.invalid/ \
      -o /dev/null 2> /dev/null; then
      return 1
    fi
    grep -q 'upstream.invalid' "$dir/upstream-proxy.log" || return 1
    : > "$dir/upstream-proxy.log"
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/addons-e2e.sh"
    addons_e2e_build_runtime_chart 1.2.3-testing.7
  )
}

addons_e2e_runtime_build_executes_real_offline_scripts() {
  local dir="$TEST_TMP/addons-runtime-real-offline"
  local fixtures="$SCRIPT_DIR/fixtures/runtime-dependencies"
  local version=1.2.3-testing.7
  make_addons_e2e_real_runtime_sandbox "$dir" "$fixtures" || return 1
  if ! run_addons_e2e_real_runtime_build "$dir" "$fixtures" \
    > "$dir/build.log" 2>&1; then
    tail -80 "$dir/build.log"
    return 1
  fi
  if [ -s "$dir/podman.log" ]; then
    cat "$dir/podman.log"
    return 1
  fi
  if [ -s "$dir/upstream-proxy.log" ]; then
    cat "$dir/upstream-proxy.log"
    return 1
  fi
  grep -q '^http://127\.0\.0\.1:[0-9]' "$dir/network.log" || return 1
  if grep -Ev '^http://127\.0\.0\.1:[0-9]+(/|$)' "$dir/network.log"; then
    return 1
  fi
  local artifact
  for artifact in \
    crossplane-2.5.0.tgz \
    pkg.crossplane.io_providers.yaml \
    pkg.crossplane.io_deploymentruntimeconfigs.yaml \
    pkg.crossplane.io_functions.yaml; do
    grep -E "$artifact: OK$" "$dir/build.log" || return 1
  done
  local package="$dir/e2e/runtime-offline/_dist/runtime-$version.tgz"
  [ -f "$package" ] || return 1
  helm show chart "$package" | grep -qx "version: $version" || return 1
  python3 - "$package" "$fixtures" << 'PY'
from pathlib import Path
import sys
import tarfile

package_path, fixture_root = sys.argv[1:]
fixture_root = Path(fixture_root)
with tarfile.open(package_path, "r:gz") as package:
    with tarfile.open(fixture_root / "crossplane-2.5.0.tgz", "r:gz") as upstream:
        for member in upstream.getmembers():
            if not member.isfile():
                continue
            target = f"runtime/charts/{member.name}"
            packaged = package.extractfile(target)
            original = upstream.extractfile(member)
            assert packaged is not None, f"missing packaged dependency file: {target}"
            assert original is not None
            assert packaged.read() == original.read(), target
    for name in (
        "pkg.crossplane.io_providers.yaml",
        "pkg.crossplane.io_deploymentruntimeconfigs.yaml",
        "pkg.crossplane.io_functions.yaml",
    ):
        packaged = package.extractfile(f"runtime/crds/{name}")
        assert packaged is not None, f"missing packaged discovery CRD: {name}"
        assert packaged.read() == (fixture_root / "crds" / name).read_bytes(), name
PY
  git -C "$SCRIPT_DIR/../../runtime" diff --exit-code -- \
    Makefile _scripts charts > /dev/null
}

addons_e2e_runtime_build_rejects_corrupted_tracked_inputs() {
  local dir="$TEST_TMP/addons-runtime-corrupted"
  local pristine="$SCRIPT_DIR/fixtures/runtime-dependencies"
  local corrupted="$dir/fixtures"
  mkdir -p "$dir"
  cp -a "$pristine" "$corrupted"
  printf '\n# corrupted acceptance input\n' \
    >> "$corrupted/crds/pkg.crossplane.io_providers.yaml"
  make_addons_e2e_real_runtime_sandbox "$dir" "$pristine" || return 1
  if run_addons_e2e_real_runtime_build "$dir" "$corrupted" \
    > "$dir/build.log" 2>&1; then
    printf 'corrupted runtime fixture unexpectedly produced a chart\n' >&2
    return 1
  fi
  grep -q 'pkg.crossplane.io_providers.yaml: FAILED' "$dir/build.log" || {
    tail -80 "$dir/build.log"
    return 1
  }
  if find "$dir/e2e" -type f -name 'runtime-1.2.3-testing.7.tgz' \
    -print -quit | grep -q .; then
    return 1
  fi
  [ ! -s "$dir/podman.log" ] && [ ! -s "$dir/upstream-proxy.log" ]
}

addons_e2e_install_uses_isolated_plain_http_and_helm_only() {
  local dir="$TEST_TMP/addons-install"
  mkdir -p "$dir/bin" "$dir/workflow/addons/values"
  touch "$dir/workflow/install-addons.sh" "$dir/workflow/addons/values/quickstart.yaml"
  cat > "$dir/versions.env" << 'EOF'
RUNTIME_VERSION=1.2.3
API_VERSION=2.3.4
PROVIDER_HELM_VERSION=3.4.5
EOF
  cat > "$dir/bash" << 'EOF'
#!/bin/sh
{
  printf 'ADDONS_CHARTS_URL=%s\n' "$ADDONS_CHARTS_URL"
  printf 'ADDONS_PLAIN_HTTP=%s\n' "$ADDONS_PLAIN_HTTP"
  printf 'ADDONS_PROVIDER_HELM_REPOSITORY=%s\n' "$ADDONS_PROVIDER_HELM_REPOSITORY"
  printf 'ADDONS_VERSIONS_FILE=%s\n' "$ADDONS_VERSIONS_FILE"
  printf 'arguments=%s\n' "$*"
} > "$CALL_LOG"
EOF
  chmod +x "$dir/bash"
  (
    export PATH="$dir:$PATH" CALL_LOG="$dir/calls"
    export E2E_REPO_ROOT="$dir/workflow" ADDONS_E2E_VERSIONS_FILE="$dir/versions.env"
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/addons-e2e.sh"
    addons_e2e_install_chart_stack \
      oci://127.0.0.1:15000/drycc-addons/charts-testing \
      oci://chart-registry.addons-e2e.svc:5000/drycc-addons/charts-testing
  ) || return 1
  cat > "$dir/expected" << EOF
ADDONS_CHARTS_URL=oci://127.0.0.1:15000/drycc-addons/charts-testing
ADDONS_PLAIN_HTTP=1
ADDONS_PROVIDER_HELM_REPOSITORY=oci://chart-registry.addons-e2e.svc:5000/drycc-addons/charts-testing
ADDONS_VERSIONS_FILE=$dir/versions.env
arguments=$dir/workflow/install-addons.sh --providers helm --values $dir/workflow/addons/values/quickstart.yaml
EOF
  diff -u "$dir/expected" "$dir/calls"
}

addons_e2e_registry_is_provisioned_and_cleaned_by_platform_cleanup() {
  local dir="$TEST_TMP/addons-registry"
  mkdir -p "$dir/bin" "$dir/e2e"
  cat > "$dir/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$CALL_LOG"
if [ "$1" = apply ]; then
  cat > "$MANIFEST_LOG"
fi
EOF
  chmod +x "$dir/kubectl"
  (
    export PATH="$dir:$PATH" CALL_LOG="$dir/calls" MANIFEST_LOG="$dir/manifest.yaml"
    export E2E_TMP="$dir/e2e" E2E_REUSE=1 E2E_KEEP=0
    export CLUSTER=drycc-platform-e2e-dev KUBECONFIG="$dir/kubeconfig"
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/addons-e2e.sh"
    log() { :; }
    kind_load_image() { printf 'kind_load_image %s\n' "$*" >> "$CALL_LOG"; }
    start_tcp_port_forward() { printf 'start_tcp_port_forward %s\n' "$*" >> "$CALL_LOG"; }
    stop_port_forward() { printf 'stop_port_forward\n' >> "$CALL_LOG"; }
    remove_platform_hostnames() { :; }
    wait_for() { shift; "$@"; }
    addons_e2e_registry_http_ready() { return 0; }
    addons_e2e_start_registry
    cleanup
  ) || return 1
  grep -qx 'kind_load_image docker.io/library/registry:2' "$dir/calls" || return 1
  grep -qx 'kubectl apply -f -' "$dir/calls" || return 1
  grep -qx 'kubectl -n addons-e2e wait --for=condition=Available deployment/chart-registry --timeout=5m' "$dir/calls" || return 1
  grep -qx 'start_tcp_port_forward addons-e2e service/chart-registry 15000 5000' "$dir/calls" || return 1
  grep -qx 'kubectl delete namespace addons-e2e --ignore-not-found --wait=true --timeout=120s' "$dir/calls" || return 1
  grep -q '^  name: chart-registry$' "$dir/manifest.yaml" || return 1
  grep -q '^  name: addons-e2e$' "$dir/manifest.yaml" || return 1
  grep -q 'image: docker.io/library/registry:2' "$dir/manifest.yaml" || return 1
  [ ! -e "$dir/e2e" ]
}

dump_diagnostics_collects_addon_evidence() {
  local dir="$TEST_TMP/dump-addons-diagnostics"
  mkdir -p "$dir/e2e"
  : > "$dir/kubeconfig"
  cat > "$dir/kubectl" << 'EOF'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$KUBECTL_LOG"
printf 'addon diagnostic: %s\n' "$*"
EOF
  cat > "$dir/helm" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$dir/kubectl" "$dir/helm"
  (
    export PATH="$dir:$PATH" E2E_TMP="$dir/e2e" KUBECTL_LOG="$dir/kubectl.log"
    export CLUSTER=drycc-platform-e2e-test KUBECONFIG="$dir/kubeconfig"
    dump_diagnostics > "$dir/ci.out" 2>&1
  ) || return 1
  local artifacts="$dir/e2e/diagnostics"
  grep -q 'get providers,functions,addonclasses,compositions,xrds' "$dir/kubectl.log" || return 1
  grep -q 'get releases.helm.m.crossplane.io -A -o yaml' "$dir/kubectl.log" || return 1
  grep -q 'get generic.addons.drycc.dev -A -o yaml' "$dir/kubectl.log" || return 1
  grep -q -- '-n crossplane-system logs deployment/crossplane --tail=100' "$dir/kubectl.log" || return 1
  grep -q -- '-n addons-e2e logs deployment/chart-registry --tail=100' "$dir/kubectl.log" || return 1
  grep -q 'addon diagnostic' "$artifacts/addons-resources.txt" || return 1
  grep -q 'addon diagnostic' "$artifacts/addons-releases.yaml" || return 1
  grep -q 'addon diagnostic' "$artifacts/addons-generic.yaml" || return 1
  grep -q 'addon diagnostic' "$artifacts/addons-crossplane.log" || return 1
  grep -q 'addon diagnostic' "$artifacts/addons-chart-registry.log"
}

check "scenario_addons runs isolated installation before the CLI journey" \
  scenario_addons_runs_isolated_install_and_cli_client
check "addons client update TOML removes fields but retains a valid workload" \
  addons_e2e_client_toml_supports_complete_parameter_replacement
check "addons update waits for a new Helm revision and current workload" \
  addons_e2e_client_update_rejects_old_revision_and_workload
check "addons client honors the constructed provider registry override" \
  addons_e2e_client_honors_nondefault_provider_repository
check "make test-addons-e2e selects only install, CLI seed, and addons" \
  addons_e2e_make_target_uses_platform_harness
check "addons acceptance packages exact local runtime/API/Helm charts only" \
  addons_e2e_packages_only_local_helm_charts_with_exact_versions
check "addons runtime packaging executes real offline dependency and build scripts" \
  addons_e2e_runtime_build_executes_real_offline_scripts
check "addons runtime packaging rejects corrupted fixtures without a chart" \
  addons_e2e_runtime_build_rejects_corrupted_tracked_inputs
check "addons acceptance installs Helm only from isolated plain-HTTP OCI" \
  addons_e2e_install_uses_isolated_plain_http_and_helm_only
check "addons registry uses the shared port-forward and cleanup lifecycle" \
  addons_e2e_registry_is_provisioned_and_cleaned_by_platform_cleanup
check "failure diagnostics collect bounded Addon and registry evidence" \
  dump_diagnostics_collects_addon_evidence

# --------------------------------------------------- infrastructure chart sources

# The infrastructure charts (Cilium, MetalLB, cert-manager) come from their
# upstream OCI registries, not from a cached copy in the Drycc registry. Each
# installer pins its chart version, honors an environment override, and routes
# through the Drycc path-style OCI mirror when INSTALL_DRYCC_MIRROR=cn.
production_infrastructure_chart_sources() {
  local install="$SCRIPT_DIR/../install.sh"
  grep -q 'CILIUM_VERSION="${CILIUM_VERSION:-1.20.6}"' "$install" || return 1
  grep -q 'METALLB_VERSION="${METALLB_VERSION:-0.16.2}"' "$install" || return 1
  grep -q 'CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.22.0}"' "$install" || return 1
  grep -q 'quay_charts_url=oci://m.drycc.dev/quay.io' "$install" || return 1
  grep -q 'quay_charts_url=oci://quay.io' "$install" || return 1
  grep -q 'helm_upgrade cilium "$CILIUM_CHARTS_URL/cilium" --version "$CILIUM_VERSION"' "$install" || return 1
  grep -q 'helm_upgrade metallb "$METALLB_CHARTS_URL/metallb" --version "$METALLB_VERSION"' "$install" || return 1
  grep -q 'helm_upgrade cert-manager "$CERT_MANAGER_CHARTS_URL/cert-manager" --version "$CERT_MANAGER_VERSION"' "$install" || return 1
  grep -q 'CILIUM_CHARTS_URL="${CILIUM_CHARTS_URL:-${quay_charts_url}/cilium/charts}"' "$install" || return 1
  grep -q 'METALLB_CHARTS_URL="${METALLB_CHARTS_URL:-${quay_charts_url}/metallb/chart}"' "$install" || return 1
  grep -q 'CERT_MANAGER_CHARTS_URL="${CERT_MANAGER_CHARTS_URL:-${quay_charts_url}/jetstack/charts}"' "$install" || return 1
  ! grep -q 'PROXY_CHARTS_URL' "$install"
}

# The component chart path is always the drycc Harbor project; no chart may be
# read from or pushed to the ownerless legacy charts/charts-testing project.
production_charts_never_use_the_legacy_project() {
  local install="$SCRIPT_DIR/../install.sh"
  grep -q 'DRYCC_CHARTS_URL=oci://registry.drycc.dev/drycc/' "$install" || return 1
  [ ! -f "$SCRIPT_DIR/../_scripts/generate_cache.sh" ] || return 1
  ! grep -q 'generate_cache.sh' "$SCRIPT_DIR/../.woodpecker/publish.yml"
}

check "infrastructure charts use pinned upstream OCI sources with the Drycc mirror" \
  production_infrastructure_chart_sources
check "no chart uses the ownerless legacy Harbor project" \
  production_charts_never_use_the_legacy_project

# --------------------------------------------------------------- extended CI

ci_pipeline_keeps_core_and_schedules_extended_for_tag_and_cron() {
  local dir="$TEST_TMP/ci-addon-source-bundles"
  mkdir -p "$dir/workflow/.woodpecker" "$dir/workflow/_tests"
  cp "$SCRIPT_DIR/../.woodpecker/e2e-linux.yml" "$dir/workflow/.woodpecker/"
  cp -a "$SCRIPT_DIR/fixtures" "$dir/workflow/_tests/fixtures"
  python3 - "$dir" << 'PY' || return 1
from pathlib import Path
import os
import shutil
import subprocess
import sys
import yaml

root = Path(sys.argv[1])
workflow = root / "workflow"
try:
    with (workflow / ".woodpecker/e2e-linux.yml").open(encoding="utf-8") as handle:
        pipeline = yaml.safe_load(handle)
    steps = {step["name"]: step for step in pipeline["steps"]}
    sources = steps["addon-sources"]
    assert sources["image"] == "bash"
    assert sources["when"]["event"] == ["push", "tag", "cron"]
    core = steps["e2e-smoke"]
    assert core["commands"] == ["PROFILE=core _tests/platform-e2e.sh"]
    assert core["depends_on"] == ["addon-sources"]
    assert core["when"]["event"] == ["push", "tag", "cron"]
    addons = steps["e2e-addons"]
    assert addons["commands"] == ["make test-addons-e2e"]
    assert addons["depends_on"] == ["e2e-smoke"]
    assert addons["when"]["event"] == ["push", "tag", "cron"]
    extended = steps["e2e-extended"]
    assert extended["commands"] == ["PROFILE=extended _tests/platform-e2e.sh"]
    assert extended["depends_on"] == ["e2e-addons"]
    assert extended["when"]["event"] == ["tag", "cron"]
    assert "push" not in extended["when"]["event"]
    assert pipeline["labels"] == {"type": "e2e"}

    environment = dict(os.environ)
    environment.update({
        "HOME": str(workflow / ".home"),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_ALLOW_PROTOCOL": "file",
    })
    for command in sources["commands"]:
        completed = subprocess.run(
            command, shell=True, cwd=workflow, env=environment,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, check=False,
        )
        print(f"$ {command}\n{completed.stdout}", end="")
        if completed.returncode:
            raise AssertionError(
                f"source provisioning exited {completed.returncode}: {command}"
            )
    expected = {
        "api": (
            "27054e27a38df986a09020f083db4260c9976daa",
            "charts/api/Chart.yaml",
        ),
        "runtime": (
            "e3b5a31839b6a66f085d5c63d9b40d5a13c9c52b",
            "charts/runtime/Chart.yaml",
        ),
        "provider-helm": (
            "bff1419a2ed79fbfeb3c873ee413c58c8d44ebd3",
            "charts/provider-helm/Chart.yaml",
        ),
    }
    for name, (revision, chart) in expected.items():
        checkout = root / name
        head = subprocess.check_output(
            ["git", "-C", str(checkout), "rev-parse", "HEAD"],
            env=environment, text=True,
        ).strip()
        assert head == revision, (name, head)
        symbolic = subprocess.run(
            ["git", "-C", str(checkout), "symbolic-ref", "-q", "HEAD"],
            env=environment, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, check=False,
        )
        assert symbolic.returncode == 1, f"{name} is not detached"
        assert (checkout / chart).is_file(), f"{name} chart is missing"
finally:
    shutil.rmtree(root)
assert not root.exists(), "temporary source workspace was not cleaned"
PY
  [ ! -e "$dir" ]
}

check "CI serializes smoke, Addon acceptance, and extended kind platforms" \
  ci_pipeline_keeps_core_and_schedules_extended_for_tag_and_cron

# ------------------------------------------------------------------- summary

printf '\n%d passed, %d failed\n' "$PASS" "$FAILED"
[ "$FAILED" -eq 0 ]