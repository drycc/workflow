# Drycc Workflow Release Runbook

This runbook defines the formal release process for the Workflow platform. It
is written to be executed directly by an AI agent or a maintainer; every
command below has been verified against the live services.

## Prerequisites

- `GITHUB_TOKEN` exported in the environment with write access to the `drycc`
  organization (releases, discussions). `gh` picks it up automatically.
- `git`, `gh`, `helm`, and `curl` installed.
- All component repositories cloned as siblings of this repository under a
  common parent directory (for example `~/Sources`).

## 1. Release scope

The release tracks 16 items. The authoritative dependency list is
`charts/workflow/Chart.yaml` in this repository — re-read it at release time
instead of trusting this table:

| Item | Role |
| --- | --- |
| builder, imagebuilder, controller, fluentbit, gateway, quickwit, valkey, storage, grafana, database, registry, passport, victoriametrics | The 13 umbrella chart dependencies; each publishes a Helm chart on tag. |
| workflow-cli | Publishes CLI binaries to its GitHub release on tag. |
| filer | Publishes only a GitHub release. Controller's CI pins the new filer version into the controller chart at controller tag time (`_scripts/util/update_filer.sh`), so filer must be released and its release visible before controller is tagged. |
| website | Publishes the documentation site; released last, in step 9. |

Excluded: `dashboard` (closed source, not part of the community umbrella),
`controller-sdk-go` (consumed via Go pseudo-versions, never tagged),
`manager` (v1 reference).

## 2. Derive the version matrix

For each tracked item, determine the previous version and the commits since:

```bash
# Previous version: GitHub release, falling back to the highest tag,
# falling back to v0.0.0 for repositories with no releases at all.
gh api repos/drycc/{repo}/releases/latest --jq .tag_name
git ls-remote --tags https://github.com/drycc/{repo}.git

# Commits since the previous version on main.
gh api 'repos/drycc/{repo}/compare/{pre_version}...main' --jq '.commits[]'
```

Version numbering rules:

1. Only commits whose subject starts with a conventional prefix are
   counted: `feat`, `fix`, `docs`, `style`, `ref`, `test`, `chore`. A commit
   like `type(scope): message` counts as `type`. Commits without a recognized
   prefix are excluded from both the version decision and the changelog.
2. If any counted commit is a `feat`, the next version is a **minor** bump;
   otherwise it is a **patch** bump.
3. An item with no counted commits since its previous version is skipped
   entirely (no tag, no changelog entry).
4. The changelog subject is the commit subject with the conventional prefix
   stripped, single line only. Link commits as
   `github.com/drycc/{repo}/commit/{sha}`.

The changelog groups counted commits by type, in this order: Features (`feat`),
Fixes (`fix`), Docs (`docs`), Test case (`test`), Maintenance (`chore`), then
any remaining type capitalized (`style` → Style, `ref` → Refactor).

## 3. Approval gate

Present to the maintainer, in one message:

- The version matrix: item, previous version, proposed version, bump reason.
- The proposed workflow version: **patch** if every bumped component is a
  patch bump, **minor** if any component takes a minor bump or the platform
  changed materially.
- The changelog draft (the content that will become the release notes).

The maintainer approves or adjusts; nothing is created before approval. This
is the only human decision point in the process.

## 4. Publish component releases

Create each component release on `main`. The release API creates the tag,
which triggers the component's Woodpecker tag pipeline (chart build, tests,
publish):

```bash
gh release create vX.Y.Z --target main \
  --title "Drycc {Name} Release vX.Y.Z" \
  --notes-file /tmp/opencode/{repo}-notes.md
```

The release body is the per-item changelog from step 2. Release filer first
among the items that will be consumed downstream; controller's chart pins the
latest filer release version during its own tag build.

Do not run `git tag` + `git push` for components — the release API is the
mechanism, and it keeps tag and release in one atomic operation.

## 5. Wait for component CI

Both conditions below are required for every tagged component. A green test
pipeline alone does not mean the chart is consumable.

Condition 1 — the Woodpecker tag pipeline succeeded:

```bash
# Resolve the repository id (anonymous access works).
curl -s https://woodpecker.drycc.cc/api/repos/lookup/drycc/{repo} | jq .id

# Find the tag pipeline; match on event=tag and ref, not branch
# (Woodpecker 3.x records branch as "main" for tag events).
curl -s "https://woodpecker.drycc.cc/api/repos/{id}/pipelines?per_page=50" \
  | jq -r '.[] | select(.event == "tag") | "\(.number) \(.ref) \(.status)"'
```

Condition 2 — the chart exists in the registry:

```bash
helm show chart oci://registry.drycc.cc/drycc/charts/{name} --version X.Y.Z
```

Note the OCI path: Harbor project `drycc`, repository `charts` (or
`charts-testing` for non-tag builds). Only Drycc component charts are
published there; infrastructure charts such as Cilium, MetalLB, and
cert-manager are consumed from their upstream OCI registries at install
time.

If a pipeline is stuck, see the pitfall list in section 12 before
re-triggering anything.

## 6. Publish and verify Addon components

Addon charts are released and installed independently of the Workflow umbrella.
When a Workflow release changes the Addon version matrix, every selected Addon
chart must be published and verified before the workflow tag is created.

### Publication channels and versions

Each Addons repository publishes exactly one chart named after the repository:

| Build | OCI chart reference | Package version |
| --- | --- | --- |
| Non-tag | `oci://registry.drycc.cc/drycc-addons/charts-testing/{repository}` | `<Chart.yaml.version>-testing.<pipeline-number>` |
| Tag | `oci://registry.drycc.cc/drycc-addons/charts/{repository}` | `Chart.yaml.version` |

A stable repository tag is exactly `"v" + Chart.yaml.version`; chart version
`1.2.3` is released as tag `v1.2.3` and package version `1.2.3`. The tag and the
chart version must be updated together.

Testing packages are immutable prereleases. The pipeline number makes every
package version unique; never overwrite or reuse a testing version. Testing
consumers pin the complete prerelease, including its pipeline number, rather
than the base version or a floating channel. A provider bundle version advances
when any service changes, and the complete bundle is tested and released
together.

`ADDONS_CHARTS_URL` selects only the channel root, without a chart name. Use the
stable root for stable packages and the testing root for testing packages. An
isolated plain-HTTP registry also requires `ADDONS_PLAIN_HTTP=1`; publication
and installation never enable plaintext implicitly.

### Exact installation matrix

`addons/versions.env` is the authoritative exact installation matrix:

| Chart | Matrix key |
| --- | --- |
| `runtime` | `RUNTIME_VERSION` |
| `api` | `API_VERSION` |
| `provider-helm` | `PROVIDER_HELM_VERSION` |
| `provider-aws` | `PROVIDER_AWS_VERSION` |
| `provider-aliyun` | `PROVIDER_ALIYUN_VERSION` |

Stable matrix entries equal the selected charts' `Chart.yaml.version` values.
Native provider entries are added only when their catalogs are released; a
request for a provider without an entry fails before installation starts. For a
testing installation, supply a complete matrix of immutable prereleases through
`ADDONS_VERSIONS_FILE`. Versions must never be ranges, wildcards, or `latest`.

Verify each selected artifact at its exact matrix version before installation:

```bash
helm show chart oci://registry.drycc.cc/drycc-addons/charts/{repository} \
  --version X.Y.Z
```

### Backend and catalog order

Publish and test the runtime, API, and every selected provider bundle before
updating the matrix. Installation then consumes those artifacts in strict
backend/catalog order:

1. Install `runtime` with the selected values.
2. Wait for Crossplane, the shared functions, and every configured upstream
   Provider to be healthy. A failed wait stops the sequence.
3. Install `api` and wait for its AddonClass CRD to be established.
4. Install each requested provider catalog in the requested provider order.
   Install `provider-helm` with `addon=""` and its own channel root; install
   native catalogs without `addon` or `instance` dispatch values.
5. Create Addon instances through Controller, not through the installer.

Any Helm or kubectl failure prevents every later stage. Addon charts are not
added to `charts/workflow/Chart.yaml` or installed through the umbrella release.
Installation never deletes XRs or cloud resources.

Workflow owns the ordered installer and exact matrix. Runtime values and health
semantics are owned by `runtime/docs/installation.md`; provider-neutral
conformance is owned by `api/docs/conformance.md`; Helm catalog values and
upgrades are owned by `provider-helm/docs/installation.md`. Update the owning
document with its component contract.

## 7. Publish the workflow release

Unlike components, the workflow tag is pushed with git; the Woodpecker
`publish` pipeline then creates the GitHub release and uploads the installer
scripts (`*.sh`) as release assets:

```bash
git tag vX.Y.Z
git push origin vX.Y.Z
```

Wait for the `e2e-linux` (core and extended profiles both run on tag events)
and `publish` pipelines to succeed, then verify all of:

1. The pipeline for `refs/tags/vX.Y.Z` has `status: success`.
2. The umbrella chart resolved the intended dependency versions. The
   published package keeps `x.x.x` wildcards in its `Chart.yaml`, so `helm
   show chart` is useless here — pull the package and read the lock:

   ```bash
   helm pull oci://registry.drycc.cc/drycc/charts/workflow --version X.Y.Z \
     --destination /tmp/opencode/umbrella
   tar xzf /tmp/opencode/umbrella/workflow-X.Y.Z.tgz -C /tmp/opencode/umbrella
   grep -E '^- name|^  version' /tmp/opencode/umbrella/workflow/Chart.lock
   ```

   Every dependency version must equal the version matrix from step 2. A
   mismatch means an unrelated chart was published in the window between
   component verification and workflow tag publication (see section 12).
3. The GitHub release exists and carries the `*.sh` assets:

   ```bash
   gh api repos/drycc/workflow/releases/tags/vX.Y.Z \
     --jq '.assets[].name'
   ```

On failure: find the failing step via the Woodpecker UI or API, fix the
cause, and re-run the pipeline from the Woodpecker UI. If the failure is a
zombie pipeline (never dispatched after a Woodpecker server restart), follow
the recovery procedure in the `drycc-devops` repository's AGENTS.md. Deleting
the tag and re-pushing is the last resort.

## 8. Backfill the workflow release body

The Woodpecker `plugin-release` step uploads assets but writes no release
body, so fill it in:

```bash
gh release edit vX.Y.Z --repo drycc/workflow \
  --notes-file /tmp/opencode/workflow-notes.md
```

## 9. Website release notes

Generate the release notes in both languages:

- `../website/content/en/blog/releases/vX.Y.Z.md`
- `../website/content/zh-cn/blog/releases/vX.Y.Z.md` (same structure; the
  historical zh-cn pages mirror the English content)

Format:

```markdown
---
title: Drycc Workflow vX.Y.Z
date: YYYY-MM-DD
description: New Drycc Workflow Release vX.Y.Z
---

## Workflow ## vPRE -> vX.Y.Z

#### Releases

- {item} {pre} -> {next}
...

#### Features

- [`sha7`](https://github.com/drycc/{repo}/commit/{sha}) ({repo}) - {subject}
```

For releases with major platform changes, precede the `#### Releases` section
with an `## !IMPORTANT` section listing them (see the v1.8.1 note for the
format).

Commit and release the website with the same version (the release API
creates the tag, which triggers the website publish pipeline):

```bash
git add content/en/blog/releases/vX.Y.Z.md \
        content/zh-cn/blog/releases/vX.Y.Z.md
git commit -m "chore(blog): add vX.Y.Z release note"
git push origin main
gh release create vX.Y.Z --target main \
  --repo drycc/website \
  --title "Drycc Workflow Release vX.Y.Z" \
  --notes-file /tmp/opencode/workflow-notes.md
```

The website release must be created **after** the workflow GitHub release
exists: the website publish pipeline downloads the workflow and
workflow-cli release assets and republishes them through the download
mirror. The website pipeline then pushes the built site to the
`www.drycc.cc` repository.

## 10. Announce on GitHub Discussions

Organization discussions are hosted on the `drycc/workflow` repository.
Resolve the ids by name at run time — never hardcode them:

```bash
gh api graphql -f query='
{
  repository(owner: "drycc", name: "workflow") {
    id
    discussionCategories(first: 10) {
      nodes { id name }
    }
  }
}'
```

Post the announcement to the Announcements category with the release notes as
the body:

```bash
gh api graphql -f query='
mutation($repo: ID!, $cat: ID!, $title: String!, $body: String!) {
  createDiscussion(input: {
    repositoryId: $repo, categoryId: $cat, title: $title, body: $body
  }) { discussion { url } }
}' \
  -f repo=REPOSITORY_ID -f cat=ANNOUNCEMENTS_CATEGORY_ID \
  -f title="Drycc Workflow Release vX.Y.Z" \
  -f body="$(cat /tmp/opencode/workflow-notes.md)"
```

## 11. Rollback

Rollback is only meaningful before downstream consumption: per component,
within the release session and before the workflow tag is pushed:

```bash
gh release delete vX.Y.Z --repo drycc/{repo} --yes
git push https://github.com/drycc/{repo}.git --delete refs/tags/vX.Y.Z
```

Once the workflow chart is published, rollback is over: published OCI charts
in Harbor are the public contract. Recover a bad release by shipping a patch
release, not by deleting history.

## 12. Pitfalls

- **The `x.x.x` wildcard window.** The umbrella chart resolves its dependency
  versions at the moment the workflow tag pipeline runs. Between component
  verification and workflow tag publication, no unrelated component version
  may be published, or it will be swept into this release silently. The
  workflow lock check exists to catch exactly this.
- **Zombie pipelines.** Recreating the Woodpecker server container can orphan
  a pipeline: rows exist in the database but the pipeline is never dispatched.
  After any server restart, check for stuck `created` pipelines and
  re-trigger them; see the drycc-devops AGENTS.md for the full procedure.
- **A failed workflow tag pipeline means the release does not exist.** When
  the publish pipeline fails there is no umbrella chart and no GitHub
  release, and nothing downstream alerts on its own. Every component and
  workflow verification exists so that this failure mode stops a release
  loudly instead of silently.
- **Do not skip the release-body backfill** (step 8) or the website notes
  (step 9). Both are part of the definition of a complete release.
- **Never commit credentials.** This runbook reads `GITHUB_TOKEN` from the
  environment and writes nothing sensitive to any file.
