# Workflow platform E2E

The integration suite above the component E2E suites. It installs the assembled
Drycc platform on a disposable kind cluster from the umbrella chart, then drives
the user journey through `workflow-cli`.

Design: `docs/specs/2026-12-06-platform-e2e-design.md`.

## Prerequisites

- `podman` usable for the current user (rootless podman needs cgroup v2 with
  user delegation), `kind`, `helm` (v3 or v4), `kubectl`, `curl`, `python3`.
- Host `kind` and `helm` are authoritative: any valid version is accepted and
  recorded in the run log, never pinned. The CI e2e agent runs kind v0.33.0 and
  helm v3.22.1.
- The harness always runs kind through the podman provider. Set
  `KIND_EXPERIMENTAL_PROVIDER` only to override deliberately.
- Envoy Gateway is pulled from `oci://docker.io/envoyproxy`; set
  `EG_CHARTS_URL` to a mirror when docker.io is unreachable.
- The `csi-driver-nfs` chart comes from
  `https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts`;
  the repo is added with `--force-update` (set `CSI_NFS_REPO_URL` to a mirror).

### Rootless hosts cannot run this suite

The core install needs a kind node in the initial user and mount namespace.
Two hard requirements fail on a rootless podman host:

- **NFS cannot be mounted.** The kernel refuses filesystems without
  `FS_USERNS_MOUNT` (NFS, ext4, ...) outside the initial user namespace, so
  `csi-driver-nfs` returns `mount failed: exit status 32` /
  `Operation not permitted` and the `nfs-rwx` claim never binds. The
  Controller's `csi` volume type and the app-volume path need it.
- **The per-user keyring quota is small.** Rootless kind runs every container
  of every cluster under one uid, and each container's session keyring counts
  against `kernel.keys.maxkeys` (200 by default). The platform runs about 40
  containers; once the quota is exhausted containers fail at init with
  `unable to join session keyring: ... disk quota exceeded`. The harness warns
  when fewer than 100 key slots remain.

Run the suite on a rootful kind/podman host (as the CI `type: e2e` agent does),
or raise the host limits (`sysctl -w kernel.keys.maxkeys=1000000
kernel.keys.maxbytes=10000000`) and switch kind to a rootful provider. The
harness itself never requires root.

Future scenarios need more: a `workflow-cli` binary (or `CLI_BIN`), a sibling
source checkout for the CLI build, and nested-privileged-container support for
the Builder/Imagebuilder pods. The imagebuilder build pod is privileged; the
CI `type: e2e` agent must allow that.

## Usage

```bash
make test-e2e            # PROFILE=core
make test-e2e-extended   # PROFILE=extended
make test-e2e-lib        # fake-binary unit tests, no cluster
```

Direct entry points:

```bash
_tests/platform-e2e.sh --list
_tests/platform-e2e.sh
_tests/platform-e2e.sh --only install
_tests/platform-e2e.sh --only preflight   # harness-only smoke test
```

## Profiles

- `core` (default): kind cluster, Envoy Gateway, the NFS server fixture plus
  `csi-driver-nfs` (`nfs-rwx` ReadWriteMany StorageClass), the CoreDNS
  Passport rewrite, the umbrella install with the minimal component set, and
  the CLI journey (create/config, git push build, `ps`, HTTP through Envoy,
  scale, destroy).
- `extended`: core plus the full umbrella (observability components), upgrade
  and uninstall, TLS through cert-manager, and a failure path.

Task 2 registers `install` as the first core scenario: it creates the cluster,
installs the Gateway API standard CRDs, the Envoy Gateway controller in
`GatewayNamespace` mode, `GatewayClass/eg` and `EnvoyProxy/eg` (ClusterIP data
plane), installs the NFS server fixture and `csi-driver-nfs` with the `nfs-rwx`
StorageClass, adds the CoreDNS rewrite that resolves
`drycc-passport.<platformDomain>`, generates the installable umbrella chart
from `charts/workflow`, installs it into `drycc`, and asserts every workload
and upgrade Job is Ready, the Gateway is `Accepted` and `Programmed`, the
Registry answers 401 on `/v2/`, and `nfs-rwx` exists. `preflight` remains the
smaller harness-only smoke test for debugging (`--only preflight`).

## Environment variables

| Variable | Meaning |
| --- | --- |
| `PROFILE` | `core` (default) or `extended`. |
| `E2E_REUSE` | `1` reuses the fixed `drycc-platform-e2e-dev` cluster and its kubeconfig under `~/.cache/drycc-platform-e2e/`. |
| `E2E_KEEP` | `1` keeps the kind cluster and the run directory after the run (useful with failures). |
| `E2E_ONLY` | Comma-separated scenario names to run instead of the profile list. |
| `E2E_PRELOAD` | `0` skips preloading the chart images into kind (the node then needs registry egress). |
| `DRYCC_CHARTS_URL` | OCI repository for the component charts (default `oci://registry.drycc.cc/drycc/charts-testing`). |
| `E2E_PASSPORT_ADMIN_PASSWORD` | Passport admin password; a random one is generated per run otherwise. It never enters a tracked file. |
| `CSI_NFS_CHART_VERSION` | `csi-driver-nfs` chart version (default `4.13.6`). |
| `EG_CHARTS_URL` | Envoy Gateway OCI chart registry (default `oci://docker.io/envoyproxy`). |
| `ENVOY_GATEWAY_VERSION` | Envoy Gateway release (default `v1.10.0`). |
| `EG_CONTROLLER_IMAGE` / `EG_ENVOY_IMAGE` | Preloaded EG control-plane and Envoy data-plane images. |
| `CLUSTER` | Kind cluster name override (defaults to the run/cluster name). |
| `KUBECONFIG` | Inherited kubeconfig; the harness never deletes one outside its run directory. |

## Layout

- `drycc`: fixed release namespace for the umbrella chart (not configurable);
  it also hosts the NFS server fixture and the RWX probe claim.
- `envoy-gateway-system`: Envoy Gateway controller. EG is installed outside the
  umbrella, mirroring `install.sh`; there is no MetalLB, so the data-plane
  Services are ClusterIP and scenarios port-forward them.
- `kube-system`: the `csi-driver-nfs` controller and node plugin, installed from
  the upstream Helm chart; the chart creates StorageClass `nfs-rwx`
  (provisioner `nfs.csi.k8s.io`, server `nfs-server.drycc.svc`, share
  `/nfsshare`). The Controller's `csi` volume type requests `ReadWriteMany`.
- Each app deploys to its own namespace.
- The kind config patches containerd with a registry mirror for
  `127.0.0.1:5555`: the in-cluster Registry proxy serves on the node hostPort
  5555 and the Controller pulls app images as `127.0.0.1:5555/<app>:<tag>`,
  which must be plain HTTP (the registry has no TLS in kind).

## Failure artifacts

On failure the harness writes diagnostics to the run's temporary directory
(under `${TMPDIR:-/tmp}/drycc-platform-e2e.*`):

- `diagnostics/nodes.txt`, `pods.txt`, `events.txt`
- `diagnostics/gatewayclasses.yaml`, `gateways.yaml`, `eg-pods.txt`,
  `eg-logs.txt`
- `diagnostics/platform-resources.txt`, `platform-workloads.txt`,
  `platform-pods.yaml`, `helm-releases.txt`, `helm-status.txt`
- `diagnostics/<component>.log` for the Controller, Passport, and Builder

The directory is printed on failure. Set `E2E_KEEP=1` to keep the cluster and
the run directory for inspection; without it, cleanup deletes only the run's
`drycc-platform-e2e-<suffix>` cluster, a kubeconfig created under the run
directory, and the run directory itself. Inherited `KUBECONFIG` files and other
kind clusters are never touched.