# All-HTTPS Platform TLS with Self-Signed Fallback — Implementation Plan

> **For agentic workers:** use subagent-driven-development or executing-plans to
> implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for
> tracking.

**Goal:** Make every platform component endpoint serve HTTPS. ACME stays
available for public domains; with the issuer flag set to `selfSigned`,
cert-manager issues a self-signed certificate so private-IP domains
(`*.ip.drycc.dev`, lab clusters) install with working TLS instead of breaking.
Browsers see a click-through warning and the CLI uses `--ssl-verify=false` in
self-signed mode; in-cluster components trust the certificate automatically
through chart-injected CA bundles.

**Architecture:** One TLS data plane on port 443; port 80 serves only ACME
HTTP-01 challenges and a 301 redirect to HTTPS. `global.certManagerEnabled`
(boolean, "TLS on/off") is **renamed** to `global.certificateIssuer`
(enum `acme` | `selfSigned`, default `selfSigned`): the old name would state a
lie because cert-manager is always installed and always issuing — the flag now
selects the issuer type. Component-to-component Passport URLs become
unconditional `https://`. No HSTS (self-signed + HSTS hard-locks browsers with
no bypass).

**Tech Stack:** Helm charts (gateway, controller, builder, grafana, passport,
workflow umbrella), cert-manager, Envoy Gateway, Gateway API HTTPRoute
RequestRedirect, bash e2e harnesses.

**Spec:** `workflow/docs/specs/2026-12-18-all-https-platform-tls-design.md`.

## Global Constraints

- Repository-tracked text is English (AGENTS.md). One commit per feature per
  repository, `type(scope): subject`.
- Smallest design: no new values beyond what operators must choose; no
  compatibility envelope for the old flag name — the rename is part of this
  delivery's deliberate breaking change, documented in release notes. No
  deprecation alias (helm silently ignores unknown keys; a stale alias key is
  exactly the trap the rename removes).
- Tests are mandatory at each layer: chart render/static tests per component,
  and platform e2e updated in the same delivery (real cluster wiring changes).
- Umbrella values synchronization: any operator-facing key changed in a
  component chart is mirrored in `charts/workflow/values.yaml` and `install.sh`
  in the same delivery.
- cert-manager is a core, always-installed dependency (`install_components`
  installs it unconditionally); self-signed issuance uses cert-manager's
  `selfSigned` issuer — no separate openssl Job.
- Application-domain TLS (per-app certificates, app-level HTTPS enforcement)
  is out of scope; the Controller's existing app TLS model (`TLS.certs_auto_enabled`)
  is a separate axis and unchanged.
- Passport `ALLOWED_REDIRECT_URI_SCHEMES=['https']` is unchanged; the
  previously diagnosed HTTP-callback 400 regression becomes unreachable for
  platform installs because no HTTP callback is generated anymore.

## Design Decisions

- **D1 TLS always on.** Gateway/ListenerSet `https-443` listeners, the
  `Certificate/drycc-tls` resource, and the Envoy 443 service port exist
  unconditionally.
- **D2 `global.certificateIssuer` selects the issuer (rename of
  `certManagerEnabled`).** `acme` → today's ACME HTTP-01 Issuer; `selfSigned`
  → same-name `selfSigned: {}` Issuer (productizes the e2e `use_test_issuer`
  pattern); `external` → the operator provides Secret `drycc-tls`
  and the chart renders no Issuer or Certificate. Default `selfSigned` everywhere; component chart defaults are
  unified (today passport/controller/grafana default `true` while
  gateway/umbrella default `false` — one default after the rename). The
  `gateway.acme.*` values keep their names: they are consumed only in `acme`
  mode and the name is accurate.
- **D3 Port 80 is redirect-and-challenge only.** Platform component
  HTTPRoutes carry backendRefs only on `https-443-<app>`. A new redirect route
  per component host attaches to `http-80-<app>` with
  `RequestRedirect {scheme: https, port: 443, statusCode: 301}` (mirrors
  Controller app enforcement in `rootfs/api/models/gateway.py`). The
  Gateway-level `http-80` listener stays for the ACME solver.
- **D4 No HSTS.** With self-signed certificates an HSTS host with a
  certificate error cannot be bypassed in Chrome/Firefox; users would be
  locked out. Revisit HSTS for the `acme` mode separately.
- **D5 In-cluster trust injection (every issuer except acme).** The
  `drycc-tls` Secret (namespace `drycc`, same namespace as every
  component) is mounted and exposed as a **merged CA bundle** (system roots +
  `tls.crt`) because `REQUESTS_CA_BUNDLE` (Python) and `SSL_CERT_FILE` (Go)
  replace rather than append to the trust store in the relevant runtimes;
  pointing them at the leaf alone would drop public CA trust (breaks
  `WORKFLOW_MANAGER_URL` etc. in `acme` mode). Not injected when
  `certificateIssuer` is `acme` (publicly trusted).
- **D6 Component URLs unconditional https.** `DRYCC_PASSPORT_URL` in
  controller/builder/grafana helpers and Grafana's own public URL become
  `https://drycc-passport.<platformDomain>` / `https://drycc-grafana...`
  without the flag branch.
- **D7 Passport internal OAuth applications register https callbacks.**
  `create_oauth2_application` always builds `https://<prefix>.<domain>...`;
  the `CERT_MANAGER_ENABLED` env var and its branch are **deleted** (not
  renamed — the http/https callback choice disappears) from the command and
  the passport chart helpers.
- **D8 Breaking change accepted.** Existing HTTP clusters switch URLs on
  upgrade; users re-run `drycc login` (adding `--ssl-verify=false` on
  self-signed clusters) and update bookmarks; custom values files referencing
  `global.certManagerEnabled` must switch to `global.certificateIssuer` (the
  old key is silently ignored by helm). Documented in release notes.
- **D9 external certificate mode.** A traditional CA certificate (GeoTrust,
  DigiCert, corporate CA) is supplied as Secret `drycc-tls` with
  `tls.crt` (leaf plus intermediates) and `tls.key`; the chart renders no
  cert-manager resources and the installer fails fast when the Secret is
  absent. Renewal replaces the Secret and restarts the Controller, Builder,
  and Grafana Pods so their CA bundle is rebuilt.
- **D10 env var inventory after the rename.** No container env named after the
  old flag remains: passport's `CERT_MANAGER_ENABLED` is deleted (D7);
  controller/builder/grafana never had one (their scheme branch was
  chart-templating on the value, now unconditional https); `install.sh`'s
  user-facing shell variable `CERT_MANAGER_ENABLED` becomes
  `CERTIFICATE_ISSUER` (default `selfSigned`); the injected
  `REQUESTS_CA_BUNDLE` / `SSL_CERT_FILE` are standard runtime names and are
  kept as-is.

## Task 1: Gateway chart — issuer enum, self-signed default, redirect-only port 80

**Files (repo `gateway`):**
- Modify: `charts/gateway/templates/issuer.yaml`
- Modify: `charts/gateway/templates/certificate.yaml`
- Modify: `charts/gateway/templates/gateway.yaml`
- Modify: `charts/gateway/templates/listenerset.yaml`
- Modify: `charts/gateway/templates/route.yaml`
- Modify: `charts/gateway/values.yaml` (rename `global.certManagerEnabled` →
  `global.certificateIssuer: selfSigned`; comments)
- Modify: `_tests/render-assertions.py`, `_tests/test_render_assertions.py`,
  `_tests/test-render.sh`, `_tests/values*.yaml`
- Modify: `_tests/gateway-e2e.sh`, `_tests/e2e_lib.sh`, `_tests/README.md`

**Interfaces:**
- `issuer.yaml`: `{{- if eq .Values.global.certificateIssuer "acme" }}` ACME
  block unchanged `{{- else if eq .Values.global.certificateIssuer "selfSigned" }}`
  Issuer with `spec.selfSigned: {}` (same name `drycc-issuer`); any other
  value must fail rendering (unknown issuer).
- `certificate.yaml`: render unconditionally.
- `gateway.yaml` / `listenerset.yaml`: `https-443` listeners render
  unconditionally (keep the `drycc-tls` certificateRef and the
  Gateway-level `http-80` listener).
- `route.yaml`: per HTTP app, render TWO routes: the service route attaching
  only to `https-443-<app>`, and a redirect route attaching to
  `http-80-<app>` with `RequestRedirect {scheme: https, port: 443,
  statusCode: 301}` and no backendRefs.

- [ ] Step 1: failing render tests first — assert selfSigned Issuer under the
      default; ACME Issuer under `certificateIssuer: acme`; https
      listeners/certificate always present; service route has no `http-80`
      parentRef; redirect route exists with the filter and no backendRefs;
      an invalid enum value fails render.
- [ ] Step 2: verify RED via `bash _tests/test-render.sh`.
- [ ] Step 3: implement template and values changes only.
- [ ] Step 4: verify GREEN; run `bash _tests/test-render.sh` and chart lint.
- [ ] Step 5: update gateway e2e — the default install now has TLS: assert
      Certificate Ready and Secret present without issuer swapping (the ACME
      scenario keeps the test-issuer swap for `certificateIssuer: acme`),
      assert 80 → 301 → https and `-k` HTTPS routing through the forwarded
      443 port. Update scenario order and README notes.
- [ ] Step 6: commit `feat(gateway): serve https with self-signed fallback`.

## Task 2: Passport — https-only internal application callbacks

**Files (repo `passport`):**
- Modify: `rootfs/api/management/commands/create_oauth2_application.py`
- Modify: `charts/passport/templates/_helpers.tpl` (delete the
  `CERT_MANAGER_ENABLED` env; rename the global key in any remaining use)
- Modify: `charts/passport/values.yaml` (global rename, default `selfSigned`)
- Modify: `rootfs/api/tests/test_create_oauth2_application.py`
- Modify: `_tests/*` as needed (e2e already requires https redirect URIs)

**Interfaces:** `_get_redirect_uri` returns
`https://{prefix}.{domain}{redirect_uri}` unconditionally when `prefix` is
set; remove the `CERT_MANAGER_ENABLED` read and env plumbing.

- [ ] Step 1: failing unit tests — callback is https with the env unset and
      with either value.
- [ ] Step 2: verify RED.
- [ ] Step 3: implement; delete the env from chart helpers; rename the values
      key.
- [ ] Step 4: verify GREEN; run the passport backend suite and
      `bash charts/render-check.sh` if present; adjust passport e2e values.
- [ ] Step 5: commit `feat(charts): register https oauth callbacks`.

## Task 3: Controller — https Passport URL and merged CA bundle

**Files (repo `controller`):**
- Modify: `charts/controller/templates/_helpers.tpl`
- Modify: `charts/controller/templates/controller-api-deployment.yaml` (and
  other templates that include the envs: celery, mutate, metric, jobs — via
  the shared helper where possible)
- Modify: `charts/controller/values.yaml` (global rename, default
  `selfSigned`)
- Modify chart render/static tests for the affected templates.

**Interfaces:**
- `DRYCC_PASSPORT_URL` → `https://drycc-passport.{{ platformDomain }}`
  unconditionally.
- When `global.certificateIssuer` is `selfSigned`: mount Secret
  `drycc-tls` (readOnly) plus an emptyDir; an init container concatenates
  the system bundle (`/etc/ssl/certs/ca-certificates.crt`) and `tls.crt` into
  `/ca-bundle/drycc-ca.crt`; set `REQUESTS_CA_BUNDLE=/ca-bundle/drycc-ca.crt`
  for the Python processes. When `acme`: no mount, no env.

- [ ] Step 1: failing render tests — URL https in both issuer modes; bundle
      mount/init/env only in selfSigned mode.
- [ ] Step 2: verify RED.
- [ ] Step 3: implement via the shared helper.
- [ ] Step 4: verify GREEN; run the controller chart render tests and the
      backend unit suite.
- [ ] Step 5: commit `feat(charts): serve passport over https with injected ca`.

## Task 4: Builder and Grafana — https Passport URL and CA bundle

**Files (repos `builder`, `grafana`):**
- Modify: `charts/builder/templates/_helpers.tpl` (+ deployment mounts,
  values.yaml global rename)
- Modify: `charts/grafana/templates/_helpers.tmpl` (+ statefulset mounts,
  values.yaml global rename)

**Interfaces:** same as Task 3, with `SSL_CERT_FILE=/ca-bundle/drycc-ca.crt`
for the Go processes; Grafana's own public URL env (root/redirect URL)
becomes `https://drycc-grafana.{{ platformDomain }}` unconditionally.

- [ ] Step 1: failing render tests in each repo.
- [ ] Step 2: verify RED.
- [ ] Step 3: implement.
- [ ] Step 4: verify GREEN; run each repo's chart tests.
- [ ] Step 5: commit per repo
  `feat(charts): serve passport over https with injected ca`.

## Task 5: Workflow umbrella, installer, platform e2e

**Files (repo `workflow`):**
- Modify: `charts/workflow/values.yaml` (rename
  `global.certManagerEnabled: false` → `global.certificateIssuer: selfSigned`;
  semantics comments; no other new keys)
- Modify: `install.sh` (shell var `CERT_MANAGER_ENABLED` →
  `CERTIFICATE_ISSUER` defaulting to `selfSigned`; comments; final message
  noting self-signed mode: browser warning expected, CLI login needs
  `--ssl-verify=false`)
- Modify: `_tests/values-core.yaml`, `_tests/values-extended.yaml` (key
  rename; value `selfSigned`)
- Modify: `_tests/e2e_lib.sh` (`enable_tls` flips
  `certificateIssuer: selfSigned` → `acme`; `use_test_issuer` stays for the
  acme scenario), `_tests/platform-e2e.sh`, `_tests/test_e2e_lib.sh`
- Modify normative docs that reference the old key
  (`docs/specs/2026-12-06-platform-e2e-design.md` and related plans state
  current rules, so they are updated, not appended).

**Interfaces:**
- CLI e2e traffic may keep using the internal ClusterIP service
  port-forward (plain HTTP behind Envoy TLS termination) — token seeding is
  unchanged, so the CLI harness needs no ssl changes.
- New/updated platform scenario asserting through Envoy: 443 serves TLS with
  the self-signed certificate (`curl -k https://drycc.$PLATFORM_DOMAIN/v2/`),
  port 80 answers `301` to https for component hosts, and
  `https://drycc-passport.$PLATFORM_DOMAIN/oauth/.well-known/openid-configuration`
  returns the https issuer via `curl -k`.
- The existing `enable_tls`/`use_test_issuer` scenario remains as the
  `acme`-mode scenario.

- [ ] Step 1: failing static tests (`bash _tests/test_e2e_lib.sh`) for the
      new wiring expectations (including the renamed key).
- [ ] Step 2: verify RED.
- [ ] Step 3: implement values/install/e2e changes.
- [ ] Step 4: verify GREEN: `bash _tests/test_e2e_lib.sh`, `bash -n install.sh
      install-cli.sh uninstall.sh`, then the full platform e2e on kind
      (`make test-e2e`).
- [ ] Step 5: stale-reference sweep — across all six repositories in this
      delivery, `grep -rn "certManagerEnabled\|CERT_MANAGER_ENABLED"` over
      charts, `_tests`, `install.sh`, and `docs` returns zero hits (git
      history keeps the old narrative; normative docs state the current rule
      only).
- [ ] Step 6: commit `feat(install): default platform tls with self-signed
      fallback`.

## Task 6: Documentation (website) — https examples and self-signed notes

**Files (repo `website`):** `content/en/docs/...installing-workflow`,
`configuring-dns`, CLI login examples; mirror in `content/zh-cn`.

- [ ] Replace `http://drycc.<ip>.ip.drycc.dev/...` examples with https; document
      the two issuer modes (`certificateIssuer: acme` public /
      `selfSigned` private), the `CERTIFICATE_ISSUER` installer variable, the
      browser click-through warning, and
      `drycc login ... --ssl-verify=false`.
- [ ] Commit `docs: https endpoints and self-signed mode`.

## Task 7: Live verification on the private cluster

With the user's explicit approval, on `server-7-8` (PLATFORM_DOMAIN
`192.168.254.0.ip.drycc.dev`, `certificateIssuer: selfSigned`):

- [ ] `Certificate/drycc-tls` Ready; `drycc-envoy` exposes 443.
- [ ] `curl -kI https://drycc.../v2/` 200; `curl -I http://drycc.../v2/` 301.
- [ ] Builder pod healthy (health server reaches
      `https://drycc-passport.../oauth/token/` with injected bundle).
- [ ] Grafana OIDC login page loads; passport authorize round trip returns to
      the controller callback without a 400.
- [ ] `drycc login https://drycc.192.168.254.0.ip.drycc.dev --ssl-verify=false`
      completes the browser flow (user accepts the two host warnings) and the
      CLI token works.

## Rollout Order and Migration

1. Task 1 (gateway) first — the chart must support both issuer modes before
   any consumer switches.
2. Tasks 2–4 in the same delivery window (passport, controller, builder,
   grafana); each repository's own CI must pass before the next consumer.
   During the cross-repo window the umbrella still passes the old key;
   component charts' new-key default (`selfSigned`) keeps intermediate
   renders coherent, and the final Task 5 umbrella rename completes the
   switch.
3. Task 5–6 (umbrella, installer, e2e, docs) last; `make test-e2e` green.
4. Existing HTTP clusters: `helm upgrade` (via `install.sh`) switches
   component env, listeners, and passport callback rows in one release; pods
   wait for the `drycc-tls` secret (self-signed issues in seconds — the
   CA mount init container waits bounded). Users must re-login with the CLI
   and update bookmarks. Operators with custom values files must rename
   `global.certManagerEnabled` → `global.certificateIssuer` (`true` → `acme`,
   absent/false → `selfSigned`). Note all of this explicitly in release
   notes.

## Review Focus

- No backendRefs remain on port-80 component routes; challenge routing for
  ACME still works (Gateway-level `http-80` listener untouched).
- CA injection only in selfSigned mode; the bundle is merged (system + leaf),
  never the leaf alone, so public CA trust is not lost.
- No HSTS header anywhere in this change.
- Passport settings (`ALLOWED_REDIRECT_URI_SCHEMES`) unchanged; passport's
  `CERT_MANAGER_ENABLED` env deleted, not renamed.
- App-domain TLS behavior unchanged.
- Umbrella values surface stays curated: the only operator-facing change is
  the renamed enum key; no other new keys.
- Zero stale `certManagerEnabled`/`CERT_MANAGER_ENABLED` references remain
  (Task 5 Step 5).
