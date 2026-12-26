# Workflow Platform E2E Design

**Date:** 2026-12-06
**Status:** Implemented

## Verification evidence

- Core profile (eight scenarios): PASS on Woodpecker pipeline #919 at
  `0ad44aeca7bacc970ae6bc0a139fc40babd5ebe6`.
- Extended profile (13 scenarios: the eight core plus full-umbrella,
  fluentbit-logs, upgrade, tls, and failure): PASS on Woodpecker pipeline #920
  at the same commit, together with chart publication. The FluentBit assertion
  matched the current run's exact marker Pod and stripped log payload
  `4cee5d3f-92fe-4736-8f28-365e7776ab36`; the failure scenario pulled its
  app-scoped base and reached the intentional `RUN exit 1`.
- The fake-binary suite passes 114 checks with zero failures.
- Runner: Podman + kind, privileged imagebuilder and csi-s3/GeeseFS RWX,
  containerd HTTP mirror for `127.0.0.1:5555`, CoreDNS rewrite for
  `drycc-passport.<platformDomain>`, and direct Registry HTTPS checks with
  certificate verification disabled only in the E2E clients.

## 1. Purpose

Add the Workflow-owned platform end-to-end suite: install the assembled Drycc
platform on a disposable kind cluster from the umbrella chart, then drive the
user journey through **workflow-cli** — create an app, configure it, push
source through the real Builder, wait for the build and Release, reach the app
through Envoy Gateway, scale it, and destroy it.

This is the integration layer above the component E2E suites. Component
suites isolate internal behavior; this suite proves the assembled platform
works from the user's entry point.

## 2. Why this suite exists

Every component now has (or is getting) its own gate, but nothing exercises
the platform as a product:

- The umbrella chart's dependency set, values, and install order are only
  exercised at manual install time or by the publish pipeline's packaging.
- The CLI's controller contract (`create`, `config`, `git`, `ps`, `scale`,
  `destroy`) is unit-tested against mocks, not a live Controller.
- Auth wiring (CLI token → Controller → Builder → Passport), storage wiring
  (Database/Valkey/RustFS), and routing (Controller → Gateway API → Envoy)
  cross repository boundaries and have no end-to-end proof.
- The Builder's full `git push` journey was deliberately excluded from the
  component-level Builder work in favor of this suite.

The old `drycc/workflow-e2e` repository filled part of this role and was
removed; this suite replaces it inside the repository that owns integration.

## 3. Goals

- One command (`make test-e2e`) installs the umbrella chart on kind and runs
  the core journey.
- Core proves: install/ready, headless CLI auth, create/config, `git push` →
  build → image → Release, `ps`, HTTP reachability through Envoy, a second push
  whose rolling update serves a new HTTP marker, the log data plane (CLI
  websocket streaming plus Controller event logs searchable in Quickwit),
  scale, destroy.
- Extended proves: the full umbrella (observability components), a unique
  current-run container stdout marker delivered by FluentBit and searchable in
  Quickwit, a repeated upgrade, TLS certificate/listener programming through
  cert-manager, and API validation plus a failing-build path.
- Every assertion crosses a real boundary; the suite is self-contained in the
  Workflow repository and does not use `install.sh` (which targets k3s on
  real nodes).

## 4. Non-goals

- Replacing component E2E suites or `install.sh` acceptance on a real k3s
  cluster.
- Multi-cluster, Dashboard/Organization billing, or the Manager control
  plane.
- Performance, HA, or disaster recovery.
- The browser OAuth login page interaction (the Passport E2E and the
  cross-component PKCE acceptance own that); the CLI uses its documented
  headless `DRYCC_ENDPOINT`/`DRYCC_TOKEN` path.

## 5. Anti-goals

- Installing the published umbrella chart from the OCI registry instead of
  the working tree (the suite must gate changes in this repository).
- Mocking the Controller, Passport, Registry, Database, Storage, Builder, or
  Gateway.
- A slow, flaky suite on every Workflow PR.
- Printing tokens, passwords, SSH keys, or registry credentials.
- Deleting clusters or resources the run did not create.

## 6. Constraints

- The checked-in `charts/workflow/Chart.yaml` contains `{{repository}}`
  placeholders and `x.x.x` dependency versions; the suite generates a
  temporary installable chart (sed the repository, `helm dependency update`),
  exactly as the publish pipeline does.
- Core installs a **minimal dependency set**: builder, imagebuilder,
  controller, gateway, quickwit, valkey, storage, database, registry, passport.
  The generated Chart.yaml drops only fluentbit, grafana, and victoriametrics;
  their `.tgz` files must also be removed from the generated `charts/`
  directory, because Helm renders every chart present there; extended installs
  the complete umbrella. Quickwit is core because the suite discovered that the
  Controller release pipeline writes application logs to
  `drycc-quickwit-indexer:7280` and fails when it is absent.
- The complete cert-manager chart is installed outside the umbrella in both
  profiles, with the same settings as `install.sh` (`clusterResourceNamespace`
  `drycc`, Gateway API support, and CRDs enabled). The suite discovered that app
  creation reconciles a cert-manager Issuer even with the self-signed issuer;
  installing only CRDs is insufficient. The platform installs with the
  self-signed issuer in every profile; the extended TLS scenario switches the
  issuer to ACME.
- Envoy Gateway is installed outside the umbrella, mirroring `install_gateway`
  (Gateway API standard CRDs + EG controller in `GatewayNamespace` mode +
  `GatewayClass/eg` + `EnvoyProxy/eg` with a ClusterIP data-plane Service).
  No MetalLB: the `eg` class's EnvoyProxy forces ClusterIP data-plane
  Services (including per-app Gateways), and the suite port-forwards them.
- The kind node's containerd is configured to pull `127.0.0.1:5555` over plain
  HTTP: the Controller records app images as `127.0.0.1:5555/<app>:<tag>` and
  the Registry proxy DaemonSet serves pulls on that host port.
- Before saving and loading an image into kind, the harness always pulls mutable
  `:canary`, `:latest`, and `:latest-*` references, even when they already exist
  locally. Normal versioned tags and digest-pinned references are pulled only
  when absent, preserving offline and reused fixtures without needless pulls.
  Chart and image versions must agree because a newly resolved chart can
  require behavior absent from a stale binary cached under a mutable tag.
- The full platform requires larger PID and nofile limits than Podman's defaults.
  The harness follows kind's rootless guidance with a run-local `containers.conf`
  containing `pids_limit = 65536`, passed through `CONTAINERS_CONF` only to
  `kind create cluster`. On both create and reuse, it resolves the node image,
  runs that image's `ctr -n k8s.io oci spec`, and preserves the resulting OCI
  spec except for one `RLIMIT_NOFILE` entry with soft and hard values of 65536.
  It copies the spec to `/etc/containerd/cri-base.json`, idempotently sets
  `base_runtime_spec` in the CRI table of `/etc/containerd/config.toml`, restarts
  containerd, and waits for node Ready. It does not edit host configuration, add
  capabilities, or hardcode a node image tag.
- On both create and reuse, the harness reads and logs the kind node's
  `/proc/sys/fs/inotify/max_user_instances`. Below 1024, it writes
  `/etc/sysctl.d/99-drycc-inotify.conf` inside the node with
  `fs.inotify.max_user_instances = 1024` and applies the value with `sysctl -w`.
  At or above 1024, it makes no change. The formal file and effective value are
  persistent production configuration for FluentBit's `Inotify_Watcher: true`;
  repeated setup is idempotent, and cleanup does not restore an original value
  or remove the file. The host's own `/etc/sysctl.d` is never modified and no
  capabilities are added.
- The umbrella wires Passport with `http://drycc-passport.<platformDomain>`
  for both the Controller and the Builder. On kind that name has no DNS, so
  the harness adds a CoreDNS rewrite from `drycc-passport.<platformDomain>` to
  `drycc-passport.drycc.svc.cluster.local` and restarts CoreDNS. This keeps
  the production wiring instead of overriding it with service URLs.
- `global.platformDomain` is a test domain (for example `example.test`);
  the app hostname is `<app>.<platformDomain>`.
- Controller values: `appGatewayClass=eg`, `appStorageClass=s3-rwx` (the
  harness's RWX StorageClass), `filerImage` from the Drycc registry, single
  replicas.
- The RWX proof uses **`yandex-cloud/k8s-csi-s3` with the GeeseFS mounter**,
  installed outside the umbrella and backed by the platform's RustFS. It has a
  real CSI provisioner: a `csi` volume PVC dynamically creates a bucket/prefix
  and mounts it over FUSE, which is `FS_USERNS_MOUNT` and therefore works on
  the rootless podman kind runner. `appStorageClass=s3-rwx`.
- Rejected RWX options, with evidence:
  - `csi-driver-nfs` and the Controller's in-tree `nfs` volume type: the
    kernel denies NFS mounts outside the initial user namespace
    (`mount.nfs4: Operation not permitted`), so they cannot run on rootless
    kind. They need a rootful host.
  - The platform's own `s3.csi.drycc.dev` driver: node-only, no provisioner;
    the Controller's `oss` volume type hand-builds a static PV/PVC, so it
    cannot serve the `csi` volume type's dynamic claim.
  - Longhorn: the production choice, but it is a distributed block store and
    has the same rootful requirement.
  - `cloud-provider-kind` for LoadBalancer Services: it manages node
    containers through the Docker/Podman socket and rootless mode requires
    sudo or `--enable-lb-tunnel`; kind itself ships no LoadBalancer. The
    suite keeps ClusterIP data planes and port-forwarding instead.
- The E2E core does not install Cilium or MetalLB; kindnet and port-forwarding
  provide the same platform behavior for this journey.
- The E2E core does not install Cilium or MetalLB; kindnet and port-forwarding
  provide the same platform behavior for this journey.
- Database, Valkey, and Storage use the umbrella subcharts (real Patroni,
  Valkey, and RustFS) with persistence disabled to fit the single kind node.
  The database keeps its three Patroni replicas (one primary plus two
  replicas) because the Controller and Passport set a read-replica URL to
  `drycc-database-replica`; Valkey runs a single replica because the
  multi-replica HAProxy proxy answers `<NOSRV>` (a Valkey chart bug found by
  this suite); Storage keeps its four RustFS replicas.
- CLI headless auth uses `DRYCC_ENDPOINT`, `DRYCC_TOKEN`, `DRYCC_WORKSPACE`,
  and `DRYCC_CA_CERT` (the CLI's documented environment path); the admin token
  is seeded in the Controller and the workspace is created through the CLI.
- Each sample app is container-mode with a `Dockerfile` whose base image is
  pushed into the in-cluster Registry by the harness (the kind node cannot
  reach Docker Hub). For app `<app>`, the Dockerfile uses
  `FROM 127.0.0.1:5555/<app>/<app>:base`: inside the imagebuilder pod that
  address is the build's own repository-scoped Caddy proxy to the Registry.
  The base and build output therefore share the current app repository, while
  the dedicated `base` tag cannot collide with `latest`, `cache`, or Git tags.
  Do not use a shared cross-repository base, add a gateway exception, or require
  an external base registry. The intentional-failure app uses its own base so
  its build reaches the deliberate `RUN exit 1`. The Dockerfile listens on the
  Controller's default container port (5000) because no `PORT` override is
  necessary.
- The Builder/Imagebuilder run privileged nested podman; the first real run
  must verify the CI `type: e2e` agent supports it.
- Host kind/helm are authoritative and recorded; helm v3 and v4 accepted.

## 7. Approaches considered

| Approach | What it covers | Trade-offs | Decision |
|---|---|---|---|
| **A. Workflow-owned platform E2E from the CLI** | The assembled platform and the user journey | Heaviest suite; owns cross-component acceptance | **Chosen** |
| B. Builder-owned full-stack suite | The build journey | Duplicates the platform install inside a component repo; the user entry point is still untested | Rejected after design review |
| C. Extend component suites | Component internals | Never proves the assembled platform | Rejected |

## 8. Design

### 8.1 Topology

- One kind cluster per run, `drycc-platform-e2e-<suffix>`; `E2E_REUSE=1`
  keeps a development cluster.
- Platform components in `drycc`; the app deploys to its own namespace.
- Installed outside the umbrella: Envoy Gateway (CRDs + controller +
  GatewayClass/EnvoyProxy), the complete cert-manager chart in core and
  extended, and the `csi-s3` (GeeseFS) RWX driver backed by RustFS.
- Installed by the umbrella (core): database, valkey, storage, registry,
  passport, controller, builder, imagebuilder, gateway, quickwit.
- Extended adds: fluentbit, grafana, victoriametrics.

The production `install.sh` also installs Cilium, MetalLB, Longhorn, and the
Mountpoint S3 CSI driver. On kind the suite makes these substitutions:

| install.sh component | E2E choice | Reason |
|---|---|---|
| Cilium CNI | kind's default kindnet | Cilium's BPF/kube-proxy replacement is privileged node plumbing and does not change the platform journey |
| MetalLB | none; port-forward the Envoy Services | the `eg` GatewayClass's `EnvoyProxy` sets `envoyService.type=ClusterIP`, so every data-plane Service (including the Controller-generated per-app Gateways) is ClusterIP; kind has no node IP pool |
| Envoy Gateway | installed identically | required for app routing |
| cert-manager | installed identically in core and extended | every profile serves HTTPS; app creation reconciles an Issuer even with the self-signed issuer; the extended profile covers the ACME issuer |
| Longhorn (RWX `csi` volumes) | `yandex-cloud/k8s-csi-s3` (GeeseFS) + the platform's RustFS, StorageClass `s3-rwx` | dynamic RWX CSI over FUSE; works on rootless kind |
| Mountpoint S3 CSI (`oss` volumes) | not installed; the `storage` chart's `s3.csi.drycc.dev` driver provides `oss` volumes | the Controller's `oss` PV template targets `s3.csi.drycc.dev`; Mountpoint is not referenced |

The Controller creates a `Gateway/<app>` in the app namespace for each app.
Because that Gateway uses the `eg` GatewayClass and the class references the
`EnvoyProxy/eg` with `envoyService.type=ClusterIP`, Envoy Gateway provisions a
ClusterIP data-plane Service for it too. No LoadBalancer is involved; the
`ps-route` scenario port-forwards the app-namespace Envoy Service. MetalLB is
only needed in a real cluster that must expose those Services on a node IP.
kind itself has no LoadBalancer implementation; `cloud-provider-kind` is a
separate host binary that needs root/sudo and rootless tunneling, so the suite
does not use it.

### 8.2 Harness layout

```text
_tests/
  platform-e2e.sh      # orchestrator: preflight, cluster, EG, umbrella, scenarios
  e2e_lib.sh           # helpers: waits, port-forward, chart generation, diagnostics
  cli.sh               # thin wrapper: DRYCC_ENDPOINT/DRYCC_TOKEN + drycc binary
  values-core.yaml     # install_drycc-equivalent values, minimal deps
  values-extended.yaml # full umbrella + observability
  csi-s3.yaml          # csi-s3 chart values: geesefs, s3-rwx, --no-systemd
  sample-app/          # Dockerfile (in-cluster base), container mode
  test_e2e_lib.sh      # fake-binary unit tests for the harness
  README.md            # prerequisites, profiles, failure artifacts
```

The suite obtains the `workflow-cli` binary without requiring a sibling
checkout, because CI clones only this repository:

- `CLI_BIN` points at an existing binary (local development).
- Otherwise, if `../workflow-cli` exists and the host has Go, the binary is
  built from that working tree.
- Otherwise the published CLI image
  `registry.drycc.dev/drycc/workflow-cli:latest-linux-amd64` is pulled and the
  binary is extracted from `/usr/local/bin/drycc` (the CI path).

The CLI drives the journey. Direct `curl` is used only for assertions the CLI
does not expose (for example the app's HTTP response).

### 8.2.1 CLI contract details

- The CLI requires a workspace. `seed-cli` creates one with
  `drycc workspaces create <workspace> --email ...` and exports
  `DRYCC_WORKSPACE`; `DRYCC_ENDPOINT` and `DRYCC_TOKEN` come from the seeded
  Controller token.
- The CLI reaches the platform over HTTPS only: `DRYCC_ENDPOINT` is
  `https://drycc.<platformDomain>:<local port>`, one port-forward of the
  `drycc-envoy` data-plane Service carries the platform TLS listener, the name
  is mapped to `127.0.0.1` in the hosts file because the Gateway routes by
  hostname and the CLI cannot pin a Host header, and `DRYCC_CA_CERT` is Secret
  `drycc-tls` so certificate verification stays on. Every CLI scenario sets
  this endpoint before its first command, which also re-reads the certificate
  after an umbrella upgrade re-issues it.
- `drycc create <app> --no-remote` is used, and the git remote is configured
  directly to the port-forwarded Builder (`ssh://git@127.0.0.1:<port>/<app>.git`).
  The CLI's derived Builder hostname (`<controller-host>-builder.<domain>`)
  assumes DNS that a kind cluster does not provide.
- The Controller gives each app its own namespace named after the app id, so
  `drycc destroy` removes that namespace.
- Assertions that parse CLI output set `LANG=C`/`LC_ALL=C` so the CLI emits
  English on any host.

### 8.3 Install flow

1. Preflight: kind/helm/kubectl/podman/curl/python3 present; host versions
   recorded; podman provider forced.
2. Build and load the component images under test? No — the umbrella uses the
   components' pinned published charts/images; the workflow working tree under
   test is the umbrella Chart.yaml/values only. (Component images are covered
   by their own suites.) The e2e records the resolved chart versions.
3. Install Envoy Gateway (CRDs, controller, GatewayClass/EnvoyProxy), then the
   complete cert-manager chart with `install.sh` parity. Preload both chart
   image sets when the node cannot pull them.
4. Add the CoreDNS rewrite for `drycc-passport.<platformDomain>` and restart
   CoreDNS.
5. Generate the installable umbrella chart from `charts/workflow` (repository
   sed + dependency update) and `helm upgrade --install drycc ... --wait`.
6. Wait for every Deployment/Job Ready; assert the Database, Storage, Quickwit,
   Registry, Passport, Controller, Builder, and Gateway are healthy and the
   Passport `drycc-passport.<platformDomain>` name resolves in-cluster.
7. Install `csi-s3` (GeeseFS) against RustFS with the `storage-creds` keys,
   create the `s3-rwx` StorageClass, and prove a ReadWriteMany claim binds.

### 8.4 Scenario matrix

**Core profile (push/tag/cron; PR optional)**

1. `install`
   - Cluster, EG, cert-manager, umbrella install, all components Ready.
   - GatewayClass accepted and Gateway programmed.
   - Passport admin application set seeded; Registry reachable.
2. `seed-cli`
   - Create an admin token in the Controller pod (`manage.py shell`, the
     Controller E2E pattern); export `DRYCC_ENDPOINT`/`DRYCC_TOKEN`.
   - `drycc whoami` succeeds; `drycc workspaces create <workspace>` owns a
     workspace and `DRYCC_WORKSPACE` selects it.
3. `create-config`
   - `drycc create <app> --no-remote` creates the app namespace;
     `drycc config set KEY=value` persists and `drycc config` displays it.
   - `drycc volumes add data 1G` (the default `csi` volume type) creates a
     `ReadWriteMany` PVC on the `s3-rwx` class in the app namespace and it
     becomes Bound; `drycc volumes info data` records the unmounted volume.
4. `git-push-build`
   - Prepare the sample app with a Dockerfile based on the in-cluster base
     image, no `.drycc` (container mode, default `web` ptype), and a git
     remote pointing at the port-forwarded Builder
     (`ssh://git@127.0.0.1:<port>/<app>.git`).
   - Push; wait for the Builder Job and the Controller Release; assert the
     pushed image tag appears in the Registry.
   - Once the first build and Release have created the `web` ptype, run
     `drycc volumes mount data web=/data` and assert `drycc volumes info data`
     shows the mount. The suite discovered that the Controller rejects this
     mount before a build because the app has no process types.
5. `ps-route`
   - `drycc ps` shows the web process type with a running pod, and the Pod
     has the `data` PVC mounted at `/data`.
   - `drycc domains add <app>.<platformDomain>` assigns the hostname (the
     Controller does not create a default domain); port-forward the app's
     Envoy data-plane Service and `curl` with the app Host header; assert the
     sample app's response.
6. `redeploy`
   - Edit the sample page in the existing repository (never recreate it or
     re-register the SSH key), commit, and push a second time.
   - Assert the new build Job, Registry tag, CLI Release, and Deployment image
     for the new commit; require the app to serve a new HTTP marker through
     Envoy, proving the rolling update.
7. `logs`
   - `drycc ps logs <pod>` exits 0, proving the Controller websocket →
     Kubernetes API streaming path (the sample httpd may print nothing, so the
     exit status is the assertion).
   - Poll the Quickwit `logs-<app>` index through a forwarded searcher Service
     until the Controller's ingested application event logs are searchable.
   - Quickwit assertions query the searcher directly: the Controller's
     `/v2/quickwit` proxy enforces a Passport-introspected `controller:logs`
     scope that the seeded headless token cannot satisfy; proxy authorization
     belongs to the Controller's component tests.
8. `scale-destroy-rwx`
   - `drycc scale web=2`; assert two Ready pods.
   - Write a file under `/data` in one web Pod and read it from the other;
     this proves the RWX StorageClass end to end.
   - `drycc destroy`; assert the app namespace and routes are removed.

**Extended profile (tag/cron)**

9. `full-umbrella`
   - The extended run's initial install still uses the core dependency set.
     Regenerate with the complete dependency set (no stripping), preload the
     added images, and `helm upgrade` with `values-extended.yaml`.
   - Assert the added FluentBit/Grafana/VictoriaMetrics workloads and all core
     components are Ready; record the resolved chart versions.
10. `fluentbit-logs`
    - Generate a UUID and create `drycc-fluentbit-marker-<uuid>` in `drycc`
      with the preloaded `docker.io/library/busybox:1.37` image,
      `imagePullPolicy=IfNotPresent`, and `restart=Never`. Its command prints
      the UUID once to stdout, producing a real container log for FluentBit.
    - Poll Quickwit `logs-drycc` through the forwarded searcher with a
      server-side query that filters `kubernetes.pod_name` to the exact marker
      Pod and searches for the marker; the bounded wait absorbs FluentBit flush
      intervals and Quickwit commit lag. Examine up to 100 returned hits and
      additionally require exact `kubernetes.pod_name` equality with the marker
      Pod and `hit.log.strip()` equality with the marker. Arbitrary or stale
      platform log hits, Quickwit's own search-request logs, and `num_hits`
      alone do not pass. Save bounded valid JSON containing the original `num_hits`
      and only the validated matching hit's `kubernetes.pod_name` and `log`
      fields as `fluentbit-logs-search.json` before deleting the marker Pod on
      success. This retained artifact is matching-hit response evidence, never
      the query.
    - On timeout, print only the last curl exit, HTTP status, and bounded error
      response. Missing indexes, empty results, and commit lag remain retryable
      throughout the wait. Valid empty and nonmatching 2xx responses do not
      copy their successful payloads into the error artifact; transport,
      non-2xx, and malformed-response failures retain bounded diagnostics.
11. `upgrade`
   - Run the documented upgrade path again (`helm upgrade` with the same chart
     and runtime values) and assert components stay Ready.
   - Assert `_tests/cli.sh whoami` and `apps list` still work. No app is needed:
     `scale-destroy-rwx` has already destroyed the core app.
12. `tls`
   - Switch `global.certificateIssuer` to `acme` against the cert-manager
     installation shared with core, allowing the gateway chart to create its
     Certificate and ACME Issuer before substituting a same-name test-only
     selfSigned Issuer (kind cannot satisfy public ACME HTTP01).
   - Assert `Certificate/drycc-tls` is Ready, its Secret has both PEM
     fields, and `Gateway/drycc-gateway` has a Programmed `https-443` listener.
     No app or live application HTTPS request is required.
13. `failure`
   - `drycc create Invalid_App` fails with a clear 4xx API validation error.
   - Create throwaway app `e2ebad`, reuse the registered SSH key, and push a
     sample whose Dockerfile runs `exit 1`; assert the imagebuilder Job reaches
     Failed=True, git push reports an error, and the Release list is unchanged
     from before the push (an initial app-creation Release may already exist).
   - Destroy `e2ebad` and assert its namespace and routes are removed.

### 8.5 Assertion rules

- Assert real CLI output, real Kubernetes objects, real HTTP, and real chart
  releases; never internal component state.
- Log-delivery assertions require the current run's unique marker from real
  container stdout, with exact marker-Pod metadata and stripped-log equality.
  An existing index, unrelated positive hit, or aggregate hit count is not
  enough.
- Bounded waits; no fixed sleeps. The umbrella `--wait` has a long timeout.
- Never print tokens, passwords, keys, request bodies, or authorization data.
  Quickwit failure output is limited to the last curl/HTTP outcome and a
  bounded error response.

### 8.6 Diagnostics and cleanup

- `E2E_KEEP=1` preserves the cluster.
- On failure, dump `helm status`, all Pods/Events, the app namespace, the
  Controller/Builder/Passport logs, the Gateway/route status, and the CLI
  config (redacted).
- Also collect bounded FluentBit current and `--previous` logs, Quickwit
  indexer/searcher logs, and FluentBit Pod JSON reduced to container
  current/last termination state. Print key tails to CI. Missing previous logs
  are best-effort evidence and must not mask the original failure; container
  environment values are excluded.
- Cleanup deletes only the run's kind cluster and temp directory.

### 8.7 CI and local entry points

- New `.woodpecker/e2e-linux.yml` (`labels: type: e2e`): the `e2e-smoke` step
  runs core on `push`, `tag`, `cron` (PR optional after the first stable runs);
  the separate `e2e-extended` step runs extended on `tag` and `cron` only;
  `depends_on: test-linux`? The Workflow repo has no test
  pipeline today — the e2e pipeline runs on its own, and the umbrella
  publish pipeline gains `depends_on: [e2e-linux]`.
- `Makefile` does not exist yet; add one with `test-e2e`/`test-e2e-extended`,
  or document the script entry points.
- Local development uses `E2E_REUSE=1` and `E2E_KEEP=1`.

## 9. Decisions made in this design

These are my calls, open to correction:

- Platform E2E lives in Workflow, driven by workflow-cli.
- The umbrella is installed from the working tree (generated chart), not the
  published release.
- Core installs a minimal component set, but retains Quickwit for Controller
  release logging. FluentBit, Grafana, VictoriaMetrics, and TLS enablement are
  extended; cert-manager itself is core because app creation needs its Issuer
  reconciliation and full controller/webhook installation.
- EG and cert-manager are installed outside the umbrella; no MetalLB;
  port-forward the Envoy data-plane Service for HTTP assertions.
- Longhorn is replaced by `yandex-cloud/k8s-csi-s3` (GeeseFS) backed by the
  platform's RustFS, with the `s3-rwx` StorageClass. The Controller's `csi`
  volume type requests `ReadWriteMany`, so the suite proves the RWX app-volume
  path with a real dynamically provisioning CSI driver that works on rootless
  kind. Cilium, MetalLB, and Mountpoint are production choices that do not
  change this journey.
- CLI auth uses the headless
  `DRYCC_ENDPOINT`/`DRYCC_TOKEN`/`DRYCC_WORKSPACE`/`DRYCC_CA_CERT` path; the
  token is seeded in the Controller and the workspace is created through the
  CLI. The browser login is out of scope.
- The CLI binary is obtained from `CLI_BIN`, a local sibling build when Go is
  available, or the published `workflow-cli` image in CI. CI does not have
  sibling checkouts.
- Component images are the pinned published charts; this suite does not build
  component images.
- The sample app uses container mode with an in-cluster base image.
- Core runs on push/tag/cron initially; PR runs are added after the suite is
  proven stable.

## 10. Left to the builder

- The exact minimal dependency list and values (derived from `install_drycc`,
  with kind-appropriate storage classes and no MetalLB).
- The `workflow-cli` acquisition path, the workspace bootstrap, and the config
  seeding details.
- The sample app contents and the in-cluster base-image push.
- The `csi-s3` chart version, its image set, the `s3-rwx` StorageClass
  parameters (`mounter: geesefs`, `--no-systemd`, `--dir-mode 0777`), and the
  RustFS endpoint wiring.
- Runner sizing/timeouts; the first real run verifies privileged nested
  builds, EG, and the full stack fit the CI e2e agent.
- Whether the gateway/cert-manager install is shared with the Gateway E2E.

## 11. Risks

- **Runtime and capacity:** the full stack on kind is the heaviest suite; core
  also requires cert-manager and all Quickwit roles, so the shared `type: e2e`
  agent may need more CPU/memory. The privileged imagebuilder build must be
  supported. The live run must watch memory rather than dropping Quickwit.
- **Umbrella dependency drift:** the umbrella pulls latest published
  component charts (`x.x.x` wildcard); a component release can change
  defaults the journey assumes. Record the resolved versions on every run and
  pin them if flakiness appears.
- **Database/Storage subcharts on kind:** Patroni and distributed RustFS must
  come up on one node with the kind default StorageClass; resource limits may
  need tuning.
- **RWX storage substitute:** `csi-s3` runs privileged and mounts `/dev/fuse`
  from the node; kind nodes expose it. GeeseFS must run with `--no-systemd`
  because kind has no systemd. The provisioner creates buckets in RustFS, so
  the StorageClass secret must carry the real `storage-creds` keys. If the
  runner is ever rootful, `csi-driver-nfs` can be added as an alternative.
- **CLI headless auth:** `DRYCC_TOKEN` must be accepted by the Controller and
  the CLI must not require a browser for the commands used. The seed scenario
  asserts this before the journey.
- **App image pull path:** the Controller deploys
  `127.0.0.1:5555/<app>/<app>:<tag>`; the node's containerd must reach the
  Registry proxy DaemonSet host port and treat it as HTTP. The kind containerd
  patch and the first app deployment prove this before the HTTP assertion.
- **Envoy Gateway on kind:** `GatewayNamespace` mode and the per-app service
  discovery are already proven by the Gateway E2E; reuse that knowledge.
- **CI runner provisioning:** the e2e pipeline needs a runner with nested
  containers and enough memory; a dedicated `type: e2e` capacity increase may
  be required.

## 12. Rollout

1. Harness, kind, Envoy Gateway, cert-manager, CoreDNS rewrite, umbrella chart generation and install (including Quickwit), and the csi-s3 RWX driver.
2. Seed CLI, workspace, create/config, and the Bound RWX volume without a build or mount.
3. Git push → build → Release, mount `data` at `web=/data`, `ps`, and the Envoy HTTP assertion.
4. Scale/destroy, extended full umbrella, upgrade.
5. TLS and the failure path.
6. CI pipeline, publication gating, evidence record, and design status.