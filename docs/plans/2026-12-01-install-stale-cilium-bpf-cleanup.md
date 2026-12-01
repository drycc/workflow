# install.sh 陈旧 Cilium BPF 清理 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** install.sh 在全新安装/同机重建场景下自动摘除上一代 Cilium 留在根 cgroup 上的 socket-LB BPF 程序，防止 kube-dns 被劫持（Longhorn 安装失败的根因）。

**Architecture:** 新增一个 best-effort 的 bash 清理函数（两阶段：bpf_link detach + 经典 detach），由两个带守卫的调用点触发：`configure_os`（k3s 未运行时）与 `install_network`（本集群无 cilium release 时）。守卫保证永远不会摘除活着的 Cilium 的程序。

**Tech Stack:** bash（install.sh 既有风格）、bpftool（可选依赖）、helm status、pgrep/systemctl。

**Spec:** `docs/specs/2026-12-01-install-stale-cilium-bpf-cleanup-design.md`

## Global Constraints

- install.sh 运行于 `set -eo pipefail`：清理函数任何路径都必须返回 0，不得让安装中断。
- 日志风格沿用 install.sh：`echo -e "\\033[32m---> ...\\033[0m"`（绿）/`\\033[33m`（黄警告）。
- bpftool 为可选依赖；缺失时仅警告。不引入 jq 依赖。
- 仅修改 `install.sh` 与本设计/计划文档；**不得提交**用户的未提交文件（`README.md`、`todo.md`、`docs/plans/2026-11-13-organization-billing-integration.md`）。
- 实测钉死的事实（实现必须依据）：k3s 主进程 comm 为 `k3s-server`（`pgrep -x k3s` 匹配不到，须用子串匹配 `pgrep k3s`）；`bpftool cgroup show /sys/fs/cgroup` 列序为 `ID AttachType AttachFlags Name` 且带表头；`bpftool link show` 中 cgroup link 为两行一组（`N: cgroup  prog P` + 缩进的 `cgroup_id C  attach_type T`）；Cilium 程序名以 `cil_` 开头。

## Review Focus

最可能咬人的五类输入/失效模式及钉住它们的验证：

1. **活集群误摘**：守卫漏判运行中的 k3s（`pgrep -x k3s` 陷阱）→ 会摘掉活 Cilium。钉住：server-7-8 活集群上验证守卫判据命中（k3s-server 进程 + helm release 存在）。
2. **set -e 中断安装**：函数内某命令非零退出导致整个安装退出。钉住：`bash -n` + 在活集群上以"detach 替换为 echo"的干跑副本完整执行函数（顺带证明解析循环）。
3. **bpftool 缺失**：新机器无 bpftool → 必须走警告分支且返回 0。钉住：屏蔽 /usr/sbin 的 PATH 下运行函数。
4. **陈旧程序摘不掉**（旧内核经典挂载/未知持有者）→ 必须显式警告建议重启节点，而不是静默成功。钉住：干跑副本末尾的残留计数逻辑（对 11 个 live 程序打印 warning）。
5. **helm 二进制缺失时守卫误判**：`helm status` 因 command not found 返回 127 被当成"无 release"→ 在有活 Cilium 的集群上触发清理。钉住：守卫须先 `command -v helm`。

---

### Task 1: `cleanup_stale_cilium_bpf` 函数与两个守卫调用点

**Files:**
- Modify: `install.sh`（函数定义置于 `configure_os` 之前；调用点分别在 `configure_os` 的 bpffs mount 之后、`install_network` 的起始 echo 之后）

**Interfaces:**
- Consumes: 无（首个任务）。
- Produces: bash 函数 `cleanup_stale_cilium_bpf`（无参数，恒返回 0）；`configure_os`/`install_network` 内新增守卫调用块。后续验证任务按函数名独立调用该函数。

- [ ] **Step 1: 在 install.sh 中实现函数与调用点**

函数体（含实测格式注释；awk 解析是经验格式，不在签名层面可推导，故完整给出）：

```bash
# cleanup_stale_cilium_bpf detaches Cilium socket-LB BPF programs that
# previous cluster generations left attached to the root cgroup.
# k3s-uninstall stops processes but never removes these programs, and k3s
# reassigns the same service VIPs on every rebuild (kube-dns 10.43.0.10):
# a stale generation keeps rewriting connect() to dead pod IPs and breaks
# DNS cluster-wide. Call this only when no live Cilium exists - the guards
# at both call sites ensure that. Best-effort: warns when bpftool is
# unavailable. Never returns non-zero (install.sh runs under set -e).
function cleanup_stale_cilium_bpf {
  if ! command -v bpftool >/dev/null 2>&1; then
    echo -e "\\033[33m---> Warning: bpftool not found, cannot clean stale Cilium BPF programs.\\033[0m"
    echo -e "\\033[33m---> If this machine ran a previous k3s cluster with Cilium, reboot it once\\033[0m"
    echo -e "\\033[33m---> before installing, or kube-dns may be hijacked by leftover BPF programs.\\033[0m"
    return 0
  fi
  local detached=0
  # Phase 1: Cilium attaches socket-LB programs via bpf_link; the classic
  # detach API cannot remove those ("failed to detach program").
  # bpftool link show prints two lines per link:
  #   "N: cgroup  prog P" followed by "  cgroup_id C  attach_type T"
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
    /^[0-9]+: cgroup +prog +[0-9]+/ {
      link_id = $1; sub(/:/, "", link_id)
      for (i = 1; i <= NF; i++) if ($i == "prog") prog_id = $(i + 1)
      pend = 1; next
    }
    pend && $1 == "cgroup_id" { print link_id, prog_id; pend = 0 }
  ')
  # Phase 2: older Cilium versions attach classically; this API works for
  # those and harmlessly fails for link-attached programs.
  # bpftool cgroup show prints "ID AttachType AttachFlags Name" + header.
  local attach_type prog_name
  while read -r prog_id attach_type _flags prog_name; do
    case "${prog_id}" in ""|*[!0-9]*) continue ;; esac
    case "${prog_name}" in cil_*)
      if bpftool cgroup detach /sys/fs/cgroup "${attach_type}" id "${prog_id}" 2>/dev/null; then
        detached=$((detached + 1))
        echo -e "\\033[32m---> Detached stale Cilium BPF program ${prog_id} (${prog_name})\\033[0m"
      fi
      ;; esac
  done < <(bpftool cgroup show /sys/fs/cgroup 2>/dev/null)
  local remaining
  remaining=$(bpftool cgroup show /sys/fs/cgroup 2>/dev/null | awk '$4 ~ /^cil_/ { n++ } END { print n + 0 }')
  if [[ "${detached}" -gt 0 ]]; then
    echo -e "\\033[32m---> Removed ${detached} stale Cilium BPF program(s) from previous clusters.\\033[0m"
  fi
  if [[ "${remaining}" -gt 0 ]]; then
    echo -e "\\033[33m---> Warning: ${remaining} cil_ BPF program(s) still attached to the root cgroup.\\033[0m"
    echo -e "\\033[33m---> Reboot this node before installing to clear them completely.\\033[0m"
  fi
  return 0
}
```

`configure_os` 中 bpffs mount 行之后插入（守卫：k3s 在运行则跳过；无法探测则视为在运行，宁跳勿摘）：

```bash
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
```

`install_network` 的起始 echo 之后插入（守卫：本集群已有 cilium release 则跳过；helm 二进制缺失也跳过，防 127 误判）：

```bash
  # Remove Cilium BPF residue from previous clusters before installing
  # Cilium. Guard: an existing cilium release means live Cilium whose
  # programs must stay attached (also covers the idempotent upgrade path).
  if command -v helm >/dev/null 2>&1 && ! helm status cilium -n kube-system >/dev/null 2>&1; then
    cleanup_stale_cilium_bpf
  fi
```

- [ ] **Step 2: 本地语法检查**

Run: `bash -n install.sh`
Expected: 无输出（退出码 0）。

- [ ] **Step 3: 上传 server-7-8 并做干跑验证（不真摘 live 程序）**

上传 `install.sh` 到 `/tmp/install.sh`；再生成把两处 detach 替换为 echo 的干跑副本 `/tmp/install-dryrun.sh`（`sed -e 's|bpftool link detach id|echo DRYRUN-detach-link|' -e 's|bpftool cgroup detach /sys/fs/cgroup|echo DRYRUN-detach-prog|'`）。

Run: `ssh root@server-7-8 'bash /tmp/install-dryrun.sh cleanup_stale_cilium_bpf'`
Expected: 11 行 `DRYRUN-detach-link`（live 代 11 个 cgroup link 被正确解析枚举）+ 黄色 warning "11 cil_ BPF program(s) still attached"（残留计数逻辑生效）+ 退出码 0（set -e 安全）。

- [ ] **Step 4: 守卫判据在活集群上验证**

Run（server-7-8）: `pgrep k3s`（命中 k3s-server）；`helm status cilium -n kube-system`（release 存在）。
Expected: 两个守卫都命中 → `configure_os`/`install_network` 路径都会跳过清理。

- [ ] **Step 5: bpftool 缺失分支验证**

Run（server-7-8）: `PATH=/usr/local/bin:/usr/bin:/bin bash /tmp/install.sh cleanup_stale_cilium_bpf`
Expected: 黄色警告（bpftool not found + 建议重启）且退出码 0。

- [ ] **Step 6: 真实调用点幂等验证（`install_network` 在活集群重跑）**

Run（server-7-8）: `cd /root && source export.sh; bash /tmp/install.sh install_network`
Expected: 守卫跳过清理（无 detach 日志）；helm upgrade cilium 幂等完成；`cilium` pod 无重启、DNS 仍正常。

- [ ] **Step 7: 提交并推送**

```bash
git add install.sh docs/specs/2026-12-01-install-stale-cilium-bpf-cleanup-design.md docs/plans/2026-12-01-install-stale-cilium-bpf-cleanup.md
git commit -m "fix(install): clean stale Cilium socket-LB BPF programs before (re)installing"
git push
```

注意：`git status` 中用户的 `README.md`/`todo.md`/`docs/plans/2026-11-13-organization-billing-integration.md` 保持未提交。
