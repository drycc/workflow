# Drycc Registry Mirrors Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Use Drycc-operated mirrors for installation and build acceleration, add GHCR coverage, and replace the JuiceFS bucket client with rclone.

**Architecture:** One Drycc pull-through host, `m.drycc.dev`, serves every upstream before its registry as `https://m.drycc.dev/v2/<registry>/...`. `registry.drycc.dev` remains the component publication registry, while the `docker.io` path handles build-time acceleration and the GHCR path serves rclone.

**Tech Stack:** Bash installer and shell tests, Helm OCI charts, containerd mirrors, rclone S3 environment configuration.

**Spec:** `docs/specs/2026-12-17-drycc-registry-mirror-design.md`

## Global Constraints

- Keep official upstream registries as final fallbacks; remove DaoCloud and 163 mirrors.
- Do not change component publication away from `registry.drycc.dev`.
- Pin rclone to `ghcr.io/rclone/rclone:1.76.1` and keep bucket creation idempotent.
- Tests must be hermetic; no full installer run, k3s restart, or registry-mirror redeployment.
- Baseline before changes: Workflow shell suite **121 passed, 0 failed**.

## Review Focus

- Every registry must prefer its Drycc mirror and retain its upstream fallback; pin this in Task 1.
- `ghcr.io` must exist in the generated configuration and no DaoCloud/163 endpoint may remain; pin this in Task 1.
- CN and non-CN Envoy chart selection must remain distinct; pin this in Task 1.
- Build acceleration must use `m.drycc.dev/docker.io` without changing component publication; pin this in Task 1.
- The bucket Job must use rclone with S3 environment configuration and no MinIO client image, hostPath, or `MC_HOST_*`; pin this in Task 1.

---

### Task 1: Implement Registry and Rclone Wiring

**Files:**
- Modify: `install.sh` (`configure_registry`, `install_gateway`, `install_juicefs`, `install_drycc`)
- Modify: `_tests/test_e2e_lib.sh`
- Create: `docs/specs/2026-12-17-drycc-registry-mirror-design.md`
- Create: `docs/plans/2026-12-17-drycc-registry-mirrors.md`
- Modify: `docs/specs/2026-12-01-envoy-gateway-migration-design.md`
- Modify: `docs/plans/2026-12-01-envoy-gateway-migration.md`

**Interfaces:**
- Consumes: the existing `m.drycc.dev` path-style mirror and `storage-creds` in namespace `drycc`.
- Produces: Drycc-first mirror YAML, CN Envoy OCI chart URL, imagebuilder mirror TOML, and an rclone bucket Job manifest.

- [ ] **Step 1: Write failing tests**

Add these tests to `_tests/test_e2e_lib.sh`:
- `production_registry_mirrors_prefer_drycc_and_cover_ghcr`: execute `configure_registry` into a temporary file; assert all five path-style mirrors with rewrite rules, no old mirror hosts, and no DaoCloud/163 endpoint.
- `production_gateway_uses_drycc_chart_mirror`: inspect `install_gateway`; assert CN uses `oci://m.drycc.dev/docker.io/envoyproxy`, non-CN uses `oci://docker.io/envoyproxy`, and no DaoCloud URL remains.
- `production_imagebuilder_uses_drycc_build_mirror`: inspect the generated mirror values; assert `location = "m.drycc.dev/docker.io"`, `registry-1.docker.io` remains the origin, and `hub-mirror.c.163.com` is absent.
- `production_bucket_job_uses_rclone`: inspect the Job manifest; assert image `ghcr.io/rclone/rclone:1.76.1`, `rclone mkdir rustfs:`, the S3 environment keys, and no `minio/mc`, `MC_HOST_`, `hostPath`, or runtime-download command.

- [ ] **Step 2: Run tests to verify they fail**

Run: `bash _tests/test_e2e_lib.sh`.
Expected: the new checks fail while the 121 baseline checks retain their existing results.

- [ ] **Step 3: Implement minimal changes**

Update only the scoped installer blocks:
- The path-style `m.drycc.dev` endpoint plus registry-path rewrites for Docker, Quay, GCR, `registry.k8s.io`, and GHCR.
- CN Envoy chart URL `oci://m.drycc.dev/docker.io/envoyproxy`.
- Imagebuilder mirror location `m.drycc.dev/docker.io`.
- Rclone image and `rclone mkdir` with the S3 environment already validated against RustFS.

- [ ] **Step 4: Run the complete unit suite**

Run: `bash _tests/test_e2e_lib.sh`.
Run: `bash -n install.sh install-cli.sh uninstall.sh _tests/test_e2e_lib.sh`.
Expected: **125 passed, 0 failed** and syntax exit 0.

- [ ] **Step 5: Update docs and commit**

Replace stale DaoCloud references in the two Envoy documents with the Drycc mirror rule. Mark Workflow and imagebuilder rows in the new design registry as `implemented`, then commit:

```bash
git add install.sh _tests/test_e2e_lib.sh \
  docs/specs/2026-12-17-drycc-registry-mirror-design.md \
  docs/plans/2026-12-17-drycc-registry-mirrors.md \
  docs/specs/2026-12-01-envoy-gateway-migration-design.md \
  docs/plans/2026-12-01-envoy-gateway-migration.md
git commit -m "fix(install): use drycc mirrors and rclone"
```

### Task 2: Verify Live Evidence and Push

**Files:**
- No new files; inspect only the Task 1 commit.

**Interfaces:**
- Consumes: reviewed Task 1 commit and existing Drycc mirror services.
- Produces: one fast-forward commit on `origin/main`.

- [ ] **Step 1: Inspect the change**

Run `git diff --check origin/main...HEAD`, `git status --short`, and `git log -1 --oneline`. Confirm no generated files or unrelated edits are included.

- [ ] **Step 2: Recheck live mirror behavior**

Confirm both Envoy charts render through `m.drycc.dev/docker.io` and rclone pulls plus repeated `rclone mkdir rustfs:juicefs` succeed through `m.drycc.dev`. Do not rerun the full installer or restart k3s.

- [ ] **Step 3: Request whole-branch review and verify upstream**

Obtain an independent read-only review. Address Critical/Important findings with RED→GREEN tests, then fetch and ensure `origin/main` is an ancestor of `HEAD`.

- [ ] **Step 4: Push and verify**

Run `git push origin HEAD:main` using HTTPS if SSH is unavailable. Fetch or `git ls-remote` again and confirm remote `main` exactly equals the reviewed local commit. Report test evidence and that no full installer or k3s restart was performed.
