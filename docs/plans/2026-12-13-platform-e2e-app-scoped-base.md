# Platform E2E App-Scoped Base Image Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep each E2E sample app's base image inside the repository scope enforced by its imagebuilder gateway.

**Architecture:** The harness pushes BusyBox to `<app>/<app>:base` through the direct HTTPS Registry forward and renders `FROM 127.0.0.1:5555/<app>/<app>:base` for each app. The dedicated `base` tag shares the app's repository scope without colliding with output tags.

**Tech Stack:** Bash, Podman, curl, Docker Registry v2, workflow-cli, fake-binary shell tests.

**Spec:** `docs/specs/2026-12-06-platform-e2e-design.md`

## Global Constraints

- Change only Workflow E2E code, tests, and documentation; do not modify Registry, Builder, imagebuilder, production charts, or installers.
- Use `127.0.0.1:5001/<app>/<app>:base` for the host-side push and `127.0.0.1:5555/<app>/<app>:base` for the in-Pod build.
- Preserve direct Registry HTTPS with certificate verification disabled only in the E2E clients; never print registry credentials.
- Both `e2eapp` and `e2ebad` receive their own base. The failure scenario must reach its deliberate `RUN exit 1` rather than fail during `FROM`.
- Do not add external-registry dependencies or cross-repository gateway exceptions.

## Review Focus

- App names: `e2eapp` and `e2ebad` must never share a base repository.
- Tag collisions: `base` must remain distinct from `latest`, `cache`, and Git tags.
- Failure semantics: the intentional build failure must execute `RUN exit 1` after a permitted base pull.
- Existing HTTPS auth and tag assertions must remain unchanged.
- Registry credentials must remain absent from logs.

---

### Task 1: Scope each sample app's base image

**Files:**
- Modify: `_tests/e2e_lib.sh` (`push_base_image`, `configure_git_remote`)
- Modify: `_tests/platform-e2e.sh` (`scenario_git_push_build`, `scenario_failure`)
- Modify: `_tests/sample-app/Dockerfile`
- Test: `_tests/test_e2e_lib.sh`
- Modify: `_tests/README.md`, `docs/specs/2026-12-06-platform-e2e-design.md`, `docs/plans/2026-12-06-platform-e2e.md`

**Interfaces:**
- `push_base_image <app>` requires the app name and pushes `127.0.0.1:5001/<app>/<app>:base` without logging credentials.
- `configure_git_remote` continues using `E2E_CLI_APP` and commits a Dockerfile whose first line is `FROM 127.0.0.1:5555/<app>/<app>:base`.

- [x] **Step 1: Write failing assertions.** Require per-app Podman tag/push calls, per-app committed Dockerfiles for `e2eapp` and `e2ebad`, `push_base_image e2eapp` in the success scenario, and `push_base_image e2ebad` plus the correct `FROM` and `RUN exit 1` in the failure scenario.
- [x] **Step 2: Verify RED.** Run `make test-e2e-lib`; expect only the base-image, source-preparation, and build-scenario checks to fail against the old shared `e2e/base:latest` behavior.
- [x] **Step 3: Implement the scoped base.** Add the app argument, render the sample `FROM` after copying it, pass the app in both scenarios, and update the failure Dockerfile and documentation.
- [x] **Step 4: Verify GREEN.** Run `make test-e2e-lib`; expect `114 passed, 0 failed`.
- [x] **Step 5: Run static checks.** Run `bash -n _tests/e2e_lib.sh _tests/platform-e2e.sh _tests/test_e2e_lib.sh` and ShellCheck on the same files; expect exit 0.
- [x] **Step 6: Commit.** Commit all Task 1 files as `fix(e2e): keep base images in app repository scope`.
