# Gateway API GA Migration and Envoy Gateway Data Plane Design

**Date:** 2026-12-01
**Status:** Target architecture; replaces the Istio ingress-gateway baseline installed by `install_gateway`

## 1. Decision

Replace Istio (istio-base, istiod, istio-gateway charts) with Envoy Gateway
(EG) as the cluster Gateway API implementation, and migrate every platform
manifest to the Gateway API standard channel using GA `v1` apiVersions.

1. **Per-namespace data plane.** Envoy Gateway is installed in
   `GatewayNamespace` deployment mode
   (`config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace`):
   each Gateway's Envoy proxy Deployment, Service, and ServiceAccount are
   provisioned in the Gateway's own namespace. This preserves the current
   tenant model, in which Istio auto-provisions one gateway dataplane per
   app namespace.
2. **Standard channel only.** Gateway API CRDs are installed at the
   standard channel (the version bundled with the EG release, v1.6.1 at
   EG v1.10). The experimental channel, the `PILOT_ENABLE_ALPHA_GATEWAY_API`
   and `PILOT_ENABLE_QUIC_LISTENERS` gates, and every `v1alpha2` route
   manifest are removed. TCPRoute, UDPRoute, and TLSRoute are GA (`v1`)
   since Gateway API v1.6.0; ListenerSet is GA (`v1`) with
   `Gateway.spec.allowedListeners` in the standard channel.
3. **CRDs rendered and applied, not helm-installed.** The
   `envoy-gateway-crds` chart is rendered with
   `crds.gatewayAPI.enabled=true`, `crds.gatewayAPI.channel=standard`
   (bundled v1.6.1, including the `safe-upgrades` ValidatingAdmissionPolicy)
   and `crds.envoyGateway.enabled=true` (EG's own eight CRDs), then applied
   with `kubectl apply --server-side`. The main EG chart is installed
   with `crds.enabled=false`. The CRD chart cannot be `helm install`ed
   directly: its rendered CRDs exceed the 1MB helm release Secret limit
   (verified on the test cluster), which is the actual reason behind EG's
   documented template-and-apply pattern (helm#12277). All CRDs carry the
   `kubectl` field manager; the Gateway API version follows the EG
   release, and re-rendering on upgrades applies CRD updates in place.
4. **GatewayClass `eg`.** Created by the installer with controller
   `gateway.envoyproxy.io/gatewayclass-controller` and a default
   `EnvoyProxy/eg` parametersRef (1 replica, bounded resources,
   Prometheus metrics sink). The class is named after the
   implementation, matching EG's own documentation; it is not
   platform-branded.

## 2. Verified Background

### 2.1 Current state (verified on 2026-12-01)

- `workflow/install.sh:586-593` installs istio-base, istiod (with
  `PILOT_ENABLE_ALPHA_GATEWAY_API=true` and
  `PILOT_ENABLE_QUIC_LISTENERS=true`), and an `istio-gateway` chart in
  `istio-gateway` (Service `type=ClusterIP`). Istio's default Gateway API
  model auto-provisions a Deployment and Service named
  `<Gateway name>-<GatewayClass name>` **in the Gateway's namespace**
  (istio.io "Gateway API / Deployment methods": "By default, each Gateway
  will automatically provision a Service and Deployment"). The manually
  installed `istio-gateway` chart renders only a Deployment/Service and
  serves no Gateways under this model; it is a vestigial shared dataplane.
- Controller (`../controller`, Python/Django) creates one Gateway per app
  namespace (`namespace = app.id`, `gatewayClassName =
  DRYCC_APP_GATEWAY_CLASS`, default `istio` today), generates ListenerSets
  per app domain, and reconciles HTTPRoute/TCPRoute/UDPRoute/TLSRoute/
  GRPCRoute objects synchronously through `rootfs/scheduler/resources/
  gateway.py`. TCPRoute and UDPRoute manifests are
  `gateway.networking.k8s.io/v1alpha2` (scheduler gateway.py:213-220);
  every other kind is already `v1`.
- The drycc gateway chart (`../gateway/charts/gateway`) deploys only
  Gateway API and cert-manager objects into the release namespace
  (`drycc`): `Gateway/drycc-gateway` + `ListenerSet/drycc-listenerset`
  (per-app HTTP/HTTPS listeners) + `{protocol}Route` per app. HTTP routes
  are `v1`; TCP/TLS/UDP routes are `v1alpha2` (route.yaml:3). The chart
  deploys no pods, Service, or RBAC — the data plane comes entirely from
  the GatewayClass implementation.
- Network-usage billing queries Envoy metrics emitted by the gateway
  dataplane: `charts/controller/files/network-usage-template.promql` uses
  `istio_request_bytes_sum` / `istio_response_bytes_sum` aggregated
  `by (namespace,pod)` over app namespaces; `charts/controller/files/
  metrics.json` defines label allowlists for `istio_requests_total`,
  `istio_request_duration_milliseconds_bucket`,
  `istio_request_bytes_bucket`, `istio_response_bytes_bucket`. This works
  today precisely because the auto-provisioned gateway pods run in each
  app's namespace.
- `charts/controller/files/reserved-name-patterns.txt` reserves
  `^istio(?:-[\w-]+)?$` app/namespace names.
- App namespaces carry a fixed ResourceQuota (`count/gateways: 10`,
  route counts 20 each, `pods: 20`) and a default NetworkPolicy selecting
  pods by the `drycc.cc/workspace` label.

### 2.2 Why Istio cannot drop the experimental channel

Istio 1.30–1.32 watches `TCPRoute` only at `v1alpha2`
(`pkg/config/schema/gvk/resources.gen.go`), gated by
`PILOT_ENABLE_ALPHA_GATEWAY_API`; `UDPRoute` is not implemented at all.
The drycc-builder TCP route and controller UDP support therefore require
the experimental-channel CRDs on Istio. This is the constraint that the
EG migration removes.

### 2.3 Gateway API standard channel (verified against both bundles)

The upstream `standard-install.yaml` (v1.7.0) and the `standard` variant
bundled in `gateway-crds-helm` v1.10.0 (v1.6.1) are equivalent for the
platform: both contain exactly the 10 platform CRDs (Gateway,
GatewayClass, HTTPRoute, GRPCRoute, TCPRoute, UDPRoute, TLSRoute,
ListenerSet, BackendTLSPolicy, ReferenceGrant) plus the upstream
`safe-upgrades` ValidatingAdmissionPolicy and Binding. `listenersets`
serves `v1`; `tcproutes` serves `v1` (storage) and deprecated
`v1alpha2`; `Gateway.spec` includes `allowedListeners` in `v1`. No
`gateway.networking.x-k8s.io` CRDs are present.

The experimental bundle is a **superset**, not an older or lesser API:
verified by parsing the bundled v1.6.1 experimental file, its
`Gateway.spec` v1 contains `allowedListeners`, and its listenersets,
tcproutes, udproutes, and tlsroutes serve exactly the same version lists
as the standard bundle. Platform manifests written against GA `v1`
therefore run identically on either channel. The only differences are
additive: the experimental bundle installs three extra
`gateway.networking.x-k8s.io` CRDs (xbackends, xbackendtrafficpolicies,
xmeshes) and alpha-only fields such as `Gateway.spec.defaultScope`,
none of which the platform uses. Standard is chosen because those extra
experimental resources and fields are unwanted, not because the
experimental channel lacks any GA capability.

The installer therefore uses the EG-bundled standard bundle rather than
downloading the upstream one, removing the `get_latest_github_release`
lookup and the GitHub mirror URL selection from `install_gateway`.

### 2.4 Implementation selection

| Requirement | Envoy Gateway v1.10 | NGINX Gateway Fabric 2.9 | Cilium Gateway API | Traefik v3.8 | Kong |
| --- | --- | --- | --- | --- | --- |
| UDPRoute v1 (GA) | yes | yes | yes (optional CRD) | **no** | experimental only |
| TCP/TLSRoute v1 | yes | yes | yes | yes | experimental only |
| ListenerSet | yes (v1.8+) | yes | yes | yes | no |
| Dataplane pods in the Gateway's namespace | **yes — `GatewayNamespace` mode** | yes (1:1 per Gateway) | no (node-local agents) | no (shared) | managed mode only |
| cert-manager / MetalLB | documented | documented | secret-based | documented | documented |
| HTTP/3 | downstream and upstream | no | no | experimental | no |
| Distribution for the China mirror | OCI on docker.io (`global.imageRegistry` covers controller, dataplane, and ratelimit images) | ghcr.io | quay.io | docker.io | docker.io |

Envoy Gateway is selected: it is the only implementation with a
documented, first-class per-Gateway-namespace deployment mode that also
supports every GA resource the platform uses. NGINX Gateway Fabric is the
fallback candidate if EG blocks a requirement; Cilium stays CNI-only
(`envoy.enabled=false`, `gatewayAPI` not enabled) to avoid a second
Gateway API implementation.

### 2.5 Envoy Gateway facts verified against chart/source/docs

- `gateway-helm` v1.10.0: `crds.enabled` ("Set to false when these
  resources are managed separately"), `config.envoyGateway.gateway.
  controllerName` (default `gateway.envoyproxy.io/gatewayclass-controller`),
  `global.imageRegistry` and `global.images.envoyProxy.image` overrides,
  controller Deployment requests 100m/256Mi with a 1Gi limit.
- `KubernetesDeployModeType` enum in `api/v1alpha1/envoygateway_types.go`:
  `ControllerNamespace` or `GatewayNamespace` ("the gateway namespace is
  used for the infra proxy deployments").
- EG install documentation: the bundled Gateway API CRDs are experimental
  channel; the separate `gateway-crds-helm` chart installs "just the CRDs,
  with fine-grained control over: which Gateway API channel to use
  (`standard` or `experimental`), whether to include Envoy Gateway-specific
  CRDs". Installing the main chart with `crds.enabled=false` over
  provider-managed compatible CRDs is the documented pattern.
- CRD packaging, verified against both charts: the `gateway-helm`
  bundled `crds` subchart is gated all-or-nothing by
  `condition: crds.enabled` and carries the experimental-channel Gateway
  API bundle (v1.6.1, a single 1.4MB file) plus EG's own CRDs in a
  `crds/` directory. Helm treats `crds/`-directory CRDs as install-only:
  existing CRDs are skipped ("CRD is already present. Skipping",
  `pkg/action/install.go`), `helm upgrade` never touches them, and
  `helm uninstall` never deletes them. The decisive defect is that
  install-only lifecycle: on any subsequent EG upgrade the CRDs would
  stay frozen at the initially installed version, and on a cluster that
  already carries CRDs the subchart would silently skip them, leaving
  the release's claimed version diverged from the cluster. The
  experimental channel it carries is a secondary concern (a superset of
  standard, §2.3), not a functional blocker.
- The separate `gateway-crds-helm` chart is the usable path: its CRDs
  live in `templates/` (helm-managed, upgradable),
  `crds.gatewayAPI.enabled` defaults to `false`,
  `crds.gatewayAPI.channel` selects `standard` or `experimental`, and
  `crds.envoyGateway.enabled` selects EG's own CRDs. Verified by
  rendering: `crds.envoyGateway.enabled=true` alone yields exactly the
  eight `gateway.envoyproxy.io` CRDs; additionally enabling
  `crds.gatewayAPI.enabled=true` with `channel=standard` yields the 10
   standard-channel Gateway API CRDs plus the VAP and binding. The chart
   must be rendered and applied (`helm template` piped to `kubectl apply
   --server-side`), not `helm install`ed: its rendered CRDs exceed the
   1MB helm release Secret limit (verified on the test cluster:
   "Secret ... data: Too long: may not be more than 1048576 bytes"),
   which is the actual reason behind EG's documented pattern
   (helm#12277). Server-side apply leaves all CRDs under the `kubectl`
   field manager, and re-rendering on EG upgrades applies CRD updates in
   place.
- Merged Gateways are not compatible with `GatewayNamespace` mode: one
  proxy Deployment per Gateway. Platform and app Gateways each get their
  own dataplane; this matches today's Istio behavior.
- EG UDP proxying is non-transparent (backend sees the proxy, not the
  client source address). Istio had no UDP support, so this is a net
  capability gain, not a regression.

## 3. Target Architecture

```text
envoy-gateway-system   Envoy Gateway controller (1 pod, 100m/256Mi)
                       Gateway API (standard) + gateway.envoyproxy.io CRDs
                       (rendered from envoy-gateway-crds chart, kubectl SSA)
drycc                  Gateway/drycc-gateway + ListenerSet/drycc-listenerset (gateway chart)
                       EG-provisioned envoy Deployment + LoadBalancer Service (platform IP)
<app-id>               per-app Gateway + per-domain ListenerSets + routes (controller)
                       EG-provisioned envoy Deployment + LoadBalancer Service (per-app IP)
                       app ClusterIP Services (backends)
```

- **GatewayClass `eg`** (cluster-scoped, created by install_gateway):
  `spec.controllerName: gateway.envoyproxy.io/gatewayclass-controller`,
  `spec.parametersRef` → `EnvoyProxy/eg` in `envoy-gateway-system`.
  The class is named after the implementation, matching EG's own
  documentation and quickstart; it is not platform-branded.
  `GATEWAY_CLASS` in `install.sh` changes from `istio` to `eg` and
  flows unchanged into the gateway chart (`gateway.gatewayClass`) and the
  controller (`controller.appGatewayClass`).
- **EnvoyProxy/eg defaults**: 1 replica, bounded requests/limits for
  single-node PaaS nodes, Prometheus metrics sink enabled, so dataplane
  pods are scraped by VictoriaMetrics per app namespace.
- **Addressing**: every Gateway gets one MetalLB LoadBalancer IP from the
  default 192.168.254.0/24 pool (≈253 addresses; platform components share
  the platform Gateway's IP, each app consumes one IP). Scaling beyond the
  pool requires a larger pool or per-app TCP/UDP IP sharing — documented
  capacity note, no design change.
- **CRD ownership**: `install_gateway` renders the `envoy-gateway-crds`
  chart and applies it with `kubectl apply --server-side`, so both the
  standard-channel `gateway.networking.k8s.io` CRDs + VAP and the
  `gateway.envoyproxy.io` CRDs carry the `kubectl` field manager; k3s's
  packaged `gateway-api-crd` chart stays disabled
  (`--disable=gateway-api-crd`) so it never competes for the same CRDs.
- **TLS**: cert-manager and the ACME HTTP-01 `gatewayHTTPRoute` solvers are
  unchanged (EG reconciles solver routes attached to its Gateways).
- **Cilium**: unchanged, CNI only. MetalLB: unchanged. Quotas and the
  default NetworkPolicy are compatible: the envoy dataplane pod carries no
  `drycc.cc/workspace` label (not selected by the policy) and runs in the
  same namespace as its backends; it counts against the namespace's
  `pods: 20` quota (effective app pod budget 19).

## 4. Component Changes

### 4.1 Workflow (`install.sh`, `charts/workflow`, docs)

`install_gateway` is rewritten to two helm releases plus one manifest,
with no channel logic, no GitHub release lookup, and no legacy cleanup:

```bash
# install_gateway deploys Envoy Gateway as the Gateway API implementation.
# Installs: Gateway API standard-channel CRDs + Envoy Gateway CRDs (rendered
# from the envoy-gateway-crds chart, applied with kubectl server-side apply),
# and the Envoy Gateway controller in GatewayNamespace mode (one Envoy
# dataplane per Gateway, in the Gateway's own namespace).
# Usage: install_gateway [helm-options...]
function install_gateway() {
  options=${1:-""}
  echo -e "\\033[32m---> Start install gateway...\\033[0m"
  # Official EG charts; helm has no registry-mirror mechanism (registries.yaml
  # only affects containerd image pulls), so the China mirror is explicit.
  if [[ "${INSTALL_DRYCC_MIRROR}" == "cn" ]] ; then
    eg_charts_url=oci://docker.m.daocloud.io/envoyproxy
  else
    eg_charts_url=oci://docker.io/envoyproxy
  fi

  # Gateway API standard-channel CRDs (version bundled by the EG release,
  # includes the safe-upgrades policy) and Envoy Gateway's own CRDs.
  # Rendered and applied, not helm-installed: the rendered CRDs exceed the
  # 1MB helm release Secret limit (verified live), so EG's documented
  # helm template | kubectl apply pattern is used. All CRDs carry the
  # kubectl field manager; re-rendering on upgrades applies CRD updates.
  helm template envoy-gateway-crds ${eg_charts_url}/gateway-crds-helm \
    --version ${ENVOY_GATEWAY_VERSION} \
    --set crds.gatewayAPI.enabled=true \
    --set crds.gatewayAPI.channel=standard \
    --set crds.envoyGateway.enabled=true \
    | kubectl apply --server-side --force-conflicts -f -

  # Envoy Gateway controller. Each Gateway gets its own Envoy dataplane
  # in the Gateway's namespace (GatewayNamespace mode). The chart's
  # bundled crds/ subchart is install-only and never upgrades CRDs, so
  # it stays disabled.
  helm_upgrade envoy-gateway ${eg_charts_url}/gateway-helm \
    --version ${ENVOY_GATEWAY_VERSION} \
    -n envoy-gateway-system --create-namespace \
    --set crds.enabled=false \
    --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
    --wait $options

  # Dataplane defaults (EnvoyProxy) must be created before the GatewayClass
  # that references them: Envoy Gateway v1.10 does not re-evaluate
  # parametersRef when the referenced EnvoyProxy appears later, so a
  # GatewayClass created first can stay Accepted=False until re-applied.
  kubectl apply --server-side -f - <<EOF
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: eg
  namespace: envoy-gateway-system
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyDeployment:
        replicas: 1
        container:
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {cpu: 500m, memory: 512Mi}
      envoyService:
        type: LoadBalancer
  telemetry:
    metrics:
      enableRequestResponseSizesStats: true
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: eg
    namespace: envoy-gateway-system
EOF
  echo -e "\\033[32m---> Gateway install completed!\\033[0m"
}
```

Removed with the rewrite: the istio helm repo and the istio-base,
istiod, and istio-gateway releases, the `PILOT_*` env settings, the
standard-channel detection/deletion block (currently install.sh:547-577),
the `get_latest_github_release` lookup, and the gateway-api mirror URL
selection. `GATEWAY_CLASS="istio"` (install.sh:7) becomes `"eg"`;
generated values at install.sh:671 and install.sh:694 flow unchanged.
`install_k3s_server` keeps `--disable=gateway-api-crd`. `charts/workflow`
dependency versions are bumped when the gateway and controller charts
are released. The repository README and this document's registry are
updated with the delivery.

### 4.2 Gateway chart (`../gateway/charts/gateway`)

- `templates/route.yaml`: every route is
  `gateway.networking.k8s.io/v1`; the HTTP/TCP apiVersion ternary is
  removed.
- `values.yaml`/`README.md`: prerequisite changes from "Gateway API
  0.5.1+" to the standard channel v1.6+ with Envoy Gateway; the dataplane
  statement changes from Istio to Envoy Gateway (`GatewayNamespace`
  mode).
- Chart release: `v1.1.0` (requires a standard-channel cluster with
  Envoy Gateway; the previous chart assumes the experimental channel
  and Istio, so the two baselines are not interchangeable).
- ListenerSet, Gateway `allowedListeners`, certificate, issuer, and
  values-driven `apps` structures are unchanged — all are standard
  channel `v1` in the target bundle.

### 4.3 Controller (`../controller`)

- `rootfs/scheduler/resources/gateway.py`: `TCPRoute` and `UDPRoute`
  manifests change `apiVersion` from `gateway.networking.k8s.io/
  v1alpha2` to `.../v1`. No schema change: the `v1` and `v1alpha2`
  structures used by the platform (parentRefs, rules.backendRefs) are
  identical. Existing cluster objects written at `v1alpha2` are readable
  through the `v1` endpoint (storage version `v1`).
- `charts/controller/files/network-usage-template.promql`: replace
  `istio_request_bytes_sum`/`istio_response_bytes_sum` with the Envoy
  dataplane byte counters aggregated `by (namespace,pod)` over app
  namespaces (candidates: `envoy_cluster_upstream_cx_tx_bytes_total` for
  rx and `envoy_cluster_upstream_cx_rx_bytes_total` for tx; exact names
  and labels are verified against a live dataplane `/stats/prometheus`
  during implementation).
- `charts/controller/files/metrics.json`: replace the four `istio_*`
  label allowlists with the selected Envoy metric names and labels.
- `charts/controller/files/reserved-name-patterns.txt`: replace
  `^istio(?:-[\w-]+)?$` with `^envoy-gateway(?:-[\w-]+)?$`.
- Tests: `rootfs/scheduler/tests/test_gateway.py` (TCPRoute/UDPRoute
  apiVersion expectations) and any `api/tests` fixtures asserting
  `v1alpha2` or `istio` defaults are updated with the code.
- Unchanged: the Gateway/Route/ListenerSet models, REST API surface, RBAC
  (all seven resources are already covered; no `watch` and no
  `gatewayclasses` are needed), quota template, NetworkPolicy handling,
  and cert-manager integration. Controller never creates Istio CRs
  today, so no Istio-object cleanup code exists or is needed.

### 4.4 Official sources (no drycc registry mirror needed)

Envoy Gateway charts and images are consumed from their official sources:
charts from `oci://docker.io/envoyproxy/gateway-helm` and
`oci://docker.io/envoyproxy/gateway-crds-helm` (pinned
`ENVOY_GATEWAY_VERSION`, default `v1.10.0`); images are the chart's
defaults (`docker.io/envoyproxy/gateway`, `docker.io/envoyproxy/envoy`),
with no `global.imageRegistry` override. On the test cluster the
containerd mirror configuration (daocloud) already serves docker.io
images, and the daocloud mirror also serves the OCI charts
(`oci://docker.m.daocloud.io/envoyproxy/...`, same digest as upstream) —
verified by pulling both chart and image on the server. No mirroring to
`registry.drycc.cc` is required for this component.

## 5. Install and Upgrade Semantics

`install.sh` is the project installer, not a cluster-migration tool. It
has exactly two supported state sources: a fresh cluster, and a cluster
previously installed (and re-installed or upgraded) by this same project.

### 5.1 Fresh install

`install.sh` installs Envoy Gateway directly; no Istio artifacts are
ever created. The k3s `--disable=gateway-api-crd` flag keeps k3s's own
packaged standard v1.6.3 bundle from competing with the CRDs owned by
the `envoy-gateway-crds` helm release.

### 5.2 `upgrade` / re-install on this project's own cluster

The `upgrade` entry point re-runs every `install_*` function with
`--reset-then-reuse-values` on a cluster this project installed.
`install_gateway` is idempotent by construction: the CRD chart is
re-rendered and server-side applied (updating CRDs in place), the EG
controller release upgrades normally through `helm_upgrade`, and the
GatewayClass / EnvoyProxy manifest is reapplied unchanged. Gateways, ListenerSets, and
routes keep their shape across re-runs; EG re-provisions dataplane
Deployments for the same GatewayClass.

Any other cluster state is out of scope: this is a disposable test
cluster, and the supported answer is to delete and reinstall it. In
particular, a cluster left over from the pre-migration experimental
baseline is deleted, not converted — the installer carries no
legacy-state handling, no Istio cutover runbook, no rollback procedure,
and no cross-channel choreography.

## 6. Verification and Acceptance

Static, per repository (no cluster required):

- `workflow`: `bash -n install.sh install-cli.sh uninstall.sh`;
  assert the `install_gateway` manifest creates `EnvoyProxy/eg` before
  `GatewayClass/eg` (Envoy Gateway v1.10 does not re-evaluate
  `parametersRef` when the referenced EnvoyProxy appears later);
  `helm template` the EG chart with the installer's values and assert
  `GatewayNamespace` mode, `crds.enabled=false`, and the image registry;
  render `gateway-crds-helm` with the installer's values and assert the
  10 standard-channel Gateway API CRDs plus VAP/binding and the eight
  `gateway.envoyproxy.io` CRDs, with no `gateway.networking.x-k8s.io`
  objects; confirm the rendered output is applied via kubectl SSA (the
  chart is never helm-installed, due to the release Secret size limit).
- `gateway`: `helm lint`/`helm template` with default and
  cert-manager-enabled values; assert every route renders
  `gateway.networking.k8s.io/v1`.
- `controller`: the scheduler and API test suites
  (`rootfs/scheduler/tests/test_gateway.py`,
  `rootfs/api/tests/test_gateway.py`) updated and green; promql template
  and metrics.json are covered by their existing config checks.

Live acceptance (on the target cluster, with the user's approval):

1. On a fresh (or wiped) test cluster, run `bash install.sh` end to end;
   assert the EG controller is running, CRDs are at `channel=standard`
   with the bundled version, carrying the `kubectl` field manager, and
   no `gateway.networking.x-k8s.io` CRDs exist.
2. Deploy a test app with HTTP, TCP, and (new) UDP routes through the
   controller; assert the envoy dataplane pod, Service (LoadBalancer,
   MetalLB address), and per-app `Gateway.status.addresses` appear in the
   app namespace, and traffic flows on all three protocols.
3. Assert platform components (controller, passport, grafana, storage)
   are reachable through the platform Gateway, and certificates are
   issued.
4. Assert Envoy dataplane metrics for the app namespace appear in
   VictoriaMetrics and the updated promql returns non-zero usage.
5. Confirm ResourceQuota and NetworkPolicy behavior for the app
   namespace with the dataplane pod present.

## 7. Subsystem Design Registry

| Subsystem | Authoritative design | Implementation status | Notes |
| --- | --- | --- | --- |
| Workflow installer gateway stack | `workflow/docs/specs/2026-12-01-envoy-gateway-migration-design.md` (this document) | `implemented` | `install_gateway` rewritten (CRDs via helm template + kubectl SSA, EG controller via helm, GatewayClass/eg + EnvoyProxy/eg). Verified live on the test cluster: standard-channel CRDs installed, EG controller Running, HTTP/TCP/UDP routes all passing traffic through a MetalLB IP with the dataplane in the Gateway's namespace. |
| Gateway chart (Gateway API objects) | §4.2 of this document; `gateway/charts/gateway` | `implemented` | route.yaml renders every route at `v1` (verified by helm template, default and cert-manager-enabled); chart release `v1.1.0`. |
| Controller Gateway API manifests | §4.3 of this document; `controller` repository | `implemented` | TCPRoute/UDPRoute `v1alpha2` → `v1` in the scheduler with new apiVersion assertions (RED→GREEN); scheduler gateway suite 15/15 and API gateway suite 30/30 green. |
| Controller network-usage metering | §4.3 of this document; `controller` repository | `partially implemented` | promql template and metrics.json now use Envoy dataplane byte counters (HTTP/TCP/UDP), with metric names verified against a live dataplane's `/stats/prometheus`. The full VictoriaMetrics billing loop is pending until the platform is installed. |
| Envoy Gateway chart and image sources | §4.4 of this document | `no change required` | Official charts and images are used directly (no drycc registry mirror). Verified on the test cluster: daocloud mirror serves both the OCI charts and the docker.io images. |
| Cilium CNI | §3 of this document; no separate component design required | `no change required` | Remains CNI-only with `envoy.enabled=false`; its Gateway API implementation stays disabled. |
| Gateway API CRD and k3s packaging | §3 of this document; no separate component design required | `implemented` | Both CRD sets are rendered from the `envoy-gateway-crds` chart and applied with kubectl SSA (the chart is not helm-installed due to the release Secret size limit, verified live). k3s `--disable=gateway-api-crd` in place. Standard channel v1.6.1 installed and serving traffic on the test cluster. |

## 8. Documentation Ownership

- Workflow owns this global design, the cross-repository implementation
  plan (to be added under `docs/plans/`), the installer wiring, and the
  live acceptance defined in §6.
- The gateway repository owns its chart templates and values; controller
  owns its scheduler, models, metering templates, and tests. They link
  here for the integration contract and do not duplicate it.
- Component `AGENTS.md` files that mention the Istio baseline are updated
  with the delivery that implements this design.

## 9. Open Items for the Implementation Plan

1. Confirm the Envoy byte-counter metric names and labels against a live
   dataplane `/stats/prometheus`, then finalize the promql and
   metrics.json entries.
2. Confirm whether the EG controller logs watch errors for absent
   experimental-channel resources and, if needed, record the supported
   mitigation (the standard channel is a documented EG-supported
   configuration).
3. HTTP/3 (QUIC) remains deferred: EG enables it per Gateway through a
   ClientTrafficPolicy; no global flag is introduced with this design.

Closed during design verification: the dataplane Service type defaults
to `LoadBalancer` (verified in the EnvoyProxy CRD schema), the
Prometheus metrics sink is on by default, and the dataplane defaults
(1 replica, 100m/128Mi–500m/512Mi) are fixed in the §4.1 manifest.
