# Passport Security and Reliability Remediation Design

**Status:** Approved
**Date:** 2026-12-02
**Owners:** Passport component, with coordinated integration changes where required

## 1. Intent

Remediate the confirmed Passport account, secret, authorization, rendering,
notification, frontend, and release defects without silently breaking the Drycc
components that consume its OAuth/OIDC and message contracts.

The immediate motivation is the combination of a source-known Django fallback
secret and an activation endpoint that accepts tokens for active users. The
work also covers the separately approved administrator default and Host allowlist,
plus the reviewed local defects. Cross-component behavior is an explicit design
decision, not an incidental side effect.

## 2. Goals

1. Remove the default `admin/admin` provisioning path and avoid injecting
   administrator credentials into unrelated containers.
2. Wire the persistent Chart-generated Django secret into every Passport
   process while retaining the existing application fallback for local use, as
   explicitly selected by the user (option 2a).
3. Prevent activation links from authenticating active users and make activation
   and account-update tokens purpose-specific and state-bound.
4. Restrict Host headers using the configured platform domain.
5. Remove the reachable message HTML execution path and unsafe action URLs.
6. Make OAuth scope checks real and explicit, remove raw bearer tokens from the
   token-management response, and reduce service-message permissions if the
   cross-component decisions below are approved.
7. Keep OIDC signing keys stable, remove credentials from ConfigMaps, and make
   migration Jobs run reliably on installation and upgrade.
8. Replace pickle task payloads and make notification dispatch commit-aware.
9. Fix confirmed frontend error handling, secret logging, stale state, race
   conditions, and validation defects; add frontend regression tests.
10. Make frontend builds lockfile-driven and improve CI/release verification.

## 3. Non-goals and anti-goals

- Do not change Workspace, Organization, Payment, Billing, Cluster, or Controller
  authority boundaries.
- Do not require Dashboard in community Controller + Passport deployments.
- Do not route CLI/SDK traffic through Dashboard or Manager.
- Do not remove the one-time raw token returned by Controller token creation or
  login; the CLI requires it. This remediation only removes rediscovery of
  existing Passport bearer tokens through `/user/tokens`.
- Do not repair unrelated legacy Manager endpoints during this work.
- Do not broadly rewrite `AccountSetting.vue` solely for style; only remove dead
  code or extract logic when needed by a tested fix.
- Do not enable all OAuth RFC 9700 compliance switches blindly. Protocol changes
  require the explicit compatibility decision in Section 8. In particular, do not
  require PKCE without enabling S256 in Grafana's Authlib client, and do not split
  or rename Grafana's shared internal-grant application during this work.
- Do not run installation, migration, or uninstall commands against a real
  cluster without a separate explicit request.
- Do not discard or overwrite unrelated existing work in any sibling checkout.

## 4. Constraints and existing decisions

1. **Administrator provisioning:** Default installation must not create an
   administrator. Creation occurs only when credentials are explicitly supplied.
2. **Django secret:** Use the existing `passport-creds`/`django-secret-key`
   value through `secretKeyRef`. Keep the application fallback unchanged for
   local development; the Chart must never depend on it.
3. **Activation:** Reject activation for users who are already active. Separate
   activation and account-update token generators and bind tokens to relevant
   account state. Existing activation/update links may be invalidated.
4. **Host validation:** The user requested wildcard platform-domain matching.
   Django syntax is `.${PLATFORM_DOMAIN}`, which covers the bare domain and its
   subdomains; `*.${PLATFORM_DOMAIN}` is not Django `ALLOWED_HOSTS` syntax.
   Local development retains explicit localhost/loopback hosts. Tests set their
   own hosts explicitly.
5. **Coordinated changes:** Sibling repositories may be changed when their
   checked-in contracts require it. Each repository keeps its own tests and
   conventions. Workflow owns this cross-component design.
6. **Documentation language:** Repository-tracked documentation and comments in
   Workflow are English.
7. **Existing work:** The Workflow and Manager checkouts already contain
   unrelated modified/untracked files. Do not clean, reset, or reformat them.
8. **Operations:** Changing the Django secret invalidates signed state and may
   invalidate existing sessions. Removing pickle requires draining or replacing
   old queued notification tasks during deployment. Existing default
   administrator accounts are not automatically deleted; operators must rotate
   or disable them separately.

## 5. Approaches considered

### 5.1 Passport-only, compatibility-preserving patches

This is the smallest code delta, but cannot answer whether scope, raw-token,
message CRUD, OIDC, and CORS changes break consumers. It risks publishing a
Passport release whose behavior is incompatible with the rest of Drycc.

### 5.2 Coordinated remediation with secure defaults

Audit and test sibling consumers, keep contracts unchanged where possible, and
update consumer configuration in the same delivery when necessary. This is the
selected approach. It has more verification work but avoids hidden integration
breakage and avoids retaining dangerous legacy switches.

### 5.3 Secure defaults plus legacy compatibility switches

This preserves more legacy behavior but adds configuration branches and allows
operators to re-enable the same weaknesses. It is not selected as a general
strategy. A narrowly scoped switch is acceptable only where a legitimate feature
would otherwise be removed, such as explicitly allowing private-network
webhooks, if approved in Section 8.

## 6. Passport implementation design

### 6.1 Administrator and Chart credentials

- Set `adminPassword` to empty by default. Avoid Helm `default` functions that
  turn an explicitly empty password back into `admin`.
- Move `ADMIN_USERNAME`, `ADMIN_PASSWORD`, and `ADMIN_EMAIL` out of the shared
  environment helper. Add them only to the provisioning/migration Job.
- When a password is explicitly supplied, store it in a dedicated
  `passport-admin-creds` Secret used only by the provisioning Job through
  `secretKeyRef`. Do not put it literally in a Pod spec, in `passport-creds`, or
  in a volume readable by API/Celery containers.
- Keep the management command idempotent. Document that changing a Chart value
  does not rotate an existing user's password.
- Add `DRYCC_SECRET_KEY` to API, Celery, and migration environments through
  `secretKeyRef`. Direct Helm upgrades retain generated values through
  `common.secrets.lookup`. Deployment tooling that renders/applies manifests
  remains responsible for stable credentials; no new deployment abstraction is
  added here.
- Remove `key` and `secret` from the JSON placed in `passport-config`. Continue
  writing generated or explicitly configured credentials only to
  `passport-creds`; the management command reads the mounted files.
- Persist `oidc-rsa-private-key` with `common.secrets.lookup`, matching the other
  generated credentials. Any future rotation is a separate operation with an
  overlap/rollover plan.

### 6.2 Activation, account updates, and Host handling

- Activation succeeds only for an existing inactive user with a valid activation
  token. Invalid or already-active accounts follow the existing failure path and
  never call `login()`.
- Activation and account-update generators include a distinct purpose and
  account state such as password, last login, email, and active status. Successful
  activation or account update invalidates the old token.
- Preserve the existing cache-based account-update confirmation flow.
- Build `ALLOWED_HOSTS` from `.${PLATFORM_DOMAIN}` when configured; otherwise use
  explicit local development hosts. Because tenant-controlled subdomains may be
  inside that allowlist, activation, account-update, OAuth callback, and password
  reset links must use a fixed configured Passport public origin rather than any
  request Host. The Chart derives `https://drycc-passport.${PLATFORM_DOMAIN}` (or
  HTTP for the explicitly non-TLS mode) and supports an explicit public-URL
  override. Test both an arbitrary Host and an allowed-but-untrusted subdomain.

### 6.3 OAuth authorization and account creation

The following items affect consumers and require the approval in Section 8:

- Treat blank `Application.allowed_scopes` as the basic default scope set
  (`openid email profile`) inside the OAuth validator, not unrestricted access.
  Explicit application scopes remain authoritative. This runtime fallback needs
  no schema/data migration and must not modify the already published migration.
  Update the existing service-message fixture to request its privilege through
  an explicit `allowed_scopes` value.
- Enforce `required_scopes` for bearer-token authentication on user detail/email
  endpoints with django-oauth-toolkit's `IsAuthenticatedOrTokenHasScope` or an
  equivalent permission. Session-authenticated browser requests remain valid;
  do not loosen the separate bearer-only `HasOAuthScope` used by service messages.
- Remove raw `token`, ID-token material, and other credentials from
  `UserTokensSerializer`. Return only explicit metadata needed by the management
  page. Update the token list mapping, token list column, and delete confirmation
  to use a checksum or masked identifier; deletion continues to use the token ID.
- Restrict `ServiceMessageViewSet` to creation. Existing Controller call sites
  found locally use only POST; integration tests must protect this contract.

Previously issued access tokens retain their existing scopes and expiry. Do not
revoke all tokens automatically: the blank-scope change governs new issuance, and
there is no evidence that every existing token is compromised. Provide an
operator revocation procedure for suspected disclosure. Built-in Controller,
Builder, Grafana, and Dashboard configurations must work without a simultaneous
flag-day deployment; custom blank-scope applications and undocumented raw-token
or service-message consumers are the explicit compatibility exceptions.

For all OAuth-created local users:

- Apply registration/LDAP policy consistently if approved in Section 8, without
  blocking login through an already associated social identity.
- Run the configured username validator, reserved-name validator, email
  validation, and Django password validation before writing.
- Create User and UserSocialAuth inside one transaction and translate uniqueness
  races into controlled validation responses.
- Use `secrets`, not the `random` module, for generated OAuth credentials.

### 6.4 Messages, webhooks, and notifications

- Replace the custom raw-HTML interpolation with escaped text plus a very small
  formatter for supported bold/code markup. All source content is escaped before
  any known markup is emitted. Add payloads covering event attributes, SVG,
  attribute termination, and malformed markup.
- Permit action links only for safe relative paths and explicit HTTP(S) URLs;
  reject script/data schemes and protocol-relative external ambiguity. Add
  `noopener noreferrer` to new-tab links.
- If private-network webhook blocking is approved, accept only HTTP(S), resolve
  and reject non-global addresses by default, and reject redirect responses rather
  than implementing a redirect follower. Provide an explicit private-network
  setting only for existing internal webhook use. Keep outbound timeouts and
  recommend worker egress policy as the deployment backstop.
- Dispatch tasks with `message.id` after `transaction.on_commit`. The task loads
  the message and user, handles a missing row, and uses JSON serialization.
  Remove pickle from accepted and produced content at cutover.
- A rolling deployment is not required for this lightly used queue. Use the
  approved night maintenance window: stop Passport producers, drain the old queue
  with old workers, stop old workers, and deploy the JSON API/worker together.
- Preserve category preferences and existing email/webhook semantics except for
  the explicitly approved network policy.

### 6.5 Other backend fixes

- Add short hCaptcha connection/read timeouts and controlled validation failure
  for request/JSON/schema errors; never log the hCaptcha secret.
- Require LDAP TLS certificate verification when LDAP TLS is used if approved in
  Section 8. Support an explicitly configured trusted CA. Do not silently accept
  an untrusted certificate.
- Change credentialed CORS to an exact configured Origin allowlist if approved in
  Section 8. Same-origin and server-to-server calls do not require CORS. Update
  the Vite development guide so an allowed `localhost:5173` Origin is configured
  together with the corresponding CSRF trusted Origin. Do not add Dashboard to
  the allowlist merely because it integrates with Passport: its Passport API
  calls are server-side and its browser flows use top-level navigation.
- Prevent activation/reset/update tokens and OAuth callback query parameters from
  being written verbatim to access logs. Prefer safe structured request metadata
  over raw request lines on sensitive routes.
- Keep object-level query scoping and existing CSRF middleware unchanged.

### 6.6 Frontend fixes

- Replace object-as-function notification calls with one safe notification API.
  Normalize DRF response shapes without assuming strings, preserve the original
  Axios error, and never log request bodies, authorization headers, or password
  fields.
- Do not redirect every endpoint's 401 indiscriminately when it represents a
  failed current-password check; display a field/action error while retaining
  login redirect behavior for genuinely unauthenticated sessions.
- With SMTP confirmation enabled, report `confirmation email sent` rather than
  `profile updated`, and do not mark unconfirmed values as saved.
- Add explicit initialization/load-failure state to message preferences. Disable
  editing/saving until loading succeeds and prevent stale loads from overwriting
  newer edits/saves.
- Add latest-request-wins protection to message lists and details, prevent
  duplicate refresh paths, disable conflicting pagination while loading, and
  reload details when the route ID changes.
- Replace the restrictive email regex with browser/backend email validation.
- Make unread indicators use actual unread state, invalidate shared message state
  after detail reads, and remove the unconditional Overview unread marker.
- Remove unused account-setting handlers only when covered by the component
  tests; no separate broad refactor.

### 6.7 Build, CI, and release

- Use `npm ci` and `npm run build` in both Docker build stages. Remove the unused
  runtime `yarn` dependency and global Yarn installation.
- Update direct frontend dependencies to compatible patched releases and
  regenerate the npm lockfile. Distinguish actual browser paths from Node/SSR-only
  advisories, but do not knowingly keep a locked vulnerable version when a
  compatible patched release exists. Verify from the clean lockfile.
- Add a frontend test command and focused unit/component tests for the fixes;
  correct the development README's script names and required environment setup.
- Correct `make deploy` to target `drycc-passport-api` through an explicit
  variable.
- Replace the Codecov `curl | bash` evaluation with explicit CI environment
  propagation.
- Split connection-wait environment variables from full application secrets so
  init containers receive only the addresses they need. Image-tag/digest policy
  remains with the existing release tooling and is not expanded in this work.
- Run tests for pull requests without adding publish permissions. Add Chart
  lint/render/schema checks and an install/upgrade migration Job test where the
  available CI environment supports it.

## 7. Chart migration Job design

Use a normal release-managed Job, not a post-install/post-upgrade hook. Workflow
uses `helm upgrade --install --wait`; a post-hook would run only after normal
resources are ready, while Passport readiness deliberately waits for migrations,
creating a timeout cycle.

Suffix the Job name with Helm's `.Release.Revision`. Every actual install/upgrade
gets a new immutable Job, while an unchanged render of the same revision remains
idempotent. Keep Secrets and ConfigMaps as normal resources so they are available
in the same apply. Set `ttlSecondsAfterFinished` for cleanup and retain controlled
failure behavior.

The Job, API, and Celery changes are applied together; readiness prevents new API
pods from becoming ready before migrations finish, while the existing rolling
update policy retains old capacity. A failed migration makes the deployment fail
visibly rather than silently skipping migration. Verify fresh install, unchanged
re-render, and upgrade with changed application content under `--wait`. Static
template inspection alone is not sufficient.

## 8. Approved cross-component decisions

The user approved the following behavior changes. Built-in component compatibility
is still verified by tests; historical Celery payload compatibility is explicitly
out of scope because the queue is lightly used and the cutover can occur during a
night maintenance window:

| Item | Proposed behavior | Compatibility effect |
| --- | --- | --- |
| Blank OAuth application scopes | Runtime fallback to `openid email profile`; no schema/data migration | Blank custom applications lose implicit access to privileged scopes |
| User detail/email scopes | Enforce `openid` for bearer tokens | Bearer tokens without `openid` are rejected; sessions remain valid |
| Raw token listing | Remove token material from responses and UI | Clients relying on rediscovery of existing tokens must change |
| Private-network webhooks | Block by default, with an explicit private-network option if required | Existing internal webhook URLs may require configuration |
| LDAP TLS | Require trusted certificates and configurable CA | Self-signed/untrusted LDAP deployments must configure a CA |
| CORS | Same-origin by default plus exact `CORS_ALLOWED_ORIGINS` | Cross-origin browser clients must be configured explicitly |
| Social registration policy | Registration-disabled and LDAP modes do not create new local-password accounts through social pending flow | New social signup behavior changes; existing linked login remains |
| Service messages | Create-only | Any undocumented GET/PUT/DELETE consumers must change |
| Celery JSON cutover | Approved: controlled producer stop, old-queue drain, then coordinated API/worker cutover during a night maintenance window | Brief Passport write interruption is accepted; no historical payload compatibility is required |
| OAuth RFC 9700 warnings | Defer batch protocol changes to a separate compatibility migration | No behavior change in this remediation |

## 9. Coordinated sibling changes

### Controller

- Keep existing built-in Passport scopes and POST-only message publishing.
- Add an explicit external-Passport `passportScopes` value with the current full
  Controller scope set, and ensure the referenced Secret key is always generated
  in external mode. The external Passport Application must use the same set.
- Add contract tests for token form fields, scope equality, POST `/messages/`,
  and 201 handling. Fix the existing M2M cache-hit branch so both hit and miss
  return the same headers mapping.
- Do not change refresh-token authentication in this Passport remediation.
- Do not enable mandatory PKCE or remove password grant here. Those changes need
  a separate CLI/Controller authorization-flow design.

### Builder

- Default external-Passport scope to `controller:hook` and generate Passport URL,
  key, secret, and scope fields independently of `registryHost`.
- Correct token tests that use `passport:message`; the actual Controller hook
  contract is `controller:hook`. Pin environment setup in helpers and cover scope
  mismatch refresh behavior.
- Add chart rendering assertions for built-in and external Passport modes.

### Dashboard

- Keep server-side Passport calls and top-level browser navigation unchanged.
- Explicitly set the Passport Dashboard application's allowed scopes to
  `openid profile email`, strengthen the login query assertion, and document the
  same requirement for shared Passport registration.
- Keep Controller token creation responses unchanged. CLI/SDK token list types
  are unrelated to Passport `/user/tokens`.

### Manager and Workflow

- Manager needs rendering/contract verification for its Passport
  `initApplications` override; do not change unrelated legacy endpoints.
- Workflow inherits the Passport subchart and needs no duplicated credentials or
  scope configuration. Add or update integration verification only where needed.

## 10. Subsystem registry

| Subsystem | Responsibility and contract | Status |
| --- | --- | --- |
| Passport | Implements the security, API, UI, task, and Chart fixes | `not implemented` |
| Controller | Keeps built-in scopes and POST-only publishing; fixes external scope chart wiring and the M2M cache-hit return type with tests | `not implemented` |
| Builder | Keeps `controller:hook`; fixes external Secret wiring and incorrect test scopes with chart/Go tests | `not implemented` |
| Grafana | Current authorization-code + client-credentials flows, scopes, claims, and JWKS consumption already fit. Keep the shared `internal` grant; no runtime change. A future mandatory-PKCE project must separately enable Authlib S256 | `no change required` |
| Dashboard | Retains server-side user info/email/message contracts; explicitly declares `openid profile email` for its Passport application and strengthens login/deployment tests and documentation | `not implemented` |
| Workflow CLI / Controller SDK | Direct Controller authentication remains unchanged; one-time Controller token creation retains raw token output | `no change required` |
| Manager | Verify its Passport `initApplications` override and legacy OIDC usage; no unrelated legacy repair | `not implemented` pending verification |
| Workflow | Owns this design and inherits the Passport subchart; update integration verification only where needed | `not implemented` |
| Gateway | Existing `drycc-passport.${PLATFORM_DOMAIN}` route fits the Host policy | `no change required` |
| Other reviewed components | Imagebuilder, Registry, Storage, Status, Helmbroker, drycc-addons, and drycc-devops have no discovered Passport credential/API contract | `no change required` |

## 11. Verification and rollout

1. Add failing regression tests before each implementation group where feasible.
2. Run Passport backend tests with the official PostgreSQL test container path;
   the temporary SQLite run is only a supplemental local check.
3. Run Passport frontend unit tests, type checking, lint/static checks, and a
   clean `npm ci`-based production build.
4. Render Passport charts with default values, explicit credentials/scopes,
   custom Origins, and Manager-style `initApplications` overrides.
5. Test fresh install and upgrade behavior of the migration Job and persistence
   of Django/OIDC secrets. Do not run these against a real cluster without
   explicit authorization.
6. Run affected sibling component contract tests and add integration checks for
   any coordinated edits. Specifically verify Dashboard OIDC login, bearer user
   synchronization, email fallback and recent messages; verify CLI token
   add/list/remove and browser/password login without changing Controller token
   creation responses.
7. Document operator actions: rotate/remove existing default administrator
   credentials, set the platform domain and any required Origins/LDAP CA/private
   webhook policy, drain legacy pickle tasks, restart consumers after scope Secret
   changes because environment variables are not live-updated, refresh affected
   token caches, and expect signed-session invalidation if an installation
   previously used the source-known secret.
8. Deliver changes in reviewed groups: account/secret blockers, OAuth/API,
   messaging/frontend, Chart/build/CI, then cross-component integration.
