# Passport Frontend Remediation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Eliminate message XSS and unsafe links, fix credential/error handling, make account and message UI state truthful, and add a durable frontend regression suite.

**Architecture:** Keep Vue 3, Vite, Axios, and the existing component structure. Extract only pure message formatting and error-normalization helpers that need isolated tests; use component-local request sequencing rather than introducing a new state/query framework.

**Tech Stack:** Vue 3, TypeScript, Vite, Axios, Vitest, Vue Test Utils, jsdom.

**Spec:** `workflow/docs/specs/2026-12-02-passport-security-remediation-design.md`

**Repository:** `../passport`; file paths below are relative to that repository.

## Global Constraints

- Message source text is escaped before supported markup is generated; no raw `v-html` source path remains.
- Action links allow only safe relative paths and explicit HTTP(S); new-tab links use `noopener noreferrer`.
- Never log password fields, request bodies, Authorization headers, or complete Axios responses.
- Existing-token responses provide metadata only; deletion continues by token ID. Controller token creation is out of scope.
- Use backend HTTP 202 `confirmation_pending` and HTTP 400 password field errors from Backend Plan Task 8.
- Preserve existing visual design except for necessary pending/error/disabled states and token metadata display.
- Use `npm ci` for clean verification; do not use the previously unused Yarn path.

## Review Focus

1. Event attributes, SVG, malformed markup, `javascript:`, `data:`, and protocol-relative links must remain inert — Task 2 tests.
2. DRF strings, lists, dictionaries, field errors, empty bodies, and network errors must preserve the original Axios failure without secondary exceptions — Task 3 tests.
3. Delayed/out-of-order requests, route reuse, double invalidation, and rapid pagination must not commit stale state — Tasks 5–6 tests.
4. Slow/failed initialization and unconfirmed SMTP updates must never be shown as saved or overwrite server preferences — Tasks 3 and 5 tests.
5. More than five messages, zero unread messages, detail reads, and mark-all-read must keep every unread indicator truthful — Task 7 tests.

---

### Task 1: Test harness and patched dependency baseline

**Files:**
- Modify: `rootfs/web/package.json`
- Modify: `rootfs/web/package-lock.json`
- Create: `rootfs/web/vitest.config.ts`
- Create: `rootfs/web/tests/setup.ts`
- Create: `rootfs/web/tests/unit/smoke.spec.ts`
- Modify: `rootfs/web/README.md`

**Interfaces:**
- Produces `npm test` (`vitest run`) and `npm run test:watch`.
- Vitest uses the Vue plugin, jsdom, and `tests/setup.ts`; tests live in `tests/unit/**/*.spec.ts`.

- [ ] **Step 1: Establish the test dependencies and scripts**

Verify current compatible releases with `npm view`. Use Axios >=1.19.1, Vue >=3.5.42, and Vue I18n >=11.4.14 within their existing majors when available, and install current compatible Vitest, Vue Test Utils, and jsdom development versions. Regenerate `package-lock.json`; remove the unused production `yarn` dependency.

- [ ] **Step 2: Add a failing smoke test before configuring the runner**

Create a one-assertion smoke spec, then run `npm test`; expect failure until the script/configuration exists.

- [ ] **Step 3: Configure Vitest and correct development documentation**

Add the Vue/jsdom configuration and setup file. Correct README script names (`dev`, `build`, `serve`, `test`) and document clean setup with `npm ci`.

- [ ] **Step 4: Verify clean install, tests, types, build, and audit**

Run `rm -rf node_modules` only in the Passport Web worktree, then `npm ci`, `npm test`, `./node_modules/.bin/vue-tsc --noEmit`, `npm run build`, and `npm audit --package-lock-only --omit=dev`. Expect tests/build/types to pass; triage any remaining advisory by actual browser/SSR/build reachability rather than hiding it.

- [ ] **Step 5: Commit**

```bash
git add rootfs/web/package.json rootfs/web/package-lock.json rootfs/web/vitest.config.ts rootfs/web/tests rootfs/web/README.md
git commit -m "test(web): add Vitest and update patched dependencies"
```

### Task 2: Safe message formatting and action links

**Files:**
- Create: `rootfs/web/src/utils/messageContent.ts`
- Modify: `rootfs/web/src/views/MessageDetail.vue`
- Create: `rootfs/web/tests/unit/message-content.spec.ts`
- Create: `rootfs/web/tests/unit/message-detail.spec.ts`

**Interfaces:**
- `renderMessageContent(value: unknown): string` returns escaped paragraphs/lists and only known bold/code markup.
- `getSafeActionLink(value: unknown): string | null` returns a safe relative or HTTP(S) URL, otherwise null.
- `MessageDetail` consumes both helpers and never directly interpolates raw content into `v-html`.

- [ ] **Step 1: Write failing formatter and component tests**

Cover `<img onerror>`, SVG, attributes, malformed tags, existing `<b>`/`<code>`, bullet lists, blank lines, non-string/null values, and links using script/data/protocol-relative/HTTP(S)/relative forms. Mount the detail view and assert attack markup is not present as elements and action links get `rel="noopener noreferrer"`.

- [ ] **Step 2: Run the new specs and verify failure**

Run `npm test -- message-content message-detail`; expect the raw-content and unsafe-link cases to fail.

- [ ] **Step 3: Implement escape-first formatting and URL allowlisting**

Escape all source HTML entities first, then emit only the known formatter tags. Use `URL` parsing for explicit HTTP(S), allow local paths beginning with one `/` but not `//`, and return null for everything else.

- [ ] **Step 4: Verify formatter, component, and type checks**

Run the focused specs and `vue-tsc --noEmit`; expect PASS/no errors.

- [ ] **Step 5: Commit**

```bash
git add rootfs/web/src/utils/messageContent.ts rootfs/web/src/views/MessageDetail.vue rootfs/web/tests/unit/message-content.spec.ts rootfs/web/tests/unit/message-detail.spec.ts
git commit -m "fix(web): sanitize message content and action links"
```

### Task 3: Safe Axios errors and truthful account settings

**Files:**
- Create: `rootfs/web/src/utils/apiError.ts`
- Modify: `rootfs/web/src/utils/axios.js`
- Modify: `rootfs/web/src/views/AccountSetting.vue`
- Create: `rootfs/web/tests/unit/axios.spec.ts`
- Create: `rootfs/web/tests/unit/account-setting.spec.ts`

**Interfaces:**
- `getApiErrorMessage(error: unknown, fallback = 'Request failed'): string` handles DRF detail strings/lists, field dictionaries, plain objects, empty responses, and network failures without throwing.
- Axios notifications use `ElMessage.error(message)`; rejected promises retain the original Axios error.
- Account settings handles 202 as pending confirmation, 204 as saved, wrong-password 400 inline, and native/backend email validation without the old regex.

- [ ] **Step 1: Write failing error and account tests**

Spy on console/alert and prove password values never appear. Cover 400 field objects, string/object 404, empty/non-string 403, network errors, and redirect only for genuinely unauthenticated requests. Mount account settings for 202 pending, 204 saved, wrong-current-password, and `user+tag@example.technology`.

- [ ] **Step 2: Run specs and verify current secondary failures**

Run `npm test -- axios account-setting`; expect object-as-function, unsafe logging, false-success, and email-regex cases to fail.

- [ ] **Step 3: Implement normalized errors and account state**

Use the helper before notification, log only sanitized status/message diagnostics, and rethrow the original rejection. Remove broad response logging. Handle pending versus saved explicitly, keep unconfirmed values out of `originUser`, and rely on `type="email"` plus backend errors. Remove unused cancel handlers and state only after component tests pass.

- [ ] **Step 4: Verify account, password, and error regression**

Run focused specs, type checking, and the backend Task 8 contract tests; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/web/src/utils/apiError.ts rootfs/web/src/utils/axios.js rootfs/web/src/views/AccountSetting.vue rootfs/web/tests/unit/axios.spec.ts rootfs/web/tests/unit/account-setting.spec.ts
git commit -m "fix(web): preserve API errors and truthful account state"
```

### Task 4: Token metadata presentation

**Files:**
- Modify: `rootfs/web/src/services/tokens.js`
- Modify: `rootfs/web/src/views/AccessTokenList.vue`
- Modify: `rootfs/web/src/components/AccessTokenDelete.vue`
- Create: `rootfs/web/tests/unit/access-tokens.spec.ts`

**Interfaces:**
- Consumes backend `token_checksum` and exposes it as `checksum`; no `token` property is read or displayed.
- Delete consumes `id` exactly as before.

- [ ] **Step 1: Write failing token UI tests**

Use a fixture containing a known raw token to prove the UI never renders it, renders a masked/truncated checksum and metadata, and deletes by ID.

- [ ] **Step 2: Run the token spec and verify failure**

Run `npm test -- access-tokens`; expect current raw-token rendering to fail.

- [ ] **Step 3: Update mapping and both displays**

Change table and delete-confirmation labels to a checksum/token identifier; leave delete URL and state flow unchanged.

- [ ] **Step 4: Verify token UI and backend response contract together**

Run the frontend spec and Passport token API tests; expect PASS and no token/id_token material in either contract.

- [ ] **Step 5: Commit**

```bash
git add rootfs/web/src/services/tokens.js rootfs/web/src/views/AccessTokenList.vue rootfs/web/src/components/AccessTokenDelete.vue rootfs/web/tests/unit/access-tokens.spec.ts
git commit -m "fix(web): stop displaying raw access tokens"
```

### Task 5: Notification preference initialization safety

**Files:**
- Modify: `rootfs/web/src/views/MessagePreferences.vue`
- Create: `rootfs/web/tests/unit/message-preferences.spec.ts`

**Interfaces:**
- Produces explicit `initialized`, `loadFailed`, `loading`, and `isSaving` states.
- `savePreferences()` is a no-op unless initialization succeeded and no save is active; retry reloads rather than saving defaults.

- [ ] **Step 1: Write failing deferred-load tests**

Cover save before GET completion, failed GET, retry, late GET completion, normal save, and rapid double save. Assert no default payload is sent before successful initialization and server values remain authoritative.

- [ ] **Step 2: Run the preference spec and verify failure**

Run `npm test -- message-preferences`; expect current early-save behavior to fail.

- [ ] **Step 3: Implement state gating and disabled controls**

Disable editing/saving during initial load or save, expose a retryable load error, and retain existing success feedback after a real 200 save.

- [ ] **Step 4: Verify preferences and type checking**

Run the focused spec and `vue-tsc --noEmit`; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/web/src/views/MessagePreferences.vue rootfs/web/tests/unit/message-preferences.spec.ts
git commit -m "fix(web): prevent preference initialization races"
```

### Task 6: Latest-request-wins lists and route-aware details

**Files:**
- Modify: `rootfs/web/src/views/MessageList.vue`
- Modify: `rootfs/web/src/views/MessageDetail.vue`
- Modify: `rootfs/web/src/components/MessageRightSidebar.vue`
- Create: `rootfs/web/tests/unit/message-list.spec.ts`
- Extend: `rootfs/web/tests/unit/message-detail.spec.ts`

**Interfaces:**
- Both views use monotonically increasing request IDs; only the latest request commits data or loading state.
- Detail watches `route.params.id` with immediate loading and invalidates shared read state after a successful read.
- Message invalidation has one refresh path; right-sidebar mark-all-read does not also emit a duplicate parent reload.

- [ ] **Step 1: Write failing deferred-response tests**

Make older category/search requests finish after newer ones, hold pagination responses, navigate `/messages/A → /messages/B`, and count requests after mark-all-read. Assert final data belongs to the latest route/query and only one refresh occurs.

- [ ] **Step 2: Run list/detail specs and verify failure**

Run `npm test -- message-list message-detail`; expect stale commit, route reuse, and duplicate-request cases to fail.

- [ ] **Step 3: Implement request ownership and route watching**

Capture query/offset per request, increment sequence on every load, clear stale detail content on ID change, and guard previous/next while loading. Remove the duplicate event path while preserving global invalidation.

- [ ] **Step 4: Verify asynchronous behavior and full frontend suite**

Run focused specs, then `npm test`; expect PASS.

- [ ] **Step 5: Commit**

```bash
git add rootfs/web/src/views/MessageList.vue rootfs/web/src/views/MessageDetail.vue rootfs/web/src/components/MessageRightSidebar.vue rootfs/web/tests/unit/message-list.spec.ts rootfs/web/tests/unit/message-detail.spec.ts
git commit -m "fix(web): prevent stale message requests and duplicate refreshes"
```

### Task 7: Truthful unread state

**Files:**
- Modify: `rootfs/web/src/store.ts`
- Modify: `rootfs/web/src/components/NavBar.vue`
- Modify: `rootfs/web/src/views/Overview.vue`
- Create: `rootfs/web/tests/unit/unread-state.spec.ts`

**Interfaces:**
- `globalState.unreadCount` is populated by `refreshUnreadCount(): Promise<void>` using `is_read=false&limit=1` and the server `count`.
- NavBar keeps its recent-five panel but uses global unread count for its badge; Overview shows a marker only when that count is positive.
- Successful detail reads and mark-all-read invalidate/refresh the same shared state.

- [ ] **Step 1: Write failing unread-state tests**

Cover five recent read messages plus a sixth unread, zero messages, failed count requests, detail-read invalidation, and mark-all-read. Assert Overview has no unconditional marker and NavBar reflects server count rather than only recent rows.

- [ ] **Step 2: Run the unread spec and verify failure**

Run `npm test -- unread-state`; expect recent-only and unconditional-marker cases to fail.

- [ ] **Step 3: Implement the shared unread count**

Add the store action and wire NavBar/Overview without polling or changing Dashboard's recent-five contract. Keep request failures non-blocking and avoid resetting a known count to a misleading zero on network failure.

- [ ] **Step 4: Run complete frontend verification**

Run `npm ci`, `npm test`, `vue-tsc --noEmit`, and `npm run build`; expect all to pass.

- [ ] **Step 5: Commit**

```bash
git add rootfs/web/src/store.ts rootfs/web/src/components/NavBar.vue rootfs/web/src/views/Overview.vue rootfs/web/tests/unit/unread-state.spec.ts
git commit -m "fix(web): synchronize unread message indicators"
```

## Final Frontend Gate

- [ ] Run clean `npm ci`, full Vitest, `vue-tsc --noEmit`, production build, and lockfile audit; report exact results.
- [ ] Inspect built output for known XSS payloads, raw token fixture values, and password fixture values; expect none.
- [ ] Run `git diff --check`; expect no errors.
