# Drycc Workflow Release Runbook

This runbook defines the formal release process for the Workflow platform. It
is written to be executed directly by an AI agent or a maintainer; every
command below has been verified against the live services. It replaces the
legacy `workflow-release` tooling (see section 12) and fixes the release
defects that process accumulated: the v1.8.2 GitHub release shipped with an
empty body, and the v1.8.3 tag shipped nothing at all (no umbrella chart, no
GitHub release) because its failed pipeline was never followed up.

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
| website | Publishes the documentation site; released last, in step 8. |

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

Version numbering rules (inherited from the legacy release tool):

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
   `github.com/drycc/{repo}/commit/{sha}` — this intentionally deviates from
   the legacy format, which linked API tree objects that render poorly in
   browsers.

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
pipeline alone does not mean the chart is consumable (see v1.8.3 below).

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
helm show chart oci://registry.drycc.cc/charts/{name} --version X.Y.Z
```

Note the OCI path: Harbor project `charts`, not `drycc/charts`.

If a pipeline is stuck, see the pitfall list in section 11 before
re-triggering anything.

## 6. Publish the workflow release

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
   helm pull oci://registry.drycc.cc/charts/workflow --version X.Y.Z \
     --destination /tmp/opencode/umbrella
   tar xzf /tmp/opencode/umbrella/workflow-X.Y.Z.tgz -C /tmp/opencode/umbrella
   grep -E '^- name|^  version' /tmp/opencode/umbrella/workflow/Chart.lock
   ```

   Every dependency version must equal the version matrix from step 2. A
   mismatch means an unrelated chart was published in the window between
   steps 5 and 6 (see section 11).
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

## 7. Backfill the workflow release body

The Woodpecker `plugin-release` step uploads assets but writes no release
body; v1.8.2 shipped empty because nobody did this step:

```bash
gh release edit vX.Y.Z --repo drycc/workflow \
  --notes-file /tmp/opencode/workflow-notes.md
```

## 8. Website release notes

Generate the release notes in both languages:

- `../website/content/en/blog/releases/vX.Y.Z.md`
- `../website/content/zh-cn/blog/releases/vX.Y.Z.md` (same structure; the
  historical zh-cn pages mirror the English content)

Format, inherited from the legacy `change_log.tpl`:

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

## 9. Announce on GitHub Discussions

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

## 10. Rollback

Rollback is only meaningful before downstream consumption. The legacy tool's
`unrelease` deleted every component release created within a time window;
the equivalent here is, per component, within the release session and before
the workflow tag is pushed:

```bash
gh release delete vX.Y.Z --repo drycc/{repo} --yes
git push https://github.com/drycc/{repo}.git --delete refs/tags/vX.Y.Z
```

Once the workflow chart is published, rollback is over: published OCI charts
in Harbor are the public contract. Recover a bad release by shipping a patch
release, not by deleting history.

## 11. Pitfalls

- **The `x.x.x` wildcard window.** The umbrella chart resolves its dependency
  versions at the moment the workflow tag pipeline runs. Between step 5 and
  step 6, no unrelated component version may be published, or it will be
  swept into this release silently. Step 6.2's lock check exists to catch
  exactly this.
- **Zombie pipelines.** Recreating the Woodpecker server container can orphan
  a pipeline: rows exist in the database but the pipeline is never dispatched.
  After any server restart, check for stuck `created` pipelines and
  re-trigger them; see the drycc-devops AGENTS.md for the full procedure.
- **v1.8.3 anatomy.** Its tag pipeline failed (the publish workflow exited 1
  at a time when no e2e agent existed to gate it), and nothing downstream
  alerted anyone: no umbrella chart, no GitHub release, no announcement.
  Every verification in sections 5 and 6 exists so that this failure mode
  stops a release loudly instead of silently.
- **Do not skip the release-body backfill** (step 7) or the website notes
  (step 8). Both steps have been skipped historically, and both are part of
  the definition of a complete release.
- **Never commit credentials.** The legacy tooling kept a GitHub token in a
  tracked `env.sh`; this runbook reads `GITHUB_TOKEN` from the environment
  and writes nothing sensitive to any file.

## 12. Legacy tooling reference (to be archived)

This runbook replaces two repositories, kept for archaeology until they are
archived and deleted:

- `drycc/workflow-release` — the Python tool (`workflow-release` command)
  implementing `prerelease` (build the changelog draft), `release` (create
  component GitHub releases), and `unrelease` (delete fresh releases). Source
  of the version bump rules in section 2. Deployed at
  `root@registry.drycc.cc:/root/workflow-release`.
- `drycc/workflow-release-scripts` (private) — the working directory that
  drove releases v1.8.1 and v1.8.2: `templates/` (settings.json component
  list, changelog templates), `cache/` (per-component version and commit
  caches), `prerelease/` (the reviewed changelog drafts). Deployed at
  `root@registry.drycc.cc:/root/workflow-release-scripts`. Its tracked
  `env.sh` contains a leaked GitHub token that must be revoked before the
  repositories are archived.

The last release driven by the legacy tooling was v1.8.2. The v1.8.3 tag was
pushed without a release process at all and never completed.
