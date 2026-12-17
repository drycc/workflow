# JuiceFS Application Storage Design

## Intent

Application tenants need the Controller `csi` volume type to be a shared
filesystem that:

- is `ReadWriteMany` (mountable by every replica of a process type);
- has capacity decoupled from node disks (one object-storage-backed
  pool, expandable without touching per-node storage);
- is cheap per byte; and
- is POSIX-compatible so tenant workloads such as `git` repositories and
  SQLite databases function on a mounted volume.

Performance is explicitly not a requirement: correctness, capacity, and
cost per byte are what matter. The scale target is tenant businesses
with millions of files per tenant — billions of files across the
platform.

The mechanism is one JuiceFS Community Edition filesystem per platform
install: data as objects in object storage (the platform's RustFS by
default, or an external S3), metadata in a TiKV cluster managed by
TiDB Operator v2, exposed through the JuiceFS CSI driver as a
dynamically provisioned `ReadWriteMany` StorageClass.

## Why

- JuiceFS is a shared filesystem, so `ReadWriteMany` is the native access
  mode instead of an emulated one over block storage.
- All file data is stored as objects; capacity is the object-storage
  pool (the RustFS volume or the external S3 account), not a multiple of
  replica counts on node disks.
- JuiceFS passes the full pjdfstest suite and the file-system portion of
  LTP; it supports `flock`, traditional `fcntl` record locks, and `mmap`,
  which is what `git` and SQLite (rollback journal mode) require.
- The metadata engine is TiKV: JuiceFS documents ~300 bytes of metadata
  per file in key-value engines, and TiKV is the horizontally scaling
  engine behind JuiceFS's own multi-hundred-billion-file service tiers.
  A single relational engine was rejected: it saturates in the single-
  billions range where this platform is expected to operate.

## Goals

1. `install_juicefs` in `install.sh` deploys, idempotently: the TiDB
   Operator v2, a PD/TiKV metadata cluster, the JuiceFS CSI driver, and
   a dynamically provisioned StorageClass named `juicefs` — using the
   existing `helm_upgrade` and mirror conventions.
2. The Controller's `appStorageClass` defaults to `juicefs` in
   `install.sh`, `charts/workflow/values.yaml`, and the drycc-up Helm
   templates.
3. The configuration surface is a single variable,
   `JUICEFS_CONFIG_FILE`, holding a full Kubernetes manifest that
   overrides the installer-generated default, following the
   `METALLB_CONFIG_FILE` convention. When it is unset, the installer
   generates and applies the default manifest itself.
4. PD and TiKV replica counts adapt to the count of Ready nodes:
   three or more nodes deploy three replicas each (Raft availability);
   fewer deploy one replica each (single-node and small clusters run
   out of the box, without availability, documented as such). Re-running
   the installer after adding nodes scales the cluster in place.
5. `install_longhorn` and `install_mountpoint` are removed from
   `install.sh` together with their call sites in the default flow and
   the `upgrade` function, and their chart mirror entries are removed
   from the drycc-devops mirror service.

## Non-goals

- High availability on clusters with fewer than three nodes: one PD and
  one TiKV replica run there, with no Raft availability, and this is
  stated in the documentation.
- Per-tenant quota enforcement. Tenant volumes are bounded by the whole
  filesystem's capacity, which is the intended "effectively unlimited"
  behavior; JuiceFS Community Edition has no directory quota to enforce
  anyway.
- Automatic data migration for application volumes that already exist
  on another StorageClass. Operators copy data between mounted volumes
  manually; the website docs carry a generic runbook section.
- Changing the platform e2e kind profile: the kind suite keeps using
  the `s3-rwx` StorageClass (`yandex-cloud/k8s-csi-s3`, GeeseFS) backed
  by RustFS. `install_juicefs` targets the k3s production installer only.
- Serving the platform's own `database`, `valkey`, and `storage` volumes.
  Those stay on node-local storage (default StorageClass).
- Redesigning the RustFS deployment itself. Tenants with billion-file
  populations use an external S3 through `JUICEFS_CONFIG_FILE` so the
  data plane leaves the cluster; the `storage` component is not modified
  in this delivery.

## Anti-goals

- A large environment-variable surface. Component-level configuration
  lives in the manifest, not in a pile of variables.
- A boot-path circularity: no component of the platform boot sequence
  may depend on the `juicefs` StorageClass. `install_juicefs` runs after
  `install_drycc` so its backend and credentials already exist.
- Encoding credentials in tracked files or in Helm values. RustFS
  credentials are read at install time from the live cluster Secret;
  external-S3 credentials live only in the operator's
  `JUICEFS_CONFIG_FILE`, which is never tracked.

## Constraints

- `install.sh` conventions: `helm_upgrade` helper, chart repositories
  mirrored under `drycc-mirrors.drycc.cc/<name>-charts/`, GitHub
  release assets mirrored through path prefixes like
  `drycc-mirrors.drycc.cc/<org>/`, colored English log messages,
  `--reset-then-reuse-values` in `upgrade()`.
- `install_juicefs` must run after `install_drycc`: the default data
  backend is the `storage` component's `drycc-storage` Service (S3 API
  on port 9000, credentials in the `storage-creds` Secret in namespace
  `drycc`), which does not exist before the platform is installed.
- Nodes must expose `/dev/fuse`; this is already a platform requirement
  for FUSE-based CSI drivers.
- Kubernetes >= 1.30 and kubectl >= 1.30: the TiDB Operator v2 line's
  hard requirement; the k3s version installed by `install_k3s_server`
  must satisfy it.
- The TiDB Operator v2 line publishes its Helm chart to an OCI registry
  only (`ghcr.io`), which the path-based mirror service cannot proxy.
  The operator is therefore installed from its GitHub release manifests
  (CRD and deployment YAML) through the mirror's GitHub proxy, with the
  release resolved by `get_latest_github_release` filtered on
  `^v2\.[0-9]+\.[0-9]+$` (v1 line and prereleases never match; resolves
  to v2.0.1 as of this writing).
- Images are pulled from their public registries as published by the
  chart (`juicedata/*`, `registry.k8s.io` sidecars) and by PingCAP
  releases; a restricted environment overrides image repositories
  through `JUICEFS_CONFIG_FILE`.
- Chart versions are not pinned in `install.sh`; the mirror serves the
  chart repository's latest, matching the existing infrastructure-chart
  practice.
- TiKV requires SSD-class persistence (local-path is acceptable only
  when the node's disk is SSD-class) and at least three nodes for
  three-replica availability.
- The e2e kind profile is out of scope (see non-goals).
- Tracked text is English only; documentation states current behavior
  without narrating component history.

## Approaches

The architecture fork is the metadata engine, and the choices are
per-filesystem and effectively permanent for the install (a later
switch is an offline `juicefs dump | juicefs load` migration):

1. **TiKV via TiDB Operator v2 (chosen).** Component-level CRDs
   (`Cluster` + `PDGroup` + `TiKVGroup`, no TiDB component); horizontal
   metadata scaling by adding TiKV replicas; Raft availability at three
   replicas; ~300 bytes per file, reaching hundreds of millions to
   billions of files.
2. **A dedicated single PostgreSQL (rejected).** Its comfortable ceiling
   (tens of millions of files, ~600 bytes each) sits below this
   platform's stated scale target, and keeping it alongside TiKV as a
   second profile doubles the installer's code paths permanently.
3. **The platform `database` component as metadata engine (rejected).**
   Tenant application storage would depend on the platform database's
   availability and on a bootstrap step inside the platform chart;
   layers stay decoupled instead.
4. **Redis metadata engine (rejected).** Officially suitable for testing
   only.

The configuration surface fork is the input style:

1. **A single manifest override, `JUICEFS_CONFIG_FILE` (chosen).**
   Follows the `METALLB_CONFIG_FILE` convention: unset means the
   installer generates and applies its default manifest; set means the
   installer applies the operator's manifest verbatim. All component
   configuration — engine topology, external S3 credentials, sizing,
   strict scheduling, trash retention — lives in that manifest.
2. **A set of per-knob environment variables (rejected).** The
   installer already has a convention for component-level overrides
   (`*_CONFIG_FILE`); a dozen new variables would depart from it.

## Design

### Target install flow

```
install_k3s_server → install_helm → install_components
→ install_drycc (database/valkey/storage boot on node-local storage)
→ install_juicefs
```

`upgrade()` calls `install_juicefs --reset-then-reuse-values` in the
same position, after `install_drycc`.

### install_juicefs

1. **CSI driver.** `helm repo add juicefs
   https://drycc-mirrors.drycc.cc/juicefs-charts` (mirroring
   `https://juicedata.github.io/charts/`), then `helm_upgrade` the
   `juicefs-csi-driver` chart into `juicefs-system` with
   `storageClasses[0].enabled=false` — the Secret and StorageClass are
   managed as a manifest, which is also the chart's own production
   recommendation — and with the chart's `csi-dashboard` and its
   `secretManagement` disabled: the dashboard is an authenticated-HTTP
   Secrets browser granted create/update/delete on Secrets
   cluster-wide, which does not belong in the platform's default
   footprint. Operators who want the dashboard enable it through
   `JUICEFS_CONFIG_FILE`.
2. **TiDB Operator v2.** Resolve the latest stable v2 release with
   `get_latest_github_release` on `pingcap/tidb-operator`
   (`^v2\.[0-9]+\.[0-9]+$`; v2.0.1 as of this writing), then
   `kubectl apply --server-side` the release's CRD manifest
   (`tidb-operator.crds.yaml`) and operator manifest
   (`tidb-operator.yaml`) through the mirror's GitHub proxy
   (`https://drycc-mirrors.drycc.cc/pingcap/tidb-operator/releases/download/<version>/...`),
   deploying the operator into `tidb-admin`.
3. **Metadata cluster.** Count Ready nodes:
   `kubectl get nodes --no-headers | awk '$2 ~ /^Ready/ {n++} END
   {print n+0}'`. Three or more Ready nodes deploy three PD and three
   TiKV replicas; fewer deploy one of each. Then `kubectl apply
   --server-side` the metadata manifest in `juicefs-system`: a `Cluster`
   named `juicefs-meta`, a `PDGroup`, and a `TiKVGroup` (no TiDB
   group), TiKV volume default `100Gi` (a cap on local-path, not a
   reservation; ~300 bytes per file means three replicas hold roughly a
   billion files), PD/TiKV component version pinned to the current
   PingCAP LTS. Wait for PD and TiKV group readiness.
4. **Data backend and JuiceFS volume.** If `JUICEFS_CONFIG_FILE` is
   set, `kubectl apply --server-side` the operator's manifest verbatim —
   it replaces the generated metadata cluster, JuiceFS Secret,
   StorageClass, and bucket creation, and its prerequisites (the bucket
   is pre-created; external-S3 credentials live only in that file) are
   documented as the operator's responsibility. The CSI driver chart
   and the TiDB Operator are installed by the installer in either mode.
   If unset, the installer generates and applies the default manifest:
   a one-shot `ghcr.io/rclone/rclone:1.76.1` Job that runs
    `rclone mkdir rustfs:${JUICEFS_BUCKET:-juicefs}` on
   `http://drycc-storage.drycc.svc:9000` (default `juicefs`) if the
   bucket does not exist, with S3 environment configuration and
   credentials read at run time from the `storage-creds` Secret in
   namespace `drycc` (the Job is idempotent);
   and a JuiceFS Secret plus the `juicefs` StorageClass:
   - `provisioner: csi.juicefs.com`, dynamic provisioning,
     `reclaimPolicy: Delete`, `allowVolumeExpansion: true`;
   - JuiceFS volume name `jfs`; `metaurl` is the TiKV form pointing at
     the cluster's PD service; the storage config is the S3-compatible
     backend on the RustFS endpoint with the `storage-creds` keys;
   - `trashDays: 0` — deleted content is reclaimed immediately, matching
     the reclamation semantics of the rest of the platform; a nonzero
     value is an opt-in recovery window set in the manifest;
   - a `pathPattern` unique per PersistentVolume, derived from the
     PVC's namespace and name, so PVCs with equal names in different
     namespaces never share a directory.

Tenant volumes are subdirectories of the single JuiceFS filesystem;
each PVC consumes as much of the pool as it writes. One bucket holds
the whole platform's file content as opaque chunk objects — the file
tree lives only in the metadata engine, which is why the metadata
cluster is the component to back up and size carefully.

### Capacity

The capacity budget is the object-storage pool. On the default RustFS
path it is the RustFS volume (`STORAGE_PERSISTENCE_SIZE`); on the
external-S3 path it is the S3 account. Operators who want large tenant
volumes raise the pool rather than provisioning per-volume storage.
Every small file becomes at least one object: tenant populations in the
billions require an external S3 (or a multi-node RustFS sized for tens
of TiB and billions of objects), and the documentation states this.

### Tenant-facing POSIX semantics

Documented for tenants: close-to-open consistency; `git` works as
expected; SQLite works in rollback journal mode — WAL mode across
multiple pods on a shared filesystem is not recommended. Traditional
`fcntl` locks and `flock` are supported; open-file-description locks
are not (FUSE limitation).

### Repository changes

- **workflow**: `install.sh` (add `install_juicefs`; remove
  `install_longhorn` and `install_mountpoint` and their call sites;
  `CONTROLLER_APP_STORAGE_CLASS` default becomes `juicefs`), and
  `charts/workflow/values.yaml` (`controller.appStorageClass` default
  becomes `juicefs`).
- **drycc-devops**: `mirrors/rootfs/mirrors.py` adds `/juicefs-charts/`
  (upstream `https://juicedata.github.io/charts/`) and `/pingcap/`
  (upstream `https://github.com/pingcap/`, serving the TiDB Operator v2
  release manifests), and removes the `/longhorn-charts/`, `/longhorn/`,
  and `/mountpoint-charts/` entries.
- **drycc-up**: `templates/helm/drycc.yaml` (`appStorageClass`) and
  `templates/helm/drycc-helmbroker.yaml` (`persistence.storageClass`)
  reference the `juicefs` StorageClass. drycc-up's own install flow is
  unchanged: it does not install the StorageClass, so a drycc-up cluster
  provides it out of band or overrides `appStorageClass`.
- **website**: the installation quickstart's environment table and
  component sequence reflect the new flow (the `JUICEFS_CONFIG_FILE`
  variable in, the Longhorn and Mountpoint variables out), and carry
  the capacity note, the fewer-than-three-nodes availability note, and
  the billion-files external-S3 note.

### Verification

- `bash -n install.sh install-cli.sh uninstall.sh` for syntax.
- Render the JuiceFS chart with the installer's values via
  `helm template` to prove the CSI driver is emitted without a
  StorageClass or Secret; render the generated metadata manifest and
  confirm the CR fields against the TiDB Operator v2 API.
- End-to-end verification of a tenant volume (PVC binds, mounts RWX,
  `git init` and a SQLite journal-mode write succeed on it) belongs to
  the installation acceptance on a real cluster and runs only at the
  operator's explicit request.

## Left to the builder

- The exact `Cluster`/`PDGroup`/`TiKVGroup` spec shape for v2.0.1:
  volume entries with `type: data`, the component `version` field and
  the current PingCAP LTS to pin, and the readiness conditions to wait
  on.
- The PD service name the TiKV `metaurl` points at, and whether the
  operator manifest creates the `tidb-admin` namespace or the installer
  must.
- The v2 operator's default affinity behavior when nothing is set, so
  the generated manifest stays correct alongside it (replica counts are
  always ≤ Ready node counts, so required anti-affinity never blocks).
- The exact S3-compatible endpoint syntax in the JuiceFS Secret for a
  custom S3 endpoint (RustFS on `http://drycc-storage.drycc.svc:9000`);
  mirror the form already proven by the e2e GeeseFS configuration.
- The exact Secret key names inside `storage-creds` (read the storage
  chart's Secret template) and whether the bucket-creation Job needs
  RustFS-specific settings.
- The exact `pathPattern` syntax that yields a stable, collision-free
  directory per (PVC namespace, PVC name).
- Whether the CSI controller performs `juicefs format` automatically on
  first volume creation when the Secret is created outside Helm
  (expected: yes); if not, add an explicit format step.
- The one-shot bucket Job manifest details (namespace, service account,
  restart policy, idempotent create).
- The website doc sections that enumerate installer variables and the
  component sequence (both languages).
