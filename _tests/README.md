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
- The `csi-s3` chart comes from
  `https://yandex-cloud.github.io/k8s-csi-s3/charts`; the repo is added with
  `--force-update` (set `CSI_S3_REPO_URL` to a mirror).
- cert-manager comes from the upstream OCI release
  `oci://quay.io/jetstack/charts/cert-manager` (CN installs use
  `oci://m.drycc.cc/quay.io/jetstack/charts/cert-manager`) and is installed
  with the same settings and pinned version as `install.sh`; set
  `CERT_MANAGER_CHART_URL` to a mirror when needed.

### Image freshness

Before saving and loading an image into kind, the harness always runs
`podman pull` for mutable `:canary`, `:latest`, and `:latest-*` references,
even if the tag already exists locally. Normal versioned tags and digest-pinned
references retain pull-only-when-absent behavior, so offline or reused fixtures
do not gain needless pulls. Chart and image versions must agree: a newly
resolved chart can require behavior that is absent from a stale binary cached
under a mutable tag.

### CI agent requirements

The pipeline runs on a dedicated Woodpecker agent labeled `type: e2e`.
The agent environment must provide `kind`, `helm`, `kubectl`, `podman`, `curl`,
and `python3`. Size it for the complete platform rather than a single
component: at least 8 vCPU and 16 GiB RAM are recommended for core, including
cert-manager, Quickwit, Registry/Storage, image preloading, and a nested app
build. Extended adds Grafana, FluentBit, and VictoriaMetrics to that same node,
so it needs additional headroom. Avoid sharing the agent with another E2E or
build job.

The `addon-sources` step clones the self-contained bundles in
`_tests/fixtures/addon-sources` into the shared CI workspace, detaches each
checkout at its pinned API, runtime, or Helm provider revision, and verifies
the resulting HEAD. It does not require a public Git remote. The `e2e-smoke`
step then runs `PROFILE=core` on push, tag, and cron. The separate `e2e-addons` step
runs `make test-addons-e2e` on those same events, and `e2e-extended` runs
`PROFILE=extended` only on tag and cron. `depends_on` chains the kind steps
as smoke → addons → extended: two complete kind platforms at once exceed a
single 16 GiB agent. The extended full umbrella, two additional upgrades,
TLS, and intentional build failure are too heavy for every push.

The harness journals its kind cluster with the host-side agent-cleanup reaper
(`/usr/local/lib/agent-cleanup/lib.sh` on Woodpecker e2e agents): when CI
cancels or times out a run, the SIGKILL to the process group prevents the
script's own EXIT trap from running, and the reaper reclaims the journaled
cluster instead of leaving it orphaned on the agent. On machines without the
library the harness's own EXIT trap remains the only cleanup.

The agent must support nested containers and privileged Kubernetes pods: the
Imagebuilder build pod and csi-s3 node plugin are privileged. It must also
allow the kind node to expose `/dev/fuse` to the csi-s3 node plugin for
GeeseFS. These are runner/host requirements in addition to the rootless
keyring settings below.

The harness patches the kind node's containerd configuration with an HTTP
registry mirror for `127.0.0.1:5555`. The agent must permit that hostPort and
loopback pulls from the node; do not replace the endpoint with HTTPS. No
separate registry credential or mirror setup is required in the pipeline.

### Rootless hosts and FUSE

The ReadWriteMany path uses `yandex-cloud/k8s-csi-s3` with GeeseFS, backed by
the umbrella's RustFS at `http://drycc-storage.drycc.svc:9000`. The driver
dynamically creates a bucket/prefix for each claim. Its node plugin is
**privileged** and mounts **`/dev/fuse`** from the kind node; the runner must
permit both. GeeseFS then mounts the volume over FUSE, which is allowed in a
rootless user namespace. The `s3-rwx` mount options include `--no-systemd`
because kind has no systemd.

The harness reads `accesskey` and `secretkey` from the umbrella's
`storage-creds` Secret only after the platform is Ready, and injects them into
the csi-s3 Helm release at runtime. They never enter tracked values or logs.

Rootless podman otherwise charges every nested runc session keyring to one host
uid, exhausting `kernel.keys.maxkeys` (200 by default). The disposable kind
node's containerd config sets `NoNewKeyring = true`, so test containers share
keyrings instead of consuming one per container. The harness still checks the
quota before creating the outer Podman node and warns when it is tight. The
harness never needs root for podman or kind; its only host write is the
hosts-file mapping for the CLI's platform hostname (`PLATFORM_HOSTS_FILE`,
`/etc/hosts` by default), which it removes again on cleanup. CI runs its
pipeline steps as root, so that write always succeeds there; a rootless
developer host needs passwordless `sudo` for that file or must already map
`127.0.0.1 drycc.example.test`, and the harness fails with that guidance
rather than skipping the mapping.

The full platform requires larger PID and nofile limits than Podman's defaults.
Following kind's rootless guidance, the harness writes a run-local
`containers.conf` with `pids_limit = 65536` and sets `CONTAINERS_CONF` only for
`kind create cluster`. After creation and on every reuse, it resolves the node's
image and runs that image's `ctr -n k8s.io oci spec` to generate a base OCI spec.
The spec preserves all unrelated content and sets one `RLIMIT_NOFILE` entry to
soft and hard 65536. The harness installs it as `/etc/containerd/cri-base.json`,
sets `base_runtime_spec` in the CRI table of `/etc/containerd/config.toml`,
restarts containerd, and waits for the node to become Ready. This does not edit
host container or containerd configuration, add capabilities, or pin a node
image tag.

On both creation and reuse, the harness reads and logs the kind node's
`/proc/sys/fs/inotify/max_user_instances`. A value below 1024 is raised as
persistent production configuration: the harness writes
`/etc/sysctl.d/99-drycc-inotify.conf` inside the node with
`fs.inotify.max_user_instances = 1024` and applies it with `sysctl -w`. A value
of at least 1024 is logged and left unchanged. Repeated setup is idempotent;
normal cleanup never restores an original value or removes the formal file, so
a reused node retains the configuration. This supports the production
FluentBit `Inotify_Watcher: true` setting without changing the host's own
`/etc/sysctl.d` or adding capabilities.

The CLI scenarios acquire `workflow-cli` from `CLI_BIN`, a sibling source
checkout when Go is available, or the published CLI image. Later build scenarios
also need nested-privileged-container support for the Builder/Imagebuilder pods.
The imagebuilder build pod is privileged; the CI `type: e2e` agent must allow that.
Each build scenario pushes its sample base as `<app>/<app>:base` and renders
`FROM 127.0.0.1:5555/<app>/<app>:base`, keeping the base inside the current app
repository allowed by the imagebuilder gateway. The dedicated `base` tag does
not collide with build output tags, and the intentional-failure app uses its own
base so the build reaches `RUN exit 1`.

## Usage

```bash
make test-e2e            # PROFILE=core
make test-e2e-extended   # PROFILE=extended, including addons
make test-addons-e2e     # install,seed-cli,addons only
make test-e2e-lib        # fake-binary unit tests, no cluster
```

Direct entry points:

```bash
_tests/platform-e2e.sh --list
_tests/platform-e2e.sh
_tests/platform-e2e.sh --only install
_tests/platform-e2e.sh --only preflight   # harness-only smoke test
PROFILE=extended E2E_ONLY=install,seed-cli,addons _tests/platform-e2e.sh
```

## Profiles

- `core` (default): kind cluster, Envoy Gateway, the complete cert-manager
  chart, `csi-s3` with GeeseFS on RustFS (`s3-rwx` ReadWriteMany StorageClass),
  the CoreDNS Passport rewrite, and the umbrella install with the minimal
  component set including Quickwit. The CLI journey covers create/config and a
  Bound RWX claim, then git push build, the post-build volume mount, `ps`, HTTP
  through Envoy, a second push with the rolling update serving a new marker,
  the log data plane, scale, and destroy.
- `extended`: all eight core scenarios first, then `full-umbrella`,
  `fluentbit-logs`, `upgrade`, `tls`, `failure`, and `addons`. The initial
  install still uses the core dependency set; `full-umbrella` explicitly
  regenerates the complete chart and upgrades to it. `make test-addons-e2e`
  selects only `install`, `seed-cli`, and `addons`, so Addon acceptance does
  not require an app image build or the observability journeys.

The `install` scenario creates the cluster, installs the Gateway API standard
CRDs, the Envoy Gateway controller in `GatewayNamespace` mode,
`GatewayClass/eg` and `EnvoyProxy/eg` (ClusterIP data plane), then installs the
complete cert-manager chart with CRDs and Gateway API support. App creation
requires this even with the self-signed issuer. The platform always serves
HTTPS: the umbrella wires Passport as `https://drycc-passport.<platformDomain>`,
and the CoreDNS rewrite resolves that name to the platform data-plane Service
(`drycc-envoy`), which terminates the platform TLS. The scenario generates the
installable umbrella chart from `charts/workflow` and installs it into `drycc`.
Once every workload and upgrade Job is Ready, it installs `csi-s3`, creates
StorageClass `s3-rwx`, and runs a busybox Pod that writes and reads a marker
through a real GeeseFS ReadWriteMany mount before checking PV cleanup. Finally
it asserts the Gateway is `Accepted` and `Programmed`, the platform certificate
is Ready with both Secret PEM fields, the `https-443` listener is Programmed,
the data plane answers HTTPS and redirects plaintext component hosts to HTTPS,
Passport OIDC discovery publishes an https issuer, the Registry answers 401 on
HTTPS `/v2/`, Passport DNS resolves, and `s3-rwx` exists. The CLI reaches the
platform by its public hostname through a port-forward of the `drycc-envoy`
data-plane Service: `DRYCC_ENDPOINT` is `https://drycc.<platformDomain>:<port>`,
that name is mapped to `127.0.0.1` in the hosts file, and `DRYCC_CA_CERT`
carries Secret `drycc-tls` so the headless CLI path verifies the platform
certificate instead of disabling verification. `preflight` remains the smaller
harness-only smoke test for debugging (`--only preflight`).

After the route proof, `redeploy` pushes a second commit from the same sample
repository (it never recreates the repository or re-registers the SSH key),
waits for the new build and Release, and requires the app to serve a new HTTP
marker through Envoy. `logs` then covers the core log data plane: `drycc ps
logs` must stream through the Controller websocket (exit status is the
assertion; the sample httpd may stay silent), and the Quickwit `logs-<app>`
index must contain the Controller's ingested application event logs. Quickwit
assertions query the searcher directly over a port-forward: the Controller's
`/v2/quickwit` proxy enforces a Passport-introspected `controller:logs` scope
that the seeded headless token cannot satisfy, and proxy authorization is
covered by the Controller's component tests.

The extended scenarios then run in this order:

1. `full-umbrella` regenerates the working-tree chart without stripping any
   dependency, records the resolved versions, preloads the images, and upgrades
   with the runtime values generated from `values-extended.yaml`. In addition to
   the core readiness checks, it requires Grafana, FluentBit, and the
   VictoriaMetrics agent/insert/select/storage workloads to be Ready.
2. `fluentbit-logs` creates a short-lived BusyBox Pod in `drycc` using the
   preloaded `docker.io/library/busybox:1.37` image. The Pod prints a UUID to
   stdout. The scenario polls Quickwit `logs-drycc` through the forwarded
   searcher with a server-side query that filters `kubernetes.pod_name` to the
   exact marker Pod and searches for the marker, absorbing FluentBit flush and
   commit lag with a bounded wait. The predicate examines up to 100 returned
   hits and additionally requires exact `kubernetes.pod_name` equality with
   that Pod and `hit.log.strip()` equality with the marker. An arbitrary or
   stale platform log, Quickwit's own search-request log, or `num_hits` alone
   cannot pass. The validated matching-hit response evidence, never the query,
   is saved as `fluentbit-logs-search.json` before the marker Pod is deleted on
   success; a timeout prints the last bounded transport/HTTP outcome and error
   response. The helper does not add request data to that diagnostic.
3. `upgrade` runs `helm upgrade` again with exactly the same chart and values,
   waits for every component, and proves `whoami` and `apps list` still succeed.
   It deliberately requires no app because the core journey destroyed `e2eapp`.
4. `tls` changes only `global.certificateIssuer` from `selfSigned` to `acme` and upgrades. The
   gateway chart first creates `Certificate/drycc-tls` and its ACME Issuer;
   the harness then replaces that Issuer with a same-name selfSigned Issuer for
   kind, which has no public HTTP01 ingress. The scenario asserts Certificate
   Ready, both Secret PEM fields, and a Programmed `https-443` Gateway listener.
5. `failure` asserts an invalid app name returns a clear 4xx API error. It then
   creates `e2ebad`, reuses the registered Builder SSH key, and pushes a
   Dockerfile containing `RUN exit 1`. The push must fail, the matching
   imagebuilder Job must reach Failed=True, the Release list must remain
   unchanged from before the push (Controller may create an initial v1 Release
   with the app), and the throwaway app is destroyed.
6. `addons` packages only the sibling `api`, `runtime`, and `provider-helm`
   charts at the exact versions in `addons/versions.env`. Runtime packaging
   validates `_tests/fixtures/runtime-dependencies/SHA256SUMS`, copies the
   locked Crossplane archive and three discovery CRDs into a disposable
   loopback Helm repository, and builds a temporary runtime copy. The real
   runtime dependency and build scripts execute against that repository, so
   all four original SHA-256 checks run and tracked runtime files are never
   edited. Packaging does not invoke Podman or contact an upstream chart or
   CRD endpoint. It pushes those packages over plain HTTP to a temporary
   in-cluster OCI registry, then runs
   `install-addons.sh --providers helm` through the host port-forward with
   `ADDONS_PLAIN_HTTP=1`. `ADDONS_PROVIDER_HELM_REPOSITORY` separately writes
   the same registry's in-cluster Service URL into the Composition, so host
   Helm and Crossplane each use a reachable endpoint. No external chart
   publication occurs; native AWS and Alibaba Cloud providers are neither
   built nor installed.
   The CLI journey creates `e2eaddons` without a source build, discovers the
   Generic class and visible plan fields, applies a BusyBox `sleep 3600`
   workload with a valid Service, and waits for the namespaced Generic XR,
   Helm Release, StatefulSet, and Service. It checks explicit `generic`
   plural identity, plan defaults/overrides, parameter merging, and
   `addon: generic` dispatch. Invalid parameters and changes to create-only
   fields must be rejected without replacing the XR. `addons info` output is
   reapplied verbatim, then an update removes `env` and changes `replicas`
   from 2 to 1 to prove complete parameter replacement without confusing a
   schema-defaulted field with stale merging. The update gate records the
   deployed Helm revision before applying, requires a newer deployed revision,
   and polls the StatefulSet until its current generation is observed and its
   replica, current-replica, and ready-replica counts are all one. The removed
   environment key must also be absent from the current pod template. The
   Python client receives the exact in-cluster provider repository constructed
   for the run, including nondefault registry namespaces and channels. The
   journey validates `addons conn`
   against the connection Secret, rejects App deletion while the Addon is
   attached, removes the Addon and its workload, then destroys the App and
   waits for namespace removal. The registry namespace is removed by the
   shared cleanup path on reuse runs; normal runs delete the whole owned kind
   cluster and its port-forwards.

When the runtime advances its Crossplane version, update the runtime's four
checksum pins and rebuild its test image through the runtime repository's
normal versioned build process. Replace the tracked acceptance inputs from
that image and regenerate their manifest:

```bash
podman run --rm --entrypoint sh <runtime-test-image> \
  -c 'tar -C /opt/runtime-test-dependencies -cf - .' \
  | tar -C _tests/fixtures/runtime-dependencies -xf -
(
  cd _tests/fixtures/runtime-dependencies
  sha256sum crossplane-2.5.0.tgz \
    crds/pkg.crossplane.io_providers.yaml \
    crds/pkg.crossplane.io_deploymentruntimeconfigs.yaml \
    crds/pkg.crossplane.io_functions.yaml > SHA256SUMS
  sha256sum -c SHA256SUMS
)
```

The fixture hashes must match the runtime dependency script's four pins. Keep
the archive version, CRD contents, and runtime source revision in the same
delivery. Regenerate a source bundle with `git -C ../<repository> bundle
create <fixture-path> <ref>` only when `<ref>` identifies the reviewed source
revision; `git bundle list-heads` and the clean-workspace provisioning test
must confirm that exact revision.

The test profiles currently run one Valkey replica. The multi-replica HAProxy
configuration assigns `weight 0` to every backend and was reproduced closing
client connections with `<NOSRV>`; one replica retains the normal chart-generated
password and proxy path without that failure. This keeps the install scenario
independent of the component bug, but deliberately does not test Sentinel
failover.

## Environment variables

| Variable | Meaning |
| --- | --- |
| `PROFILE` | `core` (default) or `extended`. |
| `E2E_REUSE` | `1` reuses the fixed `drycc-platform-e2e-dev` cluster and its kubeconfig under `~/.cache/drycc-platform-e2e/`. |
| `E2E_KEEP` | `1` keeps the kind cluster and the run directory after the run (useful with failures). |
| `E2E_ONLY` | Comma-separated scenario names to run instead of the profile list. |
| `E2E_PRELOAD` | `0` skips preloading the chart images into kind (the node then needs registry egress). |
| `DRYCC_CHARTS_URL` | OCI repository for the component charts (default `oci://registry.drycc.cc/drycc/charts-testing`). |
| `PLATFORM_HOSTS_FILE` | Hosts file the CLI resolves `drycc.<platformDomain>` through (default `/etc/hosts`); the harness appends the mapping and removes it on cleanup. |
| `PLATFORM_TLS_LOCAL_PORT` | Local port for the platform data-plane port-forward the CLI uses (default `18443`). |
| `CERT_MANAGER_CHART_URL` | Complete cert-manager chart (default `oci://quay.io/jetstack/charts/cert-manager`). |
| `CERT_MANAGER_VERSION` | cert-manager chart version (default `v1.22.0`, the `install.sh` pin). |
| `CLI_BIN` / `CLI_IMAGE` | Existing CLI binary override / published image fallback. |
| `CONTROLLER_IMAGE` | Optional `<registry>/<org>/controller:<tag>` override forwarded to umbrella rendering, install, and upgrade; use a locally built image for sibling-source acceptance. The default chart image is unchanged. |
| `E2E_PASSPORT_ADMIN_PASSWORD` | Passport admin password; a random one is generated per run otherwise. It never enters a tracked file. |
| `CSI_S3_CHART_VERSION` | `csi-s3` chart version (default `0.43.7`). |
| `CSI_S3_REPO_URL` | csi-s3 Helm repository (default `https://yandex-cloud.github.io/k8s-csi-s3/charts`). |
| `BUSYBOX_IMAGE` | Preloaded DNS, GeeseFS mount-probe, FluentBit marker-Pod, and Generic Addon workload image (default `docker.io/library/busybox:1.37`). |
| `ADDON_API_ROOT` / `ADDON_RUNTIME_ROOT` / `ADDON_PROVIDER_HELM_ROOT` | Local chart checkouts packaged by the addons scenario (default `../api`, `../runtime`, and `../provider-helm`). |
| `ADDONS_E2E_VERSIONS_FILE` | Exact chart version matrix forwarded to package builds and `install-addons.sh` (default `addons/versions.env`). |
| `ADDONS_E2E_RUNTIME_DEPENDENCIES` | Checksum-manifest directory containing the tracked Crossplane archive and discovery CRDs for offline runtime packaging (default `_tests/fixtures/runtime-dependencies`). |
| `ADDONS_E2E_REGISTRY_LOCAL_PORT` | Host port for the temporary OCI registry port-forward (default `15000`). |
| `EG_CHARTS_URL` | Envoy Gateway OCI chart registry (default `oci://docker.io/envoyproxy`). |
| `ENVOY_GATEWAY_VERSION` | Envoy Gateway release (default `v1.10.0`). |
| `EG_CONTROLLER_IMAGE` / `EG_ENVOY_IMAGE` | Preloaded EG control-plane and Envoy data-plane images. |
| `CLUSTER` | Kind cluster name override (defaults to the run/cluster name). |
| `KUBECONFIG` | Inherited kubeconfig; the harness never deletes one outside its run directory. |

## Layout

- `drycc`: fixed release namespace for the umbrella chart (not configurable);
  it also hosts RustFS and the throwaway RWX probe Pod and claim.
- `addons-e2e`: temporary unauthenticated OCI registry reachable only through
  its in-cluster Service and the harness-owned plain-HTTP port-forward. It is
  removed by the addons cleanup hook; no credentials or external publication
  endpoint are used.
- `crossplane-system`: ordered Addon runtime, shared API, and provider-helm
  catalog releases installed by `install-addons.sh` during the addons
  scenario. Addon instances remain App-scoped and are created only through
  workflow-cli.
- `envoy-gateway-system`: Envoy Gateway controller. EG is installed outside the
  umbrella, mirroring `install.sh`; there is no MetalLB, so the data-plane
  Services are ClusterIP and scenarios port-forward them.
- `cert-manager`: the complete cert-manager controller/webhook/cainjector
  installation and CRDs, required by core app creation as well as extended TLS.
- `kube-system`: the `csi-s3` provisioner StatefulSet and privileged node
  DaemonSet, installed from the upstream Helm chart. The chart creates
  StorageClass `s3-rwx` (provisioner `ru.yandex.s3.csi`, GeeseFS, runtime
  `csi-s3-secret` credentials). The Controller's `csi` volume type requests
  `ReadWriteMany` from this class.
- Each app deploys to its own namespace.
- The kind config patches containerd with a registry mirror for
  `127.0.0.1:5555`: the in-cluster Registry proxy serves plain HTTP on the node
  hostPort 5555 and the Controller pulls app images as
  `127.0.0.1:5555/<app>:<tag>`. Direct port-forwards to the Registry Deployment
  instead use HTTPS; the E2E curl and Podman clients skip verification of its
  generated certificate without disabling the Registry's Basic Auth checks.

## Failure artifacts

On failure the harness writes diagnostics to the run's temporary directory
(under `${TMPDIR:-/tmp}/drycc-platform-e2e.*`):

- `diagnostics/nodes.txt`, `pods.txt`, `events.txt`
- `diagnostics/gatewayclasses.yaml`, `gateways.yaml`, `eg-pods.txt`,
  `eg-logs.txt`
- `diagnostics/platform-resources.txt`, `platform-workloads.txt`,
  `platform-pods.yaml`, `helm-releases.txt`, `helm-status.txt`
- `diagnostics/<component>.log` for the Controller, Passport, and Builder
- `diagnostics/fluentbit-current.log`, `fluentbit-previous.log`, and
  `fluentbit-pods.json` (termination state only; container environment values
  are excluded). A missing previous container is recorded without aborting
  diagnostic collection.
- `diagnostics/quickwit-indexer.log` and `quickwit-searcher.log`
- `diagnostics/addons-resources.txt`, `addons-releases.yaml`, and
  `addons-generic.yaml`
- `diagnostics/addons-crossplane.log` and `addons-chart-registry.log`
- `addons-client/` in the run directory, containing numbered combined-output
  records for every workflow-cli and kubectl invocation, plus the exact TOML
  fixtures and verbatim `addons info` output used by the journey
- `quickwit-last-search-outcome.txt`, `quickwit-last-search-response.json`, and
  `quickwit-last-search-error.txt` in the run directory. Response and error
  files are bounded to 16 KiB and 4 KiB. Exact-marker success evidence is valid
  JSON containing the original `num_hits` and only the validated matching hit's
  `kubernetes.pod_name` and `log` fields, never the query. Valid empty or
  nonmatching 2xx responses leave the error artifact empty; transport, non-2xx,
  and malformed-response failures retain bounded diagnostics. CI prints only
  the curl/HTTP outcome and bounded error, and never adds request data.

The directory is printed on failure. Set `E2E_KEEP=1` to keep the cluster and
the run directory for inspection; without it, cleanup deletes only the run's
`drycc-platform-e2e-<suffix>` cluster, a kubeconfig created under the run
directory, and the run directory itself. Inherited `KUBECONFIG` files and other
kind clusters are never touched.