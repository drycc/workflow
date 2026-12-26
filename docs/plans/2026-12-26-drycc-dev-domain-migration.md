# Drycc Dev Domain Migration Implementation Plan

## Goal

Replace the legacy Drycc `.cc` domain with `drycc.dev` throughout every current
Drycc and Drycc Addons repository, deployed Kubernetes resource, deployment
configuration, and Woodpecker database record. The final state has no legacy
domain references in current release branches or targeted live configuration.

The website repository is scanned and its references are included in the
handoff, but only the independently running website task edits that repository.
The two deleted Pages artifact repositories are not recreated.

## Global Constraints

- Treat every legacy-domain occurrence as in scope: network hostnames, email
  addresses, Kubernetes labels/annotations, API groups, CRDs, RBAC, webhook
  names, CSI driver names, selectors, fixtures, tests, scripts, documentation,
  and database text/JSON fields. There is no Kubernetes-identifier allowlist.
- Preserve underlying data. Registry content remains in GHCR/OSS, PostgreSQL
  keeps its database, and object-storage buckets keep their objects. Change
  identities and references, then migrate live resource bindings without
  deleting user data.
- Do not rewrite Git history. Regenerate generated artifacts with their owning
  build or dependency tools rather than editing compressed output manually.
- Infrastructure ordering is mandatory: DNS/Traefik/data plane, then
  Woodpecker/agents/integrations, then build images, component charts and
  images, Addons, Workflow, CLI, and website/status handoff.
- Pause uncontrolled publication before migration pushes. Do not publish a
  Workflow testing umbrella until its changed component artifacts are ready.
  Do not overwrite published stable versions; release new versions.
- All repository text and commit messages are English. Use one focused commit
  per repository and the repository's established test/build commands.
- Keep secrets out of logs, reports, commits and test output. Store backups
  outside `/opt/devops` and any served/repository path with restrictive modes.
- Run required unit/style/chart tests and relevant E2E. Record every skipped or
  blocked verification explicitly.
- Final acceptance requires zero legacy-domain matches in target repositories,
  Woodpecker data and target Kubernetes/deployment configuration, plus passing
  functional verification with the legacy domain unavailable.

## Task 1: Frozen inventory and live access preflight

1. Enumerate both GitHub organizations again and clone missing repositories.
2. Fetch each nonempty default release branch over HTTPS and scan all tracked
   files for literal and escaped legacy-domain forms. Record repository, file,
   line and matched identifier without modifying release branches.
3. Check local working-tree state and create isolated migration worktrees for
   repositories that will be edited. Never overwrite unrelated work.
4. Confirm read access to the devops server, Woodpecker PostgreSQL and agent
   hosts. Record service versions, running pipelines, scheduler state and
   relevant DNS/OSS/GitHub integration state without printing secrets.
5. Produce the changed-artifact matrix: repository, image/chart/release asset,
   stable/testing channel, owning pipeline and dependency order.

Expected: `inventory/repositories.tsv`, `inventory/repository-hits.tsv` and
`inventory/live-preflight.md` exist and cover every enumerated repository.
Expected: inaccessible systems and dirty baselines are named explicitly.

## Task 2: Devops data-plane migration

1. Use the pre-migration scan as the failing acceptance check for devops.
2. Replace every devops repository occurrence, including Traefik, Compose,
   environment defaults, install scripts, mirrors, signpost, scheduler,
   documentation and CI workflows.
3. Run devops unit/self tests, parse YAML and shell-check changed scripts.
4. Back up live configuration securely. Apply DNS, Traefik, OSS and sslip
   changes to the same backends and data volumes; preserve data.
5. Verify HTTPS plus existing image/chart/object reads through the new names,
   authenticated registry writes, CN mirror paths, and agent gRPC reachability.

Expected: devops tests pass, the devops tracked-file legacy-domain scan is
empty, and existing artifacts can be read and written through `drycc.dev`.

## Task 3: Woodpecker, agents and GitHub integration cutover

1. Stop scheduler and uncontrolled publication, drain agents and record the
   pipeline/webhook baseline.
2. Back up PostgreSQL and verify the backup with an isolated restore. Scan all
   database tables/columns for legacy-domain values.
3. Replace every in-scope database value in a parameterized transaction,
   including registry secrets and JSON keys. Regenerate signed values if any
   contain the old hostname rather than editing their signed bytes.
4. Recreate Woodpecker with the new host, update OAuth and existing webhooks,
   update each agent with role-specific configuration, and reconcile deliveries.
5. Run one controlled build and authenticated image/chart push/pull.

Expected: Woodpecker login, agents, webhooks, pipelines and registry writes
work through the new host; the database rescan is empty; roles and data remain.

## Task 4: Build toolchain and shared infrastructure repositories

1. Run the failing legacy-domain acceptance scan for each repository.
2. Migrate base, go-dev, python-dev, common, signpost and pack-images, including
   source, scripts, CI, chart metadata, tests and documentation.
3. Run each repository's required tests and rebuild generated content.
4. Publish in dependency order: base, go-dev/python-dev, common, then other
   shared artifacts. Verify anonymous reads and intended release channels.

Expected: all changed repository tests pass and tracked-file scans are empty;
new toolchain artifacts are consumable through the new registry.

## Task 5: Core component repositories and Kubernetes identities

1. Migrate controller, builder, imagebuilder, filer, gateway, passport,
   dashboard, database, valkey, registry, storage, fluentbit, grafana,
   victoriametrics, quickwit, stacks and drycc-up.
2. Replace all network and Kubernetes identifiers, including labels,
   annotations, selectors, API groups, webhooks and the CSI driver. Update
   source constants and generated manifests together.
3. Run unit/style tests and chart rendering/linting for every repository.
4. Publish component artifacts in dependency order, keeping filer before
   controller and preventing unrelated stable releases during the window.

Expected: every changed component passes its required tests, its tracked scan
is empty, and its new artifact is available at the selected version/channel.

## Task 6: Addons and service-catalog repositories

1. Migrate addons, api, runtime, provider-helm, service-catalog, containers,
   helmbroker, resources, go-open-service-broker-client and both organization
   profile repositories; record empty provider repositories as no-change.
2. Replace Addon API groups, CRD names, compositions, RBAC, labels and test
   identities, as well as image/chart/documentation references.
3. Run chart, conformance, unit and source assertions. Publish runtime, API and
   provider artifacts in their owning order before updating the exact matrix.
4. Repoint deleted service-catalog website links to maintained repository
   documentation without recreating a site or artifact repository.

Expected: all nonempty changed repositories pass required tests and scans are
empty; every selected Addon artifact exists at its exact new version.

## Task 7: Workflow, CLI, samples, SDK and status

1. Migrate workflow, workflow-cli, controller-sdk-go, pkg, samples and status,
   including installer/e2e configuration and the release runbook.
2. Remove the release runbook's dependency on deleted Pages artifact
   repositories and define the independent website publication handoff.
3. Run repository tests, installer syntax checks, chart tests and platform
   source assertions. Regenerate status output through its normal automation.
4. Publish workflow and workflow-cli only after all selected component and
   Addon artifacts are verified; inspect the umbrella lock and rendered refs.

Expected: Workflow core/extended/Addon source gates pass, stable and testing
artifacts have consistent new references, and website assets are ready.

## Task 8: Live Kubernetes migration and final zero-residual acceptance

1. Back up and transform existing CRs into the new API group. Install new CRDs,
   RBAC, providers and controllers, migrate resource ownership, and remove old
   identities only after the new path is healthy.
2. Patch mutable labels/annotations. Recreate workloads with immutable
   selectors. Migrate CSIDriver, StorageClass and PV/PVC bindings while keeping
   backing data, then restart consumers and remove old driver identities.
3. Migrate every affected k3s server/agent registry configuration and relevant
   image pull secret; test uncached pulls and both default and CN installs.
4. Run required core, extended, Addon, storage and conformance E2E with the
   legacy domain unavailable. Verify OAuth, webhook delivery, agents, website
   assets/status and external service endpoints.
5. Rescan every current release branch, Woodpecker table and target Kubernetes
   and deployment resource. Remove migration scratch state and report every
   remaining external-system limitation explicitly.

Expected: zero legacy-domain matches in all target surfaces, all required E2E
profiles pass, and no old CRD/RBAC/webhook/CSI/selector identity remains.
