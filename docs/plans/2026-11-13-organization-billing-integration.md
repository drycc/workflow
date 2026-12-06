# Organization Billing Integration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Preserve Controller's local Workspace model while adding deterministic, durable Usage delivery and an executable integration contract for Dashboard Organization-based billing.

**Architecture:** Workflow owns the open Usage/binding contract, cross-repository fixtures, and acceptance. Controller keeps its existing Workspace authorization and adds a canonical Usage event factory plus a database-backed outbox; Dashboard implements Organization, WorkspaceBinding, Payment, Usage attribution, Billing, and its commercial UI through a separate closed-source implementation plan.

**Tech Stack:** Python 3, Django 5.2, Django REST Framework, Celery, PostgreSQL, Redis/Valkey, requests, JSON Schema, Helm, Vue 3/Vitest for Dashboard's own verification.

**Spec:** `docs/superpowers/specs/2026-11-13-organization-billing-integration-design.md`

## Global Constraints

- Controller retains Workspace, WorkspaceMember, WorkspaceInvitation, its App foreign keys, and all local resource authorization. Do not move these models to Passport or Dashboard.
- Dashboard Organization is only a commercial billing and resource-grouping entity. It does not own members, resource roles, invitations, or global Workspace deletion.
- The canonical external Workspace identity is `(cluster_uuid, workspace_uuid)`. Dashboard derives `cluster_uuid` from the authenticated Controller Cluster credential, not from a user-supplied Usage field.
- Controller Usage keeps the existing wire names: `identifier` is the spec's `event_id`, `workspace` is `workspace_uuid`, and `timestamp` is `occurred_at` in Unix seconds.
- Every Usage event has a 64-character lowercase SHA-256 `identifier`; retries of the same event keep the same identifier and payload.
- Controller never stores Organization, Payment, Stripe, or Billing data and never adds those fields to Usage.
- Community behavior is unchanged when `WORKFLOW_MANAGER_URL` is unset: no Usage outbox rows, Dashboard calls, or new authentication requirements.
- Usage delivery is durable. Do not acknowledge HTTP requests before Dashboard persistence, do not discard tasks after a maximum retry count, and do not silently convert unknown/unassigned Usage to zero.
- Dashboard's concrete Organization/Payment/Billing schema, API routes other than the existing relative `/usage/` ingestion endpoint, commercial UI, and Stripe implementation are owned by its separate internal plan, not copied into this open plan.
- workflow-cli and controller-sdk-go remain direct Controller clients. Do not add a Dashboard CLI proxy, `X-Drycc-Cluster`, mandatory CLI Cluster profiles, or a separate CLI `builder_url` contract. Dashboard Web multi-cluster proxying and Workspace-aware commercial status are separate work packages and are not implemented here.
- Follow each sibling repository's `AGENTS.md`. Update Dashboard and Controller instructions when their architecture or verification contracts change.
- Commands prefixed with `workflow`, `controller`, `dashboard`, `controller-sdk-go`, or `workflow-cli` run from the common sibling-repository parent directory.
- Do not run `install.sh` or `uninstall.sh` as tests. Do not deploy into a real cluster without an explicit deployment request.
- Do not commit or push unless the user explicitly requests it in a separate confirmation.

## Review Focus

- **Identifier reuse with changed payloads:** the same `(cluster_uuid, identifier)` and same payload returns `duplicate`; the same identifier with a different payload returns `rejected` and never double-bills. Tasks 1, 2, 4, and 5 own this contract.
- **Partial batch results and malformed responses:** every response identifier must match the request; `accepted`, `pending`, and `duplicate` are delivered, `rejected` is failed, and missing/unknown identifiers leave the whole batch retryable. Task 4 owns these tests.
- **Periodic versus real-time events:** closed-period command reruns are deterministic, while two real-time changes in the same Unix second use a supplied `event_key` and cannot collide. Task 2 owns these tests.
- **Outage and worker duplication:** timeouts, HTTP 5xx, acknowledgement loss, cron/worker overlap, and process restart preserve events and rely on Dashboard deduplication rather than dropping or double-billing them. Tasks 3–5 own these tests.
- **Binding-time attribution and lifecycle independence:** Dashboard attributes by `[effective_from, effective_to)` at `occurred_at`, retains historical attribution, and never cascades unbind/archive into App deletion. Task 1 pins the fixtures and Task 5 requires evidence from the Dashboard internal plan and live acceptance.

---

### Task 1: Align Architecture Documents and Publish the Open Contract

**Files:**
- Create: `docs/contracts/organization-billing/usage-event.schema.json`
- Create: `docs/contracts/organization-billing/usage-ingest-result.schema.json`
- Create: `docs/contracts/organization-billing/usage-examples.json`
- Create: `docs/contracts/organization-billing/workspace-binding-examples.json`
- Create: `docs/contracts/organization-billing/test_contract.py`
- Create: `docs/contracts/organization-billing/README.md`
- Modify: `dashboard/AGENTS.md`
- Modify: `dashboard/docs/superpowers/specs/2026-11-13-dashboard-payment-design.md`

**Interfaces:**
- `UsageEvent` is an object with required fields `app_id/workspace/name/type/unit/usage/kwargs/timestamp/identifier` and no additional top-level fields.
- `app_id` and `workspace` are UUID strings; `usage` is a finite non-negative JSON number; `timestamp` is a non-negative integer; `kwargs` is an object; `identifier` matches `^[0-9a-f]{64}$`.
- `type` is one of `limits | network | volume | gateway`; `unit` is `number | bytes`.
- A request is an array of 1–1000 UsageEvents sent to the configured `{WORKFLOW_MANAGER_URL}/usage/` endpoint.
- HTTP 202 returns `{"results": [{"identifier", "status", "detail"?}]}` with exactly one result per submitted identifier. Status is `accepted | pending | duplicate | rejected`.
- `accepted` means newly persisted and attributed, `pending` means newly persisted but unassigned, `duplicate` means an identical event was already persisted, and `rejected` means permanent rejection with a sanitized detail.
- A schema-valid batch may contain `rejected` event results and still return 202 after every other event is durably handled. HTTP 400 rejects a malformed envelope/schema without accepting any event.
- HTTP 401/403 is authentication/authorization failure, 429 is retryable throttling, and 5xx is retryable upstream failure. Other 4xx responses are permanent and are not automatically retried.
- WorkspaceBinding fixtures use `[effective_from, effective_to)`, permit at most one open binding per `(cluster_uuid, workspace_uuid)`, and never overlap for that pair.

- [ ] **Step 1: Write failing standard-library contract tests**

Create `test_contract.py` using `unittest`. Assert required/unknown fields, UUID and SHA-256 formats, finite non-negative usage, batch size 1–1000, every response status, exact request/response identifier coverage, duplicate-versus-changed-payload examples, non-overlapping binding intervals, and the boundary where one interval's `effective_to` equals the next interval's `effective_from`.

- [ ] **Step 2: Run the tests and confirm the expected failure**

Run:

```bash
cd workflow
python3 -m unittest docs/contracts/organization-billing/test_contract.py -v
```

Expected: FAIL because the schema and example files do not exist.

- [ ] **Step 3: Add the schemas, examples, and contract documentation**

Implement the interfaces above without adding Organization or Payment fields to Usage. Include examples for attributed, pending, duplicate, rejected/changed-payload, unknown Workspace, late Usage, binding/rebinding, equal Workspace UUIDs on different Clusters, and unbind/archive with no resource deletion. Document that Cluster identity comes from the Controller credential.

- [ ] **Step 4: Replace Dashboard's stale architecture references**

Update Dashboard's instructions and commercial design to reference the Workflow Organization spec. Replace Workspace-based Payment ownership with Organization-based Payment, replace WorkspaceCluster deletion/routing semantics with WorkspaceBinding billing attribution, remove Passport Workspace ownership and global deletion work, retain Dashboard Web multi-cluster as a separate work package, and keep CLI/SDK on direct Controller connections. Do not add concrete backend stack or Stripe implementation decisions to the Workflow contract.

- [ ] **Step 5: Run contract and stale-reference checks**

Run the Step 2 command, then:

```bash
! grep -R '2026-11-13-global-workspace-design\|Passport owns Workspace\|Passport is the only Workspace' \
  workflow/AGENTS.md workflow/README.md workflow/docs dashboard/AGENTS.md dashboard/docs
```

Expected: contract tests PASS and the stale-reference check exits 0.

---

### Task 2: Canonicalize Controller Usage Events

**Files:**
- Create: `controller/rootfs/api/usage.py`
- Create: `controller/rootfs/api/tests/test_usage.py`
- Modify: `controller/rootfs/api/models/app.py:1142-1164`
- Modify: `controller/rootfs/api/models/volume.py:74-86`
- Modify: `controller/rootfs/api/models/gateway.py:163-176`
- Modify: `controller/rootfs/api/management/commands/upload_network_usage.py`
- Modify: `controller/rootfs/api/management/commands/upload_volume_usage.py`
- Modify: `controller/rootfs/api/tests/test_config.py`
- Modify: `controller/rootfs/api/tests/test_volume.py`
- Modify: `controller/rootfs/api/tests/test_gateway.py`

**Interfaces:**
- Produce `build_usage_event(*, app_id: str, workspace: str, name: str, type: str, unit: str, usage: float | int | str, kwargs: dict, timestamp: float | int, event_key: str | None = None) -> dict`.
- The factory validates and normalizes the Task 1 UsageEvent, converts numeric strings to finite JSON numbers, and computes SHA-256 over canonically serialized `app_id/workspace/name/type/unit/kwargs/timestamp`, plus `event_key` when supplied. The measured `usage` value is not part of the identifier.
- Extend existing producers to `to_usage(timestamp: float, event_key: str | None = None) -> list[dict]`; periodic callers omit `event_key`, while real-time signal callers supply a fresh UUID hex string per emission.
- `enqueue_usage(events: list[dict]) -> list[UsageOutbox]` is defined in Task 3; Task 2 producers only construct events.

- [ ] **Step 1: Write failing factory and producer tests**

Cover deterministic SHA-256 output, distinct App ptypes, distinct periods, distinct pod/PVC/Gateway names, same-second real-time events with different `event_key`, complete Volume identifiers, network numeric-string normalization, and rejection of negative, NaN, infinite, malformed UUID, empty name, invalid type/unit, and invalid timestamp inputs. Assert every producer result contains exactly the Task 1 fields and valid values; the Workflow schema and live tests independently verify cross-repository compliance.

- [ ] **Step 2: Run focused tests and confirm failure**

Run:

```bash
cd controller/rootfs
../.venv/bin/python manage.py test --settings=api.settings.testing --noinput \
  api.tests.test_usage api.tests.test_config api.tests.test_volume api.tests.test_gateway
```

Expected: FAIL because `api.usage.build_usage_event` does not exist and current producers omit or reuse identifiers.

- [ ] **Step 3: Implement the factory and migrate every producer**

Use `json.dumps(..., sort_keys=True, separators=(',', ':'), ensure_ascii=True)` for identifier material and `hashlib.sha256`. Keep Unix-second timestamps. Route App, Volume, Gateway, network, and volume-command events through the factory; do not include Organization or Cluster fields and do not change Workspace relations.

- [ ] **Step 4: Run the focused tests**

Run the Step 2 command. Expected: all factory and producer tests PASS, including distinct ptypes and complete Volume events.

---

### Task 3: Add the Controller Usage Outbox and Producer Enrollment

**Files:**
- Create: `controller/rootfs/api/models/usage.py`
- Create: `controller/rootfs/api/migrations/0035_usageoutbox.py`
- Modify: `controller/rootfs/api/usage.py`
- Modify: `controller/rootfs/api/signals.py`
- Modify: `controller/rootfs/api/management/commands/upload_app_usage.py`
- Modify: `controller/rootfs/api/management/commands/upload_gateway_usage.py`
- Modify: `controller/rootfs/api/management/commands/upload_network_usage.py`
- Modify: `controller/rootfs/api/management/commands/upload_volume_usage.py`
- Modify: `controller/rootfs/api/tests/test_usage.py`
- Modify existing producer tests listed in Task 2

**Interfaces:**
- `UsageOutbox` extends `UuidAuditedModel` with `identifier` (unique 64-character string), `payload` (JSON object), `status` (`pending | delivered | failed`), `attempts` (non-negative integer), `available_at` (indexed datetime), `delivered_at` (nullable indexed datetime), and `last_error` (blank text, application-truncated to 2048 characters).
- Add an index on `(status, available_at)`. Pending and failed rows are never automatically deleted.
- `enqueue_usage(events: list[dict]) -> list[UsageOutbox]` validates every event, creates pending rows idempotently, and schedules `api.tasks.send_usage` through `transaction.on_commit`.
- Re-enqueueing an identical identifier and payload returns the existing row without scheduling a duplicate logical event. The same identifier with a different canonical payload raises `DryccException` and never overwrites the original.
- `deliver_pending_usage(limit: int = 1000) -> int` is implemented in Task 4.

- [ ] **Step 1: Write failing outbox and enrollment tests**

Cover migration/model fields, pending-row creation, scheduling only after transaction commit, duplicate same-payload enrollment, changed-payload conflict, transaction rollback, non-empty batches capped at 1000, no empty batch at zero events, real-time `event_key` propagation, and no outbox rows or task scheduling when `WORKFLOW_MANAGER_URL` is unset.

- [ ] **Step 2: Run the tests and confirm failure**

Run:

```bash
cd controller/rootfs
../.venv/bin/python manage.py test --settings=api.settings.testing --noinput api.tests.test_usage
```

Expected: FAIL because the model, migration, and `enqueue_usage` do not exist.

- [ ] **Step 3: Implement the outbox and enroll all producers**

Create the additive migration and model. Implement `enqueue_usage` with canonical payload comparison and `transaction.on_commit`. Replace direct `send_usage.apply_async` calls in signals and all four upload commands with `enqueue_usage`; pass fresh `event_key` values from real-time signals and preserve deterministic periodic identifiers.

- [ ] **Step 4: Run focused tests and migration checks**

Run the Step 2 command and then:

```bash
cd controller/rootfs
../.venv/bin/python manage.py test --settings=api.settings.testing --noinput \
  api.tests.test_usage api.tests.test_config api.tests.test_volume api.tests.test_gateway
../.venv/bin/python manage.py makemigrations --settings=api.settings.testing --check --dry-run
```

Expected: all tests PASS and Django reports no missing migrations.

---

### Task 4: Implement Durable Delivery, Recovery, and Chart Wiring

**Files:**
- Modify: `controller/rootfs/api/clients.py:82-122`
- Modify: `controller/rootfs/api/tasks.py:1-30`
- Modify: `controller/rootfs/api/usage.py`
- Modify: `controller/rootfs/api/settings/production.py:497-499`
- Modify: `controller/rootfs/api/settings/celery.py`
- Create: `controller/rootfs/api/management/commands/upload_pending_usage.py`
- Modify: `controller/rootfs/api/tests/test_usage.py`
- Modify: `controller/charts/controller/templates/_helpers.tpl:96-97`
- Modify: `controller/charts/controller/values.yaml:46-66`
- Create: `controller/charts/controller/templates/controller-cronjob-usage-outbox.yaml`
- Modify: `workflow/charts/workflow/values.yaml:40-57`
- Modify: `controller/AGENTS.md`

**Interfaces:**
- `ManagerAPI.send_usage(usage: list[dict]) -> dict` posts to `/usage/`, calls `raise_for_status()`, requires HTTP 202, and returns the Task 1 result body.
- `deliver_pending_usage(limit: int = 1000) -> int` sends due pending rows in batches, returns the number marked delivered, and leaves unacknowledged rows durable.
- For each result, `accepted | pending | duplicate` marks the row delivered with `delivered_at`; `rejected` marks it failed with a sanitized 2048-character error. Missing or unknown response identifiers raise `ServiceUnavailable` without marking any row in that batch delivered.
- Network errors, timeouts, 401/403, 429, and 5xx are retryable. Increment `attempts`, update `available_at` using exponential backoff from 60 seconds to 3600 seconds with jitter, and retain the same identifier/payload. HTTP 400/409/422 marks every row in the rejected request failed without automatic retry; event-level `rejected` results in a 202 response affect only their matching rows.
- `send_usage()` is the Celery wrapper. Transient retries have no maximum retry count; `upload_pending_usage` independently reclaims due rows after worker or broker loss. `--retry-failed` explicitly resets failed rows for operator-approved redelivery.
- Delivered rows are purged after `DRYCC_USAGE_OUTBOX_RETENTION_SECONDS=604800`; pending/failed rows are retained.
- Helm value `controller.workflowManagerUrl` sets `WORKFLOW_MANAGER_URL` in API, Celery, and CronJob environments. `usageOutbox.schedule` defaults to `*/5 * * * *`; its CronJob uses `concurrencyPolicy: Forbid` and is rendered only when the manager URL is non-empty.

- [ ] **Step 1: Write failing delivery, failure-injection, and chart tests**

Cover all four result statuses, partial batches, changed-payload rejection, acknowledgement loss followed by `duplicate`, missing/unknown result identifiers, timeout/5xx/429 retry, 400/409/422 failure, no maximum retry exhaustion, worker/cron duplicate delivery, same identifier on retries, delivered-row retention, pending/failed retention, and `--retry-failed`. Assert logs contain identifiers/statuses but never Authorization, OAuth bundles, or response secrets.

Add Helm rendering checks proving the currently empty `workflowManagerUrl` block produces a real `WORKFLOW_MANAGER_URL`, every workload receives it, the outbox CronJob runs every five minutes with `Forbid`, and an empty manager URL preserves community rendering.

- [ ] **Step 2: Run the tests and confirm failure**

Run:

```bash
cd controller/rootfs
../.venv/bin/python manage.py test --settings=api.settings.testing --noinput api.tests.test_usage
```

Expected: FAIL because response validation, durable result handling, and recovery are absent. The existing Chart check also fails because `_helpers.tpl:96-97` is empty.

- [ ] **Step 3: Implement response handling, retry, recovery, and retention**

Validate the complete result set before mutating a batch. Apply per-event terminal states atomically, cap stored/logged errors, and keep transient events pending with bounded exponential backoff and jitter. Use the same event payload for every retry and rely on Dashboard deduplication for concurrent worker/cron delivery.

- [ ] **Step 4: Wire the CronJob and manager URL**

Implement `upload_pending_usage`, the five-minute CronJob, retention, and `WORKFLOW_MANAGER_URL` propagation. Add `controller.workflowManagerUrl` and `controller.usageOutbox.schedule` pass-through documentation to the Workflow umbrella values; do not add Dashboard as a community dependency.

> **Decision (2026-12-06):** The community umbrella intentionally does not
> expose `controller.workflowManagerUrl`. Commercial deployments set it with
> `--set` or an overlay values file. This supersedes the pass-through
> instruction above and is enforced by the umbrella values rules in
> `workflow/AGENTS.md`.

- [ ] **Step 5: Update Controller instructions and run focused/Chart verification**

Document the Usage wire contract, outbox states, recovery command, and test commands in `controller/AGENTS.md`. Run the Step 2 tests and the focused producer tests from Task 3, then:

```bash
cd controller
helm template drycc charts/controller \
  --set workflowManagerUrl=https://dashboard.example.test/v1/clusters/cluster-a \
  --set 'usageOutbox.schedule=*/5 * * * *' > /tmp/opencode/controller-usage-commercial.yaml
grep -qF 'name: WORKFLOW_MANAGER_URL' /tmp/opencode/controller-usage-commercial.yaml
grep -qF 'value: https://dashboard.example.test/v1/clusters/cluster-a' \
  /tmp/opencode/controller-usage-commercial.yaml
grep -qF 'name: drycc-controller-cronjob-usage-outbox' \
  /tmp/opencode/controller-usage-commercial.yaml
grep -qF 'schedule: "*/5 * * * *"' /tmp/opencode/controller-usage-commercial.yaml
grep -qF 'concurrencyPolicy: Forbid' /tmp/opencode/controller-usage-commercial.yaml

helm template drycc charts/controller > /tmp/opencode/controller-usage-community.yaml
! grep -qF 'name: WORKFLOW_MANAGER_URL' /tmp/opencode/controller-usage-community.yaml
! grep -qF 'name: drycc-controller-cronjob-usage-outbox' \
  /tmp/opencode/controller-usage-community.yaml
```

Expected: all tests and every rendering assertion PASS. The commercial manifest contains the manager environment and outbox CronJob; the community manifest contains neither.

- [ ] **Step 6: Run the complete Controller suite**

Run:

```bash
cd controller/rootfs
../.venv/bin/python manage.py test --settings=api.settings.testing --noinput api scheduler.tests
```

Expected: all Controller and scheduler tests PASS with Workspace models and existing resource authorization unchanged.

---

## External Work Package: Dashboard Internal Implementation

After Task 1, Dashboard must write and obtain review for its own implementation plan at `dashboard/docs/superpowers/plans/2026-11-13-organization-billing-implementation.md`. Tasks 2–4 may proceed independently; Task 5 live acceptance must wait for the Dashboard work package.

The Dashboard plan must implement and verify, without copying its closed-source details into Workflow:

- Organization, at most one active Payment per Organization, WorkspaceBinding history, and `[effective_from, effective_to)` attribution;
- binding authorization requiring both Organization billing administration and verified target Workspace administration;
- durable `/usage/` ingestion with Cluster identity derived from the authenticated Controller credential and the exact Task 1 response contract;
- immutable attribution, duplicate detection by `(cluster_uuid, identifier)`, changed-payload rejection, pending/unassigned handling, late Usage, and closed-period adjustments;
- unbind/archive with no cascade deletion, local Workspace deletion reconciliation, and Controller-unreachable-is-unknown behavior;
- Dashboard backend, UI, Stripe, migration, and chart verification commands plus a two-Controller test environment with distinct Cluster credentials and preconfigured Organization/WorkspaceBindings.

Do not start Dashboard implementation from this Workflow plan alone. Its own plan is the authoritative source for internal files, interfaces, and test commands.

---

### Task 5: Add and Execute Cross-Repository Live Acceptance

**Files:**
- Create: `docs/contracts/organization-billing/live_usage_contract.py`
- Create: `docs/contracts/organization-billing/test_live_usage_contract.py`
- Create: `docs/contracts/organization-billing/acceptance.md`
- Modify: `README.md`
- Modify: `AGENTS.md`

**Interfaces:**
- `python3 docs/contracts/organization-billing/live_usage_contract.py` uses standard-library HTTP code and requires `DASHBOARD_USAGE_URL`, `DASHBOARD_CLUSTER_TOKEN`, `DASHBOARD_TEST_WORKSPACE_UUID`, and `DASHBOARD_TEST_APP_UUID`.
- The live runner exits 0 only when accepted, duplicate, changed-payload rejection, pending/unassigned, invalid authentication, and malformed/oversized request behavior all match Task 1. It prints statuses and identifiers but never tokens or secrets.
- `acceptance.md` records the exact component versions, two Cluster identities, test Organization/WorkspaceBindings, commands, outputs, outage/restart evidence, and Dashboard-plan verification commands used for final acceptance.

- [ ] **Step 1: Write failing runner tests with a local HTTP stub**

Use `http.server` and `unittest` to test accepted → duplicate → changed-payload rejected, pending unknown Workspace, 401/403, malformed envelope, 1001-event rejection, missing/unknown result identifiers, secret-redacted output, and nonzero exit on every contract violation.

- [ ] **Step 2: Run the runner tests and confirm failure**

Run:

```bash
cd workflow
python3 -m unittest docs/contracts/organization-billing/test_live_usage_contract.py -v
```

Expected: FAIL because `live_usage_contract.py` does not exist.

- [ ] **Step 3: Implement the live runner and acceptance record**

Implement the environment-driven runner without adding dependencies. Write the acceptance checklist for one Organization bound to Workspaces on two Controllers, including attribution by occurrence time, rebinding history, unbind/archive independence, Usage deduplication, Dashboard outage/restart, Controller outage, and no Passport Workspace/Organization models.

- [ ] **Step 4: Run all Workflow-owned tests**

Run:

```bash
cd workflow
python3 -m unittest discover -s docs/contracts/organization-billing -p 'test_*.py' -v
bash -n install.sh install-cli.sh uninstall.sh
```

Expected: all contract/runner tests and shell syntax checks PASS.

- [ ] **Step 5: Execute Dashboard and live two-Controller acceptance**

Run every verification command in the approved Dashboard internal plan, then run the live runner against each Cluster credential. Inject Dashboard unavailability only in the designated test environment: verify Controller rows remain pending, recovery repeats the same identifiers, Dashboard returns duplicates where needed, and billing contains one logical event per `(cluster_uuid, identifier)`.

Expected: all Dashboard commands and both live runs exit 0; acceptance evidence shows correct per-Cluster line items and Organization aggregation, no historical attribution rewrite, no unassigned Usage silently billed, and no App deletion after unbind/archive.

- [ ] **Step 6: Finalize documentation and regression verification**

Update Workflow `README.md` and `AGENTS.md` with the implemented contract and verification entry points, and ensure Dashboard/Controller instructions match their actual commands. Re-run Task 4's complete Controller suite and Task 5 Step 4, then run the unchanged community client suites:

```bash
cd controller-sdk-go
go test ./...

cd ../workflow-cli
go test ./...
```

Expected: all Controller, Workflow, SDK, and CLI checks PASS with no Dashboard dependency in community mode and no changes to existing Workspace command behavior.

---

## Explicitly Deferred Work

- Passport Workspace models, Workspace claims, Workspace Web UI, and Controller-to-Passport Workspace facade.
- Controller Workspace identifier-field migration or removal of local Workspace relations.
- Global Workspace deletion, cross-cluster resource-free proofs, and finalizer fencing.
- Dashboard Web multi-cluster proxying and the Workspace-aware ManagerAPI commercial status implementation, which have separate subsystem designs and work packages. CLI/SDK Dashboard proxying, `X-Drycc-Cluster`, mandatory CLI Cluster profiles, `clusters switch`, and a separate CLI `builder_url` contract are not required and must not be introduced for this architecture.
- Any production deployment, production Stripe migration, or real-cluster destructive operation without a separate explicit request.
