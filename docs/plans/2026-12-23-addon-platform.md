# Crossplane Addon Platform Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver a shared Addon API and runtime, a reference Helm provider, reliable Controller behavior, and ordered Workflow installation and acceptance.

**Architecture:** The `api` chart owns the AddonClass CRD, `runtime` owns Crossplane and generic upstream Provider installation, and each provider publishes one bundle chart. The Helm provider uses reserved `addon` and `instance` values to render either its catalog or one selected Addon. Workflow installs `runtime`, waits for Crossplane, functions, and all configured upstream Providers to become healthy, then installs `api`, followed by provider catalogs.

**Tech Stack:** Kubernetes, Crossplane v2, Helm, Python/Django/DRF, Python unittest + PyYAML/jsonschema, Shell, kind, Woodpecker.

**Spec:** `workflow/docs/specs/2026-12-23-addon-platform-design.md`

## Global Constraints

- The Addons repositories are `api`, `runtime`, `provider-helm`, `provider-aws`, and `provider-aliyun`; each publishes exactly one chart named after the repository.
- Controller REST fields stay snake_case and provider XR fields stay camelCase. Controller contains no cloud-specific branches.
- All tracked text and commit messages are English. Tests are hermetic and real cloud services require separate authorization.
- Addon XRs use `addons.drycc.dev/v1`, Namespaced scope, explicit plural, and complete parameter replacement.
- Workflow installs `runtime`, waits for Crossplane, functions, and all configured upstream Providers to become healthy, then installs `api`, followed by provider catalogs.
- No per-service OCI artifacts, chart-specific tags, floating versions, build-time source edits, ignored lint failures, or default `cluster-admin`.
- Kind runs only on `type: e2e` agents. Registry injection follows `../workflow/AGENTS.md`.
- Registry statuses change to `implemented` only after their required verification actually passes.

## Review Focus

- Duplicate XR kind/plural or AddonClass names across providers must fail conformance (Task 2).
- Removed user parameters must disappear from the XR, and non-404 deletion failures must retain the database row (Task 5).
- An unhealthy upstream Provider must prevent both API and catalog installation (Task 6).
- Reserved `addon` and `instance` values must not be writable through plan or user parameters (Tasks 2 and 4).
- Cloud credentials and arbitrary cross-namespace Secret references must never enter Addon parameters (Tasks 2, 8, and 9).

---

### Task 1: Record the global architecture

**Files:**
- Create: `workflow/docs/specs/2026-12-23-addon-platform-design.md`
- Create: `workflow/docs/plans/2026-12-23-addon-platform.md`
- Modify: `workflow/AGENTS.md`

**Interfaces:**
- Produces the authoritative global design and subsystem registry used by every other task.

- [ ] Write the design and plan with the final one-chart-per-repository rule.
- [ ] Add the Addons sibling repositories and ownership rules to `workflow/AGENTS.md`.
- [ ] Run `git diff --check` and confirm all new tracked text is English.
- [ ] Commit with `docs(addons): define crossplane addon platform architecture`.

### Task 2: Build the API chart and conformance suite

**Files:**
- Create: `api/charts/api/Chart.yaml` and chart templates.
- Create: `api/docs/provider-contract.md`, `compatibility.md`, and `conformance.md`.
- Create: `api/schemas/meta.schema.json` and `plans.schema.json`.
- Create: `api/conformance/`, `api/tests/`, `api/Makefile`, `api/AGENTS.md`, and CI workflows.

**Interfaces:**
- Publishes chart `api` and the only `addonclasses.addons.drycc.dev` CRD.
- Requires `targetResource.apiVersion`, `kind`, and `plural`; class name is `kind.lower()`.
- Exposes a local conformance command that validates provider class files and rendered manifests without network access.

- [ ] Write failing tests for required plural, class/kind naming, unique plans, allow paths, input limits, storage models, multiplier precedence, reserved dispatch values, and duplicate provider identities.
- [ ] Run `make test-unit` in `api` and confirm the tests fail because the implementation is absent.
- [ ] Implement the CRD, schemas, contract documentation, conformance command, and test targets.
- [ ] Run `make test` and `helm template drycc-addons-api charts/api`; expect valid shared API resources only.
- [ ] On kind, verify AddonClass create/read/update/delete, admission rejection, and idempotent installation.
- [ ] Commit with `feat(api): add addon contract and conformance suite`.

### Task 3: Build the shared runtime chart

**Files:**
- Create: `runtime/charts/runtime/Chart.yaml`, `Chart.lock`, `values.yaml`, and templates.
- Create: `runtime/docs/installation.md`, `upgrades.md`, and `security.md`.
- Create: `runtime/tests/`, `runtime/Makefile`, `runtime/AGENTS.md`, and CI workflows.

**Interfaces:**
- Publishes chart `runtime` with Crossplane core and shared functions.
- Accepts `providers[]` entries containing name, package, and runtime configuration without provider-specific templates.
- Does not install AddonClass or any Drycc provider catalog.

- [ ] Write failing render tests for exact versions, generic providers, no wildcard managed-resource activation, and absence of Drycc provider resources.
- [ ] Run `make test-unit` in `runtime` and confirm failure.
- [ ] Implement the chart using a verified Crossplane 2.5.x patch and compatible function versions; document upgrade and security rules.
- [ ] Run `make test`; expect all render and schema tests to pass without dependency downloads during tests.
- [ ] On kind, verify Crossplane/function health, generic upstream Provider installation, and restricted activation.
- [ ] Commit with `feat(runtime): add shared crossplane runtime chart`.

### Task 4: Rebuild provider-helm as the unified reference provider

**Files:**
- Create: `provider-helm/charts/provider-helm/` with catalog and per-addon templates.
- Move the class declarations from `provider-helm/classes/files/` into the unified chart.
- Move and adapt `provider-helm/addons/generic/` and `valkey/` templates into the unified chart.
- Delete the provider-owned AddonClass CRD and obsolete chart layout.
- Create: `provider-helm/templates/native/` and `provider-helm/templates/operator/`.
- Create: `provider-helm/docs/` and `provider-helm/tests/`.
- Modify: `provider-helm/Makefile`, build scripts, CI, README, and AGENTS.md.

**Interfaces:**
- Publishes only chart `provider-helm`.
- Reserved values are `addon: ""` and `instance: {}`; catalog renders only for an empty addon.
- Every Composition uses chart `provider-helm`, `.Chart.Version`, and a configured OCI repository; values merge into `instance` in defaults/parameters/overrides order.
- AddonClass names come from declaration directory names. Metadata contains no registry, chart, or chartVersion duplication.

- [ ] Write failing render and conformance tests for catalog-only rendering, selected-addon rendering, unsupported addons, merge precedence, reserved values, Secret naming/namespace, least-privilege RBAC, and forbidden cluster resources in instance rendering.
- [ ] Run `make test-unit` and confirm failure before restructuring.
- [ ] Implement the unified chart and adapt generic and valkey. Validate `helm template` for the catalog and every plan/addon fixture.
- [ ] Add native and operator development templates with minimal valid and invalid fixtures.
- [ ] Update build and publication so one package is produced without editing tracked files. Run `make test`, `make build`, and `git diff --exit-code`.
- [ ] On kind, install `runtime`, wait for Crossplane, functions, and all configured upstream Providers to become healthy, then install `api`, followed by the `provider-helm` catalog; verify generic and valkey lifecycle, connection details, upgrades, and deletion.
- [ ] Commit with `feat(provider-helm): establish unified reference provider`.

### Task 5: Harden Controller Addon behavior

**Files:**
- Modify: `controller/rootfs/api/models/addon.py` and `scheduler/resources/addon.py`.
- Modify: `controller/rootfs/api/tests/test_addon.py` and `scheduler/tests/test_addon.py`.
- Create: `controller/rootfs/api/migrations/0037_addoninstance_resource_plural.py`.
- Modify: `controller/_tests/controller-e2e.sh`, `e2e_client.py`, `e2e_lib.sh`, and `_tests/README.md`.

**Interfaces:**
- Persists internal `AddonInstance.resource_plural` from `targetResource.plural`; no new REST write field.
- Scheduler requires explicit `plural` in addon resource kwargs. Every Controller AddonResource caller passes the class-declared or persisted plural; no caller falls back to `kind.lower()`.
- Upsert replaces XR `spec.parameters`; delete ignores only a 404 response.

- [ ] Add failing tests `test_create_uses_target_resource_plural`, `test_existing_instance_keeps_resource_plural`, `test_update_replaces_removed_parameters`, `test_delete_preserves_record_when_kubernetes_delete_fails`, `test_delete_accepts_missing_xr`, `test_addon_resource_uses_explicit_plural`, and `test_addon_resource_requires_explicit_plural`.
- [ ] Run the addon unit tests and confirm the new cases fail.
- [ ] Implement the migration, require and propagate explicit plural at every Controller AddonResource call site, replace parameters completely, and handle deletion errors.
- [ ] Run `make test` in `controller`; expect the full suite to pass.
- [ ] Add an extended `addons` kind scenario using the shared API CRD and a generic CRD fixture; verify REST create/update/connection/delete and explicit plural behavior.
- [ ] Run `PROFILE=extended E2E_ONLY=addons _tests/controller-e2e.sh` from `controller`.
- [ ] Commit with `fix(addons): honor addon resource identity and write semantics`.

### Task 6: Add ordered Workflow installation

**Files:**
- Create: `workflow/install-addons.sh`, `addons/versions.env`, and values under `addons/values/`.
- Create: `workflow/_tests/test_install_addons.sh`.
- Modify: `workflow/docs/release.md` and `workflow/README.md`.

**Interfaces:**
- Provides `install-addons.sh --providers helm --values <file>` and later comma-separated `aws` and `aliyun` providers.
- Loads exact chart versions; installs `runtime`, waits for Crossplane, functions, and every configured upstream Provider to become healthy, then installs `api`, followed by provider catalogs.

- [ ] Write failing tests with fake Helm and kubectl binaries for runtime/health-wait/API/catalog command order, exact versions, health gates, failure stops, idempotency, `provider-helm`-only `addon=""` dispatch, native catalog-only installation without dispatch values, and absence of resource deletion.
- [ ] Run `bash _tests/test_install_addons.sh` and confirm failure.
- [ ] Implement the installer and values. Do not add the Addon stack to the one-release Workflow umbrella.
- [ ] Document chart publication channels and component release ordering; ensure the content of the installation note has formal owners.
- [ ] Run `bash -n install-addons.sh` and `bash _tests/test_install_addons.sh`; expect success.
- [ ] Commit with `feat(addons): add ordered addon installation`.

### Task 7: Add Workflow acceptance and downstream verification

**Files:**
- Create: `workflow/_tests/addons-e2e.sh` and `addons_e2e_client.py`.
- Modify: `workflow/_tests/README.md`, `Makefile`, and `.woodpecker/e2e-linux.yml`.
- Modify the subsystem registry in `workflow/docs/specs/2026-12-23-addon-platform-design.md`.

**Interfaces:**
- Provides `make test-addons-e2e` on the dedicated kind agent.

- [ ] Add failing harness tests for scenario registration, cleanup, version forwarding, and diagnostics.
- [ ] Implement the complete CLI journey: class discovery, apply, XR identity, merge behavior, invalid and immutable parameters, reusable info output, connection, parameter removal, remove, and App deletion protection.
- [ ] Run all static installer and E2E library tests.
- [ ] Run `make test-addons-e2e` and record the result.
- [ ] Run `go test ./...` in `controller-sdk-go` and `workflow-cli`; no REST-shape change is expected.
- [ ] Update only verified subsystem statuses and commit with `test(addons): add platform acceptance`.

### Task 8: Implement AWS services through approved subplans

**Files:**
- Create service-specific files under `provider-aws/charts/provider-aws/`, `docs/`, `templates/`, and `tests/` after selecting initial services.
- Modify the subsystem registry in `workflow/docs/specs/2026-12-23-addon-platform-design.md` after verification.

**Interfaces:**
- Uses namespaced `crossplane-contrib/provider-upjet-aws` managed resources and one `provider-aws` chart.
- Publishes a catalog-only chart that does not accept `addon` or `instance` dispatch values.
- Uses unique AWS Addon kinds, scoped platform identity, required MR activation, and observed connection outputs.

- [ ] Write and approve a service-specific design before implementation.
- [ ] Add failing render and conformance fixtures, then implement the service and ProviderConfig wiring.
- [ ] Run provider tests and kind fake-cloud E2E.
- [ ] Run Workflow integration and authorized isolated-account acceptance, or report live acceptance as blocked.
- [ ] After verification, update the Workflow subsystem registry with the verified AWS service scope and implementation status.
- [ ] Commit with `feat(aws): add <service> addon`.

### Task 9: Implement Alibaba Cloud services through approved subplans

**Files:**
- Create service-specific files under `provider-aliyun/charts/provider-aliyun/`, `docs/`, `templates/`, and `tests/` after selecting initial services.
- Modify the subsystem registry in `workflow/docs/specs/2026-12-23-addon-platform-design.md` after verification.

**Interfaces:**
- Uses a verified v2 `crossplane-contrib/provider-upjet-alibabacloud` release with namespaced managed resources and one `provider-aliyun` chart.
- Publishes a catalog-only chart that does not accept `addon` or `instance` dispatch values.
- A prerelease provider requires an explicit version/digest pin and production risk approval.

- [ ] Write and approve a service-specific design before implementation.
- [ ] Add failing render and conformance fixtures, then implement the service and RAM/STS/RRSA identity wiring.
- [ ] Verify creation, update, deletion, ProviderConfig deletion protection, and connection details in kind fake-cloud E2E.
- [ ] Run Workflow integration and authorized isolated-account acceptance, or report live acceptance as blocked.
- [ ] After verification, update the Workflow subsystem registry with the verified Alibaba Cloud service scope and implementation status.
- [ ] Commit with `feat(aliyun): add <service> addon`.
