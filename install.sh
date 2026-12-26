#!/usr/bin/env bash
set -eo pipefail
shopt -s expand_aliases

# default vars
CHANNEL="${CHANNEL:-testing}"
GATEWAY_CLASS="eg"
ENVOY_GATEWAY_VERSION="${ENVOY_GATEWAY_VERSION:-v1.10.0}"
CLUSTER_CIDR=${CLUSTER_CIDR:-"10.42.0.0/16"}
SERVICE_CIDR=${SERVICE_CIDR:-"10.43.0.0/16"}
CERTIFICATE_ISSUER="${CERTIFICATE_ISSUER:-selfSigned}"
DRYCC_REGISTRY="${DRYCC_REGISTRY:-registry.drycc.dev}"
DRYCC_CHARTS_URL=oci://registry.drycc.dev/drycc/$([ "$CHANNEL" == "stable" ] && echo charts || echo charts-testing)

# Infrastructure charts come from their upstream OCI registries, pinned to an
# exact version so installs are reproducible. Helm has no registry-mirror
# mechanism (registries.yaml only affects containerd image pulls), so the China
# mirror is explicit, matching the Envoy Gateway chart selection below.
CILIUM_VERSION="${CILIUM_VERSION:-1.20.6}"
METALLB_VERSION="${METALLB_VERSION:-0.16.2}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.22.0}"
if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
  quay_charts_url=oci://m.drycc.dev/quay.io
else
  quay_charts_url=oci://quay.io
fi
CILIUM_CHARTS_URL="${CILIUM_CHARTS_URL:-${quay_charts_url}/cilium/charts}"
METALLB_CHARTS_URL="${METALLB_CHARTS_URL:-${quay_charts_url}/metallb/chart}"
CERT_MANAGER_CHARTS_URL="${CERT_MANAGER_CHARTS_URL:-${quay_charts_url}/jetstack/charts}"
CONTAINERD_RUNTIMES="${CONTAINERD_RUNTIMES:-runc}"
CONTAINERD_CONFIG_PATH="${CONTAINERD_CONFIG_PATH:-/var/lib/rancher/k3s/agent/etc/containerd}"
CONTAINERD_CONFIG_FILE="${CONTAINERD_CONFIG_PATH}/config.toml.tmpl"
REGISTRY_CONFIG_PATH="${REGISTRY_CONFIG_PATH:-/etc/rancher/k3s/}"
REGISTRY_CONFIG_FILE="${REGISTRY_CONFIG_PATH}/registries.yaml"

# initArch discovers the architecture for this system.
init_arch() {
  ARCH=$(uname -m)
  case $ARCH in
    aarch64) ARCH="arm64";;
    x86_64) ARCH="amd64";;
  esac
}

function clean_before_exit {
    local exit_code=$?
    rm -rf /tmp/drycc-values.yaml
    # delay before exiting on error, so stdout/stderr flushes through the logging system
    if [[ $exit_code -ne 0 ]]; then
      sleep 3
    fi
}
trap clean_before_exit EXIT
init_arch

urlencode() {
  # urlencode <string>

  old_lang=$LANG
  LANG=C

  old_lc_collate=$LC_COLLATE
  LC_COLLATE=C

  local length="${#1}"
  for (( i = 0; i < length; i++ )); do
      local c="${1:i:1}"
      case $c in
          [a-zA-Z0-9.~_-]) printf "$c" ;;
          *) printf '%%%02X' "'$c" ;;
      esac
  done

  LANG=$old_lang
  LC_COLLATE=$old_lc_collate
}

# get_latest_github_release fetches the latest GitHub release tag matching a regex pattern.
# Usage: get_latest_github_release <org/repo> <pattern>
#   org/repo  - GitHub organization and repository (e.g. "helm/helm")
#   pattern   - extended regex that the tag must match (e.g. "^v[0-9]+\.[0-9]+\.[0-9]+$")
# The function automatically selects the mirror URL based on INSTALL_DRYCC_MIRROR.
function get_latest_github_release {
  local repo="$1"
  local pattern="$2"
  local base_url
  local page=1
  local html tags canonical_tags matches
  local -A seen_tag_sets=()

  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]]; then
    base_url="https://mirrors.drycc.dev/${repo}"
  else
    base_url="https://github.com/${repo}"
  fi

  while true; do
    if ! html=$(curl -fLs "${base_url}/releases?page=${page}"); then
      return 1
    fi
    tags=$(printf '%s\n' "${html}" \
      | grep -o "href=\"/${repo}/releases/tag/[^\"]*\"" \
      | sed "s|href=\"/${repo}/releases/tag/||; s|\"$||" || true)
    if [[ -z "${tags}" ]]; then
      return 1
    fi
    canonical_tags=$(printf '%s\n' "${tags}" | sort)
    if [[ -n "${seen_tag_sets[${canonical_tags}]+seen}" ]]; then
      return 1
    fi
    seen_tag_sets["${canonical_tags}"]=1
    matches=$(printf '%s\n' "${tags}" \
      | grep -E "${pattern}" \
      | sort -Vr \
      | head -1 || true)
    if [[ -n "${matches}" ]]; then
      printf '%s\n' "${matches}"
      return 0
    fi
    page=$((page + 1))
  done
}

# install_helm downloads and installs the Helm CLI tool from the latest GitHub release.
function install_helm {
  echo -e "\\033[32m---> Start install helm\\033[0m"
  version=$(get_latest_github_release "helm/helm" "^v[0-9]+\.[0-9]+\.[0-9]+$")
  tar_name="helm-${version}-linux-${ARCH}.tar.gz"
  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
    helm_download_url="https://mirrors.drycc.dev/helm/${tar_name}"
  else
    helm_download_url="https://get.helm.sh/${tar_name}"
  fi
  curl -fsSL -o "${tar_name}" "${helm_download_url}"
  tar -zxvf "${tar_name}"
  mv "linux-${ARCH}/helm" /usr/local/bin/helm
  rm -rf "${tar_name}" "linux-${ARCH}"
  echo -e "\\033[32m---> helm install completed!\\033[0m"
}

# helm_clean_poisoned_cache removes helm repository cache entries whose
# content is an HTML page. A rate-limited or misbehaving mirror can serve
# an HTML error page with status 200; helm then caches it as chart
# content, and every retry reuses the bad file ("does not appear to be a
# gzipped archive; got 'text/html'"). Real charts are gzip data, so the
# first bytes never look like HTML. Best-effort, never fails.
function helm_clean_poisoned_cache {
  local cache_dir="${HELM_CACHE_HOME:-${XDG_CACHE_HOME:-${HOME:-/root}/.cache}/helm}/content"
  [ -d "${cache_dir}" ] || return 0
  find "${cache_dir}" -type f -name '*.chart' 2>/dev/null | while read -r f; do
    if head -c 256 "${f}" 2>/dev/null | grep -aqiE '<html|<!doctype html'; then
      rm -f "${f}" && echo -e "\\033[33m---> Warning: removed poisoned helm cache entry ${f} (mirror served HTML instead of the chart).\\033[0m"
    fi
  done
  return 0
}

# helm_upgrade wraps "helm upgrade --install" with retry logic and a default timeout.
# Usage: helm_upgrade <release> <chart> [helm-options...]
#   HELM_MAX_RETRIES    - max number of retry attempts (default: 3)
#   HELM_RETRY_INTERVAL - seconds between retries (default: 10)
# A default timeout of 10m0s is applied unless --timeout is explicitly passed.
# Retries clear poisoned chart cache entries first (see helm_clean_poisoned_cache).
function helm_upgrade {
  local max_retries=${HELM_MAX_RETRIES:-3}
  local retry_interval=${HELM_RETRY_INTERVAL:-10}
  local has_timeout=false
  for arg in "$@"; do
    if [[ "$arg" == "--timeout" ]]; then
      has_timeout=true
      break
    fi
  done
  local timeout_args=()
  if [[ "$has_timeout" == "false" ]]; then
    timeout_args=(--timeout 10m0s)
  fi
  helm_clean_poisoned_cache
  for (( attempt=1; attempt<=max_retries; attempt++ )); do
    if helm upgrade --install "$@" "${timeout_args[@]}"; then
      return 0
    fi
    if [[ $attempt -lt $max_retries ]]; then
      helm_clean_poisoned_cache
      echo -e "\\033[33m---> Warning: helm upgrade --install failed (attempt $attempt/$max_retries), retrying in ${retry_interval}s...\\033[0m"
      sleep "$retry_interval"
    fi
  done
  echo -e "\\033[31m---> Error: helm upgrade --install failed after $max_retries attempts\\033[0m"
  return 1
}

# cleanup_stale_cilium_bpf detaches Cilium BPF programs that previous
# cluster generations left attached: socket-LB cgroup programs AND tcx
# datapath programs (from/to_host, from/to_netdev, from_container,
# from/to_overlay). k3s-uninstall stops processes but never removes them,
# and the devices they sit on survive it - physical NICs persist, and
# cilium_host/cilium_net are not deleted either. k3s reassigns the same
# service VIPs on every rebuild (kube-dns 10.43.0.10), so a stale
# generation keeps rewriting connect() to dead pod IPs, and stacked stale
# tcx programs drop host<->pod and pod->Service traffic on the new
# cluster. Call this only when no live Cilium exists - the guards at both
# call sites ensure that. Best-effort: warns when bpftool is unavailable.
# Never returns non-zero (install.sh runs under set -e).
function cleanup_stale_cilium_bpf {
  if ! command -v bpftool >/dev/null 2>&1; then
    echo -e "\\033[33m---> Warning: bpftool not found, cannot clean stale Cilium BPF programs.\\033[0m"
    echo -e "\\033[33m---> If this machine ran a previous k3s cluster with Cilium, reboot it once\\033[0m"
    echo -e "\\033[33m---> before installing, or kube-dns may be hijacked by leftover BPF programs.\\033[0m"
    return 0
  fi
  local detached=0
  # Phase 1: modern Cilium attaches programs via bpf_link (cgroup and tcx);
  # the classic detach API cannot remove those ("failed to detach program").
  # bpftool link show prints a header line per link ("N: <type>  prog P")
  # followed by a detail line. cgroup links carry the cgroup on the detail
  # line ("cgroup_id C  attach_type T"), so they are emitted when that line
  # arrives; tcx links are fully identified by the header line.
  local link_id prog_id
  while read -r link_id prog_id; do
    if [[ -z "${link_id}" ]]; then continue; fi
    if bpftool prog show id "${prog_id}" 2>/dev/null | grep -q "name cil_"; then
      if bpftool link detach id "${link_id}" 2>/dev/null; then
        detached=$((detached + 1))
        echo -e "\\033[32m---> Detached stale Cilium BPF link ${link_id} (prog ${prog_id})\\033[0m"
      fi
    fi
  done < <(bpftool link show 2>/dev/null | awk '
    /^[0-9]+: (cgroup|tcx) +prog +[0-9]+/ {
      link_id = $1; sub(/:/, "", link_id)
      for (i = 1; i <= NF; i++) if ($i == "prog") prog_id = $(i + 1)
      if ($2 == "tcx") { print link_id, prog_id; pend = 0; next }
      pend = 1; next
    }
    pend && $1 == "cgroup_id" { print link_id, prog_id; pend = 0 }
  ')
  # Phase 2: older Cilium versions attach classically; this API works for
  # those and harmlessly fails for link-attached programs.
  # bpftool cgroup show prints "ID AttachType AttachFlags Name" + header,
  # but AttachFlags prints as an empty string when no flags are set, which
  # collapses the row to 3 columns - so parse with awk scanning fields for
  # the cil_* name instead of positional read.
  local attach_type prog_name
  while read -r prog_id attach_type prog_name; do
    if [[ -z "${prog_id}" ]]; then continue; fi
    if bpftool cgroup detach /sys/fs/cgroup "${attach_type}" id "${prog_id}" 2>/dev/null; then
      detached=$((detached + 1))
      echo -e "\\033[32m---> Detached stale Cilium BPF program ${prog_id} (${prog_name})\\033[0m"
    fi
  done < <(bpftool cgroup show /sys/fs/cgroup 2>/dev/null | awk '
    $1 ~ /^[0-9]+$/ {
      for (i = 3; i <= NF; i++) if ($i ~ /^cil_/) { print $1, $2, $i; break }
    }
  ')
  # The residual count must tolerate the same collapsed columns, and a
  # failing query (e.g. EPERM) must not abort the installer under set -e:
  # awk prints a number via END even on empty input, and || true keeps the
  # assignment benign.
  local remaining
  remaining=$(bpftool cgroup show /sys/fs/cgroup 2>/dev/null \
    | awk '{ for (i = 3; i <= NF; i++) if ($i ~ /^cil_/) { n++; break } } END { print n + 0 }') || true
  if [[ "${detached}" -gt 0 ]]; then
    echo -e "\\033[32m---> Removed ${detached} stale Cilium BPF program(s) from previous clusters.\\033[0m"
  fi
  if [[ "${remaining}" -gt 0 ]]; then
    echo -e "\\033[33m---> Warning: ${remaining} cil_ BPF program(s) still attached to the root cgroup.\\033[0m"
    echo -e "\\033[33m---> Reboot this node before installing to clear them completely.\\033[0m"
  fi
  return 0
}

# stale_cilium_cleanup_needed reports whether cleanup_stale_cilium_bpf
# should run before installing Cilium: true only when this node has no
# cilium helm release AND no running cilium agent. The agent check is the
# authoritative one: helm exit 1 covers both "release: not found" and
# transient failures (apiserver briefly unreachable), so only a live agent
# proves that live socket-LB programs must stay attached. When pgrep is
# unavailable the answer is "not needed" (never sweep blindly).
function stale_cilium_cleanup_needed {
  if ! command -v pgrep >/dev/null 2>&1; then
    return 1
  fi
  if command -v helm >/dev/null 2>&1 \
    && ! helm status cilium -n kube-system >/dev/null 2>&1 \
    && ! pgrep cilium-agent >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# configure_os tunes kernel parameters and OS settings for Kubernetes workloads.
# Includes: iptables cleanup, swap disable, BPF mount, sysctl overrides, CPU governor.
function configure_os {
  echo -e "\\033[32m---> Start configuring kernel parameters\\033[0m"
  if [[ "$(command -v iptables)" != "" ]] ; then
    iptables -F || echo -e "\\033[33m---> Warning: iptables -F failed, skipping (container environment?)\\033[0m"
    iptables -X || echo -e "\\033[33m---> Warning: iptables -X failed, skipping\\033[0m"
    iptables -F -t nat || echo -e "\\033[33m---> Warning: iptables -F -t nat failed, skipping\\033[0m"
    iptables -X -t nat || echo -e "\\033[33m---> Warning: iptables -X -t nat failed, skipping\\033[0m"
    iptables -P FORWARD ACCEPT || echo -e "\\033[33m---> Warning: iptables -P FORWARD ACCEPT failed, skipping\\033[0m"
  else
    echo -e "\\033[33m---> Warning: iptables does not exist, skipping iptables configuration...\\033[0m"
  fi
  swapoff -a 2>/dev/null || true
  sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab 2>/dev/null || true
  mount bpffs -t bpf /sys/fs/bpf 2>/dev/null || echo -e "\\033[33m---> Warning: mount bpffs failed, skipping (container environment?)\\033[0m"
  # Remove Cilium BPF residue from previous clusters before (re)installing
  # k3s. Guard: never run while a k3s of a live cluster is up - its Cilium
  # must stay attached. The k3s process comm is "k3s-server"/"k3s-agent",
  # so pgrep matches the substring (pgrep -x k3s matches nothing).
  local k3s_running=false
  if command -v pgrep >/dev/null 2>&1; then
    pgrep k3s >/dev/null 2>&1 && k3s_running=true
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet k3s 2>/dev/null && k3s_running=true
    systemctl is-active --quiet k3s-agent 2>/dev/null && k3s_running=true
  else
    k3s_running=true  # cannot verify: assume a live cluster, never detach
  fi
  if [[ "${k3s_running}" == "true" ]]; then
    echo -e "\\033[33m---> k3s is running; skipping stale Cilium BPF cleanup.\\033[0m"
  else
    cleanup_stale_cilium_bpf
  fi
  mkdir -p /etc/sysctl.d
  cat << EOF > /etc/sysctl.d/99-zzz-override-drycc.conf
fs.file-max = 2097152
fs.inotify.max_user_instances = 65535
fs.inotify.max_user_watches = 1048576
net.core.rmem_max = 2500000
EOF
  sysctl --system 2>/dev/null || echo -e "\\033[33m---> Warning: sysctl --system failed, skipping (container environment?)\\033[0m"

  cpufreq=$(ls /sys/devices/system/cpu/cpu*/cpufreq >/dev/null 2>&1 || echo "false")
  if [[ $cpufreq != "false" ]]; then
    for cpu in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
      echo performance > $cpu 2>/dev/null || true
    done
  fi
  echo -e "\\033[32m---> Configuring kernel parameters finish\\033[0m"
}

# install_crun_runtime downloads and installs the crun OCI runtime binary.
function install_crun_runtime {
  echo -e "\\033[32m---> Start install crun runtime\\033[0m"
  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
    crun_base_url="https://mirrors.drycc.dev/containers"
  else
    crun_base_url="https://github.com/containers"
  fi
  crun_version=$(get_latest_github_release "containers/crun" "^[0-9]+\.[0-9]+(\.[0-9]+)?(-rc[0-9]+)?$")
  crun_download_url=${crun_base_url}/crun/releases/download/${crun_version}/crun-${crun_version}-linux-${ARCH}
  curl -sfL "${crun_download_url}" -o /usr/local/bin/crun
  chmod a+rx /usr/local/bin/crun
  echo -e "\\033[32m---> crun runtime install completed!\\033[0m"
}

# install_kata_runtime downloads and installs the Kata Containers runtime-rs with Dragonball VMM.
# Dragonball is the built-in VMM for runtime-rs, providing lowest memory overhead and fastest startup.
# static_sandbox_resource_mgmt is enabled by default in the Dragonball configuration template.
# Requires PodOverhead configured in the RuntimeClass (see install_k3s_server).
function install_kata_runtime {
  echo -e "\\033[32m---> Start install kata runtime\\033[0m"
  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
    kata_base_url="https://mirrors.drycc.dev/kata-containers"
  else
    kata_base_url="https://github.com/kata-containers"
  fi

  kata_version=$(get_latest_github_release "kata-containers/kata-containers" "^[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?$")
  kata_package=kata-static-${kata_version}-${ARCH}.tar.zst
  kata_download_url=${kata_base_url}/kata-containers/releases/download/${kata_version}/${kata_package}

  curl -fL "${kata_download_url}" -o ${kata_package}
  tar -I zstd -xf ${kata_package} -C /
  # configure kata runtime for Dragonball VMM
  cp /opt/kata/share/defaults/kata-containers/runtime-rs/configuration-dragonball.toml \
    /opt/kata/share/defaults/kata-containers/runtime-rs/configuration.toml
  # enable static_sandbox_resource_mgmt for Dragonball VMM
  sed -i 's/static_sandbox_resource_mgmt = false/static_sandbox_resource_mgmt = true/g' \
    /opt/kata/share/defaults/kata-containers/runtime-rs/configuration.toml
  # create symlinks for containerd to find the kata runtime binaries
  ln -sf /opt/kata/runtime-rs/bin/containerd-shim-kata-v2 /usr/local/bin/containerd-shim-kata-v2
  ln -sf /opt/kata/runtime-rs/bin/kata-runtime /usr/local/bin/kata-runtime
  rm -rf ${kata_package}
  echo -e "\\033[32m---> Kata runtime install completed!\\033[0m"
}

# install_runtime configures containerd runtimes based on CONTAINERD_RUNTIMES.
# Supported values: "runc" (default), "crun", "kata". Multiple values can be comma-separated.
# Generates the containerd config template and installs the selected runtimes.
function install_runtime {
  readarray -d , -t containerd_runtimes <<<"$CONTAINERD_RUNTIMES"
  mkdir -p "${CONTAINERD_CONFIG_PATH}"
  if [[ "$CONTAINERD_RUNTIMES" =~ "crun" ]]; then
    containerd_default_runtime="crun"
  else
    containerd_default_runtime="runc"
  fi
  cat << EOF > "${CONTAINERD_CONFIG_FILE}"
{{ template "base" . }}

[plugins.cri.containerd]
  snapshotter = "overlayfs"
  default_runtime_name = "${containerd_default_runtime}"
  disable_snapshot_annotations = true
EOF

  for (( n=0; n < ${#containerd_runtimes[*]}; n++ ))
  do
    if [[ "${containerd_runtimes[n]}" == "kata" ]]; then
      install_kata_runtime
      cat << EOF >> "${CONTAINERD_CONFIG_FILE}"
[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata]
  runtime_type = "io.containerd.kata.v2"
  privileged_without_host_devices = true
  pod_annotations = ["io.katacontainers.*"]
  container_annotations = ["io.katacontainers.*"]
[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata.options]
  ConfigPath = "/opt/kata/share/defaults/kata-containers/runtime-rs/configuration.toml"
EOF
    elif [[ "${containerd_runtimes[n]}" == "crun" ]]; then
      install_crun_runtime
      cat << EOF >> "${CONTAINERD_CONFIG_FILE}"
[plugins.cri.containerd.runtimes.crun]
  runtime_type = "io.containerd.runc.v2"
[plugins.cri.containerd.runtimes.crun.options]
  SystemdCgroup = true
EOF
    else
      cat << EOF >> "${CONTAINERD_CONFIG_FILE}"
[plugins.cri.containerd.runtimes.runc]
  runtime_type = "io.containerd.runc.v2"
[plugins.cri.containerd.runtimes.runc.options]
  SystemdCgroup = true
EOF
    fi
  done
}

# configure_registry writes container registry mirror configuration for k3s/containerd.
# Only applies when INSTALL_DRYCC_MIRROR is set to "cn".
# One host, m.drycc.dev, serves every upstream through its registry path segment
# (https://m.drycc.dev/v2/<registry>/...). K3s rewrites never apply to the implicit
# default endpoint, so the upstream registry remains the untouched fallback.
function configure_registry {
  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]]; then
    mkdir -p "${REGISTRY_CONFIG_PATH}"
    cat << 'EOF' > "${REGISTRY_CONFIG_FILE}"
mirrors:
  docker.io:
    endpoint:
    - "https://m.drycc.dev"
    rewrite:
      "^(.*)$": "docker.io/$1"
  quay.io:
    endpoint:
    - "https://m.drycc.dev"
    rewrite:
      "^(.*)$": "quay.io/$1"
  gcr.io:
    endpoint:
    - "https://m.drycc.dev"
    rewrite:
      "^(.*)$": "gcr.io/$1"
  registry.k8s.io:
    endpoint:
    - "https://m.drycc.dev"
    rewrite:
      "^(.*)$": "registry.k8s.io/$1"
  ghcr.io:
    endpoint:
    - "https://m.drycc.dev"
    rewrite:
      "^(.*)$": "ghcr.io/$1"
EOF
  fi
}

function configure_kubeconfig {
  if [[ -f /etc/rancher/k3s/k3s.yaml ]] ; then
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
  fi
}

# configure_k3s_mirrors selects the k3s install URL based on INSTALL_DRYCC_MIRROR.
function configure_k3s_mirrors {
  echo -e "\\033[32m---> Start configuring k3s mirrors\\033[0m"
  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
    INSTALL_K3S_MIRROR="${INSTALL_DRYCC_MIRROR}"
    k3s_install_url="https://mirrors.drycc.dev/get-k3s/"
    export INSTALL_K3S_MIRROR
  else
    k3s_install_url="https://get.k3s.io"
  fi
  echo -e "\\033[32m---> Configuring k3s mirrors finish\\033[0m"
}

# install_k3s_server installs and bootstraps a k3s server (control plane) node.
# Configures OS, runtimes, kubectl, registry mirrors, then installs k3s with
# embedded registry, Cilium CNI, and registers RuntimeClass resources.
# k3s 1.37+ auto-deploys Gateway API CRDs (standard channel) via its bundled
# helm controller; they are disabled here because install_gateway manages the
# Gateway API CRDs itself (standard channel, rendered from the EG CRDs chart
# and applied with kubectl server-side apply).
# For Kata runtime, PodOverhead is configured (130Mi memory, 250m CPU)
# to enable sandbox_cgroup_only=true with Dragonball VMM.
function install_k3s_server {
  configure_os
  install_runtime
  configure_registry
  configure_k3s_mirrors
  INSTALL_K3S_EXEC="server ${INSTALL_K3S_EXEC} --embedded-registry --flannel-backend=none --disable-network-policy --disable=traefik --disable=servicelb --disable=gateway-api-crd --disable-kube-proxy --cluster-cidr=${CLUSTER_CIDR} --service-cidr=${SERVICE_CIDR}"
  if [[ -n "${K3S_DATA_DIR}" ]] ; then
    INSTALL_K3S_EXEC="$INSTALL_K3S_EXEC --data-dir=${K3S_DATA_DIR}/rancher/k3s"
  fi
  if [[ -z "${K3S_URL}" ]] ; then
    INSTALL_K3S_EXEC="$INSTALL_K3S_EXEC --cluster-init"
  fi
  curl -sfL "${k3s_install_url}" |INSTALL_K3S_EXEC="$INSTALL_K3S_EXEC" sh -s -

  configure_kubeconfig

  readarray -d , -t containerd_runtimes <<<"$CONTAINERD_RUNTIMES"
  for (( n=0; n < ${#containerd_runtimes[*]}; n++ ))
  do
    if [[ "${containerd_runtimes[n]}" == "kata" ]]; then
      kubectl apply -f - <<EOF
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: ${containerd_runtimes[n]}
handler: ${containerd_runtimes[n]}
overhead:
  podFixed:
    memory: "130Mi"
    cpu: "250m"
EOF
    else
      kubectl apply -f - <<EOF
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: ${containerd_runtimes[n]}
handler: ${containerd_runtimes[n]}
EOF
    fi
  done
}

# install_k3s_agent installs and joins a k3s agent (worker) node to an existing cluster.
function install_k3s_agent {
  configure_os
  install_runtime
  configure_registry
  configure_k3s_mirrors
  if [[ -n "${K3S_DATA_DIR}" ]] ; then
    INSTALL_K3S_EXEC="$INSTALL_K3S_EXEC --data-dir=${K3S_DATA_DIR}/rancher/k3s"
  fi
  curl -sfL "${k3s_install_url}" |INSTALL_K3S_EXEC="$INSTALL_K3S_EXEC" sh -s -
  configure_kubeconfig
}

# check_metallb validates that METALLB_CONFIG_FILE exists if it is set.
function check_metallb {
  if [[ "${METALLB_CONFIG_FILE}" && ! -f "${METALLB_CONFIG_FILE}" ]] ; then
    echo -e "\\033[33m---> The path ${METALLB_CONFIG_FILE} does not exist...\\033[0m"
    exit 1
  fi
}

# check_juicefs validates that JUICEFS_CONFIG_FILE exists if it is set.
function check_juicefs {
  if [[ "${JUICEFS_CONFIG_FILE}" && ! -f "${JUICEFS_CONFIG_FILE}" ]] ; then
    echo -e "\\033[33m---> The path ${JUICEFS_CONFIG_FILE} does not exist...\\033[0m"
    exit 1
  fi
}

# install_juicefs deploys the JuiceFS CSI driver with a TiKV metadata cluster.
# Usage: install_juicefs [helm-options...]
#   JUICEFS_CONFIG_FILE - path to a custom manifest that replaces the generated
#   metadata cluster, JuiceFS Secret, StorageClass, and bucket creation; when
#   unset, the installer generates a manifest backed by the platform's RustFS.
function install_juicefs {
  check_juicefs
  options=${1:-""}
  echo -e "\\033[32m---> Start install juicefs...\\033[0m"
  kubectl create namespace juicefs-system >/dev/null 2>&1 || true

  # JuiceFS CSI driver: no chart-managed StorageClass, no dashboard
  helm repo add juicefs https://mirrors.drycc.dev/juicefs-charts
  helm repo update
  helm_upgrade juicefs-csi-driver juicefs/juicefs-csi-driver \
    --set dashboard.enabled=false \
    --namespace juicefs-system \
    --create-namespace $options --wait

  # TiDB Operator v2 from the mirrored GitHub release assets
  version=$(get_latest_github_release "pingcap/tidb-operator" "^v2\.[0-9]+\.[0-9]+$")
  kubectl apply --server-side -f "https://mirrors.drycc.dev/pingcap/tidb-operator/releases/download/${version}/tidb-operator.crds.yaml"
  kubectl apply --server-side -f "https://mirrors.drycc.dev/pingcap/tidb-operator/releases/download/${version}/tidb-operator.yaml"

  if [[ -n "${JUICEFS_CONFIG_FILE}" ]] ; then
    kubectl apply --server-side -f "${JUICEFS_CONFIG_FILE}"
    echo -e "\\033[32m---> JuiceFS install completed (custom manifest)!\\033[0m"
    return
  fi

  # Metadata cluster: replicas follow the count of Ready nodes, but only
  # ever scale up — never shrink a healthy cluster whose node count dipped
  # transiently (node reboot, upgrade).
  ready_nodes=$(kubectl get nodes --no-headers | awk '$2 ~ /^Ready/ {n++} END {print n+0}')
  if [[ ${ready_nodes} -ge 3 ]] ; then
    pd_replicas=3 ; tikv_replicas=3
  else
    pd_replicas=1 ; tikv_replicas=1
  fi
  pd_current=$(kubectl get pdgroup juicefs-meta-pd --namespace juicefs-system -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)
  tikv_current=$(kubectl get tikvgroup juicefs-meta-tikv --namespace juicefs-system -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)
  if [[ ${pd_current} =~ ^[0-9]+$ && ${pd_current} -gt ${pd_replicas} ]] ; then
    pd_replicas=${pd_current}
  fi
  if [[ ${tikv_current} =~ ^[0-9]+$ && ${tikv_current} -gt ${tikv_replicas} ]] ; then
    tikv_replicas=${tikv_current}
  fi

  kubectl apply -f - <<EOF
apiVersion: core.pingcap.com/v1alpha1
kind: Cluster
metadata:
  name: juicefs-meta
  namespace: juicefs-system
spec: {}
---
apiVersion: core.pingcap.com/v1alpha1
kind: PDGroup
metadata:
  name: juicefs-meta-pd
  namespace: juicefs-system
spec:
  cluster:
    name: juicefs-meta
  replicas: ${pd_replicas}
  template:
    spec:
      version: v8.5.8
      volumes:
      - name: data
        mounts:
        - type: data
        storage: 20Gi
---
apiVersion: core.pingcap.com/v1alpha1
kind: TiKVGroup
metadata:
  name: juicefs-meta-tikv
  namespace: juicefs-system
spec:
  cluster:
    name: juicefs-meta
  replicas: ${tikv_replicas}
  template:
    spec:
      version: v8.5.8
      volumes:
      - name: data
        mounts:
        - type: data
        storage: 100Gi
EOF

  # Wait for the metadata pods. Scope the wait to the operator's pods:
  # completed Job pods never report Ready and hang an unscoped wait on
  # re-runs. Wait for the pods to exist first, because kubectl wait fails
  # outright while nothing matches (operator has not created them yet).
  for (( i=0; i<30; i++ )); do
    [[ -n "$(kubectl get pods --namespace juicefs-system --selector=pingcap.com/cluster=juicefs-meta -o name 2>/dev/null)" ]] && break
    sleep 2
  done
  kubectl wait --namespace juicefs-system --for=condition=Ready pod \
    --selector=pingcap.com/cluster=juicefs-meta --timeout=600s

  # discover the PD service the TiKV metaurl points at
  pd_service=$(kubectl get svc --namespace juicefs-system -o name | grep -- '-pd' | head -1 | cut -d/ -f2 || true)
  if [[ -z "${pd_service}" ]] ; then
    echo -e "\\033[33m---> PD service not found for the JuiceFS metadata cluster...\\033[0m"
    exit 1
  fi

  # bucket on the platform's RustFS, credentials read from the live Secret
  accesskey=$(kubectl --namespace drycc get secret storage-creds -o jsonpath='{.data.accesskey}' | base64 -d)
  secretkey=$(kubectl --namespace drycc get secret storage-creds -o jsonpath='{.data.secretkey}' | base64 -d)
  if [[ -z "${accesskey}" || -z "${secretkey}" ]] ; then
    echo -e "\\033[33m---> The storage-creds secret is missing or has empty credentials...\\033[0m"
    echo -e "\\033[33m---> Run install_drycc first, or check the storage component...\\033[0m"
    exit 1
  fi
  # a failed Job has an immutable spec and cannot be re-applied: remove it
  # so retries get a fresh Job
  kubectl --namespace juicefs-system delete job juicefs-create-bucket --ignore-not-found >/dev/null
  kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: juicefs-create-bucket
  namespace: juicefs-system
spec:
  backoffLimit: 3
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: rclone
        image: ghcr.io/rclone/rclone:1.76.1
        command: ["sh", "-c", "rclone mkdir rustfs:${JUICEFS_BUCKET:-juicefs}"]
        env:
        - name: RCLONE_CONFIG_RUSTFS_TYPE
          value: s3
        - name: RCLONE_CONFIG_RUSTFS_PROVIDER
          value: Other
        - name: RCLONE_CONFIG_RUSTFS_ENV_AUTH
          value: "false"
        - name: RCLONE_CONFIG_RUSTFS_ACCESS_KEY_ID
          value: "${accesskey}"
        - name: RCLONE_CONFIG_RUSTFS_SECRET_ACCESS_KEY
          value: "${secretkey}"
        - name: RCLONE_CONFIG_RUSTFS_ENDPOINT
          value: http://drycc-storage.drycc.svc:9000
        - name: RCLONE_CONFIG_RUSTFS_FORCE_PATH_STYLE
          value: "true"
EOF
  kubectl wait --namespace juicefs-system --for=condition=complete job/juicefs-create-bucket --timeout=120s

  kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: juicefs-secret
  namespace: juicefs-system
  labels:
    juicefs.com/validate-secret: "true"
type: Opaque
stringData:
  name: jfs
  metaurl: tikv://${pd_service}.juicefs-system.svc:2379
  storage: s3
  bucket: http://drycc-storage.drycc.svc:9000/${JUICEFS_BUCKET:-juicefs}
  access-key: ${accesskey}
  secret-key: ${secretkey}
  format-options: trash-days=0
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: juicefs
provisioner: csi.juicefs.com
reclaimPolicy: Delete
allowVolumeExpansion: true
volumeBindingMode: Immediate
parameters:
  csi.storage.k8s.io/provisioner-secret-name: juicefs-secret
  csi.storage.k8s.io/provisioner-secret-namespace: juicefs-system
  csi.storage.k8s.io/node-publish-secret-name: juicefs-secret
  csi.storage.k8s.io/node-publish-secret-namespace: juicefs-system
  pathPattern: "\${.pvc.namespace}-\${.pvc.name}"
EOF
  echo -e "\\033[32m---> JuiceFS install completed!\\033[0m"
}

# install_network deploys Cilium as the CNI with kube-proxy replacement and BPF masquerade.
# Usage: install_network [helm-options...]
#
# Best practices for production optimization:
# 1. Jumbo frames, change MTU(9000).
# 2. Big tcp, enableIPv6BIGTCP/enableIPv4BIGTCP.
# 3. Set `routingMode=native` and `ipv4NativeRoutingCIDR`.
# 4. Change `loadBalancer.mode` to dsr(requires `routingMode=native`).
# 5. Set `loadBalancer.acceleration=native`(requires hardware support).
#
# The following is a general configuration without optimization.
function install_network() {
  options=${1:-""}
  echo -e "\\033[32m---> Start install network...\\033[0m"
  # Remove Cilium BPF residue from previous clusters before installing
  # Cilium. Guard: live Cilium must keep its programs attached - see
  # stale_cilium_cleanup_needed (cilium helm release OR running cilium
  # agent; also covers the idempotent upgrade path).
  if stale_cilium_cleanup_needed; then
    cleanup_stale_cilium_bpf
  fi
  kubernetes_service_host=$(ip -o route get 8.8.8.8 2>/dev/null | sed -n 's/.*src \([0-9.]\+\).*/\1/p')
  if [[ -z "$kubernetes_service_host" ]]; then
    kubernetes_service_host=$(ip -o route get default 2>/dev/null | sed -n 's/.*src \([0-9.]\+\).*/\1/p')
  fi
  helm_upgrade cilium "$CILIUM_CHARTS_URL/cilium" --version "$CILIUM_VERSION" \
    --set endpointHealthChecking.enabled=false \
    --set healthChecking=false \
    --set operator.replicas=1 \
    --set sysctlfix.enabled=true \
    --set bpf.masquerade=true \
    --set bandwidthManager.enabled=true \
    --set bandwidthManager.bbr=true \
    --set kubeProxyReplacement=true \
    --set hubble.enabled=false \
    --set hostPort.enabled=true \
    --set k8sServiceHost=${KUBERNETES_SERVICE_HOST:-$kubernetes_service_host} \
    --set k8sServicePort=${KUBERNETES_SERVICE_PORT:-6443} \
    --set prometheus.enabled=true \
    --set operator.prometheus.enabled=true \
    --set envoy.enabled=false \
    --set ipam.operator.clusterPoolIPv4MaskSize=${CLUSTER_POOL_IPV4_MASK_SIZE:-24} \
    --set ipam.operator.clusterPoolIPv4PodCIDRList=${CLUSTER_POOL_IPV4_PODCIDR_LIST:-10.0.0.0/8} \
    --namespace kube-system $options --wait
  echo -e "\\033[32m---> Network install completed!\\033[0m"
}

# install_metallb deploys MetalLB for LoadBalancer service support with L2 advertisement.
# Usage: install_metallb [helm-options...]
#   METALLB_CONFIG_FILE - path to a custom IPAddressPool/L2Advertisement manifest;
#                         uses a default 192.168.254.0/24 pool if unset.
function install_metallb() {
  check_metallb
  options=${1:-""}
  echo -e "\\033[32m---> Start install metallb...\\033[0m"
  helm_upgrade metallb "$METALLB_CHARTS_URL/metallb" --version "$METALLB_VERSION" \
    --namespace metallb \
    --create-namespace $options --wait

  if [[ -z "${METALLB_CONFIG_FILE}" ]] ; then
    echo -e "\\033[32m---> Metallb using the default configuration.\\033[0m"
    kubectl apply -n metallb -f - <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: default
spec:
  addresses:
  - 192.168.254.0/24

---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: drycc-l2-advertisement
  namespace: metallb
spec:
  ipAddressPools:
  - default
EOF
  else
    kubectl apply -n metallb -f ${METALLB_CONFIG_FILE}
  fi
  echo -e "\\033[32m---> Metallb install completed!\\033[0m"
}

# install_gateway deploys Envoy Gateway as the Gateway API implementation.
# Installs: Gateway API standard-channel CRDs + Envoy Gateway CRDs (rendered
# from the envoy-gateway-crds chart, applied with kubectl server-side apply),
# and the Envoy Gateway controller in GatewayNamespace mode (one Envoy
# dataplane per Gateway, in the Gateway's own namespace).
# Usage: install_gateway [helm-options...]
function install_gateway() {
  options=${1:-""}
  echo -e "\\033[32m---> Start install gateway...\\033[0m"
  # Official EG charts; helm has no registry-mirror mechanism (registries.yaml
  # only affects containerd image pulls), so the China mirror is explicit.
  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
    eg_charts_url=oci://m.drycc.dev/docker.io/envoyproxy
  else
    eg_charts_url=oci://docker.io/envoyproxy
  fi

  # Gateway API standard-channel CRDs (version bundled by the EG release,
  # includes the safe-upgrades policy) and Envoy Gateway's own CRDs.
  # Rendered and applied, not helm-installed: the rendered CRDs exceed the
  # 1MB helm release Secret limit (verified live), so EG's documented
  # helm template | kubectl apply pattern is used. All CRDs carry the
  # kubectl field manager; re-rendering on upgrades applies CRD updates.
  helm template envoy-gateway-crds ${eg_charts_url}/gateway-crds-helm \
    --version ${ENVOY_GATEWAY_VERSION} \
    --set crds.gatewayAPI.enabled=true \
    --set crds.gatewayAPI.channel=standard \
    --set crds.envoyGateway.enabled=true \
    | kubectl apply --server-side --force-conflicts -f -

  # Envoy Gateway controller. Each Gateway gets its own Envoy dataplane
  # in the Gateway's namespace (GatewayNamespace mode). The chart's
  # bundled crds/ subchart is install-only and never upgrades CRDs, so
  # it stays disabled.
  helm_upgrade envoy-gateway ${eg_charts_url}/gateway-helm \
    --version ${ENVOY_GATEWAY_VERSION} \
    -n envoy-gateway-system --create-namespace \
    --set crds.enabled=false \
    --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
    --wait $options

  # Dataplane defaults (EnvoyProxy) must be created before the GatewayClass
  # that references them: Envoy Gateway v1.10 does not re-evaluate
  # parametersRef when the referenced EnvoyProxy appears later, so a
  # GatewayClass created first can stay Accepted=False until re-applied.
  kubectl apply --server-side -f - <<EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: eg
  namespace: envoy-gateway-system
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 1
        container:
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
        type: LoadBalancer
  telemetry:
    metrics:
      enableRequestResponseSizesStats: true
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
    namespace: envoy-gateway-system
EOF
  echo -e "\\033[32m---> Gateway install completed!\\033[0m"
}

# install_cert_manager deploys cert-manager with Gateway API support enabled.
# Usage: install_cert_manager [helm-options...]
function install_cert_manager() {
  options=${1:-""}
  echo -e "\\033[32m---> Start install cert-manager...\\033[0m"
  helm_upgrade cert-manager "$CERT_MANAGER_CHARTS_URL/cert-manager" --version "$CERT_MANAGER_VERSION" \
    --namespace cert-manager \
    --create-namespace \
    --set clusterResourceNamespace=drycc \
    --set config.gatewayAPI.enabled=true \
    --set crds.enabled=true --wait $options
  echo -e "\\033[32m---> Cert-manager install completed!\\033[0m"
}

# install_components installs all infrastructure components in order:
# network (Cilium), metallb, gateway (Envoy Gateway), cert-manager.
function install_components {
  install_network
  install_metallb
  install_gateway
  install_cert_manager
}

# check_drycc validates that required environment variables are set before installing workflow.
# Requires: PLATFORM_DOMAIN, DRYCC_ADMIN_USERNAME, DRYCC_ADMIN_PASSWORD.
function check_drycc {
  if [[ -z "${PLATFORM_DOMAIN}" ]] ; then
    echo -e "\\033[33m---> Please set the PLATFORM_DOMAIN variable.\\033[0m"
    echo -e "\\033[33m---> For example:\\033[0m"
    echo -e "\\033[33m---> export PLATFORM_DOMAIN=drycc.dev\\033[0m"
    echo -e "\\033[33m---> And confirm that wildcard domain name resolution has been set.\\033[0m"
    echo -e "\\033[33m---> For example, the current server IP is 8.8.8.8\\033[0m"
    echo -e "\\033[33m---> Please point *.drycc.dev to 8.8.8.8\\033[0m"
    exit 1
  fi

  case "${CERTIFICATE_ISSUER}" in
    acme|selfSigned|external) ;;
    *)
      echo -e "\\033[33m---> CERTIFICATE_ISSUER must be acme, selfSigned, or external.\\033[0m"
      exit 1
      ;;
  esac

  if [[ -z "${DRYCC_ADMIN_USERNAME}" || -z "${DRYCC_ADMIN_PASSWORD}" ]] ; then
    echo -e "\\033[33m---> Please set the DRYCC_ADMIN_USERNAME and DRYCC_ADMIN_PASSWORD variable.\\033[0m"
    echo -e "\\033[33m---> For example:\\033[0m"
    echo -e "\\033[33m---> export DRYCC_ADMIN_USERNAME=admin\\033[0m"
    echo -e "\\033[33m---> export DRYCC_ADMIN_PASSWORD=admin\\033[0m"
    echo -e "\\033[33m---> This password is used by end users to log in and manage drycc.\\033[0m"
    echo -e "\\033[33m---> Please set a high security string!!!\\033[0m"
    exit 1
  fi
}

# install_drycc deploys the Drycc Workflow platform via Helm.
# Usage: install_drycc [helm-options...]
# Requires: PLATFORM_DOMAIN, DRYCC_ADMIN_USERNAME, DRYCC_ADMIN_PASSWORD.
# Optional: VICTORIAMETRICS_CONFIG_FILE - path to custom VictoriaMetrics values file.
function install_drycc {
  check_drycc
  options=${1:-""}
  if [[ "${CERTIFICATE_ISSUER}" == "external" ]] ; then
    if ! kubectl get namespace drycc >/dev/null 2>&1 \
      || ! kubectl -n drycc get secret drycc-tls >/dev/null 2>&1 ; then
      echo -e "\\033[33m---> External certificate mode requires Secret/drycc-tls in namespace drycc.\\033[0m"
      echo -e "\\033[33m---> kubectl create namespace drycc --dry-run=client -o yaml | kubectl apply -f -\\033[0m"
      echo -e "\\033[33m---> kubectl -n drycc create secret tls drycc-tls --cert=fullchain.crt --key=private.key\\033[0m"
      exit 1
    fi
  fi
  echo -e "\\033[32m---> Start install workflow...\\033[0m"
  if [[ "$CHANNEL" == "stable" ]]; then
    FILER_VERSION=$(get_latest_github_release "drycc/filer" "^v[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?$")
    FILER_IMAGE=${DRYCC_REGISTRY}/drycc/filer:$(sed 's#v##' <<< $FILER_VERSION)
    FILER_IMAGE_PULL_POLICY="IfNotPresent"
  else
    FILER_IMAGE=${DRYCC_REGISTRY}/drycc/filer:canary
    FILER_IMAGE_PULL_POLICY="Always"
  fi

cat << EOF > "/tmp/drycc-values.yaml"
global:
  platformDomain: ${PLATFORM_DOMAIN}
  certificateIssuer: ${CERTIFICATE_ISSUER}

builder:
  replicas: ${BUILDER_REPLICAS:-1}
  imageRegistry: ${DRYCC_REGISTRY}

gateway:
  gatewayClass: ${GATEWAY_CLASS}
  acme:
    server: ${ACME_SERVER:-"https://acme-v02.api.letsencrypt.org/directory"}
    externalAccountBinding:
      keyID: ${ACME_EAB_KEY_ID:-""}
      keySecret: ${ACME_EAB_KEY_SECRET:-""}

quickwit:
  imageRegistry: ${DRYCC_REGISTRY}

database:
  imageRegistry: ${DRYCC_REGISTRY}
  resources:
    limits:
      memory: 2512Mi
  persistence:
    enabled: true
    size: ${DATABASE_PERSISTENCE_SIZE:-5Gi}
    storageClass: ${DATABASE_PERSISTENCE_STORAGE_CLASS:-""}

fluentbit:
  imageRegistry: ${DRYCC_REGISTRY}

controller:
  imageRegistry: ${DRYCC_REGISTRY}
  appRuntimeClass: ${CONTROLLER_APP_RUNTIME_CLASS:-""}
  appGatewayClass: ${CONTROLLER_APP_GATEWAY_CLASS:-$GATEWAY_CLASS}
  appStorageClass: ${CONTROLLER_APP_STORAGE_CLASS:-"juicefs"}
  filerImage: ${FILER_IMAGE}
  filerImagePullPolicy: ${FILER_IMAGE_PULL_POLICY}
  api:
    replicas: ${CONTROLLER_API_REPLICAS:-1}
  celery:
    replicas: ${CONTROLLER_CELERY_REPLICAS:-1}
  metric:
    replicas: ${CONTROLLER_METRIC_REPLICAS:-1}
  mutate:
    replicas: ${CONTROLLER_MUTATE_REPLICAS:-1}

valkey:
  imageRegistry: ${DRYCC_REGISTRY}
  username: ${VALKEY_USERNAME:-default}
  persistence:
    enabled: true
    size: ${VALKEY_PERSISTENCE_SIZE:-5Gi}
    storageClass: ${VALKEY_PERSISTENCE_STORAGE_CLASS:-""}

storage:
  zones: 1
  drivesPerNode: 1
  replicas: 4
  imageRegistry: ${DRYCC_REGISTRY}
  persistence:
    enabled: true
    size: ${STORAGE_PERSISTENCE_SIZE:-5Gi}
    storageClass: ${STORAGE_PERSISTENCE_STORAGE_CLASS:-""}

imagebuilder:
  imageRegistry: ${DRYCC_REGISTRY}

grafana:
  imageRegistry: ${DRYCC_REGISTRY}
  persistence:
    enabled: true
    size: ${MONITOR_GRAFANA_PERSISTENCE_SIZE:-5Gi}
    storageClass: ${MONITOR_GRAFANA_PERSISTENCE_STORAGE_CLASS:-""}

passport:
  api:
    replicas: ${PASSPORT_REPLICAS:-1}
  celery:
    replicas: ${PASSPORT_REPLICAS:-1}
  imageRegistry: ${DRYCC_REGISTRY}
  adminUsername: ${DRYCC_ADMIN_USERNAME}
  adminPassword: ${DRYCC_ADMIN_PASSWORD}
  adminEmail: ${DRYCC_ADMIN_EMAIL:-admin@email.com}

registry:
  replicas: ${REGISTRY_REPLICAS:-1}
  imageRegistry: ${DRYCC_REGISTRY}
EOF
  chmod 600 "/tmp/drycc-values.yaml"

  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
    cat << EOF > "/tmp/drycc-mirror-values.yaml"
imagebuilder:
  containerRegistries: |
    unqualified-search-registries = ["docker.io"]
    short-name-mode="permissive"
    [[registry]]
    prefix = "docker.io"
    location = "registry-1.docker.io"
    [[registry.mirror]]
    prefix = "docker.io"
    location = "m.drycc.dev/docker.io"
EOF
  else
    cat << EOF > "/tmp/drycc-mirror-values.yaml"
imagebuilder:
  containerRegistries: |
    unqualified-search-registries = ["docker.io"]
    short-name-mode="permissive"
EOF
  fi
  chmod 600 "/tmp/drycc-mirror-values.yaml"
  if [[ -z "${VICTORIAMETRICS_CONFIG_FILE}" ]] ; then
    VICTORIAMETRICS_CONFIG_FILE="/tmp/drycc-victoriametrics-values.yaml"
    cat << EOF > "${VICTORIAMETRICS_CONFIG_FILE}"
victoriametrics:
  enabled: true
  vmagent:
    replicas: 1
    persistence:
      enabled: true
      size: ${VICTORIAMETRICS_VMAGENT_PERSISTENCE_SIZE:-10Gi}
      storageClass: ${VICTORIAMETRICS_VMAGENT_PERSISTENCE_STORAGE_CLASS:-""}
  vminsert:
    replicas: 1
  vmselect:
    replicas: 1
  vmstorage:
    replicas: 1
    persistence:
      enabled: true
      size: ${VICTORIAMETRICS_VMSTORAGE_PERSISTENCE_SIZE:-10Gi}
      storageClass: ${VICTORIAMETRICS_VMSTORAGE_PERSISTENCE_STORAGE_CLASS:-""}
EOF
    export VICTORIAMETRICS_CONFIG_FILE
  fi

  helm_upgrade drycc $DRYCC_CHARTS_URL/workflow \
    --namespace drycc \
    --values /tmp/drycc-values.yaml \
    --values /tmp/drycc-mirror-values.yaml \
    --values ${VICTORIAMETRICS_CONFIG_FILE} \
    --create-namespace --wait --timeout 30m0s $options
  echo -e "\\033[32m---> Workflow install completed!\\033[0m"
  if [[ "${CERTIFICATE_ISSUER}" == "selfSigned" ]] ; then
    echo -e "\\033[33m---> The platform uses self-signed certificates. Browsers warn; log in with:\\033[0m"
    echo -e "\\033[33m--->   drycc login https://drycc.${PLATFORM_DOMAIN} --insecure\\033[0m"
  elif [[ "${CERTIFICATE_ISSUER}" == "external" ]] ; then
    echo -e "\\033[33m---> The platform serves the operator-provided Secret/drycc-tls.\\033[0m"
    echo -e "\\033[33m---> On renewal, replace that Secret and restart the Controller, Builder, and Grafana Pods.\\033[0m"
  fi
}

# upgrade upgrades all installed components using --reset-then-reuse-values to preserve
# previous Helm values while applying new chart defaults.
function upgrade {
  install_network --reset-then-reuse-values
  install_metallb --reset-then-reuse-values
  install_gateway --reset-then-reuse-values
  install_cert_manager --reset-then-reuse-values
  install_drycc --reset-then-reuse-values
  install_juicefs --reset-then-reuse-values
  echo -e "\\033[32m---> Upgrade complete, enjoy life...\\033[0m"
}

configure_kubeconfig

if [[ $# -eq 0 ]] ; then
  check_drycc
  check_metallb
  check_juicefs
  install_k3s_server
  install_helm
  install_components
  install_drycc
  install_juicefs
  echo -e "\\033[32m---> Installation complete, enjoy life...\\033[0m"
else
  for command in "$@"; do
    if ! declare -f "$command" > /dev/null 2>&1; then
      echo -e "\\033[31m---> Error: unknown command '$command'\\033[0m"
      exit 1
    fi
  done
  for command in "$@"
  do
    $command
    echo -e "\\033[32m---> Execute $command complete, enjoy life...\\033[0m"
  done
fi
