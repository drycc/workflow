# Passport Chart, Build, and CI Remediation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make Passport provisioning safe and repeatable, preserve secrets across supported upgrades, execute migrations reliably under `--wait`, and make build/CI inputs reproducible and tested.

**Architecture:** Use ordinary Helm release resources, dedicated admin credentials, a revision-named migration Job, and lockfile-driven frontend builds. Avoid post-hook/readiness cycles and avoid storing application credentials in ConfigMaps or unrelated containers.

**Tech Stack:** Helm 3, Kubernetes Jobs/Secrets/ConfigMaps, Docker/Podman, npm ci, Make, Woodpecker, Bash.

**Spec:** `workflow/docs/specs/2026-12-02-passport-security-remediation-design.md`

**Repository:** `../passport`; file paths below are relative to that repository.

## Global Constraints

- Default `adminPassword` is empty and default installation creates no administrator; existing admin accounts are not automatically deleted or rotated.
- Chart-generated Django/OIDC credentials persist through direct Helm lookup; deployment tooling remains responsible for externally managed credentials.
- Admin credentials never enter `passport-creds`, ConfigMaps, API/Celery environments, or API/Celery-mounted volumes.
- Migration Jobs are normal resources, not pre/post hooks; unchanged renders are idempotent and changed application content produces a new Job.
- Use `npm ci && npm run build`; no global Yarn installation.
- Pull-request tests receive no registry publishing or Codecov secrets.
- Do not run install/upgrade against a real cluster without separate explicit authorization.
- Preserve unrelated changes in all checkouts.

## Review Focus

1. Default install, explicit admin creation, and upgrades of existing default installations must have distinct, documented outcomes — Task 1 render tests and rollout documentation.
2. Direct Helm upgrades must reuse existing Django/OIDC values; no new external-secret or GitOps abstraction is added — Task 1 render/lookup tests.
3. ConfigMap readers and connection-wait init containers must not receive client/admin/LDAP/mail credentials — Task 2 assertions.
4. Repeated, changed-content, failed, and `--wait` migration runs must neither silently skip nor deadlock on immutable Jobs — Task 3 tests.
5. Clean builds and PR jobs must work without relying on stale `node_modules` or unnecessary publishing/Codecov secrets — Task 4 CI/build tests.

---

### Task 1: Safe admin provisioning and persistent application secrets

**Files:**
- Modify: `charts/passport/values.yaml`
- Modify: `charts/passport/templates/_helpers.tpl`
- Modify: `charts/passport/templates/passport-secret-creds.yaml`
- Create: `charts/passport/templates/passport-admin-secret.yaml`
- Modify: `charts/passport/templates/passport-job-upgrade.yaml`
- Modify: `charts/passport/templates/api/passport-api-deployment.yaml`
- Modify: `charts/passport/templates/celery/passport-celery-deployment.yaml`
- Create: `charts/render-check.sh`

**Interfaces:**
- `adminPassword: ""` by default; `adminUsername`/`adminEmail` retain their current non-secret defaults.
- Existing `passport-creds` remains the application credential Secret; direct Helm lookup preserves its generated values.
- Only an explicitly configured admin password creates `passport-admin-creds` and `ADMIN_PASSWORD`; only the migration/provisioning Job receives ADMIN variables.

- [ ] **Step 1: Add failing render assertions**

Assert default output has no admin Secret/env and no `admin/admin`; explicit admin output references only `passport-admin-creds` from the Job; API/Celery have no ADMIN variables and no admin Secret volume. Assert `DRYCC_SECRET_KEY` uses `passport-creds` and OIDC uses the same lookup persistence pattern as adjacent generated values.

- [ ] **Step 2: Run the render script and verify failure**

Run `bash charts/render-check.sh`; expect current fixed admin, missing Django env, and non-persistent OIDC assertions to fail.

- [ ] **Step 3: Implement Secret templates and environment isolation**

Remove ADMIN variables from the shared helper. Store an explicitly supplied password only in the dedicated admin Secret. Wire `DRYCC_SECRET_KEY` to `passport-creds`. Change OIDC to `common.secrets.lookup` with `genPrivateKey "rsa"` as first-install default.

- [ ] **Step 4: Verify all value combinations**

Run the render script for default, explicit admin, custom environment, and Manager-style initApplications inputs; expect PASS and no literal admin credential fixture in Pod specs.

- [ ] **Step 5: Commit**

```bash
git add charts/passport charts/render-check.sh
git commit -m "fix(chart): isolate admin credentials and persist application secrets"
```

### Task 2: Remove ConfigMap credentials and minimize init-container access

**Files:**
- Modify: `charts/passport/templates/passport-configmap.yaml`
- Modify: `charts/passport/templates/_helpers.tpl`
- Modify: `charts/passport/templates/api/passport-api-deployment.yaml`
- Modify: `charts/passport/templates/celery/passport-celery-deployment.yaml`
- Modify: `charts/passport/templates/passport-job-upgrade.yaml`
- Modify: `charts/passport/values.yaml`
- Extend: `charts/render-check.sh`

**Interfaces:**
- `init-applications.json` contains each application after `omit $item "key" "secret"`; other fields remain unchanged.
- `passport.connectionEnvs` exposes only database/replica/Valkey values needed by the netcat init action; full `passport.envs` includes it plus application configuration.
- Existing image selection and deployment-tool credential handling remain unchanged.

- [ ] **Step 1: Add failing secret-isolation assertions**

Use non-empty `initApplications[0].key/secret` and admin fixtures. Assert the ConfigMap contains no client key/secret and the mounted-file command still receives non-sensitive application configuration. Assert initContainers receive only connection variables.

- [ ] **Step 2: Run render checks and verify current leakage**

Run `bash charts/render-check.sh`; expect ConfigMap and full-init-env assertions to fail.

- [ ] **Step 3: Implement redaction, scoped helpers, and image pinning**

Build a public application list with Helm `list`/`append`/`omit`. Split the environment helpers without duplicating values. Do not add new image or secret-configuration abstractions.

- [ ] **Step 4: Verify credentials and mounted-file behavior**

Run render checks and the backend `create_oauth2_application` tests; expect PASS, including generated/mounted credential idempotency.

- [ ] **Step 5: Commit**

```bash
git add charts/passport charts/render-check.sh
git commit -m "fix(chart): remove credential exposure from config and init containers"
```

### Task 3: Reliable revision-named migration Jobs

**Files:**
- Modify: `charts/passport/templates/passport-job-upgrade.yaml`
- Extend: `charts/render-check.sh`

**Interfaces:**
- Job name is `drycc-passport-job-upgrade-{{ .Release.Revision }}`.
- Job has no Helm hook annotations and sets `ttlSecondsAfterFinished: 3600`; existing readiness remains migration-gated.

- [ ] **Step 1: Add failing Job lifecycle render tests**

Assert no fixed Job name or hook annotations, TTL is present, identical revision renders produce the same name, and different `Release.Revision` values produce a new name. Assert the Job still runs migration, optional admin creation, and OAuth initialization in order.

- [ ] **Step 2: Run the Job assertions and verify current failure**

Run `bash charts/render-check.sh`; expect fixed-name/no-TTL assertions to fail.

- [ ] **Step 3: Implement deterministic identity and cleanup**

Use Helm's release revision in the template, keep normal resource management, and remove any hook approach. Do not use current time, random values, or a content-hash helper in the Job name.

- [ ] **Step 4: Verify install/upgrade behavior**

Run render checks. If an ephemeral local Kubernetes environment is available, perform fresh install and a new-revision upgrade using the same `--wait` behavior as Workflow and verify Job completion/readiness; otherwise mark live upgrade verification as not run and do not claim it passed.

- [ ] **Step 5: Commit**

```bash
git add charts/passport/templates/passport-job-upgrade.yaml charts/render-check.sh
git commit -m "fix(chart): rerun migrations with release-specific jobs"
```

### Task 4: Reproducible frontend build and safe CI entry points

**Files:**
- Modify: `rootfs/Dockerfile`
- Modify: `rootfs/Dockerfile.test`
- Modify: `Makefile`
- Modify: `.woodpecker/test-linux.yml`
- Modify: `.woodpecker/chart.yaml`
- Create: `.woodpecker/test-pull-request.yml`

**Interfaces:**
- Docker stages run `npm ci` then `npm run build` with the checked-in lockfile.
- `DEPLOYMENT ?= drycc-$(COMPONENT)-api`; `make deploy` patches that Deployment.
- Coverage uploads propagate only explicit CI/Woodpecker variables; no remote shell script is evaluated.
- PR workflow runs tests/render checks with public defaults and no publishing/Codecov secrets.
- Existing manifest image selection is unchanged.

- [ ] **Step 1: Add failing static/build checks**

Extend the render/build test script to reject `yarn install`, `curl ... | bash`, and the old Deployment name. Add a PR pipeline schema/event check proving push/tag publish steps remain separate.

- [ ] **Step 2: Run static checks and verify current failures**

Run the checks; expect each legacy pattern assertion to fail.

- [ ] **Step 3: Implement build and CI corrections**

Replace Yarn with npm in both Dockerfiles. Replace Codecov `curl | bash` with explicit environment names collected locally. Add the PR-only test workflow using public `CODENAME`/`DEV_REGISTRY` values and no upload/publish. Run `bash charts/render-check.sh` before chart packaging. Leave manifest image policy unchanged.

- [ ] **Step 4: Verify clean build and Makefile behavior**

Run clean `npm ci`, tests, and production build in Web; run `make -n deploy` with test variables and assert it targets `drycc-passport-api`; run ShellCheck on changed shell scripts and parse all Woodpecker YAML. Run container builds when Podman/registry access is available and report any environment limitation.

- [ ] **Step 5: Commit**

```bash
git add rootfs/Dockerfile rootfs/Dockerfile.test Makefile .woodpecker charts/render-check.sh
git commit -m "ci: make Passport builds and release checks reproducible"
```

### Task 5: Operator documentation and final Chart gate

**Files:**
- Modify: `README.md`
- Modify: `CONTRIBUTING.md`
- Modify: `charts/passport/values.yaml` comments
- Extend: `charts/render-check.sh`

- [ ] **Step 1: Document the exact compatibility and maintenance contract**

Cover explicit admin creation, existing default-admin rotation, fixed public URL, platform Host syntax, custom OAuth scopes, CORS/LDAP/private-webhook settings, existing-token revocation for suspected compromise, consumer restarts after scope changes, and the approved night Celery cutover.

- [ ] **Step 2: Verify every documented value has a render/test assertion**

Run `bash charts/render-check.sh`; expect PASS. Check no example uses `admin/admin`, `*.${PLATFORM_DOMAIN}` as Django syntax, real credentials, or a real cluster command as a test.

- [ ] **Step 3: Run final static/container checks**

Run Helm lint/render, shell syntax checks, Dockerfile builds where available, `git diff --check`, and inspect the final diff for accidental secret fixtures or unrelated changes.

- [ ] **Step 4: Commit**

```bash
git add README.md CONTRIBUTING.md charts
git commit -m "docs(chart): document Passport security upgrade procedures"
```
