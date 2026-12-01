# install.sh Stale Cilium BPF Cleanup Design

- Date: 2026-12-01
- Status: approved (option A, selected by the user)
- Scope: hardening the `install.sh` installer (this repository only)

## Background and Root Cause

Longhorn repeatedly failed to install on the server-7-8 acceptance
environment. The root-cause chain (evidence closed):

1. `k3s-uninstall` stops processes but never removes the bpf_links that
   attach Cilium socket-LB programs to the root cgroup (`/sys/fs/cgroup`);
   the programs stay behind together with their frozen services/backends
   maps.
2. When k3s is rebuilt on the same machine, k3s assigns the **same VIP**
   to kube-dns (10.43.0.10). A stale generation rewrites
   `connect(10.43.0.10:53)` at the socket layer, DNAT-ing it to the dead
   CoreDNS pod IP of the old cluster.
3. Live observation: three generations of programs stacked on the root
   cgroup with the `multi` flag. Every pod's kube-dns query timed out and
   longhorn-manager kept dying because its webhook was unreachable; the
   apiserver VIP survived only because both generations' stale backend
   happened to be the same node IP:6443.
4. `cilium-dbg monitor --type drop` captured
   `drop (Stale or unroutable IP) bpf_host.c`.

**Second live falsification (real rebuild acceptance, 2026-12-01
evening)**: cleaning only the cgroup layer is not enough. After
uninstalling k3s, the previous generation's **tcx datapath programs**
(`from_host`/`to_host`/`from_netdev`/`to_netdev`) remain attached to
**persistent devices** - physical NICs do not disappear, and
`k3s-uninstall` does not delete the `cilium_host`/`cilium_net` devices
either. The new cluster's agent stacks its attachments on top; the stale
generation runs first with frozen maps and drops all host<->pod and
pod->Service traffic (kubelet probe timeouts, coredns and
metallb-controller crash loops, metallb helm failure). After detaching
the stale tcx links and restarting the agent, the dataplane returned to
a single generation and every symptom disappeared.

Manual remediation: detaching the two stale generations with
`bpftool link detach id <link>` immediately restored DNS, and Longhorn
installed with the full PVC end-to-end check passing (Bound ->
attached/healthy -> write-and-read-back -> delete).

**Every rebuild of a cluster on the same machine reloads this mine**
(k3s assigns the same service VIPs every time).

## Goals

- Fresh machines and machines rebuilt after an uninstall no longer have
  kube-dns hijacked by the previous generation's Cilium BPF programs.
- Never detach programs belonging to **live** Cilium (the current
  cluster).
- Degrade gracefully on machines without bpftool: warn, suggest a reboot
  before rebuilding, and do not abort the installation.

## Non-Goals

- Not cleaning **legacy (non-tcx) tc filter** attachments: legacy tc
  attachments produce no bpf_link object and cannot be detached via
  link detach; they only affect old Cilium on pre-6.2 kernels and are
  covered by the fallback "reboot before rebuilding" advice. tcx (the
  default on modern kernels/Cilium) is fully covered.
- Not managing Cilium's bpffs pin files (the agent owns those).
- No migration/cleanup logic for third-party CNIs; no node-reboot
  orchestration.

## Design

A new `cleanup_stale_cilium_bpf()` with two guarded call sites:

| Call site | Guard (skip cleanup when hit) | Covered scenarios |
|---|---|---|
| `configure_os` (first thing `install_k3s_server` / `install_k3s_agent` call) | k3s is running: `pgrep k3s` (the k3s main process comm is `k3s-server` in practice, so `pgrep -x k3s` matches nothing); falls back to `systemctl is-active k3s` / `k3s-agent` when pgrep is unavailable; when neither probe is available, assume running (prefer skipping over sweeping) | fresh machine installs; rebuilds after uninstall |
| `install_network` (before the Cilium helm install, decided by `stale_cilium_cleanup_needed`) | this cluster already has the cilium helm release (`helm status cilium -n kube-system`), **or** a `cilium-agent` process is running on the node (`pgrep cilium-agent`). A running agent is the authoritative signal: helm exit 1 cannot distinguish "release missing" from a transient failure (apiserver briefly unreachable); only a live agent proves live programs must stay. When pgrep is unavailable, conservatively return "cleanup not needed" | selectively running `install.sh install_network` after a manual k3s rebuild |

Safety argument: the guards at both call sites guarantee "no live
Cilium on this node" - at that point every `cil_*` program on the root
cgroup and the persistent devices **belongs to a previous cluster by
definition**, so detaching all of them is safe. Both guard directions
were verified live on server-7-8 (k3s running -> pgrep hits; cilium
release present -> helm status succeeds; mocked failing helm + live
cilium-agent -> cleanup skipped).

Cleanup logic (best-effort, two phases):

1. Parse `bpftool link show`: extract `(link_id, prog_id)` for both
   **cgroup and tcx** bpf_links (a cgroup link's pairing line is
   `cgroup_id ...`; a tcx link's header line is already complete),
   detach those whose prog name starts with `cil_` via
   `bpftool link detach id <link_id>`. Covers Cilium's bpf_link
   attachments (socket-LB cgroup programs + datapath tcx programs);
   the classic detach API cannot remove those.
2. Parse `bpftool cgroup show /sys/fs/cgroup` (skip the header): scan
   for `cil_*` program names with awk, then run
   `bpftool cgroup detach /sys/fs/cgroup <attach_type> id <prog_id>`.
   Do not parse by fixed column positions: bpftool prints AttachFlags
   as `""` when empty, collapsing the row to 3 columns (verified
   against bpftool's cgroup.c source). This is the fallback for older
   Cilium's classic multi attachments; for link-attached programs the
   API fails harmlessly.
3. Re-check the residual count (same awk scan rule); if `cil_*`
   programs remain on the root cgroup, emit a yellow warning advising
   a reboot before rebuilding. The count command carries `|| true`: a
   failing bpftool query (e.g. EPERM) must not abort the installer
   (install.sh runs under `set -eo pipefail`, where a bare assignment
   propagates a non-zero status).

When bpftool is missing: print a warning and `return 0` (do not block
the installation).

## Alternatives Considered (Rejected)

- Documentation only (a README note advising a reboot before
  rebuilding): the mine stays armed and relies on human memory.
- Force or recommend a node reboot from the installer: the installer
  cannot orchestrate reboots on the user's behalf, and it would disrupt
  the flow too much.

## Verification

- `bash -n install.sh`.
- Both guard criteria verified live on server-7-8 against a live
  cluster (cleanup skipped).
- A **dry-run copy** of the installer (detach commands replaced with
  echo via sed) executed the cleanup function standalone on server-7-8
  and correctly enumerated all cil_ links (proving the parse/filter
  logic; the guards ensure the function never runs against a live
  cluster).
- Running under a PATH without bpftool takes the warning branch.
- Mock-driven RED->GREEN (post-review fix pass, all executed live on
  server-7-8):
  - **EPERM**: a mock bpftool making `cgroup show` fail -> before the
    fix the function died under `set -e` (exit 1); after it, exit 0
    with no false warning.
  - **flag-less rows**: a mock emitting a `cil_` row with empty
    AttachFlags -> before the fix the row was neither detached nor
    counted (silent success); after it, both.
  - **transient helm failure**: a fake helm (always exit 1) + a live
    `cilium-agent` -> before the fix 44 programs would be detached;
    after it, 0. The guard was tested in all three directions
    (release present -> skip / fake helm + live agent -> skip / fake
    helm + no agent -> allowed).
- Idempotent regression on the live cluster: re-running
  `install_network` triggered no cleanup, cilium/coredns pod restart
  counts stayed unchanged, DNS stayed healthy.
- The design's own acceptance criterion ("a machine rebuilt after an
  uninstall no longer has kube-dns hijacked") was exercised by a real
  rebuild on 2026-12-01 evening - **the cgroup-layer cleanup worked as
  designed** (the log confirmed 33 stale links detached and the DNS VIP
  no longer hijacked to a dead backend after reinstalling k3s), but it
  exposed the **tcx-layer gap** (see "Second live falsification"):
  datapath tcx residue crashed coredns/metallb. The follow-up fix
  (phase 1 generalized to cgroup|tcx) was verified by mock RED->GREEN
  (tcx link missed -> enumerated) and a lossless dry-run parse of 128
  live links; on-site manual detachment of the stale tcx generation +
  an agent restart restored a single-generation dataplane and
  metallb installed cleanly. A full rebuild cycle through install.sh
  with the tcx fix in place has not yet been run end-to-end; it rides
  along with the full end-to-end acceptance.
