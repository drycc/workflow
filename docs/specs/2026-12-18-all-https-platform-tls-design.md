# All-HTTPS Platform TLS with Self-Signed Fallback Design

**Date:** 2026-12-18
**Status:** Implemented

## 1. Decision

Every platform component endpoint serves HTTPS. `global.certManagerEnabled`
(boolean, "TLS on/off") is replaced by `global.certificateIssuer`, an enum
that selects how the platform certificate is issued:

- `acme` — publicly trusted certificate from the configured ACME server; the
  platform domain must be reachable for HTTP-01 validation.
- `selfSigned` — cert-manager issues a self-signed certificate; used by
  clusters whose domain cannot complete a public ACME challenge, such as
  private IP names under `ip.drycc.dev`.
- `external` — the operator supplies a certificate from a traditional CA
  (for example GeoTrust or DigiCert) as Secret `drycc-tls`; the chart
  renders no Issuer or Certificate. `tls.crt` must contain the leaf
  certificate and its intermediates.

The default is `selfSigned`. cert-manager is a core dependency in every
profile; self-signed issuance uses cert-manager's `selfSigned` issuer.
Change `certificateIssuer` only; the TLS data plane itself has no off switch.

## 2. Data plane

- **Port 443 is the only component data plane.** Platform HTTPRoutes attach
  their backendRefs to the `https-443-<app>` listener. The Gateway-level
  `https-443` listener and the ListenerSet listener both carry the
  `drycc-tls` certificateRef (in `external` mode the Secret is
  operator-provided; the reference is unchanged).
- **Port 80 exists for two jobs:** ACME HTTP-01 challenges (the
  `gatewayHTTPRoute` solver on the Gateway-level `http-80` listener) and a
  `RequestRedirect {scheme: https, port: 443, statusCode: 301}` route per
  component host on the ListenerSet `http-80-<app>` listener. Port 80 carries
  no backendRefs for component hosts.
- **No HSTS.** A self-signed certificate with HSTS cannot be bypassed in
  browsers; users would be locked out. HSTS is out of scope for all issuer
  modes.
- **Application-domain TLS follows `global.certificateIssuer`.** In `acme`
  mode the Controller creates the per-app ACME Issuer and automatic
  Certificate. In `selfSigned` mode it creates a per-app `selfSigned` Issuer
  and automatic Certificate. In `external` mode it creates neither; each
  domain references the Secret uploaded and attached through the existing
  certificate API and CLI. App HTTPS enforcement and the `auto-issuer` CLI
  commands are unchanged.

## 3. In-cluster trust

Components that call Passport's external hostname (Controller API, Celery, and
the usage-upload CronJob; Builder and its token-refresher CronJob; Grafana and
its OAuth2 proxy and token-refresher CronJob) must trust the platform
certificate whenever the issuer is not `acme` (the bundle also contains the
system roots, so a publicly trusted operator certificate is harmless). Each chart mounts the `drycc-tls` Secret and an empty
directory; an init container concatenates the image's public CA store with
`tls.crt` into one bundle, which the process loads through
`REQUESTS_CA_BUNDLE` (Controller, Python) or `SSL_CERT_FILE` (Builder and
Grafana, Go; the Grafana OAuth2 proxy's httpx also honors `SSL_CERT_FILE`).

The bundle is merged on purpose: both variables select the trust file rather
than appending to the default store, so pointing them at the leaf alone would
drop public CA trust for other HTTPS calls. ACME mode injects nothing because
the certificate is publicly trusted.

Users on private clusters accept the browser certificate warning; the CLI
logs in with `drycc login https://drycc.<domain> --insecure`. Public
ACME clusters need neither.

## 4. Naming

- Platform certificate Secret and Certificate name: `drycc-tls`
  (the name describes the platform certificate, not the issuance method).
- Helm value: `global.certificateIssuer` (was `global.certManagerEnabled`).
  Every component chart, the umbrella `charts/workflow/values.yaml`, and the
  installer carry the new key in the same delivery.
- Installer variable: `CERTIFICATE_ISSUER` (was `CERT_MANAGER_ENABLED`),
  default `selfSigned`.
- Passport's container env `CERT_MANAGER_ENABLED` is deleted: internal OAuth
  applications always register `https://` callbacks.
- The injected `REQUESTS_CA_BUNDLE` and `SSL_CERT_FILE` are standard runtime
  names and are not renamed.
- Existing values files must rename the key: `true` → `acme`; absent/false →
  `selfSigned`. Helm ignores unknown keys, so release notes must call this
  out.

## 5. Subsystem Design Registry

| Subsystem | Authoritative design | Implementation status | Notes |
| --- | --- | --- | --- |
| Gateway chart (issuer, listeners, redirect) | §2 of this document; `gateway/charts/gateway` | `implemented` | `certificateIssuer` enum (`acme`, `selfSigned`, `external`) with render failure on unknown values; HTTPS listeners render unconditionally; the `Certificate`/Issuer render only for the cert-manager modes; service routes on `https-443-<app>`, redirect routes on `http-80-<app>`. Render gate covers all three modes; component E2E on kind covers self-signed, ACME test-issuer, and operator-provided certificate scenarios. |
| Passport OAuth callbacks | §4; `passport` repository | `implemented` | `create_oauth2_application` always registers `https://` callbacks; the `CERT_MANAGER_ENABLED` env is removed from the chart. Full backend suite passed (201 tests). |
| Controller chart (Passport URL, CA injection) | §3; `controller` repository | `implemented` | `DRYCC_PASSPORT_URL` is always https; API, Celery, and the usage-upload CronJob carry the merged CA bundle only in self-signed mode; the Kubernetes client ignores the injected CA environment so the service-account CA still verifies the API server (`_create_k8s_session` sets `trust_env = False`, regression test added). Chart render gate and the platform E2E user journey passed. |
| Builder chart (Passport URL, CA injection) | §3; `builder` repository | `implemented` | `DRYCC_PASSPORT_URL` is always https; the builder and its token-refresher CronJob load the merged bundle via `SSL_CERT_FILE`. Chart render gate and platform E2E (builder Ready) passed. |
| Grafana chart (Passport URL, root URL, CA injection) | §3; `grafana` repository | `implemented` | Passport and root URLs are always https; Grafana, the OAuth2 proxy, and the token-refresher CronJob load the merged bundle. Chart render gate passed. |
| Workflow umbrella and installer | §4; `charts/workflow/values.yaml`, `install.sh` | `implemented` | `certificateIssuer: selfSigned` in the umbrella and `CERTIFICATE_ISSUER` in the installer; the installer validates the enum, requires the pre-created Secret in `external` mode, and prints the self-signed CLI or external renewal hints. Static E2E unit tests and the platform E2E user journey passed; the private cluster upgraded through the published umbrella. |
| Platform E2E harness | `workflow/_tests` | `implemented` | The CoreDNS rewrite targets the `drycc-envoy` data-plane Service so the internal Passport URL reaches the TLS listener; the CLI journey runs against the same data plane (`https://drycc.<platformDomain>` through a port-forward, the hostname mapped in the hosts file, and Secret `drycc-tls` as `DRYCC_CA_CERT`); the install scenario asserts Certificate/Secret/listener readiness, HTTPS answers, the 301 redirect, and an https OIDC issuer. Static tests and the CI platform E2E user journey passed. |
| Website documentation | `website` repository | `implemented` | Installation, DNS, and CLI examples use https platform endpoints; the quickstart documents `CERTIFICATE_ISSUER` and the self-signed `--insecure` login. The Hugo container build was not run; changes are Markdown text only. |
| External certificate mode | §1/§2; `gateway/charts/gateway`, `install.sh` | `implemented` | `certificateIssuer: external` renders no Issuer/Certificate and requires Secret `drycc-tls` (leaf plus intermediates); the installer validates the Secret before install. The gateway component E2E covers the mode; no live cluster used it in this delivery. |
| Application-domain TLS | §2; Controller app TLS model and chart | `implemented` | The Controller chart passes `global.certificateIssuer` to per-app reconciliation; `acme` uses the existing ACME Issuer, `selfSigned` uses a per-app self-signed Issuer, and `external` skips automatic Issuer/Certificate creation in favor of attached domain Secrets. The full Controller unit suite, chart render gate, and self-signed and external kind scenarios passed. |

## 6. Verification

Component verification: gateway render gate (self-signed, ACME, external) and
the extended kind E2E (self-signed, ACME test issuer, external certificate);
passport backend suite; controller, builder, and grafana chart render gates;
controller unit suite (957 tests) including the Kubernetes CA trust regression
test, plus the per-app self-signed and external issuer kind scenarios;
workflow static E2E unit tests and `bash -n` over the installer and harness
scripts; website CI.

Integration verification: the CI platform E2E (`make test-e2e`, workflow
pipeline 938) passed the complete user journey on kind with the published
component charts, including the TLS assertions (Certificate/Secret Ready,
HTTPS answers, 301 redirect, https OIDC issuer) and a real git push build over
the new data plane. The private cluster was upgraded through the published
umbrella chart: Certificate/Issuer/Secret Ready, `drycc-envoy` exposes
2222/80/443, HTTPS answers, plaintext redirects, OIDC publishes an https
issuer, and Controller/Builder/Passport/Grafana are Ready.

The local workstation could not complete the imagebuilder build (rootless
podman `newuidmap` limitation); that journey is covered by the CI e2e agent.
Full controller unit tests were not completed locally (the run exceeded the
900-second local budget; the scheduler suite and app suite passed, and CI
`test-linux` is green).