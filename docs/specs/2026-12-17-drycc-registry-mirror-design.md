# Drycc Registry Mirror Design

## Intent

Use Drycc-operated pull-through mirrors for installation and build-time image
retrieval while preserving the distinct role of `registry.drycc.cc` as the
component publication registry. Remove dependencies on third-party mirror
allowlists and make GHCR available through the same configuration.

## Registry Roles

- `registry.drycc.cc` publishes Drycc component images. It is not the generic
  build acceleration endpoint.
- `docker.mirror.drycc.cc`, `quay.mirror.drycc.cc`, `gcr.mirror.drycc.cc`,
  `k8s.mirror.drycc.cc`, and `ghcr.mirror.drycc.cc` accelerate pulls from their
  corresponding upstream registries. The upstream registry remains the final
  fallback.

## Goals

- Prefer each Drycc mirror before its upstream registry in `configure_registry`.
- Add `ghcr.io` to the containerd mirror configuration.
- Use `oci://docker.mirror.drycc.cc/envoyproxy` for CN Envoy Gateway chart
  installation while retaining `oci://docker.io/envoyproxy` outside CN mode.
- Use `docker.mirror.drycc.cc` as the imagebuilder pack/Podman build mirror;
  do not change component publication to another registry.
- Replace the archived MinIO Client with the pinned `rclone/rclone:1.76.1`
  image for the JuiceFS bucket Job, configured entirely through environment
  variables and keeping bucket creation idempotent.
- Keep all changes covered by hermetic tests and existing live evidence.

## Non-goals

- Do not build or publish a new rclone image.
- Do not use runtime downloads or hostPath binaries in the installer.
- Do not change chart values unrelated to registry selection.
- Do not restart k3s, run the full installer, or reconfigure the production
  registry-mirror service during this change.

## Approaches

1. **Prefer Drycc mirrors with upstream fallback (chosen).** This gives one
   consistent retrieval policy and avoids third-party allowlists. It requires
   coordinated changes in `install.sh`, tests, and Envoy documentation.
2. **Use upstream registries directly (rejected).** Measured direct GHCR and
   Docker Hub pulls are unreliable in the target environment.
3. **Publish a dedicated internal rclone image (rejected).** The official
   multi-architecture image already works through `ghcr.mirror.drycc.cc`, so a
   new build and publication lifecycle would add unnecessary maintenance.

## Design

`configure_registry` lists each Drycc mirror first and its upstream registry
second. The `ghcr.io` block follows the same shape. No DaoCloud or 163 mirror
endpoints remain.

The Envoy chart URL uses the Drycc Docker mirror in CN mode. The imagebuilder
`[[registry.mirror]] location` also uses the Drycc Docker mirror because it is
strictly a pack/Podman build acceleration setting; component publication stays
on `registry.drycc.cc`.

The bucket Job uses `ghcr.io/rclone/rclone:1.76.1` and runs
`rclone mkdir rustfs:<bucket>`. Its environment defines the S3 type, provider,
endpoint, credentials from `storage-creds`, and path-style addressing. No
`MC_HOST_*` variables or host-specific mounts remain.

## Verification

- Unit tests execute `configure_registry` into a temporary file and inspect
  generated registry and Job manifests.
- The full Workflow shell suite and shell syntax checks must pass.
- Live evidence must show both Envoy charts render through
  `docker.mirror.drycc.cc` and rclone pulls and repeated bucket creation work
  through `ghcr.mirror.drycc.cc`.
- No live cluster reconfiguration is required for this change.

## Subsystem Registry

| Subsystem | Responsibility | Status |
| --- | --- | --- |
| Workflow installer | Registry selection, Envoy chart URL, imagebuilder build mirror, and rclone bucket Job | `implemented` |
| Registry mirror | Pull-through services and new-domain TLS certificates | `no change required` |
| Imagebuilder | Build-time mirror configuration consumed by pack/Podman builds | `implemented` |
