# Drycc Workflow — Agent Instructions

> Workflow is the open-source integration repository. Read this file before
> changing cross-component architecture, charts, installation, or integration
> documentation. Do not describe target designs as already implemented.

## Language

All repository-tracked text must be in English: commit messages, code and
chart comments, design docs and implementation plans, installer log
messages, and PR/issue text. Do not mix languages in tracked files;
translate before committing. Conversation with the human partner may use
whatever language they prefer.

## Documentation Discipline

Specifications, runbooks, and other normative documents state the rule, not
the history. Write what must be done and why it matters operationally; do
not record decommissioned components, superseded tooling, past releases,
past incidents, or "this replaces X" narratives — that context belongs in
git history, not in tracked documents. When removing a component, remove
its references; when writing a process document, derive the rules without
citing where they came from.

## AGENTS.md Maintenance

AGENTS.md files contain rules only. Do not record modification
history, change logs, session records, dated decisions, or evaluation
narratives in any AGENTS.md; that context belongs in git history.

When a change alters code patterns, conventions, or architecture,
update the affected AGENTS.md in the same commit. Every family
repository keeps an AGENTS.md whose reference block points to this
file as the source of the platform-wide rules; sub-repo files add
repository-specific rules only and never duplicate the common ones.

## Commit Message Format

Commit subjects use `type(scope): subject` with the domain as scope,
for example `feat(gateways): add gateway list and apply methods`.
One commit per feature per repository. Commit messages are English
(see Language).

## Design Discipline

Before designing, inspect the closest existing implementation in the
target repository and name it as the reference. Treat external projects
as semantic references, not local style guides. Satisfy the requirement
with the smallest design and the fewest file changes: no schema
versions, lifecycle states, compatibility envelopes, or extension
points without a current requirement, and no defensive abstractions for
hypothetical callers. Keep changes minimal: no unrelated refactoring,
dependency upgrades, or drive-by fixes in a feature change.

## Drycc Convention Fidelity

For shared build, packaging, test, and release machinery, inspect Controller and
the closest sibling Drycc repositories and reuse their established
implementation directly. This includes Makefile targets and variables,
Woodpecker step structure and command order, image tags, registry login and push
flow, version derivation, and secret scopes. Do not invent repository-specific
scripts, indirection, policies, or abstractions for these common paths. An
intentional difference must be required by current component behavior and
recorded in the relevant design document and affected `AGENTS.md`.

## Test Discipline

Every new feature ships with tests at the layer it changes: unit tests
are mandatory for new logic, and end-to-end tests are mandatory when
the feature changes real cluster behavior or chart wiring. The full
test profile must pass before a feature is claimed complete; never
commit code without tests or report completion without running the
tests locally. Tests are hermetic: they never reach the network, the
package manager, or a real external service — replace external
dependencies with stubs or fakes and keep them deterministic.

## Verification Honesty

Report every skipped, blocked, or impossible verification explicitly.
Never silently skip a check, and never claim a verification passed when
it did not run or did not pass.

## Controller API Contract

The Controller REST API is the single source of truth for the platform
resource API. JSON field names are snake_case; Kubernetes camelCase is
translated at the Controller serializer boundary (`CamelCaseJSONField`).
Every client — controller-sdk-go, workflow-cli, dashboard, TOML
payloads, and documentation examples — mirrors the Controller's
serializer output exactly and never invents field names. CLI command
fields and documentation examples use snake_case (`liveness_probe`,
`http_get`, `backend_refs`); Kubernetes camelCase appears only in prose
about the underlying resources.

## Downstream Synchronization

A change to a repository that sibling repositories consume is not
complete until every consumer pins the new revision and its builds and
tests pass within the same delivery. Check references before starting
and again before claiming completion. Canonical cases:
`controller-sdk-go` changes propagate to `builder` and `workflow-cli`
via commit-hash pinning; `pkg` follows the same rule. Never claim
downstream verification passed when it did not.

## No Committed Local State

Never commit generated artifacts (`vendor/`, `coverage.txt`) or leave a
temporary `go.mod` `replace` directive or `go.work` file in a change.

## CLI Output Fidelity

The TOML printed by `<domain> info` must be re-usable verbatim as
`<domain> apply` input. Documentation examples must mirror real CLI
output, omitting only fields the command context supplies.

## Helm Chart Hygiene

`Chart.yaml` must not contain `engine: gotpl`; Helm v4's strict parser
rejects it. Document chart values with `## @param` blocks.

## Build and Test Command Conventions

Component repositories expose the shared Makefile targets `test-style`,
`test-unit`, and `test`, run inside the `${DEV_REGISTRY}/drycc/go-dev:latest`
or `${DEV_REGISTRY}/drycc/python-dev:latest` image with `DEV_REGISTRY`
exported (see CI-Injected Build Variables). `CODENAME` belongs only to
component base images, not development tooling tags. Keep these target names
when adding or changing Makefiles so CI and humans share one interface.

## Local Development Dependencies

Prefer already-running local PostgreSQL and Valkey/Redis services over
starting containers: probe Unix sockets and `127.0.0.1:5432/6379`, and
check `podman ps` and local processes before spawning containerized
dependencies. Containers and SQLite are fallbacks only.

## Project Purpose

Drycc Workflow packages and documents the open-source CaaS platform. Individual
components live in sibling repositories; this repository owns their integration
chart, installation scripts, cross-repository architecture, and acceptance
requirements.

## Documentation Ownership

The authoritative global Organization integration documents are:

- `docs/specs/2026-11-13-organization-billing-integration-design.md`
- `docs/plans/2026-11-13-organization-billing-integration.md`

Ownership rules:

1. Workflow owns cross-component designs, implementation plans, deployment
   wiring, and multi-cluster acceptance.
2. Component repositories own their internal implementation designs,
   conventions, and project-specific `AGENTS.md` files.
3. Controller owns its durable Usage delivery design in
   `controller/docs/specs/2026-11-18-controller-usage-outbox-design.md`
   and its commercial status client design in
   `controller/docs/specs/2026-11-18-controller-commercial-status-design.md`.
4. Dashboard owns its closed-source Organization, Payment, Billing, Stripe,
   and commercial UI implementation design in
   `dashboard/docs/specs/2026-11-13-dashboard-payment-design.md`,
   and its clickable commercial UI prototype design in
   `dashboard/docs/specs/2026-11-19-dashboard-commercial-ui-prototype-design.md`.
5. The Addons API owns its provider-facing contract in
   `api/docs/provider-contract.md`; the Addons runtime owns its installation and
   upgrade documents in `runtime/docs/`.
6. Do not keep duplicate copies of global designs in component repositories.
   Link to the authoritative document instead.
7. Update the relevant global and component documents when architecture,
   repository structure, build commands, or integration contracts change.

### Subsystem Design Registry

Every authoritative global cross-component design must contain a subsystem
registry. The global document retains each subsystem's responsibility summary
and links to the single authoritative component design file; it does not copy
the component's internal implementation design.

Each registry row records an implementation status:

- `not implemented`: the target design has not been implemented;
- `partially implemented`: some target scope is implemented, and the notes must
  identify the remaining scope;
- `implemented`: the target scope and its required component and integration
  verification are complete;
- `no change required`: existing component behavior already satisfies the
  global design, so no separate component design or implementation is needed;
- `deferred`: the scope is explicitly outside the current implementation, with
  a separate design link when one exists.

Status describes implementation, not the existence, approval, or completeness
of a design document. The Workflow registry is the authoritative cross-component
status index. When a subsystem implementation and its required verification are
complete, update its registry status in the same delivery. If the component
design also carries a status header, update it at the same time so the two never
conflict. Do not mark a design implemented merely because code or a design file
exists.

## Related Sibling Projects

Read each project's own `AGENTS.md` before modifying it.

| Project | Role in the integration |
| --- | --- |
| `../passport` | User identity and OAuth/OIDC. It is not a Workspace or Organization authority in this design. |
| `../controller` | Per-cluster resource plane and authority for local Workspace, members, invitations, and resource authorization. |
| `../controller-sdk-go` | Go SDK for Controller-compatible APIs and the CLI contract. |
| `../workflow-cli` | End-user CLI with existing full cluster-scoped Workspace management. |
| `../gateway` | Gateway API and hostname routing charts. |
| `../dashboard` | Closed-source commercial control plane; owns Organization, WorkspaceBinding, Payment, Usage, Billing, and commercial UI implementation documents locally. |
| `../manager` | v1 commercial control plane with existing Cluster registration, current-Cluster UI state, and URL-path Controller proxying. It is a multi-cluster reference, not a Dashboard v2 runtime dependency or billing model. |
| `../builder`, `../imagebuilder` | Source-to-image build components. |
| `../database`, `../valkey` | Persistence and cache infrastructure. |
| `../registry`, `../storage` | Registry and object storage components. |
| `../grafana`, `../victoriametrics`, `../fluentbit`, `../quickwit` | Metrics, logging, and observability components. |
| `../base` | Debian base container image shared by all component images (`FROM ${DEV_REGISTRY}/drycc/base:${CODENAME}`). |
| `../common` | Shared Helm library chart, forked from Bitnami, that groups common logic across drycc charts. |
| `../filer` | File/object service image consumed by the Controller for per-app file storage. |
| `../go-dev`, `../python-dev` | Go and Python development toolbox images used as standard build and test environments. |
| `../pack-images` | Builds and publishes the Cloud Native Buildpacks base images for buildpack app builds. |
| `../stacks` | Compiles binary stack packages on demand; a `<stack>@<version>` git tag is a build request. |
| `../samples` | Sample implementations of core components for learning and testing. |
| `../status` | Uptime monitor and status page for drycc.dev, powered by Upptime. |
| `../website` | Documentation website (Hugo/Docsy); content is bilingual English and Chinese by design. |
| `../resources` | Standalone Kubernetes Service Catalog (svcat) resource manager extracted from the Controller. |
| `../containers` | Drycc Addons containerized application images. |
| `../drycc-addons/addons` | Addon catalog consumed by the Helm Broker; charts follow the Bitnami chart structure. |
| `../api` | Crossplane AddonClass CRD, backend-neutral provider contract, and conformance suite. |
| `../runtime` | Shared Crossplane runtime and data-driven upstream Provider installation. |
| `../provider-helm` | Reference unified Helm provider catalog and instance templates. |
| `../provider-aws` | Native AWS Crossplane Addon provider. |
| `../provider-aliyun` | Native Alibaba Cloud Crossplane Addon provider. |
| `../drycc-devops` | Collection of drycc building tools; a simple, extensible CI engine. |

## Global Organization Invariants

The target global design requires an explicit architecture review to change:

- Dashboard Organization is only a commercial billing and resource-grouping
  entity. It is not an identity, membership, resource-authorization, or global
  Workspace lifecycle authority.
- Each Controller remains the authority for its local Workspace, members,
  invitations, Apps, and resource permissions. Workspace tables are not moved
  to Passport or Dashboard.
- Community deployments use Controller + Passport without Dashboard and retain
  existing Controller-compatible Workspace APIs and full CLI management.
- Passport is shared by all Clusters. A commercial Controller's
  `WORKFLOW_MANAGER_URL` is Cluster-scoped and includes its Cluster ID, for
  example `https://dashboard.example.test/v1/clusters/{cluster_uuid}`. The
  Cluster-scoped route supplies the Cluster context and the shared Passport
  authenticates the service request. Usage payloads do not add a Cluster field;
  do not require per-Cluster Passport deployments or OAuth Applications merely
  to identify the Cluster.
- One Dashboard Organization can bind multiple cluster-scoped Workspaces. The
  canonical external Workspace identity is `(cluster_uuid, workspace_uuid)`.
- A Cluster/Workspace pair has at most one open Organization binding.
  Binding history and accepted billing attribution are immutable.
- Controller does not store Organization, Payment, Stripe, or Billing data.
  Dashboard resolves Usage attribution and Organization billing permissions do
  not grant Controller resource permissions.
- Usage retains a stable event ID, Cluster UUID, Workspace UUID, and occurrence
  time. Dashboard deduplicates delivery and never silently discards unassigned
  or ambiguous Usage.
- Organization archival, Workspace unbinding, and local Workspace deletion do
  not cascade to other Clusters. There is no global Workspace finalizer.
- Dashboard v2 uses the current Dashboard UI as its product baseline.
  Manager v1 is a multi-cluster reference for Cluster registration and
  URL-path Controller proxying for Dashboard Web, not a runtime
  dependency. Dashboard keeps session-scoped cluster context with
  page-level selectors; there is no persistent current-Cluster topbar
  switcher.
- workflow-cli and controller-sdk-go connect directly to the selected
  Controller, not through Dashboard. Existing Controller authentication,
  resource APIs, WebSockets, and Builder behavior remain unchanged. Dashboard
  CLI proxying, `X-Drycc-Cluster`, mandatory CLI Cluster profiles, and a
  separate CLI `builder_url` contract are not required by this design.
- Controller continues calling Dashboard through ManagerAPI for Usage and
  commercial User/App status. App status includes the Controller-local
  `workspace_uuid` so Dashboard can resolve the current WorkspaceBinding and
  Organization Payment without becoming a resource-permission authority.

## Repository Structure

```text
workflow/
  AGENTS.md                  # Integration context and document ownership
  README.md                  # Component index and documentation entry points
  charts/workflow/           # Umbrella chart; values.yaml is the operator surface
  docs/
    release.md               # Formal release runbook (authoritative)
    specs/                   # Global integration architecture
    plans/                   # Cross-repository implementation plans
  _scripts/                  # Repository/release helper scripts
  install.sh                 # Cluster installation; not a test command
  install-cli.sh/.ps1        # CLI installation helpers
  uninstall.sh               # Cluster removal; use only by explicit request
```

## Verification and Development

There is no single root build or unit-test command. Verify the components changed
by a task in their own repositories, then perform integration verification here.

Useful non-destructive checks:

```bash
bash -n install.sh install-cli.sh uninstall.sh
```

For chart changes, inspect `charts/workflow/Chart.yaml` and
`charts/workflow/values.yaml` and run the appropriate Helm rendering/tests with
release-provided values. The checked-in `{{repository}}` dependency placeholders
are not a complete standalone release configuration.

Do not run `install.sh` or `uninstall.sh` against a real cluster unless the user
explicitly requests that deployment operation.

## Umbrella Values Synchronization

`charts/workflow/values.yaml` is the umbrella chart's operator-facing values
surface. The umbrella chart has no templates of its own, so any key that a
component subchart does not read is silently ignored.

When a component chart adds, renames, or removes an operator-facing value,
update this file and `install.sh` in the same cross-repository delivery.

Keep the surface small and curated:

- Expose integration wiring, credentials and admin identity, replica counts,
  persistence, enable/disable toggles, external-service overrides, and new
  capabilities an operator must choose.
- Do not mirror every component value. Leave per-container resources, affinity
  presets, diagnostic mode, internal tuning, and template bodies to the
  component chart.
- Use the component's current key names. When a chart moves a value, rename the
  umbrella key instead of leaving the old one; a stale key such as
  `controller.replicas` or `passport.replicas` does nothing when the chart now
  reads `api.replicas`.
- Write installer values at the level the subchart reads. A root-level `acme`
  block is ignored when the gateway chart reads `gateway.acme`.
- Keep commercial-only values out of the community umbrella. For example,
  `controller.workflowManagerUrl` is set by commercial overlays with `--set` or
  an overlay values file, not by `charts/workflow/values.yaml`.

Verify a values change by parsing the YAML, confirming each key exists in the
component chart, and rendering the affected chart with `helm template` to show
the value is consumed.

## Platform E2E

`_tests/platform-e2e.sh` (`make test-e2e`, `make test-e2e-extended`) installs
the working-tree umbrella chart on kind and drives the user journey through
workflow-cli. `.woodpecker/e2e-linux.yml` gates umbrella chart publication on
it. Keep these constraints when changing the suite or the wiring it covers:

- cert-manager and quickwit are core dependencies, not optional observability.
  App creation reconciles a cert-manager Issuer even with
  the self-signed issuer, and the release pipeline writes app logs to
  `drycc-quickwit-indexer:7280`. Do not strip them from the core profile; only
  grafana, victoriametrics, and fluentbit are extended-only.
- Do not install Cilium, MetalLB, or Mountpoint on kind. kindnet plus
  port-forwarding cover the same journey, and the `eg` GatewayClass's
  EnvoyProxy forces ClusterIP data-plane Services, including the Controller's
  per-app Gateways.
- Dynamic RWX volumes use `yandex-cloud/k8s-csi-s3` (GeeseFS) backed by the
  platform's RustFS (`s3-rwx` StorageClass). NFS cannot be mounted on rootless
  kind (`FS_USERNS_MOUNT`), and the platform's own `s3.csi.drycc.dev` driver has
  no provisioner, so neither can serve the Controller's `csi` volume type
  there. GeeseFS must run with `--no-systemd`.
- The on-cluster app image is `127.0.0.1:5555/<app>/<app>:git-<sha>` by design:
  the imagebuilder Pod pushes through its own proxy and the node pulls through
  the registry-proxy DaemonSet hostPort. kind's containerd treats
  `127.0.0.1:5555` as HTTP. The Controller's authenticated Builder hook must
  accept that address; loopback rejection belongs only on user-supplied images.
- The umbrella wires Passport as `https://drycc-passport.<platformDomain>`,
  which has no DNS on kind; the harness adds a CoreDNS rewrite to the platform
  data-plane Service (`drycc-envoy`), which terminates the platform TLS,
  instead of overriding the production wiring.
- workflow-cli requires a workspace (`DRYCC_WORKSPACE`), and the Controller
  does not assign a default app domain, so the journey must call
  `drycc domains add`.
- workflow-cli accepts only HTTPS, so the journey reaches the platform through
  its data plane, never through a plaintext Controller Service port-forward:
  port-forward `drycc-envoy` 443, set
  `DRYCC_ENDPOINT=https://drycc.<platformDomain>:<port>`, map that hostname to
  `127.0.0.1` in the hosts file (the Gateway routes by hostname and the CLI
  cannot pin a Host header), and pass Secret `drycc-tls` as `DRYCC_CA_CERT` so
  verification stays on. Re-read the certificate after an umbrella upgrade
  re-issues it.
- A volume can only be mounted after the first build: the Controller rejects a
  mount for a process type that does not exist yet.

## Build and Release

Pushing to GitHub triggers automatic builds via Woodpecker
(https://woodpecker.drycc.dev). Every component repository builds and publishes
its own chart on push; tag builds publish versioned charts to
`oci://registry.drycc.dev/drycc/charts/{name}` (non-tag builds use
`drycc/charts-testing`) and release assets to GitHub. Infrastructure charts
(Cilium, MetalLB, cert-manager, Envoy Gateway) are not mirrored into the Drycc
registry: the installer pulls them from their upstream OCI registries at a
pinned version, using `oci://m.drycc.dev/quay.io/...` when
`INSTALL_DRYCC_MIRROR=cn`.

The formal stable-release process — version matrix derivation, component
releases, umbrella verification, release notes, and the GitHub Discussions
announcement — is defined in `docs/release.md`. Follow that runbook for every
stable release. It records the two ordering pitfalls that matter here: the
umbrella chart resolves its `x.x.x` dependency wildcards at workflow tag time
(component charts must be fully published first, and no unrelated version may
land in between), and a failed tag pipeline must be caught by the runbook's
verification steps rather than silently skipping the release.

Component e2e pipelines that need nested kind run only on the dedicated
e2e agent: label the workflow `type: e2e` so Woodpecker schedules it
there (agent fleet details in `../drycc-devops/AGENTS.md`). kind is not
installed on normal build agents, and normal `type: exec` workloads
must not require it.

A Woodpecker workflow timeout is a per-project setting in the Woodpecker
project configuration, not a pipeline-YAML key; Woodpecker rejects an
unknown `timeout:` at lint time. Set it for workflows with hard
run-time bounds so a hung run is killed instead of leaking agent
resources.

## CI-Injected Build Variables

`CODENAME` and `DEV_REGISTRY` are Woodpecker pipeline secrets, injected into
steps as `CODENAME: from_secret: codename` and `DEV_REGISTRY: from_secret:
dev_registry`. They select the Debian base-image codename and the development
image registry for component images. The contract is strict and applies to this
repository and every sibling component repository:

- Never default either variable where it is consumed. No `:-` or `?=` fallback
  and no literal fallback in scripts, Makefiles, or pipeline YAML. A missing
  required secret must fail the pipeline instead of silently redirecting to
  another registry or codename.
- Never constrain either variable to a fixed set of values; do not validate it
  against a list of codenames or registry hosts.
- Never hardcode `registry.drycc.dev` or a codename such as `trixie` where the
  injected variable should flow: production Dockerfile `FROM` lines, image
  builds, and e2e component image references use `${DEV_REGISTRY}` and
  `${CODENAME}` as appropriate. Development tooling references use
  `${DEV_REGISTRY}/drycc/go-dev:latest` or
  `${DEV_REGISTRY}/drycc/python-dev:latest`; `CODENAME` is not a tooling tag.
  Operator-facing published endpoints, chart values, and install-time endpoints
  are separate surfaces and keep their documented defaults.
- Pass them everywhere they are consumed: every Woodpecker step that runs a
  command using them declares the `from_secret` environment mapping, and every
  image build forwards `--build-arg DEV_REGISTRY=...` plus
  `--build-arg CODENAME=...` when its Dockerfile declares `CODENAME`.
- Component Dockerfiles declare `ARG CODENAME` and `ARG DEV_REGISTRY` and use
  `FROM ${DEV_REGISTRY}/drycc/base:${CODENAME}`. Test and tooling Dockerfiles
  based on `go-dev` or `python-dev` declare only `ARG DEV_REGISTRY` and use the
  `latest` tag. The fluentbit repository is the component reference
  implementation. Component-image E2E entry points enforce injection with:

  ```bash
  : "${DEV_REGISTRY:?DEV_REGISTRY must be set by Woodpecker; no default is allowed}"
  : "${CODENAME:?CODENAME must be set by Woodpecker; no default is allowed}"
  ```

New CI steps, test suites, or scripts that need a registry or base-image
codename must take them from these injected variables rather than inventing a
default, including in this repository's own platform e2e suite. Steps that do
not consume a variable do not declare its secret mapping or require its value.

The two registry secrets have distinct roles. `DEV_REGISTRY` is the build and
development source — base-image pulls, dev tooling images such as `go-dev` and
`python-dev`, and locally built e2e image names — and is injected into build,
test, and e2e steps. `DRYCC_REGISTRY` is the publication destination for image
and chart pushes and manifest substitution, injected only into publish steps
together with the registry credentials. Test and e2e steps do not receive
`DRYCC_REGISTRY`, so a harness that invokes an image-building make target
passes `DRYCC_REGISTRY="$DEV_REGISTRY"` explicitly.

The canonical image-build wiring has three parts, landed in the same commit:

1. Dockerfiles declare `ARG DEV_REGISTRY` before the first `FROM`, and every
   base or dev-tooling `FROM` uses `${DEV_REGISTRY}/...`.
2. Every Makefile build target forwards `--build-arg DEV_REGISTRY=...` and
   forwards `--build-arg CODENAME=...` when its Dockerfile declares `CODENAME`.
3. Harnesses invoking image-building make targets pass
   `DRYCC_REGISTRY="$DEV_REGISTRY"` explicitly, because image names derive
   from `DRYCC_REGISTRY`, which is not injected outside publish steps.

Makefiles keep `DRYCC_REGISTRY ?= ${DEV_REGISTRY}` as the documented
local-development bridge; publish steps override it with the injected
`drycc_registry` secret. The `DEV_REGISTRY` variable itself never carries a
Makefile default. The fluentbit and pack-images repositories are the reference
implementations.

## Brand Identity and Console Visual System

Canonical brand assets live in `drycc/.github/assets/` (`../drycc-github/assets/`):
the mark, favicon, 1280x320 banner, 1200x630 social-preview PNG, and generated
460x460 avatar PNG. The website that consumes the mark, favicon, and banner
keeps byte-identical copies under `../website/static/img/`.

The website dark visual system (`../website/sass/_site.scss` and
`_typography.scss`) is the baseline for Passport and Dashboard console surfaces.
Consoles define semantic Tailwind tokens matching the website canvas, surface,
line, ink, brand blue, and emerald values, self-host Open Sans and Fira Mono
with their upstream license texts (Open Sans Apache-2.0, Fira Mono OFL-1.1), and keep the documented accessibility
overrides: solid primary buttons use `#2563eb`/`#1d4ed8`, and `#737373` is
reserved for disabled or decorative text. Do not introduce a second theme or
repaint legacy logos.

Favicon assets are Vite-processed from `src/assets/icons/` so production emits
them under `STATIC_URL` `/assets/` rather than unserved root `public/` paths.
Component repositories own their local migration/test design and `AGENTS.md`
rules; the cross-repository contract and subsystem registry live in
`docs/specs/2026-12-27-drycc-brand-refresh-design.md`. Publishing assets or
uploading organization avatars to GitHub requires explicit authorization.

## Common Mistakes to Avoid

- Do not write historical narratives (retired components, superseded
  tooling, past releases or incidents, "this replaces X") into specs,
  runbooks, or other normative documents; state the current rule only (see
  Documentation Discipline above).
- Do not put the global cross-repository plan in Dashboard or another component
  repository.
- Do not copy Dashboard's closed-source Organization, Payment, or Stripe
  implementation into the open-source global spec; retain only the open
  integration contract.
- Do not assume Dashboard exists in community deployment or acceptance tests.
- Do not design Dashboard Web multi-cluster management from scratch without
  reviewing Manager v1, and do not force workflow-cli or the SDK through that
  Web proxy. CLI/SDK direct Controller access and existing Builder behavior are
  intentional, not missing commercial routing work.
- Do not move Workspace models to Passport or delete Controller Workspace
  tables under this design.
- Do not treat Dashboard Organization as a unified member or resource
  permission authority, and do not synchronize Organization roles to Controller.
- Do not attribute Usage by Workspace slug or solely by the binding current at
  delivery time, and do not silently treat unknown Usage as zero.
- Do not cascade Organization archival or Workspace unbinding into resource
  deletion.
- Do not treat installation scripts as harmless test commands.
- Do not default, hardcode, or range-check the Woodpecker-injected `CODENAME`
  and `DEV_REGISTRY`; pass them from pipeline secrets into every consuming
  step, Makefile target, Dockerfile, and e2e script (see CI-Injected Build
  Variables above). Do not tag `go-dev` or `python-dev` with `CODENAME`;
  development tooling uses `latest`.
- Do not leave `charts/workflow/values.yaml` or `install.sh` stale when a
  component chart adds, renames, or removes a value; umbrella keys that the
  subchart does not read are silently ignored.
- Do not mirror every component chart value into the umbrella; keep the
  operator surface curated and small.
- Do not write commit messages, comments, or documentation in a language
  other than English (see Language above).

## Why We Keep Self-Managed valkey, database, and storage Components

The platform ships its own `valkey`, `database`, and `storage` components
instead of adopting Kubernetes operators for the same workloads
(for example CloudNativePG for PostgreSQL). This is a deliberate
architectural decision, not a gap to close. Changing it requires an
explicit architecture review.

### The core property: self-contained namespace footprint

The whole platform installs into one namespace with a single Helm release
and no cluster-scoped footprint:

- No operator deployments, no custom resource definitions, and no
  cluster-scoped webhooks owned by the platform. CRDs are cluster-scoped
  by Kubernetes design; introducing any operator breaks this property.
- Uninstalling or migrating the platform means removing one namespace.
  There is no CRD ownership to unwind, and no deletion cascade that
  could drop `Cluster` custom resources across other namespaces.
- Two Workflow installations can coexist on one cluster without
  conflicts. Operator-based components share one global CRD set and
  cannot.
- The target cluster belongs to the user, not to us. A PaaS must not
  pollute the host cluster; "namespace-scoped only" is a product
  property, not an installation preference.

The only cluster-scoped object we require is one read-only `ClusterRole`
granting `get` on the `kubernetes` Endpoints object, which the
database component uses for Patroni leader election via the Kubernetes
API. It is minimal, read-only, and documented here on purpose.

### Why the remaining operator benefits do not outweigh this

Compared with CloudNativePG as the reference operator (including its
single-namespace mode):

- Physical backup and PITR are already covered. The database component
  runs wal-g for base backups and WAL archiving to object storage.
  CNPG would add little here; its backup story (Barman Cloud plugin)
  would add a cert-manager dependency instead.
- Major version upgrades are handled by `pg_dumpall`/restore bound to
  platform releases. The database holds platform state (controller,
  passport, grafana, quickwit), which is small; physical in-place
  upgrades are valuable for large datasets, not for this size. This
  also naturally verifies that backups restore.
- CVE and version tracking stay in our own pipeline (Renovate +
  Woodpecker), at a cost comparable to tracking operator releases,
  without coupling the platform to a six-month upstream support
  window per minor line.
- Community hardening is the strongest argument for an operator, but
  it does not differentiate the product: users choose Drycc for
  controller, builder, and gateway, not for its PostgreSQL chart.

### Re-evaluation triggers

Any of the following changes the trade-off and should reopen this
decision:

- The platform starts offering multi-tenant database services (per-user
  PostgreSQL instances). That is operator territory (CloudNativePG, or a
  control plane such as OpenEverest).
- Platform state grows so large that dump/restore windows become
  unacceptable.
- Cross-cluster automated failover or disaster recovery is required.
- Patroni Kubernetes DCS mechanisms we rely on (Endpoints-based leader
  election) break on future Kubernetes versions; track
  `PATRONI_KUBERNETES_USE_ENDPOINTS` and the EndpointSlice migration
  path closely.
