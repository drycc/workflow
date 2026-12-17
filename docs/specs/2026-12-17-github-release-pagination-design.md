# GitHub Release Pagination Design

## Intent

Release version discovery must work when the newest matching release is not on
GitHub's first releases page. The same behavior must be available through the
Drycc GitHub mirror.

## Goals

- Preserve `get_latest_github_release <org/repo> <pattern>` and every caller's
  existing regular expression.
- Request release pages in increasing page order and return the highest version
  from the first page that contains a match.
- Stop without a match at an empty page or when a proxy repeats a page.
- Forward the original query string through the mirror without changing its
  path mapping, response rewriting, or streaming behavior.
- Test all pagination and proxy behavior without network or cluster access.

## Non-goals

- Do not pin the TiDB Operator version or change its stable-v2 filter.
- Do not change drycc-up's installation flow or any chart values.
- Do not deploy or restart the production mirror service as part of the code
  change.

## Constraints

The closest implementation reference is the existing
`get_latest_github_release` shell pipeline and the mirror's `search`/`mirror`
path-mapping functions. Preserve their interfaces and shell/Python dependency
footprints. All repository text and commit messages must be English. Tests must
be deterministic and hermetic.

## Approaches

1. **Paginate releases and forward mirror queries (chosen).** This preserves
   latest-stable discovery for every caller and keeps the mirror path usable.
   It requires coordinated, independently tested changes in Workflow and
   drycc-devops.
2. **Pin TiDB Operator (rejected).** This would avoid pagination for one caller
   but would require manual upgrades and leave the shared helper incomplete.
3. **Paginate only direct GitHub requests (rejected).** This would leave mirror
   installations unable to resolve releases beyond the first page.

## Design

`get_latest_github_release` requests `/releases?page=N`, starting at page 1.
For each page it extracts release tags with the existing link parser. A page
with matches prints the highest matching tag and returns success. A page with
no release tags, a repeated tag set, or a failed request returns failure without
printing a version.

The mirror accepts the incoming request's raw query string and appends it to
the mapped upstream URL. No query string preserves the existing URL exactly.

## Verification

- Workflow shell tests use a fake `curl` to prove first-page compatibility,
  stable-v2 discovery on a later page, version sorting, and repeated-page
  termination.
- drycc-devops Python tests prove unchanged path mapping without a query and
  raw query forwarding through both URL construction and the request handler.
- Run the complete existing Workflow shell suite and drycc-devops scheduler
  suite, the new focused tests, and shell/Python syntax checks.
- Do not run the platform installer or modify a real cluster during this code
  change.

## Subsystem Registry

| Subsystem | Responsibility | Status |
| --- | --- | --- |
| Workflow | Paginates and filters release tags; owns cross-component verification | `implemented` |
| drycc-devops | Forwards request query strings to mapped upstream URLs | `implemented` |
