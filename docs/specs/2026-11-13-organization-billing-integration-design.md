# Dashboard Organization and Billing Integration Design

**Date:** 2026-11-13  
**Updated:** 2026-11-19  
**Status:** Target architecture; supersedes the former Passport-centric Global Workspace design

## 1. Decision

Keep Workspace, WorkspaceMember, and WorkspaceInvitation in each Controller.
Introduce Organization only in Dashboard as a commercial billing and resource
grouping layer. One Organization associates with multiple cluster-scoped
Workspaces through explicit WorkspaceBinding records. Payment, Usage
attribution, and Billing belong to Dashboard and are associated with the
Organization.

Organization is not a global identity, membership, authorization, or Workspace
lifecycle authority. Passport remains responsible for User, OAuth/OIDC, and its
existing account functionality. Controller remains the authority for its local
Workspace and resources.

This decision replaces the previous plan to move Workspace ownership to
Passport, remove Controller Workspace tables, and coordinate global Workspace
deletion across clusters.

## 2. Verified Background

Static code review for the previous design established these constraints:

- Controller currently owns Workspace, WorkspaceMember, and
  WorkspaceInvitation. App has a real foreign key to Workspace and permissions
  query local membership tables.
- Passport currently owns User, OAuth/OIDC, messages, and a Vue Web UI. It has
  no Workspace model.
- workflow-cli has one Controller URL, one Controller Token, and one local
  default Workspace per configuration file. `--config` and `DRYCC_PROFILE`
  already allow separate direct-Controller profiles. `workspaces switch` does
  not select a Cluster, and existing Builder hostname behavior assumes direct
  Controller access.
- Dashboard is the closed-source v2 rewrite of Manager. Its current `rootfs/web`
  UI is the product baseline but remains a mostly static prototype; its backend
  control plane does not yet exist.
- Manager v1 already implements Cluster registration, persistent current-Cluster
  Web UI state, and Cluster-scoped URL-path Controller proxying. These are the
  Dashboard Web multi-cluster references for Dashboard v2. Its proxy serves the
  v1 Web UI rather than transparent SDK/CLI use. Manager v1 directs CLI users to
  the selected Controller URL, and its Usage, BillingRecord, Payment, and Stripe
  ownership are User-based references rather than the target Organization model.
- Workspace is unreleased, so the rejected Passport-centric design did not
  require production Workspace data migration. Its main costs were code
  restructuring, authorization changes, and distributed lifecycle coordination.

## 3. Goals

1. Preserve the existing Controller Workspace model and local authorization.
2. Keep community Controller + Passport deployments independent of Dashboard.
3. Support commercial billing across multiple cluster-scoped Workspaces.
4. Bind one Organization to at most one active Payment in the foundation
   design.
5. Attribute Usage using immutable Cluster and Workspace identities.
6. Preserve historical billing attribution across binding changes.
7. Make Organization, WorkspaceBinding, and Workspace lifecycle independent.
8. Avoid Workspace replicas, membership synchronization, dual writes, and
   global Workspace deletion coordination.
9. Keep Controller unaware of Organization, Payment, Stripe, and Billing.

## 4. Non-Goals

- Unified Organization membership or roles across clusters.
- Moving Workspace, members, or invitations into Passport or Dashboard.
- Replacing Controller Workspace permissions with Organization permissions.
- A Passport Workspace Web UI or Controller-to-Passport Workspace facade.
- Global Workspace deletion or cross-cluster resource deletion.
- Routing workflow-cli or controller-sdk-go through Dashboard. Both continue to
  connect directly to the selected Controller.
- Defining Dashboard's closed-source Stripe, Payment, invoice, or commercial UI
  implementation in this open integration document.
- Introducing both Organization and a separate BillingAccount layer in the
  foundation design.

## 5. Deployment Topology

### 5.1 Community

```text
workflow-cli ───────> Controller-compatible API
Passport Web UI ────> Passport User / OAuth / OIDC
Controller ─────────> local Workspace / Member / Invitation
                      local Apps and resource authorization
```

Community behavior remains unchanged. No Dashboard Organization or Payment
entity is required.

### 5.2 Commercial

```text
                         Dashboard
               ┌────────────────────────────┐
               │ Organization               │
               │ WorkspaceBinding           │
               │ Payment / Usage / Billing  │
               └───────────┬────────────────┘
                           │ N bindings
              ┌────────────┴─────────────┐
              │                          │
       Controller A                 Controller B
       Workspace A1                 Workspace B1
       local members/roles          local members/roles
       local Apps                   local Apps

Passport remains the User and OAuth/OIDC authority.
```

Dashboard may present a consolidated commercial view, but permission to operate
an App is always decided by the Controller that owns that App.

## 6. Authority and Responsibility

### 6.1 Passport

Passport owns:

- User identity and authentication;
- OAuth/OIDC and existing account functionality.

Passport is shared by all Clusters. It authenticates Controller service requests
without requiring a separate Passport deployment or OAuth Application for each
Cluster merely to identify that Cluster.

Passport does not gain Workspace, Organization, Payment, Billing, or Cluster
models. No Workspace claims or internal Workspace APIs are added for this
design.

### 6.2 Controller

Each Controller owns:

- its local Workspace, WorkspaceMember, and WorkspaceInvitation;
- local Workspace roles, alerts, and invitations;
- Apps and all subordinate resources;
- resource authorization and local Workspace lifecycle;
- production of canonical Usage with Workspace identity and occurrence time;
- durable Usage delivery through its Cluster-scoped Manager endpoint when
  commercial integration is configured;
- existing ManagerAPI User/App commercial status checks, including the App's
  Controller-local Workspace UUID when Dashboard resolves Organization policy.

Controller does not store Organization UUIDs, Payment references, Stripe
state, or Organization membership. Dashboard binding and billing changes never
modify Controller resource permissions. When `WORKFLOW_MANAGER_URL` is unset,
community behavior remains unchanged and Controller creates no Usage outbox
rows or Dashboard requests.

### 6.3 Dashboard

Dashboard owns:

- Organization as a commercial billing and resource-grouping entity;
- WorkspaceBinding and its history;
- Payment, Usage attribution, Billing, and commercial auditing;
- Organization billing administration and commercial UI;
- commercial User/App status responses derived from Organization and Payment
  policy without replacing Controller resource authorization;
- reconciliation of bindings with observed Cluster and Workspace state.

Dashboard billing administrators do not automatically become Workspace
members or resource administrators. Dashboard may have separate billing
permissions, but they are not propagated as Controller Workspace roles.

### 6.4 CLI and SDK

The existing Controller-compatible Workspace APIs and full community CLI
management remain in place. `workspaces switch` continues to select only a
local default Workspace for the active Controller context.

workflow-cli and controller-sdk-go connect directly to the selected Controller,
not through Dashboard. Existing authentication, resource APIs, WebSockets, and
Builder behavior remain unchanged. Multiple direct-Controller configurations
can already be selected with `--config` or `DRYCC_PROFILE`; optional profile
management improvements are not a required Organization/Billing integration.
Dashboard CLI proxying, `X-Drycc-Cluster`, mandatory CLI Cluster profiles, and a
separate CLI `builder_url` contract are not required.

Dashboard Web multi-cluster management is independent of CLI transport. It uses
the current Dashboard UI as its baseline and references Manager v1's persistent
current-Cluster state and URL-path Controller proxy. That proxy only needs the
Dashboard Web product contract; it is not an SDK/CLI gateway.

## 7. Logical Data Contract

This section defines open integration semantics. Dashboard owns the concrete
schema, migrations, API routes, and commercial implementation.

### 7.1 Organization

Organization has at least:

```text
uuid: immutable UUID
name: display name
status: active | archived
created / updated
```

Organization may have no Payment while billing is not configured. The
foundation permits at most one active Payment per Organization. Payment and
Stripe details are owned by Dashboard's internal design.

### 7.2 WorkspaceBinding

WorkspaceBinding has at least:

```text
uuid: immutable UUID
organization_uuid
cluster_uuid
workspace_uuid
effective_from
effective_to: null while the binding is open
created
```

A Workspace display slug may be cached for presentation, but it is not a
canonical identity or billing key.

The canonical external Workspace identity is:

```text
(cluster_uuid, workspace_uuid)
```

Rules:

- One Organization can have many WorkspaceBindings.
- A `(cluster_uuid, workspace_uuid)` pair has at most one open binding, defined
  by `effective_to IS NULL`.
- Historical bindings are retained and are not deleted during unbind,
  rebinding, Workspace deletion, or Organization archival.
- Binding intervals are start-inclusive and end-exclusive:
  `[effective_from, effective_to)`. Intervals for the same Cluster/Workspace
  pair must not overlap.
- Rebinding closes the current interval before the new interval becomes
  effective; both operations share the same boundary timestamp.
- Dashboard verifies the Cluster and Workspace before activating a binding;
  client-supplied slugs or UUIDs alone are not proof of existence or ownership.

### 7.3 Usage identity

The integration requires each Usage event to carry or be associated with:

```text
event_id: stable producer event identifier
cluster_uuid: distinct Cluster identity
workspace_uuid: Controller-local Workspace UUID
occurred_at: time the usage applies to
payload: measured usage
```

A commercial Controller's `WORKFLOW_MANAGER_URL` is Cluster-scoped and includes
its Cluster ID, for example:

```text
https://dashboard.example.test/v1/clusters/{cluster_uuid}
```

`ManagerAPI` appends the relative `/usage/` path to this base URL. The matched
Cluster-scoped route supplies the Cluster context and the shared Passport
authenticates the service request. Dashboard resolves `cluster_uuid` from that
authenticated request context; Controller does not add a separate Cluster field
to the Usage payload. Per-Cluster Passport deployments or OAuth Applications
are not required merely to identify the Cluster.

The existing Usage wire names remain `identifier` for `event_id`, `workspace`
for `workspace_uuid`, and `timestamp` for `occurred_at` in Unix seconds.
Controller does not add Organization or Payment fields to Usage. Dashboard
resolves and persists the Organization attribution.

The deduplication identity is `(cluster_uuid, event_id)`. Dashboard must also
retain the original Cluster and Workspace identifiers after attribution.

### 7.4 ManagerAPI commercial status

Controller's existing ManagerAPI integration checks User status during
authentication and App status during App/subresource object-permission and
WebSocket checks. Direct CLI access does not bypass these server-side checks.

Dashboard provides Cluster-scoped status endpoints compatible with the existing
Manager base URL:

```text
{WORKFLOW_MANAGER_URL}/users/{user_id}/status/
{WORKFLOW_MANAGER_URL}/apps/{app_id}/status/?workspace={workspace_uuid}
```

Both return:

```text
{"is_active": boolean, "message": string}
```

Controller adds the App's Controller-local `workspace_uuid` to the App status
request and includes it in relevant status-cache keys. Dashboard resolves the
current WorkspaceBinding using the authenticated Cluster route and Workspace
UUID, then applies the bound Organization's Payment and commercial status
policy. The App slug remains a resource identifier, not a billing key.

User status represents account/platform eligibility and must not globally disable
a User merely because one Organization is delinquent. App commercial status may
use Organization/Payment policy, but it does not replace local Workspace
membership or resource authorization. Unknown or ambiguous Workspace/Binding
state must not be treated as paid or attributed to a User owner.

Controller preserves fail-open behavior for transient Dashboard unavailability,
including timeout, connection failure, and HTTP 5xx, so a Dashboard outage does
not become a global authorization outage. Transient fail-open results are not
cached. Authentication failures, other 4xx responses, and malformed status
payloads produce `ServiceUnavailable` rather than being silently treated as
active. Commercial status caching must not reuse an old Organization result
after an App moves to another Workspace.

## 8. Binding Authorization and Audit

Activating a binding requires both:

- permission to administer billing for the target Organization; and
- verified administration rights in the target Controller Workspace, or an
  equivalent explicitly authorized Cluster service attestation.

Organization billing permission alone must not authorize binding an arbitrary
Workspace. Workspace administration alone must not authorize changing another
Organization's billing configuration.

Dashboard records the actor, Cluster, Workspace, Organization, effective
interval, and reason for bind, unbind, and rebind operations. Authentication
tokens, Payment secrets, and Stripe secrets must not appear in these audit
records.

The concrete approval flow for commercial rebinding is owned by Dashboard, but
it must preserve both authorization checks and the immutable attribution rules
in this document.

## 9. Usage Attribution and Billing Consistency

### 9.1 Attribution

Dashboard attributes an event using the WorkspaceBinding whose interval
contains `occurred_at` and whose Cluster and Workspace identities match the
event.

Once attributed and accepted into billing, an event's Organization attribution
is immutable. Unbinding or rebinding does not move historical Usage, invoices,
or BillingRecords to another Organization.

Events before a binding's `effective_from` are not automatically attributed to
that binding. Dashboard records `received_at` as well as `occurred_at`; invalid
or untrustworthy timestamps enter an explicit exception flow rather than being
silently assigned using the current time.

### 9.2 Duplicate and delayed delivery

- Dashboard enforces uniqueness on `(cluster_uuid, event_id)`.
- Dashboard acknowledges receipt only after durable persistence succeeds.
- If persistence succeeds but the acknowledgement is lost, retries return the
  original deduplicated result and do not create another billable event.
- Events may arrive late or out of order without changing historical binding
  intervals.
- If the applicable invoice period is already closed, Dashboard records an
  adjustment according to its billing policy; it does not rewrite a closed
  invoice.

### 9.3 Unassigned and failed events

Unknown Cluster, unknown Workspace, no covering binding, overlapping bindings,
or invalid Usage identity must not be treated as zero Usage or silently
discarded.

Dashboard persists these events as `pending` or `unassigned` with a reason and
surfaces operational alerts. Transient failures are retryable. Events with no
valid covering binding require an explicit commercial reconciliation action;
creating a later binding must not silently back-bill earlier activity.

Controller or its durable delivery path retains unacknowledged Usage and
retries with bounded backoff. Retries use the same `event_id`.

## 10. Lifecycle Semantics

### 10.1 Bind and rebind

Binding changes only Dashboard billing and grouping state. They do not create,
delete, transfer, or modify Controller Apps and do not change Workspace
membership.

### 10.2 Unbind

Unbinding closes the current binding interval. Running workloads continue.
Later Usage is attributed only if another valid covering binding exists;
otherwise it follows the unassigned-event path.

### 10.3 Local Workspace deletion

Controller Workspace deletion remains a local operation. It does not require
approval from other Clusters or a global finalizer.

Dashboard may reconcile a binding after observing that the Workspace no longer
exists. It closes the current binding for future attribution while retaining
all historical Usage and billing records. An unreachable Controller is
`unknown`, not proof that a Workspace or its resources are absent.

### 10.4 Organization archival

Organization archival requires no open WorkspaceBindings. Archival does not
delete or stop any Workspace or App. Historical Organization, binding, Usage,
and billing identities remain available for audit.

There is no cascade deletion from Organization to Cluster resources and no
cross-cluster Workspace finalization protocol in this design.

## 11. Failure and Security Semantics

- Dashboard outage: running workloads and local Controller authorization
  continue; commercial management is unavailable; unacknowledged Usage is
  persisted and retried.
- Controller outage: only its Cluster is affected; Dashboard does not treat
  missing data as empty Usage or proof of resource deletion.
- Passport outage: existing authentication behavior applies; this design adds
  no Workspace authorization cache or Workspace claims to Passport.
- Dashboard and Controller failures must not produce duplicate billable Usage.
- Organization billing administrators receive no implicit App permissions.
- Cluster and Workspace identifiers used for binding and Usage are validated
  server-side; Dashboard does not trust interchangeable slug, UUID, UID, and
  Cluster parameters.
- Payment, Stripe, OAuth access tokens, and refresh tokens never appear in
  Controller Workspace records, Usage payloads, audit logs, or error responses.

## 12. Testing and Acceptance

### 12.1 Community regression

- Existing Controller Workspace CRUD, members, invitations, roles, and App
  authorization continue to pass.
- Existing CLI Workspace commands continue using Controller-compatible APIs.
- Community deployment and tests require no Dashboard or Organization schema.
- Passport gains no Workspace or Organization models.

### 12.2 Binding and authorization

- One Organization binds Workspaces from at least two Controllers.
- Duplicate open binding of the same `(cluster_uuid, workspace_uuid)` is
  rejected.
- Equal Workspace slugs or UUIDs on different Clusters do not confuse binding.
- Organization billing administration without Workspace administration cannot
  bind a Workspace.
- Organization billing administration alone cannot perform App operations.
- Binding intervals cannot overlap and all changes are audited.

### 12.3 Usage and billing

- Usage from bound Workspaces is attributed to the correct Organization.
- Attribution uses the binding covering `occurred_at`, not merely the binding
  current at delivery time.
- Bind, unbind, and rebind do not rewrite historical attribution.
- Duplicate delivery and acknowledgement-loss retries produce one billable
  event.
- Late and out-of-order Usage follows open-period and closed-period rules.
- Unknown, unbound, malformed, and ambiguous events remain visible and are not
  silently discarded or billed.
- Dashboard outage and restart preserve retryable Usage.

### 12.4 Lifecycle

- Unbind and Organization archival never delete Apps or Workspaces.
- Local Workspace deletion requires no other Cluster and no Dashboard
  finalizer.
- Dashboard reconciliation preserves historical bindings and Usage.
- Controller unreachability is not treated as Workspace absence.

### 12.5 Commercial status and direct clients

- Direct CLI/App authentication still invokes the server-side User status check.
- App and WebSocket checks send Workspace UUID and resolve the expected
  Organization/Payment commercial status without weakening local permissions.
- One Organization's delinquency does not globally disable a User or another
  Organization.
- Unknown or ambiguous binding state is not treated as paid.
- Status-cache entries do not retain an old Organization result after an App
  Workspace change.
- Dashboard timeout, connection failure, and 5xx follow the tested transient
  fail-open behavior without caching; authentication, other 4xx, and malformed
  responses follow their explicit `ServiceUnavailable` policy.
- Existing SDK/CLI suites pass without Dashboard proxying, `X-Drycc-Cluster`,
  or Builder behavior changes.

## 13. Implementation Boundaries

- Passport requires no Workspace migration or Workspace Web UI for this
  design.
- Controller retains its current Workspace relational model and authorization.
  Usage changes are owned by
  `controller/docs/specs/2026-11-18-controller-usage-outbox-design.md`;
  the Workspace-aware App status request and cache changes are owned by
  `controller/docs/specs/2026-11-18-controller-commercial-status-design.md`.
- Dashboard implements Organization, WorkspaceBinding, Payment, Usage,
  Billing, commercial status, auditing, and commercial UI under its own
  closed-source design and implementation plan.
- Dashboard Web multi-cluster management belongs to the v2 product scope and
  uses the current Dashboard UI plus Manager v1 as references. workflow-cli and
  the SDK remain direct Controller clients; no Dashboard CLI proxy,
  `X-Drycc-Cluster`, mandatory CLI Cluster profiles, or separate CLI
  `builder_url` contract is introduced.
- Workflow owns deployment wiring and cross-repository acceptance, including
  explicit test values and failure injection. Installation scripts are not
  substitute test commands.

## 14. Subsystem Design Registry

This registry is the authoritative cross-component implementation-status index.
Status describes implementation and required verification, not whether a design
file exists or has been reviewed. Update this table when a subsystem's
implementation state changes, and keep any component-level status header
consistent with it.

| Subsystem | Authoritative design | Implementation status | Notes |
| --- | --- | --- | --- |
| Workflow integration contract and acceptance | `workflow/docs/specs/2026-11-13-organization-billing-integration-design.md` (this document) | `partially implemented` | The open contract is published under `workflow/docs/contracts/organization-billing/`: the usage-event and usage-ingest-result schemas, request/response examples, WorkspaceBinding attribution fixtures, and 52-contract-test standard-library verification (green). Cross-repository wiring, the live acceptance runner, and the two-Controller live acceptance are pending. |
| Controller durable Usage delivery | `controller/docs/specs/2026-11-18-controller-usage-outbox-design.md` | `not implemented` | Canonical events, outbox, durable delivery, recovery, and Chart wiring are pending. |
| Controller commercial status client | `controller/docs/specs/2026-11-18-controller-commercial-status-design.md` | `not implemented` | Workspace-aware App status requests and cache keys are pending; existing User/App status call sites remain in place. |
| Dashboard commercial control plane | `dashboard/docs/specs/2026-11-13-dashboard-payment-design.md` | `partially implemented` | The commercial UI interaction prototype is verified. The v2 backend is implemented through phase 3 (263 unit tests, independently reviewed and approved): skeleton, commercial domain models with an audited admin, the Controller service plane (service authentication, user/workspace commercial status, Usage ingestion with attribution and dedup), and the user-plane browser API (session auth, clusters, Organizations/members, Workspace bindings with double authorization verified against the Controller's own workspace identity, Usage ledger, tickets/messages/activity). Through phase 5 the user-plane Web frontend wiring is implemented on that backend (dual-track mode with the prototype track intact; 347 frontend tests, review-round fixes included: centralized live error handling with a Passport login redirect on session expiry, DRF 400 field-error rendering, envelope pagination with load-more, known message categories always rendered), with zero backend changes. Phase 6 closes the commercial backend (406 backend tests and 365 frontend tests, independently reviewed with the Important findings fixed): the Payment domain with at most one active payment per Organization, the ChargeRule/BillingRecord ledger whose closed periods are never rewritten and whose daily recompute aggregation over attributed Usage is idempotent, payment retrieval plus checkout and portal session start endpoints, a signature-verified idempotent commercial webhook receiver that drives subscription state and billing-period closure, Workspace commercial status that deactivates only on an explicit payment suspension (no payment row is not a hold, and User status never reads payment state), and the commercial models registered in the audited admin; the Web billing page and payment badges are wired to that backend in live mode. Vouchers, late-usage adjustments, usage meter reporting, invoice reconciliation, credit-limit billing, grace periods, and subscription versioning are explicitly deferred in the Dashboard backlog. Phase 7 delivers the standalone deployment story (Dashboard deploys independently of the Workflow umbrella chart, mirroring Manager v1's chart with adjudicated subtractions): the charts/dashboard Helm chart with optional on-cluster valkey/database/passport/gateway dependencies (real resolvable OCI versions), a gunicorn Deployment with /healthz and /readiness probes, upgrade-stable secret wiring including DRYCC_SECRET_KEY (Manager v1 silently falls back to a committed constant), a post-install job running migrations then idempotent cluster seeding, a daily 02:00 UTC billing-aggregation CronJob calling the tested management command directly (no Celery worker is deployed), a cert-manager certificate, a zero-cluster render-and-assert harness (75 assertions across default, off-cluster, and cert-manager value combinations, including credential isolation and the first-install database assertion), and deployment/acceptance-readiness documentation; the image builds from the unchanged Dockerfile and the backend (406) and frontend (365) suites stay green with zero rootfs changes. Live Controller enforcement, live deployment, and the two-Controller live acceptance remain pending, deferred until a live environment exists. The Passport account/message navigation and ticket unread update (`dashboard/docs/specs/2026-11-30-dashboard-passport-account-message-design.md`) is implemented and verified: every account and message entry point opens Passport, the topbar bell is a read-only recent-message preview through `GET /v1/account/messages/`, the local Message/MessagePreference models, endpoints, admin, Mock contracts, and UI are deleted, the legacy `/account`, `/messages`, `/messages/:id`, and `/messages/preferences` routes redirect to Passport, and ticket notifications are replaced by the requester-scoped `awaiting_requester` state with `GET /v1/tickets/summary/`, a sidebar Support dot, a row marker, and an unread filter (493 Django and 734 frontend tests, Mock-backed only; real Dashboard/Passport/Controller acceptance remains pending). |
| Dashboard commercial UI interaction prototype | `dashboard/docs/specs/2026-11-19-dashboard-commercial-ui-prototype-design.md` | `implemented` | Verified on 2026-11-21 with 241 unit tests across 39 files and all six Cypress flows, including real keyboard navigation, Scenario-only User/Organization restriction, Workspace quotas, Organization profile editing with an immutable slug, light Billing presentation, Cluster/Workspace/App Grafana deep links, the runtime-focused Apps list, and the typed resource Usage ledger with canonical filters and independent aggregation. The Dashboard-wide visual refinement (`dashboard/docs/specs/2026-11-20-dashboard-visual-refinement-design.md`) also has 69-screenshot, responsive, keyboard, long-content, and mobile pointer-navigation evidence while preserving the original Primary palette; production backend and Controller execution are outside its scope. |
| Passport identity and service authentication | Section 6.1 of this document; no separate component design required | `no change required` | The shared Passport and existing authentication responsibility are retained. |
| Direct SDK and CLI Controller access | Section 6.4 of this document; no separate component design required | `no change required` | Existing direct Controller APIs, Workspace commands, WebSockets, profiles, and Builder behavior are retained without a Dashboard CLI proxy. |
| Dashboard Web multi-cluster management | `dashboard/docs/specs/2026-11-13-dashboard-payment-design.md` multi-cluster work package; Manager v1 is the implementation reference | `partially implemented` | The v2 multi-cluster UI prototype is verified with simulated Cluster context and resource state. The v2 backend implements the URL-path Controller proxy (`/v1/clusters/{cluster_uuid}/{path}` with the actor's Passport token, pagination rewriting, verbatim passthrough, outage fail-closed, CSRF-enforced write path) through phase 4 — 291 backend tests green across two independent review rounds. Through phase 5 the live Web frontend wiring is implemented on that proxy: a live session bootstrap and shared chrome with live Organization/Cluster selectors, proxied workspace and App browsing with App create/delete, binding and Usage views against the user-plane API, and prototype-only surfaces (scenario simulator, command palette, prototype-scope pages) gated out of live mode — 347 frontend tests green with the independent review's Important findings fixed (session-expiry login redirect, allSettled binding loads so one Organization 403 does not blank the rest, envelope pagination ending silent page-size truncation). Production Controller integration and multi-cluster acceptance are pending, while direct CLI/SDK access remains unchanged. |

## 15. Documentation Ownership

- Workflow owns this global integration design, the future cross-repository
  implementation plan, deployment wiring, and multi-cluster acceptance.
- Dashboard owns its closed-source Organization, Payment, Usage, Billing,
  Stripe, and commercial UI implementation design in
  `docs/specs/2026-11-13-dashboard-payment-design.md` and its own
  implementation documents.
- Component repositories own their internal implementation designs,
  conventions, and project-specific `AGENTS.md` files. They link to
  authoritative global designs rather than keeping duplicate global copies.
- Controller owns its durable Usage delivery design in
  `docs/specs/2026-11-18-controller-usage-outbox-design.md` and its
  commercial status client design in
  `docs/specs/2026-11-18-controller-commercial-status-design.md`;
  the Workflow spec retains only the cross-component Usage, identity, and
  commercial status contracts.
- The open global design retains only integration contracts and does not copy
  Dashboard's closed-source Payment or Stripe implementation details.
