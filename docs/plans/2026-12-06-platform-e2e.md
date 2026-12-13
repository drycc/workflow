# Workflow Platform E2E Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the Workflow-owned platform E2E suite that installs the umbrella chart on kind and proves the CLI user journey: create → push → build → Release → env HTTP → scale → destroy.

**Architecture:** Bash orchestrator + shared library. Envoy Gateway and cert-manager installed outside the umbrella; the umbrella generated from `charts/workflow` (working tree); component images are the pinned published charts. workflow-cli drives the journey via its headless `DRYCC_ENDPOINT`/`DRYCC_TOKEN` path.

**Tech Stack:** Bash, podman, kind, kubectl, Helm, Envoy Gateway, workflow-cli, git/ssh, curl, python3 (stdlib), Woodpecker.

**Spec:** `docs/specs/2026-12-06-platform-e2e-design.md`

## Global Constraints

- Repository: `../workflow`. The suite gates `charts/workflow`/values changes; it installs the working-tree umbrella (generated), not the published chart.
- Core installs a minimal dependency set that includes Quickwit; only FluentBit,
  Grafana, and VictoriaMetrics move to extended. The suite discovered that the
  Controller release pipeline fails without `drycc-quickwit-indexer:7280`.
- Install the complete cert-manager chart in core and extended after Envoy
  Gateway and before the umbrella, matching `install.sh`. The suite discovered
  that app creation reconciles an Issuer even with `certManagerEnabled=false`.
  TLS enablement remains extended.
- Longhorn is replaced by `yandex-cloud/k8s-csi-s3` (chart 0.43.7, GeeseFS mounter) backed by the platform's RustFS, with a `s3-rwx` StorageClass, because the Controller's `csi` volume type requests `ReadWriteMany`. NFS (`csi-driver-nfs`, in-tree `nfs`) cannot mount on rootless kind; the platform's own `s3.csi.drycc.cc` has no provisioner. Do not use Longhorn on kind.
- Cilium and MetalLB are not installed; kindnet and port-forwarding provide the same platform behavior for this journey.
- Envoy Gateway is installed outside the umbrella (standard CRDs + `GatewayNamespace` mode + `GatewayClass/eg` + `EnvoyProxy/eg` ClusterIP); no MetalLB.
- The kind node's containerd treats `127.0.0.1:5555` as HTTP, and the harness adds a CoreDNS rewrite for `drycc-passport.<platformDomain>`.
- Before saving and loading an image into kind, always pull mutable `:canary`, `:latest`, and `:latest-*` references even when they exist locally. Pull normal versioned tags and digest-pinned references only when absent so offline and reused fixtures do not gain needless pulls. Chart and image versions must agree because a newly resolved chart can require behavior absent from a stale binary cached under a mutable tag.
- Host kind/helm are authoritative and recorded; helm v3/v4 accepted. Create the Podman kind node with a run-local `containers.conf` containing `pids_limit = 65536` via `CONTAINERS_CONF`. On both create and reuse, resolve the actual node image and use its `ctr -n k8s.io oci spec` output to install `/etc/containerd/cri-base.json`, preserving all unrelated OCI content while setting one `RLIMIT_NOFILE` entry to soft and hard 65536. Idempotently configure `base_runtime_spec` in the CRI table, restart containerd, and wait for node Ready. Also read and log `/proc/sys/fs/inotify/max_user_instances` on both paths; below 1024, write the node's formal `/etc/sysctl.d/99-drycc-inotify.conf` with `fs.inotify.max_user_instances = 1024` and apply it with `sysctl -w`, otherwise make no change. Keep that production file and value idempotently across repeated setup and normal cleanup for FluentBit `Inotify_Watcher: true`; never restore an original value or remove the file. Never edit host configuration, add capabilities, or hardcode a node image tag.
- The CLI uses `DRYCC_ENDPOINT`, `DRYCC_TOKEN`, and `DRYCC_WORKSPACE`; the browser login is out of scope.
- Each sample app is container-mode with an in-cluster base image pushed by the harness as `<app>/<app>:base`, keeping the base and output in the current app repository without sharing the build's `latest`, `cache`, or Git tags.
- Never print tokens, passwords, SSH keys, or registry credentials.
- Unique kind cluster and temp dir per run; cleanup only the run's resources.
- English only in tracked files.

## Review Focus

- **Installing the wrong artifact:** the install must use the generated working-tree umbrella, not the OCI-published chart; the resolved dependency versions must be recorded.
- **Journey faked by direct API calls:** every core step must go through workflow-cli where the CLI exposes it (`whoami`, `create`, `config`, `ps`, `scale`, `destroy`); direct curl only for the app's HTTP response.
- **CLI auth not real:** the token must be a real Controller token accepted by the API; `whoami` must succeed before the journey.
- **Build/release not proven:** assert the Release and the built image tag, and that `ps` shows a running web process.
- **RWX faked:** the `csi` volume must bind a real `ReadWriteMany` claim from the `s3-rwx` StorageClass (GeeseFS on RustFS), the app Pod must mount it, and a file written in one Pod must be readable from another.
- **Foreign resource deletion:** cleanup and preflight never blanket-delete clusters; fake-binary tests cover it.

---

### Task 1: Harness skeleton, preflight, kind, and Envoy Gateway

**Files:**
- Create: `_tests/platform-e2e.sh`, `_tests/e2e_lib.sh`, `_tests/test_e2e_lib.sh`, `_tests/README.md`, `Makefile`
- (Envoy Gateway install helpers ported from `../gateway/_tests/e2e_lib.sh`)

**Interfaces:**
- `e2e_cluster_name`, `require_cmd`, `wait_for`, `setup_kind` (host kind/helm recorded; podman provider; helm v3/v4), `cleanup` (run's cluster only; preserves an inherited `KUBECONFIG`), `install_gateway_crds`, `install_envoy_gateway`, `install_gateway_class`, `dump_diagnostics`.
- `PROFILE=core|extended`, `E2E_REUSE`, `E2E_KEEP`, `E2E_ONLY`.

- [ ] **Step 1: Fake-binary tests** (missing tools, host kind/helm accepted, KUBECONFIG preserved, no blanket delete).
- [ ] **Step 2: Implement skeleton + EG helpers; run green.**
- [ ] **Step 3: Live preflight**: kind + EG Ready + GatewayClass accepted, then cleanup.
- [ ] **Step 4: Commit** `test(platform): add e2e harness skeleton`.

---

### Task 2: Umbrella generation, RWX storage, and core install

**Files:**
- Create: `_tests/values-core.yaml`, `_tests/values-extended.yaml`, `_tests/csi-s3.yaml` (chart values)
- Modify: `_tests/e2e_lib.sh` (`generate_umbrella`, `install_umbrella`, `add_passport_dns`, `install_rwx_storage`, `wait_platform_ready`)
- Modify: `_tests/platform-e2e.sh` (register `install`)

**Interfaces:**
- `generate_umbrella`: copy `charts/workflow` to `$E2E_TMP/umbrella`, replace `{{repository}}` with the Drycc charts OCI URL (`oci://registry.drycc.cc/drycc/charts-testing` by default), remove only the fluentbit/grafana/victoriametrics dependency entries and their `.tgz` files from `charts/` for core, retain Quickwit, and run `helm dependency update`.
- `install_umbrella`: `helm upgrade --install drycc $E2E_TMP/umbrella -n drycc --values ... --wait --timeout 30m`.
- `add_passport_dns`: rewrite `drycc-passport.<platformDomain>` to `drycc-passport.drycc.svc.cluster.local` in the CoreDNS Corefile and restart CoreDNS; assert the name resolves from a pod.
- `install_rwx_storage`: after the umbrella is Ready, read `storage-creds`, install `csi-s3` 0.43.7 from `https://yandex-cloud.github.io/k8s-csi-s3/charts` with `_tests/csi-s3.yaml` (StorageClass `s3-rwx`, `mounter: geesefs`, options `--memory-limit 512 --dir-mode 0777 --file-mode 0666 --no-systemd`, endpoint `http://drycc-storage.drycc.svc:9000`, access/secret keys injected at runtime), preload its images, wait for the provisioner and node DaemonSet, then prove a ReadWriteMany claim binds and is cleaned up.
- Values: database three Patroni replicas with persistence disabled (the Controller and Passport use a read-replica URL); valkey one replica (the multi-replica HAProxy proxy answers `<NOSRV>`, a Valkey chart bug); storage four RustFS replicas with persistence disabled and otelcol at 512Mi; quickwit preloaded with `IfNotPresent` and indexer/searcher persistence disabled; controller `appGatewayClass=eg`, `appStorageClass=s3-rwx`, `filerImage` from the registry; gateway `gatewayClass=eg`; platformDomain test domain; single replicas for stateless components.
- `scenario_install`: every Deployment/Job Ready; GatewayClass accepted; Gateway programmed; Registry/Passport/Controller/Builder healthy; `s3-rwx` StorageClass present and a ReadWriteMany claim bound.

- [ ] **Step 1: Failing install assertions (RED).**
- [ ] **Step 2: Implement generation/values/install.**
- [ ] **Step 3: Live run `E2E_ONLY=install`; expect PASS** (record resolved chart versions).
- [ ] **Step 4: Commit** `test(platform): install the umbrella on kind`.

---

### Task 3: CLI acquisition, seed, and the create/config journey

**Files:**
- Create: `_tests/cli.sh`
- Modify: `_tests/e2e_lib.sh` (`acquire_cli`, `seed_admin_token`, `cli_env`, `create_workspace`, `install_cert_manager`)
- Modify: `_tests/platform-e2e.sh` (register `seed-cli`, `create-config`; install cert-manager before the umbrella)

**Interfaces:**
- `acquire_cli`: use `CLI_BIN`; else build `../workflow-cli` if it exists and Go is present; else pull `registry.drycc.cc/drycc/workflow-cli:latest-linux-amd64` and extract `/usr/local/bin/drycc`. Record the resolved source and binary hash.
- `seed_admin_token`: `manage.py shell` in the Controller pod to get/create the admin user and Token.
- `create_workspace`: `drycc workspaces create <workspace> --email ...`; export `DRYCC_WORKSPACE`.
- `cli.sh`: runs `drycc` with `DRYCC_ENDPOINT`/`DRYCC_TOKEN`/`DRYCC_WORKSPACE`, `LANG=C`, and a profile file under `$E2E_TMP`.
- `install_cert_manager`: install `oci://registry.drycc.cc/charts-testing/cert-manager` in namespace `cert-manager` with `--create-namespace`, `clusterResourceNamespace=drycc`, `config.gatewayAPI.enabled=true`, `crds.enabled=true`, and `--wait`; preload its rendered images before the umbrella.
- `seed-cli`: `drycc whoami` succeeds.
- `create-config`: `drycc create <app> --no-remote`; assert the app namespace; `drycc config set KEY=value`; `drycc config` shows it. `drycc volumes add data 1G` (default `csi` type on `s3-rwx`) creates a `ReadWriteMany` PVC that becomes Bound; `drycc volumes info data` records the csi volume without mounting it. The app is kept for the build scenario; `scale-destroy-rwx` destroys it. The suite discovered that `volumes mount` requires a build and its `web` ptype, so the mount moves to Task 4.

- [ ] **Step 1: Failing assertions (RED).**
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Live run `PROFILE=core E2E_ONLY=install,seed-cli,create-config`; expect PASS.**
- [ ] **Step 4: Commit** `test(platform): drive create/config through the cli`.

---

### Task 4: Push, build, and Release

**Files:**
- Create: `_tests/sample-app/` (`Dockerfile` on an in-cluster base, static content); container mode needs no `.drycc` (default `web` ptype, Controller default port 5000)
- Modify: `_tests/e2e_lib.sh` (`push_base_image`, `configure_git_remote`, `wait_build_and_release`)
- Modify: `_tests/platform-e2e.sh` (register `git-push-build`)

**Interfaces:**
- `push_base_image <app>`: push a tiny base image into the in-cluster Registry using `registry-secret` credentials (port-forward `deployment/drycc-registry`) as `127.0.0.1:5001/<app>/<app>:base`, so the app Dockerfile's `FROM 127.0.0.1:5555/<app>/<app>:base` needs no external network and stays inside the current app repository. Set the imagebuilder chart's `containerRegistries` to mark `127.0.0.1:5555` insecure; the build logs in to that proxy address only.
- `configure_git_remote`: generate an SSH key, register it via `drycc keys add`, set the remote directly to the port-forwarded Builder (`ssh://git@127.0.0.1:<port>/<app>.git`), and render the sample Dockerfile's `FROM` for the selected app; do not use the CLI-derived Builder hostname.
- `git-push-build`: run `push_base_image "$app"`; push; wait for the Builder Job and the Release; assert the built image tag in the Registry. Once the Release supplies the `web` ptype, run `drycc volumes mount data web=/data` and assert `drycc volumes info data` shows the mount; do not attempt this before the first build. The intentional-failure scenario likewise runs `push_base_image "$app"` and renders its own base before `RUN exit 1`, so a registry-scope failure cannot satisfy the build-failure assertion.

- [ ] **Step 1: Failing assertions (RED).**
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Live run `E2E_ONLY=git-push-build`; expect PASS.**
- [ ] **Step 4: Commit** `test(platform): push build and release through the stack`.

---

### Task 5: ps and Envoy routing

**Files:**
- Modify: `_tests/e2e_lib.sh` (`envoy_service_for_app`, `port_forward_envoy`)
- Modify: `_tests/platform-e2e.sh` (register `ps-route`)

**Interfaces:**
- `ps-route`: `drycc ps` shows the web process type with a running pod; the Pod has the `data` PVC mounted at `/data`; the app namespace is the app id and the Controller creates `Gateway/<app>` there. The Controller does not assign a default domain, so run `drycc domains add <app>.<platformDomain> -a <app>` first and wait for the HTTPRoute/ListenerSet to carry the hostname; discover that Gateway's Envoy data-plane Service in the app namespace by the Gateway E2E owning-gateway label (`gateway.envoyproxy.io/owning-gateway-name=<app>`), port-forward it, and `curl -H "Host: <app>.<domain>"` (or `--resolve`) returns the sample app response. Assert the app Gateway is Accepted and Programmed with its ClusterIP data-plane Service.

- [ ] **Step 1: Failing assertions (RED).**
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Live run `E2E_ONLY=ps-route`; expect PASS.**
- [ ] **Step 4: Commit** `test(platform): verify ps and envoy routing`.

---

### Task 6: Scale, RWX, and destroy

**Files:**
- Modify: `_tests/platform-e2e.sh` (register `scale-destroy-rwx`)

**Interfaces:**
- `scale-destroy-rwx`: `drycc scale web=2`; assert two Ready pods; write a marker under `/data` in one web Pod and read it from the other with `kubectl exec`; `drycc destroy`; assert the namespace and HTTPRoutes are gone.

- [ ] **Step 1: Failing assertions (RED).**
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Live run `E2E_ONLY=scale-destroy-rwx`; expect PASS.**
- [ ] **Step 4: Commit** `test(platform): prove rwx volumes and destroy the app`.

---

### Task 7: Extended full umbrella and upgrade

**Files:**
- Modify: `_tests/e2e_lib.sh` (`generate_full_umbrella`, `upgrade_umbrella`)
- Modify: `_tests/platform-e2e.sh` (register `full-umbrella`, `upgrade`)

**Interfaces:**
- `full-umbrella`: generate the complete dependency list with no stripping, preload the added images, and `helm upgrade` with `values-extended.yaml`; assert Grafana, FluentBit, and VictoriaMetrics are present and Ready, and record the resolved versions.
- `upgrade`: run `helm upgrade` again with the same chart and runtime values; assert components stay Ready and `_tests/cli.sh whoami` and `apps list` still work. No app is required because `scale-destroy-rwx` has destroyed the core app.

- [ ] **Step 1: Failing assertions (RED).**
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Live run `E2E_ONLY=full-umbrella` and `upgrade`; expect PASS.**
- [ ] **Step 4: Commit** `test(platform): cover the full umbrella and upgrade`.

---

### Task 8: TLS and failure path

**Files:**
- Modify: `_tests/e2e_lib.sh` (`enable_tls`)
- Modify: `_tests/platform-e2e.sh` (register `tls`, `failure`)

**Interfaces:**
- `tls`: reuse the cert-manager installation already required by core; upgrade with `global.certManagerEnabled=true`, let the gateway chart create its Certificate/Issuer, then substitute a same-name selfSigned test Issuer; assert Certificate/drycc-auto-tls Ready, both Secret PEM fields, and a Programmed Gateway https-443 listener. No app is required.
- `failure`: `drycc create Invalid_App` fails with a clear 4xx API error; throwaway app `e2ebad` reuses the registered SSH key and pushes `RUN exit 1`; the imagebuilder Job reaches Failed=True, the push reports an error, the Release list stays unchanged from its pre-push baseline (an initial app-creation Release may exist), and the app is destroyed.

- [ ] **Step 1: Failing assertions (RED).**
- [ ] **Step 2: Implement.**
- [ ] **Step 3: Live run `E2E_ONLY=tls` and `failure`; expect PASS.**
- [ ] **Step 4: Commit** `test(platform): cover tls and failure paths`.

---

### Task 9: CI pipeline and publication gating

**Files:**
- Create: `.woodpecker/e2e-linux.yml`
- Modify: `.woodpecker/publish.yml` (`depends_on: [e2e-linux]`)
- Modify: `_tests/README.md`

**Interfaces:**
- `labels: type: e2e`; the existing `e2e-smoke` step remains `PROFILE=core` on `push`/`tag`/`cron` (PR optional after stable runs); add `e2e-extended` running `PROFILE=extended _tests/platform-e2e.sh` on `tag`/`cron` only; no publish credentials; the umbrella publish waits on the E2E.

- [ ] **Step 1: Write and validate the pipeline (PyYAML, dependency names).**
- [ ] **Step 2: Update README.**
- [ ] **Step 3: Commit** `ci: gate umbrella publication on platform e2e`.

---

### Task 10: Full verification and status

**Files:**
- Modify: `docs/specs/2026-12-06-platform-e2e-design.md` (status)
- Modify: `_tests/README.md` (evidence)

- [ ] **Step 1: Run `PROFILE=core` and `PROFILE=extended` on the current HEAD; both must PASS.**
- [ ] **Step 2: Record evidence: date, commit, kind/node, resolved umbrella chart versions, CLI version, scenario durations, commands.**
- [ ] **Step 3: Set the design status to `Implemented` only if both profiles pass; otherwise `Partially implemented` with the gaps.**
- [ ] **Step 4: Commit** `docs: record platform e2e verification`.