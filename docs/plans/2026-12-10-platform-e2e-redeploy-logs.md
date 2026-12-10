# Platform E2E redeploy/logs Scenarios Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the two highest-frequency platform E2E gaps: a second git push with rolling update (`redeploy`), and the log data plane (`logs` in core, `fluentbit-logs` in extended).

**Architecture:** Extend the existing scenario orchestrator `_tests/platform-e2e.sh` with three scenarios and `_tests/e2e_lib.sh` with two helpers. Quickwit assertions port-forward `drycc-quickwit-searcher` directly (the Controller's `/v2/quickwit` proxy requires a Passport-introspected `controller:logs` scope that the seeded local token cannot satisfy; proxy authorization stays in the Controller's component tests).

**Tech Stack:** bash harness, fake-binary unit tests (`_tests/test_e2e_lib.sh`), workflow-cli, Quickwit search HTTP API.

**Spec:** short design approved in conversation 2026-12-10 (redeploy + logs scenarios, direct-searcher option A); extends `docs/specs/2026-12-06-platform-e2e-design.md` §8.4.

## Global Constraints

- All tracked text in English; bounded `wait_for` polls, no fixed sleeps; never print tokens/credentials.
- Scenario order after this change — core: `install seed-cli create-config git-push-build ps-route redeploy logs scale-destroy-rwx` (8); extended adds `full-umbrella fluentbit-logs upgrade tls failure` (13 total).
- `redeploy` must NOT call `configure_git_remote` (it recreates `$E2E_TMP/app`); it edits the repo left by `git-push-build`.
- Assertions stay reuse-safe: match "contains the new sha/marker", never "exactly N releases".
- Quickwit log index prefix is the chart default `logs-`; app index `logs-e2eapp`, platform index `logs-drycc`.
- `redeploy`/`logs` depend on prior scenarios (repo, app, domain exist); this matches existing scenario dependencies and needs no extra guard.

## Review Focus

- Quickwit index absent before first ingest → search returns 404/error; the poll predicate must return 1 and retry, never abort the run (Task 2 unit test).
- `drycc ps logs` may print nothing (busybox httpd logs little); assert exit 0 (websocket connect + auth), not non-empty output (Task 2).
- New marker must be absent from the original page, or the HTTP assertion cannot prove the rollout; use a marker string that is not a substring of the original (Task 1).
- FluentBit flush/commit lag in extended → bounded 600 s poll, not a single shot (Task 3).
- `start_port_forward` readiness probes `GET /` without `-f`; Quickwit may answer 404 at `/` and that still proves the forward (Task 2 note, no code change).

---

### Task 1: `redeploy` scenario (core)

**Files:**
- Modify: `_tests/platform-e2e.sh` (CORE_SCENARIOS line 68; new `scenario_redeploy` after `scenario_ps_route`)
- Test: `_tests/test_e2e_lib.sh` (`orchestrator_list_core` ~line 1652; new fake-driven scenario test next to `scenario_install_mounts_rwx_only_after_platform_ready`)

**Interfaces:**
- Consumes: `cli_env`, `start_tcp_port_forward`, `stop_port_forward`, `wait_build_and_release <app> <shortsha>`, `port_forward_envoy <app> 18080`, `app_http_marker_responding <hostname> <marker>`, `wait_for`, `fail`, `log`; `$E2E_TMP/app` repo with registered SSH key `$E2E_TMP/id_ed25519`; `$PLATFORM_DOMAIN`.
- Produces: scenario name `redeploy` in CORE_SCENARIOS between `ps-route` and `logs`.

- [ ] **Step 1: failing test** — update `orchestrator_list_core` expected list to include `redeploy` after `ps-route` (and `logs` before `scale-destroy-rwx`, added by Task 2; if doing tasks strictly in order, add `redeploy` only here and let Task 2 extend it). Add `scenario_redeploy_drives_second_push` fake test: source the orchestrator minus its last line (`sed '$d'`), stub every helper (`wait_for() { shift; "$@"; }`, `git` fake that logs args and prints a fixed sha for `rev-parse`, `cli.sh` replaced by a recording fake), run `E2E_CLI_APP=e2eapp scenario_redeploy`, and assert: the sample file rewrite happened, `git push drycc HEAD:master` ran, `wait_build_and_release` received the new sha, `port_forward_envoy` ran, and the recorded marker is the new one. Assert `configure_git_remote` was never called.
- [ ] **Step 2:** run `bash _tests/test_e2e_lib.sh`; expect the updated list test and the new scenario test to FAIL (scenario function missing).
- [ ] **Step 3: implement** — add `redeploy` to CORE_SCENARIOS and `scenario_redeploy()`:
  1. `cli_env`; set `app=$E2E_CLI_APP`, `domain=$app.$PLATFORM_DOMAIN`, new marker `drycc platform e2e $app redeployed`.
  2. Rewrite the `<body>...</body>` line of `$E2E_TMP/app/index.html` to `<body>$marker</body>` (sed), `git add`/`git commit`, resolve `new_sha=$(git rev-parse --short=8 HEAD)`; fail if `new_sha` equals the pre-edit sha.
  3. `start_tcp_port_forward "$PLATFORM_NAMESPACE" service/drycc-builder 32222 2222`; `GIT_SSH_COMMAND="ssh -i $E2E_TMP/id_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" timeout 900 git -C "$E2E_TMP/app" push drycc HEAD:master` with the log captured to `$E2E_TMP/redeploy-git-push.log`; `stop_port_forward`; on failure dump the log and `dump_imagebuild_pod_logs`.
  4. `wait_build_and_release "$app" "$new_sha"`.
  5. `port_forward_envoy "$app" 18080`; `wait_for 300 app_http_marker_responding "$domain" "$marker"`; record the response to `$E2E_TMP/redeploy-http.html`; `stop_port_forward`.
- [ ] **Step 4:** `bash _tests/test_e2e_lib.sh` → PASS; `bash -n _tests/platform-e2e.sh`.
- [ ] **Step 5: Commit** `test: add platform e2e redeploy scenario` (orchestrator + tests).

### Task 2: `logs` scenario (core) + Quickwit helper

**Files:**
- Modify: `_tests/e2e_lib.sh` (new helpers near the build/release helpers, after `wait_build_and_release`)
- Modify: `_tests/platform-e2e.sh` (CORE_SCENARIOS; `scenario_logs` after `scenario_redeploy`)
- Test: `_tests/test_e2e_lib.sh`

**Interfaces:**
- Produces:
  - `quickwit_index_has_hits <index>` — silent predicate: `curl -fsS --max-time 10 --get --data-urlencode 'query=*' --data-urlencode 'max_hits=1' http://127.0.0.1:17280/api/v1/<index>/search`, pipe to `python3` returning 0 only when the JSON `num_hits` > 0; any curl/parse/404 failure returns 1.
  - `app_ready_web_pod_name <app>` — prints the name of one Ready `app=<app>,type=web` Pod (kubectl json + python3), non-zero when none.
  - scenario `logs` in CORE_SCENARIOS between `redeploy` and `scale-destroy-rwx`.
- Consumes: `start_port_forward <ns> service/drycc-quickwit-searcher 17280 7280`, `stop_port_forward`, `wait_for`, `$E2E_CLI_APP`, cli wrapper `_tests/cli.sh`.

- [ ] **Step 1: failing tests** — fake `curl` emitting controlled JSON/exit codes: accept `{"num_hits": 2, "hits": [...]}`, reject `num_hits: 0`, reject curl exit 22 (404), reject invalid JSON. Fake `kubectl` returning a pods JSON fixture: `app_ready_web_pod_name` prints the Ready pod, skips unready/deleting pods, fails on empty list. Update `orchestrator_list_core` to the full 8-scenario list. Add `scenario_logs_queries_searcher` fake test asserting the CLI got `ps logs <pod> --lines 50 -a e2eapp` and the predicate was called with `logs-e2eapp`.
- [ ] **Step 2:** run `bash _tests/test_e2e_lib.sh`; new/updated tests FAIL.
- [ ] **Step 3: implement** — the two helpers in `e2e_lib.sh`; `scenario_logs()`:
  1. `cli_env`; `pod=$(app_ready_web_pod_name "$E2E_CLI_APP")` or fail.
  2. `"$cli" ps logs "$pod" --lines 50 -a "$E2E_CLI_APP"` with output saved to `$E2E_TMP/logs-ps-logs.txt`; assert exit 0 only (output may be empty).
  3. `start_port_forward "$PLATFORM_NAMESPACE" service/drycc-quickwit-searcher 17280 7280`; `wait_for 300 quickwit_index_has_hits "logs-$E2E_CLI_APP"` or fail; save one search response body to `$E2E_TMP/logs-quickwit-search.json`; `stop_port_forward`.
- [ ] **Step 4:** `bash _tests/test_e2e_lib.sh` → PASS; `bash -n _tests/e2e_lib.sh _tests/platform-e2e.sh`.
- [ ] **Step 5: Commit** `test: add platform e2e core logs scenario with direct Quickwit search assertions`.

### Task 3: `fluentbit-logs` scenario (extended)

**Files:**
- Modify: `_tests/platform-e2e.sh` (EXTENDED_SCENARIOS line 69 → `full-umbrella fluentbit-logs upgrade tls failure`; new `scenario_fluentbit_logs` after `scenario_full_umbrella`)
- Test: `_tests/test_e2e_lib.sh` (`orchestrator_list_extended`; fake scenario test)

**Interfaces:**
- Consumes: `quickwit_index_has_hits` (Task 2), `start_port_forward`/`stop_port_forward`, `wait_for`.
- Produces: scenario `fluentbit-logs` between `full-umbrella` and `upgrade`.

- [ ] **Step 1: failing test** — `orchestrator_list_extended` expects the 13-scenario list; `scenario_fluentbit_logs_queries_platform_index` fake test asserts the predicate is polled with `logs-drycc` and the forward targets `service/drycc-quickwit-searcher`.
- [ ] **Step 2:** run tests → FAIL.
- [ ] **Step 3: implement** — `scenario_fluentbit_logs()`: forward the searcher on 17280; `wait_for 600 quickwit_index_has_hits logs-drycc` or fail (FluentBit flush + Quickwit commit lag); save the search response to `$E2E_TMP/fluentbit-logs-search.json`; `stop_port_forward`. Comment in the function: the Controller proxy's `controller:logs` scope needs a real Passport token, so the data plane is asserted at the searcher; the platform index is used because busybox httpd access logs are not guaranteed.
- [ ] **Step 4:** tests PASS; `bash -n` clean.
- [ ] **Step 5: Commit** `test: add platform e2e extended fluentbit-logs scenario`.

### Task 4: Documentation sync

**Files:**
- Modify: `_tests/README.md` (Profiles bullet for core journey; extended numbered list gains `fluentbit-logs` between `full-umbrella` and `upgrade`; scenario counts)
- Modify: `docs/specs/2026-12-06-platform-e2e-design.md` (§3 Goals core/extended bullets; §8.4 matrix gains scenarios 7 `redeploy` and 8 `logs` in core — renumber extended entries 9–13, with `fluentbit-logs` after `full-umbrella`; note the direct-searcher rationale in one sentence, stated as the current rule)

- [ ] **Step 1:** apply edits; keep normative current-rule wording (no "newly added" history); update the scenario-count mentions (core 8, extended 13) wherever they appear.
- [ ] **Step 2:** verify with grep that no stale "six scenarios"/"ten scenarios" wording remains in these two files; `make test-e2e-lib` still PASS.
- [ ] **Step 3: Commit** `docs: cover redeploy and log data plane scenarios in platform e2e docs`.

### Task 5: Live verification on kind

- [ ] **Step 1:** `make test-e2e-lib` and `_tests/platform-e2e.sh --list` for both profiles (fast pre-check).
- [ ] **Step 2:** run `make test-e2e` (core, ~15–20 min) with `E2E_KEEP=1` on failure for diagnostics; all 8 scenarios must PASS, including `redeploy` HTTP new-marker proof and `logs` Quickwit hit.
- [ ] **Step 3:** run `make test-e2e-extended` (all 13 scenarios); `fluentbit-logs` must PASS. If the host cannot run extended, say so explicitly and mark it unverified — do not claim it passes.
- [ ] **Step 4:** append the run evidence (date, profile, scenario count, result) to the design doc's Verification evidence section; commit `docs: record redeploy/logs e2e verification evidence`.
