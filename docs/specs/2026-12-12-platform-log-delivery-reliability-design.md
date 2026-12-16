# Platform Log Delivery Reliability Design

**Date:** 2026-12-12
**Status:** implemented

## 1. Intent

FluentBit delivery and the platform E2E must distinguish transient ingest
failures, permanent document rejection, and a crashing collector. A readiness
transition or an HTTP 2xx response alone must not be presented as proof that
logs were delivered.

The delivery covers the FluentBit output callback and its component tests, plus
Workflow's integrated diagnostics and extended verification.

## 2. Goals

- Retry transient Quickwit ingest failures through Fluent Bit's scheduler.
- Report permanent HTTP and document-schema failures without creating an
  unlimited retry loop for a poison chunk.
- Treat `num_rejected_docs > 0` as a failed ingest even when Quickwit answers
  with HTTP 2xx. A missing rejection count remains compatible with the existing
  recording sink and defaults to zero.
- Exercise the real output callback, including its Fluent Bit return code,
  rather than testing only the HTTP helper.
- Preserve enough bounded diagnostics to identify the collector termination
  reason and the last Quickwit search/ingest failure from CI output.
- Prove transient failure recovery with the real FluentBit image and chart.

## 3. Non-goals and anti-goals

- Do not retry permanent 4xx responses or rejected documents indefinitely.
- Do not rewrite request-buffer ownership without a focused race reproduction.
- Do not hide a CrashLoop by widening a timeout, weakening the Quickwit
  assertion, or accepting stale/unrelated log hits as delivery evidence.
- Do not log credentials, request headers, or whole application log payloads.
- Do not replace the component recording sink with another full Quickwit stack;
  Workflow already owns real Quickwit integration.

## 4. Approaches

| Approach | Trade-offs | Decision |
| --- | --- | --- |
| **A. Targeted delivery repair plus diagnostic evidence** | Fixes the confirmed callback/response-contract defects and makes any remaining crash diagnosable; requires coordinated component and Workflow verification | **Selected** |
| B. Diagnostics only | Avoids changing delivery behavior, but leaves confirmed batch loss in place and requires another repair cycle | Rejected |
| C. Broad output-plugin hardening | Could address additional theoretical races, but bundles unproven buffer and serialization changes and obscures the verified fixes | Rejected |

## 5. Delivery and failure contract

### 5.1 FluentBit output callback

- Transport errors, HTTP 408, HTTP 429, and HTTP 5xx return `FLB_RETRY`.
- Other non-2xx responses return `FLB_ERROR` with a bounded diagnostic containing
  the status and response message.
- A 2xx response with `num_rejected_docs > 0` returns `FLB_ERROR` with the
  submitted, ingested, and rejected counts. Missing counts default to zero.
- A 2xx response with no rejected documents returns `FLB_OK`.
- Retry exhaustion, buffer limits, and backoff remain Fluent Bit scheduler
  concerns; the callback must not implement a second retry loop.
- Error messages must not include request bodies or authorization data.

### 5.2 Component verification

- Unit tests invoke `FLBPluginFlushCtx` with an encoded record and assert the
  callback return code for transient failure, permanent HTTP failure, accepted
  ingest, and HTTP 200 with rejected documents.
- The recording sink supports bounded fault injection. An extended scenario
  fails selected transient requests and then recovers; the assertion requires
  later delivery of the same probe sequence and no collector restart.
- Component diagnostics collect both current and previous collector logs.

### 5.3 Workflow diagnostics and integration verification

- The Quickwit poll URL-encodes its optional query (default `*`) and records
  the last curl exit, HTTP status, bounded response, and bounded error response
  under the run directory. Its optional exact-match mode examines up to 100
  returned hits for exact `kubernetes.pod_name` and `hit.log.strip()` equality;
  generic callers retain positive-`num_hits` behavior. Valid empty and
  nonmatching 2xx responses remain retryable without copying their successful
  payloads into the error artifact. Transport, non-2xx, and malformed-response
  failures retain bounded diagnostics. Failure output contains only the outcome
  and bounded error. The helper does not add the query, request data, or
  authorization data and never prints a successful log payload. Missing indexes
  and commit lag remain retryable.
- Failure diagnostics include bounded FluentBit current and previous container
  logs, termination-only Pod JSON, and bounded Quickwit indexer/searcher logs.
  Container environment values are excluded from the Pod JSON. Key tails are
  printed to CI output before owned-cluster cleanup, and absent previous logs
  do not interrupt collection or replace the original failure.
- The extended scenario runs a short-lived BusyBox Pod in `drycc` with the
  preloaded BusyBox 1.37 image and `IfNotPresent`/`restart=Never`. Its stdout
  is a UUID. The `logs-drycc` search applies a server-side exact marker-Pod
  filter, and only a returned hit whose `kubernetes.pod_name` is exactly that
  Pod and whose `hit.log.strip()` is exactly the marker proves current-run
  delivery. Generic readiness, arbitrary stale hits, Quickwit search-request
  logs, and `num_hits` alone are insufficient. Before the marker Pod is deleted
  on success, the retained artifact contains bounded valid JSON with the
  original `num_hits` and only the validated matching hit's
  `kubernetes.pod_name` and `log` fields. It is matching-hit response evidence,
  never the query.
- Verification runs the FluentBit unit/component suites and Workflow's complete
  extended profile. Any remaining CrashLoop must be diagnosed from its captured
  termination state rather than masked.

## 6. Subsystem design registry

| Subsystem | Responsibility and authoritative component design | Status | Notes |
| --- | --- | --- | --- |
| FluentBit output and component E2E | `fluentbit/docs/specs/2026-12-07-fluentbit-e2e-design.md`: callback return codes, ingest response validation, transient-failure scenario, and collector diagnostics | implemented | Pipeline #673 at `f2bf073ec9fb82e9bb7a135602865daa411881b3` passed unit/style/chart verification, image and manifest publication, and all six real-image scenarios: `install ship routing prefix restart retry`. The retry assertion requires ordered 500-then-200 attempts for the exact probe sequence. |
| Workflow platform E2E | `docs/specs/2026-12-06-platform-e2e-design.md`: current-run log assertion and CI failure evidence | implemented | Pipeline #919 at `0ad44aeca7bacc970ae6bc0a139fc40babd5ebe6` passed the eight core scenarios. Pipeline #920 at the same commit passed all 13 extended scenarios and chart publication, including exact-marker `fluentbit-logs` and the intentional `RUN exit 1` build failure. |

The global document owns only the cross-component delivery and acceptance
contract. FluentBit owns its callback implementation; Workflow owns the
umbrella integration harness.
