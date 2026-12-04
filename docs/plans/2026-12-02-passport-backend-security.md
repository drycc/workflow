# Passport Backend Security and Notification Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the approved Passport account, authorization, webhook, notification, configuration, and logging defects with focused regression tests.

**Architecture:** Keep the existing Django/DRF architecture. Use purpose-specific Django token generators, django-oauth-toolkit permissions, explicit serializer fields, JSON Celery IDs, and fixed public security-link origins; do not introduce a parallel auth or messaging framework.

**Tech Stack:** Django 5.2, Django REST Framework, django-oauth-toolkit 3.4, Celery, Requests, Python unittest/Django TestCase.

**Spec:** `workflow/docs/specs/2026-12-02-passport-security-remediation-design.md`

**Repository:** `../passport`; file paths below are relative to that repository.

## Global Constraints

- Preserve the existing application `SECRET_KEY` fallback for local use (approved option 2a); Chart wiring is owned by the Chart plan.
- Host matching uses `.${PLATFORM_DOMAIN}`, not `*.${PLATFORM_DOMAIN}`; all security links also use fixed `PASSPORT_PUBLIC_URL` so allowed tenant subdomains cannot poison them.
- Blank OAuth application scopes mean exactly `openid email profile` at validation time; do not edit published migrations.
- Existing access tokens keep their scopes and expiry; do not mass-revoke them.
- Session requests remain valid on user detail/email; `/messages` service creation remains bearer-only.
- Celery uses JSON message IDs after a night stop/drain/cutover; no historical pickle or mixed-version rolling compatibility is required.
- Do not enable mandatory PKCE, disable password grant, or batch-enable other RFC 9700 behaviors.
- Preserve unrelated existing work in every checkout.

## Review Focus

1. Already-active users, cross-purpose tokens, and allowed-but-untrusted subdomains must never authenticate or alter a link target — Task 1 tests.
2. Blank/custom scopes, missing `openid`, expired tokens, and removed service methods must fail closed without breaking sessions or POST creation — Task 2 tests.
3. Existing social identities must still log in while disabled/LDAP registration and invalid/reserved usernames fail before writes — Task 3 tests.
4. Rollback, missing message IDs, private/loopback/redirected webhook targets, and DNS rebinding-style resolution changes must not emit unintended requests — Tasks 4–5 tests.
5. Sensitive request bodies, activation/reset tokens, callback query strings, untrusted Origins, and LDAP CA settings must not leak or silently fail open — Tasks 6–7 tests.

## Test Runner Setup

For fast local TDD, create `/tmp/opencode/passport_sqlite_test_settings.py` if absent:

```python
from api.settings.testing import *  # noqa: F401,F403
DEBUG = False
LOGGING = {'version': 1, 'disable_existing_loggers': True}
DATABASES = {'default': {'ENGINE': 'django.db.backends.sqlite3', 'NAME': ':memory:'}}
```

From `rootfs/`, prefix focused Django commands with:

```bash
PYTHONPATH=/tmp/opencode:. ../.venv/bin/python manage.py test --settings=passport_sqlite_test_settings --noinput
```

This is supplemental. The final gate also runs the official PostgreSQL container suite with `make test-unit`.

---

### Task 1: Activation tokens and fixed security-link origins

**Files:**
- Modify: `rootfs/api/utils.py`
- Modify: `rootfs/api/forms.py`
- Modify: `rootfs/api/views/web.py`
- Modify: `rootfs/api/settings/production.py`
- Modify: `rootfs/api/settings/testing.py`
- Test: `rootfs/api/tests/test_views.py`
- Test: `rootfs/api/tests/test_utils.py`

**Interfaces:**
- Produces `activation_token_generator` and `account_update_token_generator` with distinct `key_salt` values.
- Produces `get_public_origin() -> str`, returning `settings.PASSPORT_PUBLIC_URL.rstrip('/')`.
- Produces `PassportPasswordResetForm`, which forces the configured public domain/protocol when calling `super().save(...)`.
- `get_oauth_callback`, activation email, and account-update email consume the fixed origin.

- [ ] **Step 1: Write failing security regressions**

Add tests proving: an active user cannot activate/login; an inactive valid user can; activation/account-update tokens are not interchangeable; successful state change invalidates the old token; arbitrary Host and `tenant.${PLATFORM_DOMAIN}` cannot change activation, update, OAuth callback, or password-reset link origins. Add Host allowlist cases for the bare platform domain, subdomains, unrelated domains, and local test hosts.

- [ ] **Step 2: Run the focused tests and verify failure**

Run the `TestActivateAccount`, `TestUpdateAccountView`, password-reset, and utility test classes. Expect the active-user and fixed-origin cases to fail against current code.

- [ ] **Step 3: Implement the token and origin changes**

Subclass `PasswordResetTokenGenerator` with different `key_salt` values; include the parent hash value plus `is_active`. Use the activation generator only for activation and the update generator only for updates. Require `not user.is_active` before activation. Configure `PASSPORT_PUBLIC_URL`, local/production Host lists, and the custom reset form without retaining request-derived security-link domains.

- [ ] **Step 4: Verify the fixes and existing account tests**

Run the same focused classes; expect PASS. Then run all `api.tests.test_views` and `api.tests.test_utils`; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/api rootfs/passport
git commit -m "fix(api): isolate account tokens and security link origins"
```

### Task 2: OAuth scopes, token metadata, and create-only service messages

**Files:**
- Modify: `rootfs/api/oauth2_validators.py`
- Modify: `rootfs/api/serializers.py`
- Modify: `rootfs/api/views/api.py`
- Create: `rootfs/api/tests/test_oauth_scopes.py`
- Modify: `rootfs/api/tests/test_views.py`
- Modify: `rootfs/api/tests/test_serializers.py`

**Interfaces:**
- Blank `allowed_scopes` resolves to `{'openid', 'email', 'profile'}` inside `CustomOAuth2Validator.validate_scopes`.
- `UserDetailView` and `UserEmailView` use `IsAuthenticatedOrTokenHasScope` with existing `required_scopes = ['openid']`.
- Token list fields are exactly `id`, `application`, `token_checksum`, `expires`, `scope`, `created`, `updated`.
- `ServiceMessageViewSet` consumes `CreateModelMixin + GenericViewSet`; POST `/messages/` remains the only mutating service operation.

- [ ] **Step 1: Write failing OAuth/API contract tests**

Cover blank-scope basic success and privileged rejection; explicit scope order independence; bearer with/without `openid`; expired/invalid bearer; session GET/PUT success; token responses excluding raw `token`, `id_token`, user, and source refresh token; and service list/detail GET/PUT/PATCH/DELETE being unavailable while POST still returns 201. Set `allowed_scopes='passport:message'` in the existing service-create fixture.

- [ ] **Step 2: Run the new tests and verify failure**

Run `api.tests.test_oauth_scopes` plus the token/message/user view classes. Expect scope, raw-token, and removed-method cases to fail.

- [ ] **Step 3: Implement the minimal authorization changes**

Use the runtime basic-scope fallback, DOT's session-compatible scope permission, explicit serializer fields, and create-only service view. Do not alter `HasOAuthScope` or user `/user/messages` routes.

- [ ] **Step 4: Verify focused and full backend regression**

Run the focused tests, then the full `api` suite; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/api
git commit -m "fix(api): enforce OAuth scopes and minimize token APIs"
```

### Task 3: OAuth registration policy, validation, and atomic creation

**Files:**
- Modify: `rootfs/api/views/api.py`
- Modify: `rootfs/api/views/web.py`
- Modify: `rootfs/api/apps_extra/social_core/pipelines.py`
- Modify: `rootfs/api/management/commands/create_oauth2_application.py`
- Modify: `rootfs/api/templates/user/oauth_callback.html`
- Test: `rootfs/api/tests/test_views.py`
- Test: `rootfs/api/tests/test_pipelines.py`
- Test: `rootfs/api/tests/test_create_oauth2_application.py`

**Interfaces:**
- New social account creation honors both `REGISTRATION_ENABLED` and `LDAP_ENDPOINT`; existing linked social login and authenticated identity linking remain unchanged.
- `_create_oauth_user(request, username, password)` validates username/email/password before an atomic User + UserSocialAuth write.
- Generated OAuth credentials use `secrets.choice` over `string.ascii_letters` with existing lengths.

- [ ] **Step 1: Write failing creation-policy tests**

Cover disabled registration for API and template POST, LDAP rejection, existing linked social login, authenticated linking, invalid/reserved username (`drycc`), invalid email, weak password, duplicate races, and rollback when social-identity creation fails. Update successful social-creation fixtures to enable registration explicitly.

- [ ] **Step 2: Run tests and verify current policy/validation failures**

Run OAuth pending/create, callback, login-linking, and pipeline classes. Expect disabled/LDAP creation and reserved-name cases to fail.

- [ ] **Step 3: Implement validation and transaction boundaries**

Apply the configured `User.username_validator`, model field/unique validation, and `django.contrib.auth.password_validation.validate_password`. Convert Django validation/integrity failures to controlled DRF errors. Wrap both writes in `transaction.atomic()`. Enforce policy in both pending creation and final creation paths, and make callback copy reflect disabled registration without hiding existing-user login.

- [ ] **Step 4: Verify creation and management-command tests**

Run all affected classes; expect PASS, including mounted-secret precedence and idempotency. Verify generated credentials retain lengths 40/60.

- [ ] **Step 5: Commit**

```bash
git add rootfs/api
git commit -m "fix(api): validate and atomically create social accounts"
```

### Task 4: Commit-aware JSON notification tasks

**Files:**
- Modify: `rootfs/api/signals.py`
- Modify: `rootfs/api/tasks.py`
- Modify: `rootfs/api/settings/celery.py`
- Test: `rootfs/api/tests/test_tasks.py`
- Test: `rootfs/api/tests/test_views.py`

**Interfaces:**
- `send_notification(message_id: int)` loads `Message` with its user and returns without external side effects when the ID no longer exists.
- `message_changed_handle` schedules `send_notification.delay(instance.id)` through `transaction.on_commit`.
- Celery task/result serialization and accepted content are JSON only.

- [ ] **Step 1: Write failing task-boundary tests**

Use `captureOnCommitCallbacks` to prove no dispatch before commit, only integer IDs are sent, a missing ID is a no-op, and rollback produces no dispatch. Assert JSON serializer/accept-content settings. Preserve preference/email/webhook behavior tests by creating a persisted Message inside the task.

- [ ] **Step 2: Run task tests and verify failure**

Run `api.tests.test_tasks`; expect current model-object/pickle behavior to fail the new assertions.

- [ ] **Step 3: Implement JSON IDs and commit dispatch**

Change the signal, task lookup, and Celery configuration. Capture `instance.id` in the callback rather than retaining the model object. Do not add legacy pickle handling.

- [ ] **Step 4: Verify task and message-creation suites**

Run `api.tests.test_tasks` and `api.tests.test_views`; expect PASS.

- [ ] **Step 5: Commit and record the cutover command**

```bash
git add rootfs/api
git commit -m "fix(api): dispatch notification IDs after commit"
```

Document the approved night sequence in `CONTRIBUTING.md`: stop Passport producers, drain the old queue with old workers, stop old workers, deploy API/Celery together, then verify one notification.

### Task 5: Webhook network validation and redirect control

**Files:**
- Modify: `rootfs/api/utils.py`
- Modify: `rootfs/api/serializers.py`
- Modify: `rootfs/api/settings/production.py`
- Test: `rootfs/api/tests/test_utils.py`
- Test: `rootfs/api/tests/test_serializers.py`

**Interfaces:**
- Produces `validate_webhook_url(url: str) -> None`, raising validation on non-HTTP(S), credentials-in-URL, or non-global resolved addresses unless `WEBHOOK_ALLOW_PRIVATE_NETWORKS=true`.
- `send_webhook_notification(message, webhook_url)` validates at send time, uses `allow_redirects=False`, rejects redirect responses, and uses `(3.05, 10)` timeouts.

- [ ] **Step 1: Write failing SSRF tests**

Parameterize loopback, private, link-local, IPv6, non-HTTP, userinfo, mixed public/private DNS answers, redirect responses, and the explicit private-network opt-in. Mock DNS and HTTP; no test may contact a real target, and no redirect target may be requested.

- [ ] **Step 2: Run webhook tests and verify current acceptance**

Run the webhook utility and preference serializer tests; expect unsafe addresses/redirects to be accepted currently.

- [ ] **Step 3: Implement validation at input and dispatch**

Use `urllib.parse`, `socket.getaddrinfo`, and `ipaddress`; reject when any resolved address is non-global unless explicitly allowed. Revalidate at dispatch, pass `allow_redirects=False`, and call `raise_for_status()` on the response. Never follow a redirect or return response bodies to users.

- [ ] **Step 4: Verify network and notification regression**

Run `api.tests.test_utils`, `api.tests.test_serializers`, and `api.tests.test_tasks`; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/api
git commit -m "fix(api): validate webhook targets and redirects"
```

### Task 6: CORS and LDAP transport policy

**Files:**
- Modify: `rootfs/api/settings/production.py`
- Create: `rootfs/api/ldap.py`
- Create: `rootfs/api/tests/test_security_settings.py`

**Interfaces:**
- `CORS_ALLOW_ALL_ORIGINS=False`; `CORS_ALLOWED_ORIGINS` comes from comma-separated `CORS_ALLOWED_ORIGINS` environment input with whitespace removed.
- `build_ldap_global_options() -> dict` requires `ldap.OPT_X_TLS_DEMAND` and optionally sets `ldap.OPT_X_TLS_CACERTFILE` from `LDAP_CA_CERT_FILE`.

- [ ] **Step 1: Write failing configuration tests**

Cover allowed/denied preflight and credentialed responses, `Authorization`/`X-CSRFToken` headers, empty Origins, LDAP CA presence/absence, and verification never becoming `False`.

- [ ] **Step 2: Run security-settings tests and verify failure**

Run `api.tests.test_security_settings`; expect allow-all CORS and disabled LDAP verification assertions to fail.

- [ ] **Step 3: Implement exact Origin and LDAP options**

Wire the environment settings and helper without changing SameSite/CSRF behavior or unrelated authentication backends.

- [ ] **Step 4: Verify settings and existing auth tests**

Run the new tests plus `api.tests.test_views` and `api.tests.test_pipelines`; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/api
git commit -m "fix(api): restrict CORS origins and require LDAP TLS verification"
```

### Task 7: hCaptcha failure handling and access-log redaction

**Files:**
- Modify: `rootfs/api/forms.py`
- Modify: `rootfs/passport/gunicorn/logging.py`
- Create: `rootfs/api/tests/test_logging.py`
- Modify: `rootfs/api/tests/test_views.py`

**Interfaces:**
- hCaptcha uses `(3.05, 10)` timeouts and converts request/JSON/missing-key failures into the existing captcha validation error.
- Produces `sanitize_access_atoms(atoms: dict) -> dict`; `Logging.atoms(...)` removes all query strings and redacts activation, reset, and update path parameters before formatting.

- [ ] **Step 1: Write failing network/log tests**

Mock hCaptcha timeout, connection error, non-JSON, missing `success`, and false result. Verify no secret is logged. For log atoms, cover `/user/activate`, `/user/reset`, `/user/update`, social callback queries, and an ordinary API path; tokens/codes must be absent while method/status remain usable.

- [ ] **Step 2: Run focused tests and verify current failures**

Run registration and logging tests; expect missing timeout/redaction cases to fail.

- [ ] **Step 3: Implement controlled captcha errors and atom sanitization**

Catch `requests.RequestException`, JSON/value errors, and missing keys. In the custom Gunicorn logger, call `super().atoms(...)`, then sanitize `r`, `U`, and `q`; do not log raw `RAW_URI` through another field.

- [ ] **Step 4: Verify focused and complete backend checks**

Run the focused tests, then the full `api` suite and `flake8 --show-source`; expect PASS/no errors.

- [ ] **Step 5: Commit**

```bash
git add rootfs/api rootfs/passport
git commit -m "fix(api): handle captcha failures and redact access logs"
```

### Task 8: Truthful profile-update and current-password responses

**Files:**
- Modify: `rootfs/api/views/api.py`
- Test: `rootfs/api/tests/test_views.py`

**Interfaces:**
- SMTP-backed profile updates return HTTP 202 with `{'status': 'confirmation_pending'}` after caching/sending; immediate saves retain HTTP 204.
- A wrong current password returns HTTP 400 with a `password` field error and does not log out or mutate the user.

- [ ] **Step 1: Write failing API response tests**

Assert 202/pending plus unchanged user for the email-confirmation path, 204 plus persisted values without SMTP, and 400/unchanged password/valid session for a wrong current password.

- [ ] **Step 2: Run user detail/password tests and verify failure**

Run `TestUserDetailView` and `TestUserAccountPasswordView`; expect current 204/401 behavior to fail the new assertions.

- [ ] **Step 3: Implement the two response corrections**

Return the explicit 202 response only for pending confirmation. Replace `AuthenticationFailed` for a wrong current password with DRF `ValidationError({'password': ...})`; remove the now-unused import. Preserve logout after a successful password change.

- [ ] **Step 4: Verify account and full API regression**

Run both classes, then the full `api` suite; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/api/views/api.py rootfs/api/tests/test_views.py
git commit -m "fix(api): return truthful account update responses"
```

## Final Backend Gate

- [ ] Run the full supplemental SQLite suite: expect all discovered tests to pass.
- [ ] Run `make test-unit` with the official PostgreSQL test container: expect all tests to pass; if the environment cannot supply PostgreSQL, report that limitation instead of claiming this gate passed.
- [ ] Run `../.venv/bin/python manage.py check --deploy`; confirm no new warnings. Existing RFC 9700 warnings are explicitly deferred, not silently marked fixed.
- [ ] Run `git diff --check` and inspect that no temporary test settings or secrets are tracked.
