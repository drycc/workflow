# Crossplane Addon Platform Design

## 1. Summary

The Addon platform provides application-scoped managed resources through a
backend-neutral Controller API. Crossplane reconciles namespaced composite
resources (XRs), while provider projects supply provisioning logic for Helm,
AWS, and Alibaba Cloud. The design separates the shared Addon API, the shared
Crossplane runtime, and provider implementations.

This document owns cross-component responsibilities and integration rules.
`drycc-addons/api/docs/provider-contract.md` owns the detailed provider-facing
field contract. Each provider owns its implementation and development guide.

## 2. Goals and Non-Goals

### Goals

- Keep Controller REST APIs independent of provisioning backends.
- Provide one authoritative AddonClass and XR contract.
- Provide a reusable runtime and a reference Helm provider.
- Make provider installation ordered, testable, and independent of the Workflow
  quick-start umbrella release.
- Publish one Helm chart per Addons repository, regardless of service count.
- Validate every provider with the same contract and conformance rules.

### Non-Goals

- Do not implement cloud API calls in Controller.
- Do not define Controller REST schemas in the Addons API repository.
- Do not include OSB Service Broker components.
- Do not introduce per-service OCI charts, repositories, or release tags.
- Do not create cloud resources in hermetic tests.
- Do not select initial AWS or Alibaba Cloud services without an approved
  service-specific design.

## 3. Repository Ownership

| Repository | Responsibility |
| --- | --- |
| `drycc-addons/api` | AddonClass CRD, provider contract, source schemas, compatibility rules, and provider-neutral conformance. |
| `drycc-addons/runtime` | Crossplane core, shared Composition functions, and a data-driven list of upstream Crossplane providers. |
| `drycc-addons/provider-helm` | Reference provider with a unified catalog and Helm instance templates, plus native and operator Addon templates. |
| `drycc-addons/provider-aws` | AWS native Compositions and catalog using namespaced AWS managed resources. |
| `drycc-addons/provider-aliyun` | Alibaba Cloud native Compositions and catalog using namespaced managed resources. |

Each repository publishes exactly one Helm chart with the repository name.
Provider services remain separate in source through their metadata, schemas,
plans, Compositions, and tests; they do not have separate OCI artifacts.

## 4. API Contract

### 4.1 AddonClass

`addonclasses.addons.drycc.dev` is a cluster-scoped
`addons.drycc.dev/v1` resource owned exclusively by the `api` chart.

Its `spec.targetResource` contains required `apiVersion`, `kind`, and `plural`
fields. `metadata.name` equals `kind.lower()` for the current Controller class
lookup. The plural is explicit and must be a valid DNS subdomain; it is not
inferred from kind.

Every plan contains `name`, `description`, `defaults`, `overrides`,
`allowCreate`, and `allowUpdate`. `visiblePaths` controls public plan fields.
`storageModel` describes the metering source, not the storage medium:

- `custom`: storage is metered from a Kubernetes resource such as a Ceph PVC.
- `bundle`: storage is included in the plan.
- External cloud metering requires a separate producer and attribution design
  before another model can be introduced.

`multiplierFrom` resolves through `overrides`, user `parameters`, `defaults`,
then `1`.

### 4.2 Composite resources

Addon XRs are namespaced `addons.drycc.dev/v1` resources created in the App
namespace. Their spec contains `defaults`, `parameters`, and `overrides`.
Backends merge these maps in that order, from lowest to highest priority.

The Controller converts public snake_case JSON fields to the camelCase keys
used by XR and provider schemas. Addon-specific schemas restrict user input,
including string, array, and object size limits. Platform-owned overrides are
not user writable.

Each XR kind and plural is unique within a cluster and has one default
Composition. Provider-specific kinds such as `AWSRDS` and `AliyunRDS` avoid
cross-provider collisions. Provider selection through a shared portable kind
requires a separate Composition-selection design.

### 4.3 Connection details

A provider publishes connection data in a Secret in the XR namespace and writes
its name to `status.connectionSecretName`. The reference name is
`<xr-name>-connection`. There is exactly one writer for the final Secret.

Cloud providers publish the Secret only after required observed outputs exist.
Provider credentials, ProviderConfig credentials, and unrelated IAM or RAM
credentials never appear in this Secret. The Controller returns decoded Secret
data as the existing raw key-value connection response.

### 4.4 Lifecycle

Controller upsert replaces `spec.parameters` completely so removed user fields
do not remain in the XR. Controller persists the explicit target plural for
subsequent resource operations. Every Controller AddonResource caller passes
an explicit plural; no caller infers it from `kind.lower()`.

Deletion of an already missing XR is idempotent. Other Kubernetes deletion
failures are propagated and the AddonInstance database row is retained. An
accepted XR deletion may complete asynchronously through finalizers; API success
does not claim that the external resource has already disappeared.

## 5. Runtime and Installation

The `runtime` chart installs Crossplane core and shared functions. Its values
also accept a generic list of upstream Crossplane `Provider` packages and their
runtime configuration. Runtime templates contain no provider-specific branches.

Workflow composes the upstream provider list required by enabled Drycc
providers. A provider repository documents its required runtime and API versions
and its upstream provider packages.

Installation is ordered:

1. Install `runtime` and wait for Crossplane, functions, and all configured
   upstream Providers to become healthy.
2. Install `api`.
3. Install each enabled Drycc provider chart to render its catalog and
   ProviderConfig. Pass `addon=""` only to `provider-helm`; native AWS and
   Alibaba Cloud charts are catalog-only and do not accept `addon` or `instance`
   dispatch values.
4. Create Addon instances through Controller.

Provider and catalog CRDs therefore exist before dependent resources are
applied. Provider charts are not subcharts of `runtime` or `api`, and these
shared charts are not duplicated into provider releases.

The Workflow umbrella chart does not install the complete Addon stack in one
release. `install-addons.sh` provides the ordered installation path for quick
start and production values. It never deletes XRs or cloud resources.

## 6. Unified Provider Chart

### 6.1 Helm rendering dispatch

The `provider-helm` chart contains both catalog resources and all Helm instance
templates. Its reserved values are:

```yaml
addon: ""
instance: {}
```

Catalog templates render only when `addon` is empty. A per-addon Composition
sets `addon` to the addon directory name and merges defaults, parameters, and
overrides into `instance`. Users cannot write these reserved dispatch values.

The Composition references the same chart and version as the installed catalog:

```yaml
spec:
  forProvider:
    chart:
      name: provider-helm
      repository: <configured OCI repository>
      version: <catalog Chart.yaml version>
    values:
      addon: <addon directory name>
      instance: {}
```

`Chart.yaml.version` is the only chart version source. `.Chart.Version` keeps
catalog and instance rendering on the same package version. Addon metadata does
not duplicate a chart name, registry, or chart version.

Per-addon templates reject an unsupported `addon` value. Instance templates do
not render operators, CRDs, providers, or cluster RBAC. Operator prerequisites
are documented and installed separately.

### 6.2 Native cloud providers

`provider-aws` and `provider-aliyun` each publish one catalog-only chart and do
not accept `addon` or `instance` dispatch values. Their Compositions create
namespaced managed resources directly rather than using a Helm Release. Services
share the chart package but retain independent XRDs, Compositions, AddonClasses,
and tests.

AWS uses the maintained `crossplane-contrib/provider-upjet-aws` family. Alibaba
Cloud uses `crossplane-contrib/provider-upjet-alibabacloud`; native provisioning
requires a verified v2 provider release with namespaced managed resources. Use
of a prerelease requires an explicit pin and production risk approval.

## 7. Security and Cloud Identity

- Cloud credentials come only from platform-managed ProviderConfig identity.
- AWS prefers IRSA or Pod Identity where available. Alibaba Cloud uses scoped
  RAM, STS, or RRSA identity.
- Users cannot inject cloud credentials, arbitrary IAM/RAM policies, or
  cross-namespace Secret references through parameters.
- Public access is denied unless a plan deliberately exposes it.
- Physical cloud names include stable platform identity sufficient to prevent
  cross-App and cross-cluster collisions.
- Plans explicitly control region, network, encryption, and deletion behavior.
- Backend RBAC is least privilege; no default `cluster-admin` is allowed.
- Runtime activates only required managed resources instead of a default
  wildcard activation.

## 8. Publication

Non-tag builds publish to:

```text
oci://<registry>/drycc-addons/charts-testing/<repository-name>
```

Tag builds publish to:

```text
oci://<registry>/drycc-addons/charts/<repository-name>
```

Non-tag testing packages use `1.0.0`; tag packages use the tag version without
its leading `v`. Both channels package, authenticate, and push directly without
an existence check, so reruns may overwrite the same reference, consistent with
other Drycc components. A provider bundle version advances when any of its
services changes; the complete bundle is tested and released together.

Builds never edit tracked files. `DRYCC_REGISTRY` is injected only into publish
steps. Catalog OCI repository values select `charts` or `charts-testing` without
changing the package.

## 9. Verification

Every repository exposes `test-style`, `test-unit`, and `test`. Real Kubernetes
behavior also has kind E2E coverage on a dedicated `type: e2e` agent.

The reference path verifies:

- API CRD admission and lifecycle.
- Runtime health and restricted activation.
- Helm native and operator Addon creation, update, connection, and deletion.
- Controller plural handling, complete parameter replacement, and deletion
  failures.
- Ordered Workflow installation and the workflow-cli Addon journey.
- SDK and CLI test suites without changing the existing REST shape.

Cloud CI uses fakes or stubs. Live cloud acceptance requires separate explicit
authorization, an isolated account, budget control, and orphan-resource checks.
An unexecuted live acceptance is reported as blocked rather than passed.

## 10. Subsystem Design Registry

| Subsystem | Responsibility and authoritative design | Implementation status | Notes |
| --- | --- | --- | --- |
| Addon API | `api/docs/provider-contract.md` | `implemented` | CRD, schemas, conformance, admission, and lifecycle are verified. |
| Shared runtime | `runtime/docs/installation.md` | `implemented` | Crossplane, shared function, upstream provider health, restricted activation, and reinstallation are verified. |
| Helm provider | `provider-helm/docs/architecture.md` | `implemented` | Unified chart conformance plus native Generic and operator Valkey lifecycles are verified. |
| Controller integration | `controller/docs/specs/2026-07-21-addon-connection-design.md` and this document | `implemented` | Explicit plural, replacement semantics, deletion handling, and SDK/CLI compatibility are verified. |
| Workflow integration | This document and `workflow/docs/plans/2026-12-23-addon-platform.md` | `implemented` | Bundle-only source provisioning, real offline packaging, ordered installation, and the workflow-cli Generic journey are verified on kind, including a nondefault registry override. |
| AWS provider | Provider-specific service design required | `not implemented` | Initial services are not selected. |
| Alibaba Cloud provider | Provider-specific service design required | `not implemented` | Initial services and verified namespaced provider version are not selected. |
