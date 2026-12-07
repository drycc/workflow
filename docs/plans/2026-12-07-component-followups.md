# Component Follow-ups from the Platform E2E

**Date:** 2026-12-07
**Source:** Workflow platform E2E (`_tests/platform-e2e.sh`), built while
assembling the full platform on kind. Each item below was reproduced with
evidence; none of them is fixed by the Workflow test suite itself.

This is a handoff list for separate component tasks. The Workflow repository
owns only the integration harness; the fixes belong in the named component
repositories.

## Priority summary

| # | Component | Issue | Severity |
|---|---|---|---|
| 1 | valkey | Multi-replica HAProxy answers `<NOSRV>`; the platform cannot use the Valkey HA path | High |
| 2 | controller | The upgrade Job's Pod template is immutable, so a `helm upgrade` that changes it fails | Medium |
| 3 | storage | The `otelcol` sidecar OOMs at its default 256 MiB limit | Medium |
| 4 | registry | The GC CronJob references a ServiceAccount the chart does not create | Low |

---

## 1. Valkey: multi-replica HAProxy returns `<NOSRV>`

**Symptom.** With `valkey.replicas: 3`, every client that connects through the
chart's proxy (`drycc-valkey:16379`) gets an immediate EOF. The Builder fails
during startup with a Valkey-backed `EOF`; the same failure would hit the
Controller, Passport, and Grafana.

**Evidence** (platform E2E task-2c report):

- Direct server connection `drycc-valkey-0.drycc-valkey:6379`: `AUTH` → `+OK`,
  `PING` → `+PONG`.
- Proxy connection `drycc-valkey:16379`: `EOFError: server closed the connection`.
- HAProxy log: `valkey_write valkey_master/<NOSRV> ... SC ...`.

**Root cause.** `rootfs/scripts/haproxy-config.sh` in the valkey component
emits `default-server weight 0 ...`. A zero weight makes HAProxy treat every
server as unavailable, so the proxy has no server to route to (`<NOSRV>`).

A controlled experiment on a disposable proxy confirmed it: changing only
`weight 0` to `weight 1` and reloading HAProxy turned the same proxied `PING`
from `Server closed the connection` into `PONG`; restoring `weight 0` restored
the failure.

**Suggested fix.** In the valkey component, review the `default-server weight 0`
line in `rootfs/scripts/haproxy-config.sh` and the intent behind it. If the
intent was to start servers in a disabled state until Sentinel elects a master,
the enablement step is missing; otherwise the weight should not be zero.

**Reproduction.** In the Workflow platform E2E, set `valkey.replicas: 3` in
`_tests/values-core.yaml` and run `PROFILE=core E2E_ONLY=install
_tests/platform-e2e.sh`; the Builder never becomes Ready.

**Current workaround.** The E2E profiles use `valkey.replicas: 1`, which works
because the single-replica proxy path is functional. Production multi-replica
deployments remain exposed.

---

## 2. Controller: the upgrade Job is immutable across upgrades

**Symptom.** Re-running `helm upgrade` with a changed Controller upgrade Job
fails because the Job's Pod template is immutable.

**Evidence.** Observed during the platform E2E install/upgrade iteration: the
second upgrade failed on `drycc-controller-job-upgrade` with a Job
`spec.template` immutability error.

**Suggested fix.** The controller chart should give the upgrade/migration Job a
per-release name (or delete and recreate it on change), so a values or image
change does not collide with the existing immutable Job. Check the Passport
chart's equivalent Job as well.

**Note.** This is an upgrade-path issue, independent of the install path.

---

## 3. Storage: the `otelcol` sidecar OOMs at 256 MiB

**Symptom.** The `otelcol` sidecars of the `drycc-storage` Pods are repeatedly
OOM-killed at the default 256 MiB container limit while the full platform runs.

**Analysis.** The collector's own `memory_limiter` is configured for 256 MiB in
`rootfs/etc/otelcol/otelcol.yaml`, and the container limit is also 256 MiB, so
the kernel OOM-killer fires before the collector's limiter can shed load.

**Suggested fix.** In the storage component, either raise the default container
limit above the collector's `memory_limiter` (so the limiter engages first), or
lower the collector's limit. The platform E2E works around it with
`storage.otelcolResources.limits.memory: 512Mi` in its test values only.

---

## 4. Registry: the GC CronJob references a missing ServiceAccount

**Symptom.** The Registry chart's garbage-collection CronJob references the
`drycc-controller` ServiceAccount, which the Registry chart does not create.

**Suggested fix.** Create the intended ServiceAccount in the registry chart, or
point the CronJob at an account that exists. The GC CronJob runs with
`--dry-run` by design, so this is a latent wiring defect rather than a data-loss
risk.

---

## Fixed during this delivery (not open follow-ups)

- **Controller loopback regression.** `b2d1158c` (2026-12-03) added a loopback
  image rejection to `Build.save()`, which broke the Builder's years-old
  on-cluster path (`127.0.0.1:5555/<app>/<app>`). Fixed in controller main
  `9d4a0675` by scoping the rejection to user-supplied images and exempting the
  authenticated Builder hook.
- **Umbrella values drift.** `valkey.password` placeholder with a space, dead
  replica keys, and the acme/drives keys were fixed on Workflow main
  (`d877b182`).
- **install.sh Envoy data plane.** Added the shutdown-manager resource limits
  (app ResourceQuotas require limits) and a fixed `drycc-envoy` Service name
  (GatewayNamespace mode otherwise collides with the Controller's backend
  Service).
- **install.sh imagebuilder registry config key.** `container_registries` is
  silently ignored by the imagebuilder chart, which reads
  `containerRegistries`; corrected in this branch.
