# install.sh 陈旧 Cilium BPF 清理设计

- 日期: 2026-12-01
- 状态: approved（方案 A，用户选定）
- 范围: `install.sh` 安装器加固（仅本仓库）

## 背景与根因

server-7-8 验收环境 Longhorn 反复安装失败，根因链（证据闭环）：

1. `k3s-uninstall` 终止进程，但**不摘除** Cilium socket-LB 程序挂在根 cgroup
   （`/sys/fs/cgroup`）上的 bpf_link；程序与冻结的 services/backends map 一起残留。
2. 同机重建 k3s 时，k3s 给 kube-dns 分配**相同的 VIP**（10.43.0.10）。陈旧一代
   程序在 socket 层把 `connect(10.43.0.10:53)` DNAT 到旧集群已死的 CoreDNS Pod IP。
3. 现场实测：根 cgroup 以 `multi` 标志堆叠了 **3 代**程序，全集群 pod 的
   kube-dns 查询超时，longhorn-manager 因 webhook 不可达反复 fatal；
   apiserver VIP 仅因两代集群的旧 backend 恰好同为节点 IP:6443 而幸存。
4. `cilium-dbg monitor --type drop` 捕获 `drop (Stale or unroutable IP) bpf_host.c`。

手工修复：`bpftool link detach id <link>` 摘除两代陈旧程序后 DNS 立即恢复，
Longhorn 安装与 PVC 端到端验证（Bound → attached/healthy → 写入读回 → 删除）全部通过。

**每次同机重建集群都会重新装填这颗雷**（k3s 每次都分配相同的服务 VIP）。

## 目标

- 全新安装/卸载后重建的机器，kube-dns 不再被上一代 Cilium BPF 劫持。
- 永不摘除**活着的** Cilium（当前集群）的程序。
- 无 bpftool 的机器优雅降级：警告并建议重建前重启节点，不阻断安装。

## 非目标

- 不清理 tc/tcx 挂载（残留链路指向已消失的网卡，无害）。
- 不管理 Cilium 的 bpffs pin 文件（由 agent 自身负责）。
- 不做第三方 CNI 的迁移/清理逻辑；不做节点重启编排。

## 方案

新增 `cleanup_stale_cilium_bpf()`，两个带守卫的调用点：

| 调用点 | 守卫（命中即跳过清理） | 覆盖场景 |
|---|---|---|
| `configure_os`（`install_k3s_server` / `install_k3s_agent` 均最先调用） | k3s 在运行：`pgrep k3s`（k3s 主进程 comm 实测为 `k3s-server`，不能用 `pgrep -x k3s`）或 `systemctl is-active k3s\|k3s-agent` | 全新机器安装；卸载后重建 |
| `install_network`（helm 安装 Cilium 之前） | 集群中已存在 cilium helm release（`helm status cilium -n kube-system`） | 用户手工重建 k3s 后选择性运行 `install.sh install_network` |

安全性论证：两个调用点的守卫都保证"当前集群没有活着的 Cilium"——此时根
cgroup 上所有 `cil_*` 程序**按定义必属旧集群**，可安全全量摘除。守卫判据
均在 server-7-8 实测验证（k3s 运行中 → pgrep 命中；cilium release 存在 →
helm status 成功）。

清理逻辑（best-effort，两阶段）：

1. 解析 `bpftool link show`：提取 cgroup link 的 `(link_id, prog_id)`，
   prog 名以 `cil_` 开头 → `bpftool link detach id <link_id>`。
   覆盖 Cilium 的 bpf_link 挂载（本例实测形态；经典 detach API 对其无效）。
2. 解析 `bpftool cgroup show /sys/fs/cgroup`（跳过表头，列序
   `ID AttachType AttachFlags Name`）：剩余 `cil_*` 行 →
   `bpftool cgroup detach /sys/fs/cgroup <attach_type> id <prog_id>`。
   兜底旧版 Cilium 的经典 multi 挂载；对 link 挂载的程序该 API 报
   failed to detach，无副作用。
3. 复查残留计数；若根 cgroup 仍有 `cil_*` 程序则黄色警告，建议重建前重启节点。

bpftool 缺失时：打印警告并 `return 0`（不阻断安装）。

## 备选方案（已否决）

- 仅文档说明（README 注明重建前重启节点）：雷仍在，依赖人工记忆。
- 安装器强制/建议重启节点：安装器无法替用户编排重启，且对流程破坏过大。

## 验证

- `bash -n install.sh`。
- server-7-8 实测两处守卫判据在活集群上均正确命中（跳过清理）。
- server-7-8 上以 `sed` 把 detach 替换为 echo 的**干跑副本**单独执行清理函数，
   确认解析循环正确枚举 11 个 live cil_ 链接（证明解析/过滤逻辑有效；
   守卫保证该函数不会在活集群上被调用）。
- 无 bpftool 的 PATH 下运行 → 走警告分支。
