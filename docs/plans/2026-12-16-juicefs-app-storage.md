# JuiceFS Application Storage Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the Longhorn and Mountpoint installer components with `install_juicefs`, giving tenant `csi` volumes an RWX, POSIX, pooled-capacity shared filesystem (JuiceFS + TiKV metadata + RustFS/external-S3 data).

**Architecture:** One new function in `workflow/install.sh` installs the JuiceFS CSI driver chart (dashboard off, no chart-managed StorageClass), the TiDB Operator v2 from mirrored GitHub release manifests, and a PD/TiKV metadata cluster sized by Ready-node count; a generated manifest holds the bucket-creation Job, the JuiceFS Secret, and the `juicefs` StorageClass, and `JUICEFS_CONFIG_FILE` overrides that whole manifest (external S3 included). Longhorn and Mountpoint functions, call sites, and mirror entries are removed; the Controller's app storage class defaults to `juicefs`.

**Tech Stack:** Bash (`install.sh`, existing `helm_upgrade` / `get_latest_github_release` helpers), Helm 3, kubectl, juicedata `juicefs-csi-driver` chart, PingCAP TiDB Operator v2 release manifests, FastAPI mirror service (`drycc-devops`), Hugo docs (`website`).

**Spec:** `docs/specs/2026-12-16-juicefs-app-storage-design.md` — the plan argues from the spec; executors read both.

## Global Constraints

- All repository-tracked text (code, comments, commit messages, docs) is English only.
- `install_juicefs` runs after `install_drycc` in the default flow and in `upgrade()`.
- Kubernetes >= 1.30 is a documented prerequisite (TiDB Operator v2 hard requirement).
- Chart repo URLs go through `drycc-mirrors.drycc.cc/<prefix>/`; GitHub release assets through the `/pingcap/` mirror prefix.
- Operator release resolved by `get_latest_github_release "pingcap/tidb-operator" "^v2\.[0-9]+\.[0-9]+$"` (today: v2.0.1).
- PD/TiKV component version pinned: `v8.5.8` (latest PingCAP v8.5 LTS).
- `trash-days=0` (immediate reclamation) in the generated JuiceFS Secret; `reclaimPolicy: Delete` on the StorageClass.
- `dashboard.enabled=false` on the CSI chart; no credentials in any tracked file or Helm values.
- Fixed names: namespace `juicefs-system`, operator namespace `tidb-admin`, `Cluster` `juicefs-meta`, JuiceFS volume `jfs`, Secret `juicefs-secret`, StorageClass `juicefs`, bucket default `juicefs`, PD/TiKV group names `juicefs-meta-pd` / `juicefs-meta-tikv`.
- `pathPattern: "${.pvc.namespace}-${.pvc.name}"` (exact upstream syntax).
- Website content changes must update `content/en/` and `content/zh-cn/` together.
- Never run `install.sh` against a real cluster; verification is `bash -n`, syntax checks, greps, and renders only.

## Review Focus

1. `JUICEFS_CONFIG_FILE` set to a missing path must fail the install before any apply — pinned in Task 3 (`check_juicefs`, mirrors the `check_metallb` pattern).
2. A cluster with fewer than three Ready nodes must still install (1 PD + 1 TiKV replica), not hang Pending — pinned in Task 3 (the `ready_nodes` branch).
3. The generated JuiceFS Secret must carry `trash-days=0` and the StorageClass `reclaimPolicy: Delete` (immediate reclamation semantics) — pinned in Task 3 (grep step).
4. No `longhorn` / `mountpoint` references may survive in `install.sh`, `charts/workflow/values.yaml`, `mirrors.py`, or the drycc-up templates — pinned in Tasks 1, 2, 4, 5 (grep steps).
5. The two website languages must stay in sync (same rows removed/added, same notes) — pinned in Task 6.

---

### Task 1: drycc-devops mirror entries

**Files:**
- Modify: `/home/duanhongyi/Sources/drycc-devops/mirrors/rootfs/mirrors.py`

**Interfaces:**
- Produces: mirror path `/juicefs-charts/` (upstream `https://juicedata.github.io/charts/`), mirror path `/pingcap/` (upstream `https://github.com/pingcap/`). Task 3's helm repo URL and manifest URLs consume them.

- [ ] **Step 1: Edit `upstreams`**

In the `upstreams` list: add `["/juicefs-charts/", "https://juicedata.github.io/charts/"]` and `["/pingcap/", "https://github.com/pingcap/"]`; remove the three entries `["/longhorn/", "https://github.com/longhorn/"]`, `["/longhorn-charts/", "https://charts.longhorn.io/"]`, `["/mountpoint-charts/", "https://awslabs.github.io/mountpoint-s3-csi-driver/"]`.

- [ ] **Step 2: Edit `replacers`**

Remove the `"/longhorn-charts/"` and `"/mountpoint-charts/"` entries from the `replacers` dict (their upstreams no longer exist).

- [ ] **Step 3: Verify**

```bash
cd /home/duanhongyi/Sources/drycc-devops
python3 -m py_compile mirrors/rootfs/mirrors.py
python3 - <<'EOF'
import sys; sys.path.insert(0, "mirrors/rootfs")
from mirrors import search
assert search("/pingcap/tidb-operator/releases/download/v2.0.1/tidb-operator.yaml")[0][0] == "/pingcap/"
assert search("/juicefs-charts/index.yaml")[0][0] == "/juicefs-charts/"
assert search("/longhorn-charts/index.yaml")[0] is None
assert search("/mountpoint-charts/index.yaml")[0] is None
print("mirror routing OK")
EOF
```
Expected: `mirror routing OK`.

- [ ] **Step 4: Commit (drycc-devops repo)**

```bash
git add mirrors/rootfs/mirrors.py
git commit -m "feat(mirrors): serve juicefs charts and pingcap github releases"
```

### Task 2: remove Longhorn and Mountpoint from install.sh

**Files:**
- Modify: `/home/duanhongyi/Sources/workflow/install.sh` (delete lines 519-542 `install_longhorn` and 544-557 `install_mountpoint`; remove their call sites in `upgrade()` and in the no-argument main flow)

**Interfaces:**
- Produces: `install.sh` with neither function nor any call to them; the main flow and `upgrade()` will call `install_juicefs` in Task 4.

- [ ] **Step 1: Delete the two functions**

Remove the `install_longhorn` function (with its comment block) and the `install_mountpoint` function (with its comment block) entirely.

- [ ] **Step 2: Remove their call sites**

In `upgrade()`: delete the `install_longhorn --reset-then-reuse-values` and `install_mountpoint --reset-then-reuse-values` lines. In the no-argument main flow at the bottom of the file: delete the `install_longhorn` and `install_mountpoint` lines. Leave `install_drycc` as the last install call for now (Task 4 re-wires).

- [ ] **Step 3: Verify**

```bash
cd /home/duanhongyi/Sources/workflow
bash -n install.sh
! grep -n -i 'longhorn\|mountpoint' install.sh
```
Expected: `bash -n` silent; grep prints nothing.

- [ ] **Step 4: Commit**

```bash
git add install.sh
git commit -m "chore(install): remove longhorn and mountpoint installers"
```

### Task 3: add check_juicefs and install_juicefs to install.sh

**Files:**
- Modify: `/home/duanhongyi/Sources/workflow/install.sh` (insert `check_juicefs` next to `check_metallb` around line 559; insert `install_juicefs` where `install_mountpoint` was)

**Interfaces:**
- Consumes: `helm_upgrade <release> <chart> [flags]` and `get_latest_github_release <repo> <regex>` (existing helpers); mirror URLs from Task 1.
- Produces: function `install_juicefs [helm-options...]` (used by Task 4's wiring); env var `JUICEFS_CONFIG_FILE`; resources `Namespace juicefs-system`, `Cluster/ juicefs-meta`, `PDGroup/ juicefs-meta-pd`, `TiKVGroup/ juicefs-meta-tikv`, `Secret juicefs-secret`, `Job juicefs-create-bucket`, `StorageClass juicefs`.

- [ ] **Step 1: Add `check_juicefs`**

```bash
# check_juicefs validates that JUICEFS_CONFIG_FILE exists if it is set.
function check_juicefs {
  if [[ "${JUICEFS_CONFIG_FILE}" && ! -f "${JUICEFS_CONFIG_FILE}" ]] ; then
    echo -e "\\033[33m---> The path ${JUICEFS_CONFIG_FILE} does not exist...\\033[0m"
    exit 1
  fi
}
```

- [ ] **Step 2: Add `install_juicefs` — CSI chart and TiDB Operator sections**

```bash
# install_juicefs deploys the JuiceFS CSI driver with a TiKV metadata cluster.
# Usage: install_juicefs [helm-options...]
#   JUICEFS_CONFIG_FILE - path to a custom manifest that replaces the generated
#   metadata cluster, JuiceFS Secret, StorageClass, and bucket creation; when
#   unset, the installer generates a manifest backed by the platform's RustFS.
function install_juicefs {
  options=${1:-""}
  kubectl create namespace juicefs-system >/dev/null 2>&1 || true

  # JuiceFS CSI driver: no chart-managed StorageClass, no dashboard
  helm repo add juicefs https://drycc-mirrors.drycc.cc/juicefs-charts
  helm repo update
  helm_upgrade juicefs-csi-driver juicefs/juicefs-csi-driver \
    --set dashboard.enabled=false \
    --namespace juicefs-system \
    --create-namespace $options --wait

  # TiDB Operator v2 from the mirrored GitHub release assets
  version=$(get_latest_github_release "pingcap/tidb-operator" "^v2\.[0-9]+\.[0-9]+$")
  kubectl apply --server-side -f "https://drycc-mirrors.drycc.cc/pingcap/tidb-operator/releases/download/${version}/tidb-operator.crds.yaml"
  kubectl apply --server-side -f "https://drycc-mirrors.drycc.cc/pingcap/tidb-operator/releases/download/${version}/tidb-operator.yaml"

  if [[ -n "${JUICEFS_CONFIG_FILE}" ]] ; then
    kubectl apply --server-side -f "${JUICEFS_CONFIG_FILE}"
    echo -e "\\033[32m---> JuiceFS install completed (custom manifest)!\\033[0m"
    return
  fi
  ...default path continues in Step 3...
}
```

- [ ] **Step 3: Add `install_juicefs` — default manifest path**

Node-count sizing, metadata CRs, bucket Job, JuiceFS Secret, StorageClass (exact pinned values; single heredoc per resource group applied with `kubectl apply -f -`):

```bash
  ready_nodes=$(kubectl get nodes --no-headers | awk '$2 ~ /^Ready/ {n++} END {print n+0}')
  if [[ ${ready_nodes} -ge 3 ]] ; then
    pd_replicas=3 ; tikv_replicas=3
  else
    pd_replicas=1 ; tikv_replicas=1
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

  kubectl wait --namespace juicefs-system --for=condition=Ready pod --all --timeout=600s

  # discover the PD service the TiKV metaurl points at
  pd_service=$(kubectl get svc --namespace juicefs-system -o name | grep -- '-pd' | head -1 | cut -d/ -f2)
  if [[ -z "${pd_service}" ]] ; then
    echo -e "\\033[33m---> PD service not found for the JuiceFS metadata cluster...\\033[0m"
    exit 1
  fi

  # bucket on the platform's RustFS, credentials read from the live Secret
  accesskey=$(kubectl --namespace drycc get secret storage-creds -o jsonpath='{.data.accesskey}' | base64 -d)
  secretkey=$(kubectl --namespace drycc get secret storage-creds -o jsonpath='{.data.secretkey}' | base64 -d)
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
```

Note: the heredocs use unquoted `EOF` so `${...}` interpolates; `pathPattern`'s two `${.pvc...}` occurrences are escaped as `\${` so they reach Kubernetes literally, while `${pd_service}` etc. interpolate.

- [ ] **Step 4: Verify**

```bash
cd /home/duanhongyi/Sources/workflow
bash -n install.sh
grep -n 'function install_juicefs' install.sh
grep -n 'ready_nodes' install.sh
grep -cn 'trash-days=0' install.sh   # exactly 1
grep -n 'JUICEFS_CONFIG_FILE' install.sh
helm repo add juicefs https://drycc-mirrors.drycc.cc/juicefs-charts 2>/dev/null || true
helm repo update >/dev/null 2>&1 || true
helm template juicefs-csi-driver juicefs/juicefs-csi-driver --set dashboard.enabled=false 2>/dev/null | { grep -ci 'kind: StorageClass' || true; }
```
Expected: `bash -n` silent; each grep shows its line; `trash-days=0` count is 1; the render emits zero `kind: StorageClass` documents (the StorageClass is manifest-managed, and the chart default leaves `storageClasses[0].enabled` false).

- [ ] **Step 5: Commit**

```bash
git add install.sh
git commit -m "feat(install): add install_juicefs with tikv metadata and rustfs backend"
```

### Task 4: wire install_juicefs into the flow and flip the storage-class defaults

**Files:**
- Modify: `/home/duanhongyi/Sources/workflow/install.sh` (main flow, `upgrade()`, `CONTROLLER_APP_STORAGE_CLASS` default)
- Modify: `/home/duanhongyi/Sources/workflow/charts/workflow/values.yaml` (`controller.appStorageClass`)

**Interfaces:**
- Consumes: `install_juicefs` and `check_juicefs` from Task 3.
- Produces: default flow `... install_components, install_drycc, install_juicefs ...`; `upgrade()` calls `install_juicefs --reset-then-reuse-values` after `install_drycc`; `CONTROLLER_APP_STORAGE_CLASS` default `juicefs`.

- [ ] **Step 1: Wire the flow**

In the no-argument main flow: call `check_juicefs` next to `check_metallb`, and insert `install_juicefs` after `install_drycc`. In `upgrade()`: insert `install_juicefs --reset-then-reuse-values` after `install_drycc --reset-then-reuse-values`.

- [ ] **Step 2: Flip the defaults**

In `install.sh`'s generated values: `appStorageClass: ${CONTROLLER_APP_STORAGE_CLASS:-"juicefs"}` (was `"longhorn"`). In `charts/workflow/values.yaml`: `appStorageClass: "juicefs"` (was `"longhorn"`).

- [ ] **Step 3: Verify**

```bash
cd /home/duanhongyi/Sources/workflow
bash -n install.sh
grep -n 'install_juicefs' install.sh                       # main flow, upgrade, function def
grep -n 'CONTROLLER_APP_STORAGE_CLASS:-"juicefs"' install.sh
grep -n 'appStorageClass: "juicefs"' charts/workflow/values.yaml
! grep -rn -i 'longhorn\|mountpoint' install.sh charts/workflow/values.yaml
```
Expected: all greps hit; the final grep prints nothing.

- [ ] **Step 4: Commit**

```bash
git add install.sh charts/workflow/values.yaml
git commit -m "feat(install): default app storage to the juicefs storage class"
```

### Task 5: drycc-up template references

**Files:**
- Modify: `/home/duanhongyi/Sources/drycc-up/drycc_up/templates/helm/drycc.yaml` (line 28 `appStorageClass: longhorn`)
- Modify: `/home/duanhongyi/Sources/drycc-up/drycc_up/templates/helm/drycc-helmbroker.yaml` (line 8 `storageClass: longhorn`)

**Interfaces:**
- Produces: both templates referencing StorageClass `juicefs`; drycc-up's own install flow unchanged (a drycc-up cluster provides the StorageClass out of band or overrides `appStorageClass`).

- [ ] **Step 1: Edit both templates**

`appStorageClass: longhorn` → `appStorageClass: juicefs` in `drycc.yaml`; `storageClass: longhorn` → `storageClass: juicefs` in `drycc-helmbroker.yaml`.

- [ ] **Step 2: Verify**

```bash
cd /home/duanhongyi/Sources/drycc-up
grep -n 'juicefs' drycc_up/templates/helm/drycc.yaml drycc_up/templates/helm/drycc-helmbroker.yaml
! grep -rn -i 'longhorn' drycc_up/templates/helm/
```
Expected: the first grep shows both hits; the second prints nothing.

- [ ] **Step 3: Commit (drycc-up repo)**

```bash
git add drycc_up/templates/helm/drycc.yaml drycc_up/templates/helm/drycc-helmbroker.yaml
git commit -m "feat(templates): reference the juicefs storage class"
```

### Task 6: website quickstart documentation

**Files:**
- Modify: `/home/duanhongyi/Sources/website/content/zh-cn/docs/quickstart/install-workflow.md` (env table line ~198 `LONGHORN_CONFIG_FILE`, component-sequence sentence ~249)
- Modify: `/home/duanhongyi/Sources/website/content/en/docs/quickstart/install-workflow.md` (mirrored rows and sentence)

**Interfaces:**
- Consumes: the variable and flow names from Task 4 (`JUICEFS_CONFIG_FILE`, flow `k3s → helm → network components → drycc → juicefs`).

- [ ] **Step 1: Update the env table in both languages**

Remove the `LONGHORN_CONFIG_FILE` row (and any Mountpoint row). Add one row: `JUICEFS_CONFIG_FILE` — path to a custom JuiceFS manifest (metadata cluster, JuiceFS Secret, StorageClass); when unset the installer generates the default manifest backed by the platform's RustFS object storage.

- [ ] **Step 2: Update the component-sequence sentence and notes in both languages**

The full-install sentence lists the current sequence (k3s server, Helm, network components, Drycc, JuiceFS). Append a short note covering: tenant `csi` volumes use the `juicefs` StorageClass with capacity pooled in the object storage backend (`STORAGE_PERSISTENCE_SIZE`); clusters with fewer than three Ready nodes run the metadata cluster with single replicas (no availability); tenant file populations in the billions should use an external S3 through `JUICEFS_CONFIG_FILE`. Prose is translated; code terms stay untranslated.

- [ ] **Step 3: Verify**

```bash
cd /home/duanhongyi/Sources/website
grep -n 'JUICEFS_CONFIG_FILE' content/en/docs/quickstart/install-workflow.md content/zh-cn/docs/quickstart/install-workflow.md
! grep -rn -i 'longhorn\|mountpoint' content/en/docs/quickstart/ content/zh-cn/docs/quickstart/
```
Expected: the first grep hits both files; the second prints nothing.

- [ ] **Step 4: Commit (website repo)**

```bash
git add content/en/docs/quickstart/install-workflow.md content/zh-cn/docs/quickstart/install-workflow.md
git commit -m "docs(quickstart): document the juicefs storage installer"
```
