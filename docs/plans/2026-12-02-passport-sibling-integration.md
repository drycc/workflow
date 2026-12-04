# Passport Sibling Integration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep Controller, Builder, Dashboard, Manager, CLI, and SDK contracts compatible with the approved Passport remediation while fixing directly related consumer wiring defects.

**Architecture:** Preserve built-in scope and OIDC flows. Make external Passport scopes explicit, repair Secret generation, and strengthen contract tests. Keep CLI/SDK on direct Controller APIs and defer password-grant/PKCE migration.

**Tech Stack:** Django/Python, Go, Helm, Bash, Django TestCase, Go testing/httptest, existing Vitest where applicable.

**Spec:** `workflow/docs/specs/2026-12-02-passport-security-remediation-design.md`

**Repositories:** `../controller`, `../builder`, `../dashboard`, `../manager`, and `../workflow`; each task identifies its repository.

## Global Constraints

- Built-in Controller scopes remain `openid profile email manager:workspace manager:usage passport:message`; Builder remains `controller:hook`; Dashboard login is `openid profile email`.
- Controller publishes Passport messages only through POST `/messages/`; Builder does not call that endpoint.
- Grafana needs no current runtime change. Do not split its internal-grant application.
- Do not enable mandatory PKCE or remove password grant. Controller/CLI login-flow migration is a separate project.
- Preserve Controller token creation/login raw-token responses; CLI requires one-time token output.
- Dashboard's Passport API calls remain server-side; do not add its Origin to Passport CORS merely for integration.
- Do not repair unrelated Manager legacy endpoints or alter Workflow's Workspace/Organization architecture.
- Controller has existing unrelated `.gitignore` and documentation work; Manager and Workflow also contain existing changes. Never clean or overwrite them.

## Review Focus

1. External Passport mode with empty `registryHost`, missing scope keys, or custom applications must render valid, matching client/server scopes — Tasks 1–2 chart tests.
2. Cached and fresh Controller M2M credentials must both produce valid Bearer headers and POST 201 behavior — Task 1 tests.
3. Password grant, refresh-token authentication, and PKCE behavior remain outside this remediation — no Controller change is planned for them.
4. Dashboard browser redirects, backend bearer profile/email/messages, and CLI token creation/list behavior must not be confused or weakened — Tasks 3–4 tests.
5. Standalone and umbrella deployments must be tested with local Passport chart artifacts rather than assuming a future released chart — Task 4 integration checks.

---

### Task 1: Controller Passport client and external scope wiring

**Repository:** `../controller`; paths below are relative to that repository.

**Files:**
- Modify: `rootfs/api/clients.py`
- Modify: `rootfs/api/tests/test_clients.py`
- Modify: `charts/controller/values.yaml`
- Modify: `charts/controller/templates/controller-secret-creds.yaml`
- Create: `charts/render-check.sh`

**Interfaces:**
- `PassportAPI.headers` always returns the same headers mapping on cache hit/miss; cached value remains the opaque token string.
- External Chart value `passportScopes` defaults to the full built-in Controller set and always produces `controller-creds/passport-scopes` when external mode is used.

- [ ] **Step 1: Write failing client and render tests**

Cover token form fields, scope equality/mismatch, consecutive cached/fresh header access, and POST `/messages/` with username/Bearer/201. Render built-in and external modes, including empty registry configuration, and assert Secret/env scope equality.

- [ ] **Step 2: Run focused tests and verify current failures**

Run the client class with Controller's test settings and `bash charts/render-check.sh`; expect the cache-hit mapping and missing-scope assertions to fail.

- [ ] **Step 3: Implement the minimal client and Chart fixes**

Build the same headers dictionary for both cache paths, add the explicit scope default, and generate the scope key independently of unrelated registry values. Do not change password login, refresh authentication, PKCE, message body, or Manager URLs.

- [ ] **Step 4: Verify Controller regression**

Run focused tests, then `make test-unit` and `make test-style`; run chart rendering. Expect PASS or report any unavailable container dependency explicitly.

- [ ] **Step 5: Commit only task-owned files**

```bash
git add rootfs/api/clients.py rootfs/api/tests/test_clients.py charts/controller/values.yaml charts/controller/templates/controller-secret-creds.yaml charts/render-check.sh
git commit -m "fix: align external Passport scopes and token clients"
```

### Task 2: Builder external Secret wiring and real hook scopes

**Repository:** `../builder`; paths below are relative to that repository.

**Files:**
- Modify: `charts/builder/values.yaml`
- Modify: `charts/builder/templates/builder-secret.yaml`
- Modify: `pkg/controller/token/token_test.go`
- Modify: `pkg/controller/utils_test.go`
- Create: `charts/render-check.sh`

**Interfaces:**
- `passportScopes: "controller:hook"` by default for external Passport.
- Passport URL/key/secret/scope Secret fields are controlled by their own values, not `registryHost`.
- Token tests request/assert `controller:hook`; test helpers explicitly set all Passport environment values they consume.

- [ ] **Step 1: Write/adjust failing scope and rendering tests**

Change `TestRequestToken_SendsControllerHookScope` and related fixtures to the real hook scope, add extra/missing scope mismatch cases, and render external mode with `registryHost=""` to assert all four Passport fields exist and match env references.

- [ ] **Step 2: Run tests and verify current failures**

Run `go test --race ./pkg/controller/...` and `bash charts/render-check.sh`; expect current scope/registry-gated Secret cases to fail.

- [ ] **Step 3: Implement Chart isolation and deterministic test environments**

Move Passport fields outside the registry block, retain registry-only fields there, set the real default scope, and pin test helper environment values with `t.Setenv`.

- [ ] **Step 4: Verify Builder regression**

Run `go test --race ./...` where the local Go environment supports it, then `make test-unit`/`make test-style` and chart checks; report container-only limitations explicitly.

- [ ] **Step 5: Commit**

```bash
git add charts/builder/values.yaml charts/builder/templates/builder-secret.yaml charts/render-check.sh pkg/controller/token/token_test.go pkg/controller/utils_test.go
git commit -m "fix: repair external Passport credentials and hook scope tests"
```

### Task 3: Dashboard explicit OIDC scopes and contract tests

**Repository:** `../dashboard`; paths below are relative to that repository. Read its `AGENTS.md` before editing.

**Files:**
- Modify: `charts/dashboard/values.yaml`
- Modify: `rootfs/api/tests/test_login.py`
- Modify: `docs/deployment.md`
- Modify: `charts/render-check.sh`

**Interfaces:**
- Passport init application `dashboard` explicitly has `allowed_scopes: "openid profile email"`; existing redirect/grant behavior remains unchanged.
- Login test parses the redirect query and asserts exactly those required OIDC scopes are present.
- Shared Passport documentation requires the same scopes; no CORS Origin is added for server-side API calls.

- [ ] **Step 1: Write failing scope assertions**

Parse `Location` with `urlsplit`/`parse_qs` and compare the scope set. Add render assertions for the Passport init application and shared-registration documentation checklist.

- [ ] **Step 2: Run the focused tests and render check**

Run `rootfs/api/tests/test_login.py` with Dashboard testing settings and `bash charts/render-check.sh`; expect current missing explicit allowed-scope assertion to fail.

- [ ] **Step 3: Implement Chart and documentation changes**

Add the allowed-scope value and update deployment guidance without changing runtime authentication code, recent-message field whitelist, or token creation contracts.

- [ ] **Step 4: Run Dashboard regression**

Run login/authentication/account-proxy backend tests, chart checks, and relevant frontend navigation tests. Run the full `make test` gate when the container environment is available; report exact results.

- [ ] **Step 5: Commit**

```bash
git add charts/dashboard/values.yaml charts/render-check.sh rootfs/api/tests/test_login.py docs/deployment.md
git commit -m "test: pin Dashboard Passport OIDC scope contract"
```

### Task 4: Manager/Workflow integration and final cross-repository gate

**Repositories:** `../manager` and `../workflow`.

**Files:**
- Create only if needed for verification: `manager/charts/render-check.sh`
- Modify after all component work is complete: `workflow/docs/specs/2026-12-02-passport-security-remediation-design.md`
- Create: `workflow/docs/plans/2026-12-02-passport-security-acceptance.md` only if the acceptance results need a durable record.

**Interfaces:**
- Manager renders with its `passport.initApplications` override against the locally built Passport chart; no unrelated Manager production changes.
- Workflow inherits the same local Passport chart and retains `helm upgrade --install --wait` compatibility.
- Design registry statuses reflect actual completed implementation and verification, never planned work described as done.

- [ ] **Step 1: Build local component charts and render consumers**

Package the changed Passport chart, then use temporary chart copies to point Manager/Workflow dependencies at that artifact. Render default, external, and custom-scope values. Do not edit existing unrelated files or run install scripts.

- [ ] **Step 2: Run cross-component contract checks**

Verify built-in scope equality, ConfigMap credential absence, stable secret references, revision-named migration Jobs, Dashboard login scope, Controller POST message creation, and Builder `controller:hook`. Run the affected repositories' tests and record exact commands/results.

- [ ] **Step 3: Perform optional ephemeral lifecycle acceptance**

If a disposable local Kubernetes environment is already available, test fresh install and new-revision upgrade with `--wait`, migration readiness, secret persistence, and one notification after the approved cutover. Otherwise state that live lifecycle acceptance was not run; do not use a real cluster.

- [ ] **Step 4: Update the design registry truthfully**

Set each subsystem to `implemented` only when its code and required verification are complete, `no change required` where contracts were verified without edits, and `deferred` for live acceptance or protocol migration that remains outstanding. Link component plans rather than duplicating their implementation details.

- [ ] **Step 5: Commit only integration-owned files**

```bash
# In workflow, add only this task's new acceptance record and design status updates.
git add docs/specs/2026-12-02-passport-security-remediation-design.md docs/plans
# Commit after reviewing the exact staged list; do not stage existing unrelated work.
git commit -m "docs: record Passport security integration verification"
```

## Final Integration Gate

- [ ] All component plans report their own tests and clean targeted diffs.
- [ ] No Controller password-grant/PKCE migration, Grafana grant split, CLI rerouting, or Manager legacy rewrite is included.
- [ ] Existing unrelated modifications in Controller, Manager, and Workflow remain present and untouched.
- [ ] Any unrun PostgreSQL, container, or live Kubernetes gate is explicitly listed as unverified rather than implied to pass.
