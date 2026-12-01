# install.sh Stale Cilium BPF Cleanup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** install.sh automatically detaches the previous generation's Cilium socket-LB BPF programs left on the root cgroup when installing fresh or rebuilding on the same machine, preventing kube-dns hijacking (the root cause of the Longhorn install failures).

**Architecture:** A best-effort bash cleanup function (two phases: bpf_link detach + classic detach), triggered from two guarded call sites: `configure_os` (when k3s is not running) and `install_network` (when this cluster has no cilium release). The guards guarantee the live Cilium's programs are never detached.

**Tech Stack:** bash (install.sh's existing style), bpftool (optional dependency), helm status, pgrep/systemctl.

**Spec:** `docs/specs/2026-12-01-install-stale-cilium-bpf-cleanup-design.md`

## Global Constraints

- install.sh runs under `set -eo pipefail`: every path of the cleanup function must return 0 and must never abort the installation.
- Log style follows install.sh: `echo -e "\\033[32m---> ...\\033[0m"` (green) / `\\033[33m` (yellow warning).
- bpftool is an optional dependency; only warn when it is missing. Do not introduce a jq dependency.
- Only modify `install.sh` and this design/plan documentation; **do not commit** the user's uncommitted files (`README.md`, `todo.md`, `docs/plans/2026-11-13-organization-billing-integration.md`).
- Facts pinned by live observation (the implementation must rely on them): the k3s main process comm is `k3s-server` (`pgrep -x k3s` matches nothing; use the substring match `pgrep k3s`); `bpftool cgroup show /sys/fs/cgroup` prints an `ID AttachType AttachFlags Name` header and rows; in `bpftool link show` a cgroup link spans two lines (`N: cgroup  prog P` + the indented `cgroup_id C  attach_type T`); Cilium program names start with `cil_`.

## Review Focus

The five input classes / failure modes most likely to bite, and the verification that pins each:

1. **Sweeping a live cluster**: a guard missing a running k3s (the `pgrep -x k3s` trap) would detach the live cluster's Cilium. Pinned by: verifying both guard criteria hit on the live server-7-8 cluster (k3s-server process + helm release present).
2. **set -e aborts the installer**: any command inside the function returning non-zero could abort the whole install. Pinned by: `bash -n` plus executing the full function on the live cluster through a dry-run copy with detach replaced by echo (which also proves the parse loop).
3. **bpftool missing**: fresh machines without bpftool must take the warning branch and return 0. Pinned by: running the function under a PATH that excludes /usr/sbin.
4. **Stale programs that cannot be detached** (old-kernel classic attach / unknown holders) must produce an explicit reboot-advising warning, not a silent success. Pinned by: the residual-count logic at the end of the dry-run copy (warning printed for 11 live programs).
5. **Guard misjudging when the helm binary is missing**: `helm status` returning 127 (command not found) must not be read as "no release" and trigger cleanup on a cluster with live Cilium. Pinned by: the guard checking `command -v helm` first.

---

### Task 1: the `cleanup_stale_cilium_bpf` function and its two guarded call sites

**Files:**
- Modify: `install.sh` (function definition before `configure_os`; call sites after the bpffs mount inside `configure_os`, and after the opening echo inside `install_network`)

**Interfaces:**
- Consumes: none (first task).
- Produces: bash function `cleanup_stale_cilium_bpf` (no arguments, always returns 0); new guard blocks inside `configure_os`/`install_network`. Later verification steps invoke the function by name.

- [ ] **Step 1: Implement the function and call sites in install.sh**

Function body (with observed-format comments; the awk parsing is empirical and not derivable from the signature, so it is given in full):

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

Insert into `configure_os` after the bpffs mount line (guard: skip while k3s runs; when detection is impossible, assume running - prefer skipping over sweeping):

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

Insert into `install_network` after the opening echo (guard: skip when this cluster already has the cilium release; also skip when the helm binary is missing, to avoid misreading 127):

```bash
  # Remove Cilium BPF residue from previous clusters before installing
  # Cilium. Guard: an existing cilium release means live Cilium whose
  # programs must stay attached (also covers the idempotent upgrade path).
  if command -v helm >/dev/null 2>&1 && ! helm status cilium -n kube-system >/dev/null 2>&1; then
    cleanup_stale_cilium_bpf
  fi
```

- [ ] **Step 2: Local syntax check**

Run: `bash -n install.sh`
Expected: no output (exit 0).

- [ ] **Step 3: Upload to server-7-8 and dry-run (do not really detach live programs)**

Upload `install.sh` to `/tmp/install.sh`; generate a dry-run copy `/tmp/install-dryrun.sh` with both detach commands replaced by echo (`sed -e 's|bpftool link detach id|echo DRYRUN-detach-link|' -e 's|bpftool cgroup detach /sys/fs/cgroup|echo DRYRUN-detach-prog|'`).

Run: `ssh root@server-7-8 'bash /tmp/install-dryrun.sh cleanup_stale_cilium_bpf'`
Expected: 11 `DRYRUN-detach-link` lines (the live generation's 11 cgroup links correctly parsed and enumerated) + the yellow warning "11 cil_ BPF program(s) still attached" (residual-count logic works) + exit 0 (set -e safe).

- [ ] **Step 4: Verify guard criteria on the live cluster**

Run (server-7-8): `pgrep k3s` (hits k3s-server); `helm status cilium -n kube-system` (release exists).
Expected: both guards hit -> the `configure_os`/`install_network` paths both skip cleanup.

- [ ] **Step 5: Verify the bpftool-missing branch**

Run (server-7-8): `PATH=/usr/local/bin:/usr/bin:/bin bash /tmp/install.sh cleanup_stale_cilium_bpf`
Expected: the yellow warning (bpftool not found + reboot advice) and exit 0.

- [ ] **Step 6: Idempotent verification of the real call site (`install_network` re-run on the live cluster)**

Run (server-7-8): `cd /root && source export.sh; bash /tmp/install.sh install_network`
Expected: the guard skips cleanup (no detach logs); the cilium helm upgrade completes idempotently; no cilium pod restarts and DNS stays healthy.

- [ ] **Step 7: Commit and push**

```bash
git add install.sh docs/specs/2026-12-01-install-stale-cilium-bpf-cleanup-design.md docs/plans/2026-12-01-install-stale-cilium-bpf-cleanup.md
git commit -m "fix(install): clean stale Cilium socket-LB BPF programs before (re)installing"
git push
```

Note: keep the user's uncommitted `README.md`/`todo.md`/`docs/plans/2026-11-13-organization-billing-integration.md` out of the commit.

## Execution Record

- Task 1 executed inline (executing-plans). All steps verified on server-7-8; see the ledger at `.superpowers/sdd/2026-12-01-install-stale-cilium-bpf-cleanup/progress.md`.
- Post-review hardening (commits 0801688a, 9df3185a): `set -e` safety of the residual-count assignment (`|| true`), field-flexible parsing of collapsed cgroup rows, a live-agent guard (`stale_cilium_cleanup_needed`), and tcx link coverage - each verified by mock-driven RED->GREEN on server-7-8; the spec is the authoritative description of the final behavior.
