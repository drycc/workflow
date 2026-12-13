# Platform Log Delivery Reliability Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make FluentBit retry transient Quickwit failures without hiding permanent rejection, and make Workflow's extended E2E prove current-run delivery with diagnosable collector failures.

**Architecture:** Repair the FluentBit output callback at its Fluent Bit return-code boundary, then prove recovery through the existing real-image recording-sink harness. Workflow emits a unique marker into a platform container log, queries for that marker, and captures bounded collector/Quickwit evidence on failure.

**Tech Stack:** Go/cgo Fluent Bit output plugin, `httptest`, bash fake-binary tests, Python stdlib recording sink, Helm, kind, Quickwit, Woodpecker.

**Spec:** `docs/specs/2026-12-12-platform-log-delivery-reliability-design.md`

## Global Constraints

- All tracked text is English; do not edit the user's untracked Workflow files.
- Transport errors, HTTP 408/429/5xx return `FLB_RETRY`; all other non-2xx responses return `FLB_ERROR`.
- `num_rejected_docs > 0` is terminal; missing counts default to zero. Permanent failures must dominate mixed multi-index failures so `Retry_Limit no_limits` cannot create a poison-chunk loop.
- Never print request bodies, authorization headers, or credentials. Response diagnostics are bounded.
- Use bounded condition waits, real callback/image assertions, and no fixed propagation sleeps.
- `DEV_REGISTRY` and `CODENAME` remain required injected values for live component E2E; do not add defaults or hardcode replacements.
- Update each subsystem's registry status only after its required verification succeeds.

## Review Focus

- A 2xx empty-object response from the existing sink remains successful; malformed JSON and rejected documents do not silently succeed (Task 1 tests).
- One permanent index failure mixed with a transient failure returns `FLB_ERROR`, not an unlimited retry (Task 1 test).
- The first failed probe sequence, not merely later sequences, appears after sink recovery (Task 2 live scenario).
- A marker absent from earlier runs cannot make `fluentbit-logs` pass; Quickwit transport/HTTP errors remain visible after polling exhausts (Task 3 tests).
- Missing previous logs must not mask the original test failure; diagnostic commands are best effort and bounded (Tasks 2 and 3 tests).

---

### Task 1: FluentBit callback and ingest response contract

**Files:**
- Modify: `fluentbit/plugin/out_quickwit.go`
- Test: `fluentbit/plugin/out_quickwit_test.go`

**Interfaces:**
- Consumes: existing `FLBPluginFlushCtx`, `sendResults`, and `sendRequest` call path.
- Produces: an ingest error carrying a `retryable` classification; `sendResults` returns permanent classification if any index is permanent, and the callback maps that classification to `FLB_RETRY` or `FLB_ERROR`.

- [x] **Step 1: Write failing callback tests**

Add a cgo test helper that invokes `FLBPluginFlushCtx` with the dependency's 29-byte MessagePack record, a constant `logs-drycc` template, initialized buffer pool/date globals, and an `httptest.Server`. Add:

- `TestFLBPluginFlushCtxTransientFailureRequestsRetry`: HTTP 500 must return `output.FLB_RETRY` (currently fails with `FLB_ERROR`).
- `TestFLBPluginFlushCtxPermanentHTTPErrorIsTerminal`: HTTP 400 must return `output.FLB_ERROR`.
- `TestFLBPluginFlushCtxRejectedDocumentsAreTerminal`: HTTP 200 with `{"num_docs_for_processing":1,"num_ingested_docs":0,"num_rejected_docs":1}` must return `output.FLB_ERROR` (currently fails with `FLB_OK`).
- `TestFLBPluginFlushCtxAcceptedResponseSucceeds`: HTTP 200 with `{}` must return `output.FLB_OK`.
- `TestSendResultsPermanentFailureDominatesRetry`: one index returns 500 and another 400; the joined failure must be non-retryable.
- A response-contract test asserting the rejected-document error contains the submitted/ingested/rejected counts and malformed 2xx JSON is non-retryable.

- [x] **Step 2: Run the focused tests and confirm the new contract fails**

Run: `cd fluentbit && go test --race ./plugin -run 'TestFLBPluginFlushCtx|TestSendResultsPermanentFailureDominatesRetry' -count=1`

Expected: transient 500 and HTTP-200 rejection fail on the current callback; the permanent/mixed classifications expose the missing error type.

- [x] **Step 3: Implement the minimal classified ingest error**

In `out_quickwit.go`:

- Read and bound the response body; preserve the existing status check.
- Decode Quickwit's `num_docs_for_processing`, `num_ingested_docs`, and `num_rejected_docs`; absent fields are zero, while malformed 2xx JSON is a permanent error.
- Return a typed error with `retryable=true` for transport errors, 408, 429, and 5xx, and `retryable=false` for other non-2xx responses, rejected documents, and malformed success responses.
- Make `sendResults` preserve all error text but classify the whole result permanent when any index is permanent.
- In `FLBPluginFlushCtx`, return `FLB_RETRY` only for a transient classified result, `FLB_ERROR` otherwise, and `FLB_OK` on success. Keep existing buffer behavior unchanged.

- [x] **Step 4: Run all plugin tests**

Run: `cd fluentbit && go test --race ./... -count=1`

Expected: all Go tests pass, including the pre-existing 200 `{}`, transport-error, formatting, and conversion cases.

- [x] **Step 5: Commit the callback repair**

```bash
cd fluentbit
git add plugin/out_quickwit.go plugin/out_quickwit_test.go
git commit -m "fix(fluentbit): classify quickwit ingest failures"
```

### Task 2: Real-image transient recovery and component diagnostics

**Files:**
- Modify: `fluentbit/_tests/sink.yaml`
- Modify: `fluentbit/_tests/e2e_lib.sh`
- Modify: `fluentbit/_tests/fluentbit-e2e.sh`
- Test: `fluentbit/_tests/test_e2e_lib.sh`
- Modify: `fluentbit/_tests/README.md`
- Modify: `fluentbit/docs/specs/2026-12-07-fluentbit-e2e-design.md`

**Interfaces:**
- Consumes: Task 1's transient `FLB_RETRY` behavior.
- Produces: `install_sink [fail-first-count]` (default `0`), `sink_has_probe_seq <index> <pod> <seq>`, extended scenario `retry`, and previous-container diagnostics.

- [x] **Step 1: Add failing harness tests**

Extend the scenario-list expectation to `install ship routing prefix restart retry`. Add fake/static checks that:

- `retry` calls `install_sink 2`, applies one producer, and requires sequence `1` through `sink_has_probe_seq` after recovery;
- the sink manifest carries a numeric `FAIL_FIRST` setting and records only successful responses in `requests.jsonl`;
- diagnostics request `logs -l app=drycc-fluentbit --previous` as well as current logs.

Run: `cd fluentbit && make test-e2e-unit`

Expected: FAIL because `retry`, sequence-one assertion, and previous-log collection are absent.

- [x] **Step 2: Implement bounded sink fault injection and the scenario**

- Let the sink read `FAIL_FIRST` (default `0`), answer that many initial POSTs with HTTP 500, then answer 200 with `{}`. Keep successful-request recording semantics unchanged.
- Let `install_sink` substitute the optional count and wait for the resulting rollout; normal callers use `0`.
- Add `sink_has_probe_seq`, parsing only successful request bodies and matching the exact pod and integer sequence.
- Add `scenario_retry`: ensure the base install, install the sink with two injected failures, create one producer, require sequence `1` and the normal ship contract, assert the collector restart count is zero through `.status.containerStatuses[?(@.name=="drycc-fluentbit")].restartCount`, and delete the producer.
- Append `retry` to `EXTENDED_SCENARIOS` and add `--previous --tail=100` collector diagnostics.
- Update the component README/design with the extended `retry` scenario and previous-log diagnostics.

- [x] **Step 3: Run harness, chart, and style verification**

Run:

```bash
cd fluentbit
make test-e2e-unit
make test-chart
go test --race ./... -count=1
bash -n _tests/fluentbit-e2e.sh _tests/e2e_lib.sh
```

Expected: all pass.

- [x] **Step 4: Run the focused live recovery scenario**

Run with the injected registry/codename environment:

```bash
cd fluentbit
PROFILE=extended E2E_KEEP=1 E2E_ONLY=retry _tests/fluentbit-e2e.sh
```

Expected: two initial ingest attempts receive 500, sequence `1` is subsequently recorded, the ship contract passes, and FluentBit has zero restarts. If the environment is unavailable, record this as unverified rather than supplying defaults.

- [x] **Step 5: Commit the component recovery coverage**

```bash
cd fluentbit
git add _tests docs/specs/2026-12-07-fluentbit-e2e-design.md
git commit -m "test(fluentbit): cover transient ingest recovery"
```

### Task 3: Current-run Workflow assertion and failure evidence

**Files:**
- Modify: `workflow/_tests/e2e_lib.sh`
- Modify: `workflow/_tests/platform-e2e.sh`
- Test: `workflow/_tests/test_e2e_lib.sh`
- Modify: `workflow/_tests/README.md`
- Modify: `workflow/docs/specs/2026-12-06-platform-e2e-design.md`
- Modify: `workflow/docs/specs/2026-12-12-platform-log-delivery-reliability-design.md`

**Interfaces:**
- Consumes: the existing forwarded Quickwit searcher and Workflow diagnostic trap.
- Produces: `quickwit_index_has_hits <index> [query]` with persisted last-outcome evidence, `quickwit_last_search_diagnostic`, and a unique-marker `fluentbit-logs` assertion.

- [x] **Step 1: Add failing Workflow tests**

Extend the Quickwit helper tests to require:

- the optional query is URL-encoded and positive hits still pass;
- the last curl exit, HTTP status, and bounded error body are retained for `quickwit_last_search_diagnostic`;
- `scenario_fluentbit_logs` creates a short-lived BusyBox Pod in `drycc` that writes a UUID marker to stdout, polls `logs-drycc` with that marker, and records validated matching-hit response evidence in `fluentbit-logs-search.json`, never the query;
- `dump_diagnostics` requests FluentBit current and `--previous` logs, FluentBit Pod JSON (termination state), and bounded indexer/searcher logs without masking a missing previous container.

Run: `cd workflow && make test-e2e-lib`

Expected: FAIL because there is no marker-specific query, persisted last outcome, or FluentBit/Quickwit collection.

- [x] **Step 2: Implement the marker and diagnostic collection**

- Extend `quickwit_index_has_hits` to accept an optional query (default `*`), save the last HTTP status/curl exit and bounded response/error files under `$E2E_TMP`, and preserve its retry-on-missing/empty behavior. Keep valid empty and nonmatching 2xx payloads out of the error artifact while retaining bounded transport, non-2xx, and malformed-response diagnostics.
- Add `quickwit_last_search_diagnostic` to print only the bounded outcome on failure; call it before the `fluentbit-logs` timeout `fail`.
- In `scenario_fluentbit_logs`, generate a UUID marker and a `drycc-fluentbit-marker-<uuid>` Pod name. Run that Pod in `drycc` with the preloaded `docker.io/library/busybox:1.37`, `IfNotPresent`, and `restart=Never`, so its stdout creates a real tailed container log; poll `logs-drycc` with the marker and save bounded valid JSON containing the original `num_hits` and only the validated matching hit's `kubernetes.pod_name` and `log` fields before deleting the marker Pod on success. The retained artifact is response evidence, never the query.
- Extend `dump_diagnostics` with bounded FluentBit current/previous logs, Pod JSON termination state, and Quickwit indexer/searcher logs. Print key tails to CI output and tolerate absent previous logs.
- Update the Workflow README and platform design; keep the new global registry at `not implemented` until Task 4 completes.

- [x] **Step 3: Run Workflow verification**

Run:

```bash
cd workflow
make test-e2e-lib
bash -n _tests/platform-e2e.sh _tests/e2e_lib.sh
```

Expected: all 95+ checks and syntax validation pass.

- [x] **Step 4: Commit the Workflow diagnostic improvement**

```bash
cd workflow
git add _tests docs/specs/2026-12-06-platform-e2e-design.md docs/specs/2026-12-12-platform-log-delivery-reliability-design.md docs/plans/2026-12-12-platform-log-delivery-reliability.md
git commit -m "test: pin fluentbit delivery and capture failure evidence"
```

### Task 4: Integrated acceptance and registry status

**Files:**
- Modify: `workflow/docs/specs/2026-12-12-platform-log-delivery-reliability-design.md`
- Modify: `workflow/docs/plans/2026-12-12-platform-log-delivery-reliability.md`

**Interfaces:**
- Consumes: Tasks 1–3 implementations and focused verification.
- Produces: verified subsystem registry entries and complete run evidence.

- [x] **Step 1: Run component acceptance**

Run: `cd fluentbit && make test && make test-chart && make test-e2e-unit && PROFILE=extended _tests/fluentbit-e2e.sh`

Expected: unit/style/chart checks pass and all six real-image scenarios (`install ship routing prefix restart retry`) pass with the required injected environment.

- [x] **Step 2: Run Workflow acceptance**

Run: `cd workflow && PROFILE=extended E2E_KEEP=1 _tests/platform-e2e.sh`

Expected: all 13 scenarios pass, including a unique-marker `fluentbit-logs` hit. Keep artifacts on failure; if the host cannot execute the full profile, use the normal Woodpecker cron/tag path and record that local full-profile verification was unavailable instead of claiming success.

- [x] **Step 3: Record evidence and update statuses**

Update the global design header and the global registry's FluentBit and Workflow rows to `implemented` only after both preceding steps pass. Record the commands, scenario counts, pipeline/run identifiers where available, and any remaining limitations without historical narrative in normative sections.

- [x] **Step 4: Commit acceptance evidence**

```bash
cd workflow
git add docs/specs/2026-12-12-platform-log-delivery-reliability-design.md docs/plans/2026-12-12-platform-log-delivery-reliability.md
git commit -m "docs: record platform log delivery verification"
```

## Acceptance evidence

- `cd fluentbit && make test && make test-chart && make test-e2e-unit && PROFILE=extended _tests/fluentbit-e2e.sh`: Woodpecker pipeline #673 at `f2bf073ec9fb82e9bb7a135602865daa411881b3` passed the unit, chart, image, manifest, and extended gates. The extended log records `scenario passed` for `install`, `ship`, `routing`, `prefix`, `restart`, and `retry`, followed by `all scenarios passed`. The retry predicate requires ordered 500-then-200 attempts for the exact pod, index, and sequence so unrelated traffic cannot consume the fault budget.
- `cd workflow && PROFILE=core _tests/platform-e2e.sh`: Woodpecker pipeline #919 at `0ad44aeca7bacc970ae6bc0a139fc40babd5ebe6` passed all eight core scenarios.
- `cd workflow && PROFILE=extended _tests/platform-e2e.sh`: the normal Woodpecker cron path ran pipeline #920 at `0ad44aeca7bacc970ae6bc0a139fc40babd5ebe6`. Its extended log records all 13 scenario PASS lines, including exact current-run FluentBit marker `4cee5d3f-92fe-4736-8f28-365e7776ab36` and the intentional `RUN exit 1` after a successful app-scoped base pull. Chart publication also passed.
- `cd workflow && make test-e2e-lib`: 114 checks passed with zero failures. Local full-profile execution was not used as acceptance evidence; the approved Woodpecker path provided the complete run.
