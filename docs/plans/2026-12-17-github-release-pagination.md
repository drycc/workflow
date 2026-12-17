# GitHub Release Pagination Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Resolve matching GitHub releases beyond page one through both direct and Drycc mirror URLs.

**Architecture:** Workflow paginates the existing release-tag parser and stops on matches or terminal pages. drycc-devops preserves the incoming raw query string when constructing upstream mirror URLs. Each side is tested independently with local fakes.

**Tech Stack:** Bash, Python `unittest`, FastAPI request handling, existing shell test harness.

**Spec:** `docs/specs/2026-12-17-github-release-pagination-design.md`

## Global Constraints

- Preserve `get_latest_github_release <org/repo> <pattern>` and all caller regexes.
- Preserve mirror path mappings, response rewriting, and streaming behavior.
- Use no new runtime dependency and no network or real cluster in tests.
- Keep repository text and commit messages in English.
- Make one commit per repository and push both commits to `origin/main`.
- Do not deploy the mirror or run the Workflow installer.

## Review Focus

- A first-page match must make exactly one request; pin this in Task 2.
- Multiple tags on the first matching page must retain version sorting; pin this in Task 2.
- Empty, repeated, and failed pages must terminate without a version; pin these in Task 2.
- An empty query must preserve the original mirror URL; pin this in Task 1.
- Raw query text must reach the upstream handler unchanged; pin this in Task 1.

---

### Task 1: Forward Mirror Query Strings

**Files:**
- Modify: `../drycc-devops/mirrors/rootfs/mirrors.py:38-64`
- Create: `../drycc-devops/mirrors/rootfs/test_mirrors.py`

**Interfaces:**
- Consumes: FastAPI's incoming request and the existing `search(path)` mapping.
- Produces: `search(path, query="") -> (upstream, url)` and a mirror handler that supplies `request.url.query`.

- [ ] **Step 1: Write the failing tests**

Create hermetic tests named:
- `test_without_query_preserves_url`: `/pingcap/tidb-operator/releases` maps to the same GitHub URL without a trailing `?`.
- `test_appends_raw_query`: query `page=3&filter=a%20b` is appended verbatim.
- `test_handler_forwards_raw_query`: replace `proxy` with an async fake, invoke the handler with a request carrying `url.query`, and assert the fake receives the query-bearing upstream URL.

- [ ] **Step 2: Run tests to verify they fail**

Run: `python3 -m unittest -v test_mirrors` from `mirrors/rootfs` using the project environment.
Expected: query-related assertions fail because `search` accepts no query and the handler drops it.

- [ ] **Step 3: Implement minimal query forwarding**

Extend `search` with optional `query=""`, append `?${query}` only when nonempty, and pass `request.url.query` from the FastAPI handler. Do not alter `proxy` or response handling.

- [ ] **Step 4: Run focused and existing tests**

Run: `python3 -m unittest -v test_mirrors` from `mirrors/rootfs`.
Run: `python3 -m unittest -v test_chain` from `scheduler`.
Run: `python3 -m py_compile mirrors/rootfs/mirrors.py mirrors/rootfs/test_mirrors.py` from the repository root.
Expected: all tests pass and compilation exits 0.

- [ ] **Step 5: Commit**

```bash
git add mirrors/rootfs/mirrors.py mirrors/rootfs/test_mirrors.py
git commit -m "fix(mirrors): forward upstream query strings"
```

### Task 2: Paginate Workflow Release Discovery

**Files:**
- Modify: `install.sh:63-85`
- Modify: `_tests/test_e2e_lib.sh`
- Create: `docs/specs/2026-12-17-github-release-pagination-design.md`
- Create: `docs/plans/2026-12-17-github-release-pagination.md`

**Interfaces:**
- Consumes: direct and mirror `/releases?page=N` HTML, including Task 1's query forwarding.
- Produces: `get_latest_github_release <org/repo> <pattern>` printing one matching tag on success and returning nonzero without output on failure.

- [ ] **Step 1: Write the failing shell tests**

Add hermetic fake-`curl` tests to `_tests/test_e2e_lib.sh`:
- `production_release_lookup_paginates_to_stable_v2`: pages 1–2 contain only prereleases/v1, page 3 contains `v2.0.1`; assert `v2.0.1` and exact requests for pages 1, 2, and 3.
- `production_release_lookup_keeps_first_page_match`: include multiple matching versions; assert the highest is printed and exactly one request is made.
- `production_release_lookup_stops_without_a_match`: cover an empty page, a repeated nonempty page, and a failed request; assert nonzero status, no version output, and bounded requests.

Load only the function under test from `install.sh`; do not source the installer's main routine.

- [ ] **Step 2: Run focused tests to verify they fail**

Run: `bash _tests/test_e2e_lib.sh` and inspect the three new checks.
Expected: pagination and termination assertions fail against the single-page helper while all existing checks retain their baseline behavior.

- [ ] **Step 3: Implement minimal pagination**

In `get_latest_github_release`, request pages starting at 1, reuse the existing tag extraction and version sort, return the first matching page's highest tag, and stop on empty tags, a repeated tag set, or curl failure. Keep all processing local to the function.

- [ ] **Step 4: Run focused and full verification**

Run: `bash _tests/test_e2e_lib.sh`.
Run: `bash -n install.sh install-cli.sh uninstall.sh`.
Expected: all checks pass, including the three new checks; syntax checks exit 0.

- [ ] **Step 5: Update implementation status and commit**

After Tasks 1 and 2 pass, mark both subsystem registry rows in the design as `implemented`. Commit only the scoped files:

```bash
git add install.sh _tests/test_e2e_lib.sh \
  docs/specs/2026-12-17-github-release-pagination-design.md \
  docs/plans/2026-12-17-github-release-pagination.md
git commit -m "fix(install): paginate github release lookup"
```

### Task 3: Verify and Push Both Repositories

**Files:**
- No new files; inspect only the commits from Tasks 1 and 2.

**Interfaces:**
- Consumes: both local `fix/github-release-pagination` branches.
- Produces: fast-forward commits on each repository's `origin/main`.

- [ ] **Step 1: Inspect diffs and repository state**

Run `git diff --check origin/main...HEAD`, `git status --short`, and `git log -1 --oneline` in both repositories. Confirm no generated files, worktree metadata, caches, or unrelated changes are included.

- [ ] **Step 2: Recheck upstream and integration compatibility**

Fetch both remotes. Confirm each `origin/main` is an ancestor of the corresponding `HEAD`; if it is not, stop and re-evaluate instead of force-pushing. Re-run the focused tests after any integration change.

- [ ] **Step 3: Push both commits**

```bash
git push origin HEAD:main
```

Run once in each repository. Do not deploy the mirror and do not install JuiceFS on the test cluster.

- [ ] **Step 4: Verify remote state**

Fetch again and confirm each `origin/main` equals the reviewed local commit. Report the commit IDs, test results, and that production mirror deployment and live JuiceFS installation were not performed.
