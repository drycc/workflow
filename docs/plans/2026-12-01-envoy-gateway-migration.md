# Envoy Gateway Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the Istio ingress stack with Envoy Gateway (GatewayNamespace mode) and move every platform Gateway API manifest to standard-channel GA `v1`.

**Architecture:** One helm release `envoy-gateway-crds` owns all CRDs (Gateway API standard channel + EG's own); a second release `envoy-gateway` runs the controller with `crds.enabled=false`. Each Gateway (platform or per-app) gets its own Envoy dataplane Deployment in the Gateway's namespace. `GATEWAY_CLASS=eg` flows into the gateway chart and the controller's `appGatewayClass`.

**Tech Stack:** bash installer, Helm charts, Python/Django controller with a requests-based scheduler.

**Spec:** `docs/specs/2026-12-01-envoy-gateway-migration-design.md`

## Global Constraints

- Gateway API: **standard channel only**, version bundled by the EG release (v1.6.1 at EG v1.10). No `gateway.networking.x-k8s.io` CRDs, no experimental channel, no `PILOT_*` gates.
- All route manifests use `gateway.networking.k8s.io/v1` (HTTPRoute, TCPRoute, UDPRoute, TLSRoute, GRPCRoute).
- CRD ownership: exactly one helm release, `envoy-gateway-crds`, owns both CRD sets; the main EG chart is installed with `crds.enabled=false`. Never re-enable the bundled subchart (`crds/` directory = install-only, never upgraded, never deleted).
- `GATEWAY_CLASS="eg"` (named after the implementation, not platform-branded).
- The cluster is a disposable test cluster. The installer supports only two states: fresh cluster, or a cluster installed by this same project (idempotent re-run / `upgrade`). No legacy cleanup, no Istio cutover, no rollback logic.
- Per-app dataplane pods run in the app namespace (GatewayNamespace mode). ResourceQuota `pods: 20` accommodates one dataplane pod; the default NetworkPolicy does not select dataplane pods.
- Do not run `install.sh`/`uninstall.sh` against a real cluster without the user's explicit request (AGENTS.md).
- Chart URL convention in install.sh: `$PROXY_CHARTS_URL/<chart-name>` (`oci://registry.drycc.cc/charts-testing` by default).

## Review Focus

1. **Stale `apiVersion` left in a route subclass** — a later reader would expect every route kind to be `v1`; pinned by the new manifest assertions in Task 2.
2. **Network-usage metering silently reporting zero** after the metric swap (wrong metric name or label) — the spec requires non-zero usage; pinned by Task 3's live-metric verification step.
3. **Dataplane Service not getting an external IP** (MetalLB) — the platform gateway must be reachable; pinned by Task 4's render assertion plus Task 6's live check.
4. **A second CRD owner appearing** (bundled subchart left enabled, or k3s's `gateway-api-crd` not disabled) — pinned by Task 4's render assertion and the Task 6 managedFields check.
5. **`upgrade` re-run breaking idempotency** (the installer's built-in re-entry path) — pinned by Task 4's idempotency step (re-render/re-run diff, no channel logic).

---

### Task 1: gateway chart — all routes GA v1

**Files:**
- Modify: `../gateway/charts/gateway/templates/route.yaml:3`
- Modify: `../gateway/charts/gateway/Chart.yaml` (version `v1.0.0` → `v1.1.0`)
- Modify: `../gateway/charts/gateway/values.yaml` (comment), `../gateway/README.md` (prerequisite + dataplane statement)

**Interfaces:**
- Produces: chart `gateway` v1.1.0 rendering every `{protocol}Route` at `gateway.networking.k8s.io/v1`; `gatewayClass` value semantics unchanged (supplied by install.sh).

- [ ] **Step 1: Failing render assertion**

```bash
cd ../gateway && helm template g charts/gateway \
  --set gatewayClass=eg \
  --set global.platformDomain=example.com > /tmp/gw-before.yaml
grep -A1 '^kind: .*Route' /tmp/gw-before.yaml | grep -c 'v1alpha2'   # currently > 0 (fails the goal)
```

- [ ] **Step 2: Edit route.yaml** — replace the apiVersion line

`apiVersion: gateway.networking.k8s.io/{{ if (eq $app.protocol "HTTP") }}v1{{ else }}v1alpha2{{ end }}`
becomes
`apiVersion: gateway.networking.k8s.io/v1`

- [ ] **Step 3: Verify all routes are v1**

```bash
helm template g charts/gateway --set gatewayClass=eg \
  --set global.platformDomain=example.com > /tmp/gw-after.yaml
grep -c 'gateway.networking.k8s.io/v1alpha2' /tmp/gw-after.yaml   # expect 0
python3 - <<'EOF'
import yaml
docs=[d for d in yaml.safe_load_all(open('/tmp/gw-after.yaml')) if d]
routes=[d for d in docs if d['kind'].endswith('Route')]
assert routes and all(d['apiVersion']=='gateway.networking.k8s.io/v1' for d in routes), routes
print('OK:', [(d['kind'], d['metadata']['name']) for d in routes])
EOF
```
Expected: `OK:` list including TCPRoute drycc-builder and HTTPRoutes, all v1. Also render once with `--set global.certManagerEnabled=true` to confirm no regression.

- [ ] **Step 4: Docs + version bump** — README prerequisite becomes "Gateway API standard channel v1.6+ with Envoy Gateway (GatewayNamespace mode)"; Chart.yaml `version: v1.1.0`.

- [ ] **Step 5: Commit** in `../gateway`

```bash
cd ../gateway && git add charts/gateway README.md && \
git commit -m "feat: use Gateway API GA v1 routes (Envoy Gateway migration)"
```

---

### Task 2: controller scheduler — TCPRoute/UDPRoute to v1

**Files:**
- Modify: `../controller/rootfs/scheduler/resources/gateway.py:215,220`
- Test: `../controller/rootfs/scheduler/tests/test_gateway.py` (add apiVersion assertions)

**Interfaces:**
- Consumes: nothing from Task 1 (independent).
- Produces: `TCPRoute.api_version == UDPRoute.api_version == 'gateway.networking.k8s.io/v1'`; `Route.manifest()` (unchanged signature: `manifest(namespace, name, parent_refs, rules, **kwargs)`) emits that apiVersion.

- [ ] **Step 1: Write failing tests** — add to `test_gateway.py`, inside the existing `TCPRouteTest` and `UDPRouteTest` classes respectively:

```python
    def test_tcp_route_uses_ga_v1(self):
        manifest = self.scheduler.tcproutes.manifest(
            "test-tcp-route", "test-tcp-route", parent_refs={}, rules={})
        self.assertEqual(manifest["apiVersion"], "gateway.networking.k8s.io/v1")
        self.assertEqual(manifest["kind"], "TCPRoute")

    def test_udp_route_uses_ga_v1(self):
        manifest = self.scheduler.udproutes.manifest(
            "test-udp-route", "test-udp-route", parent_refs={}, rules={})
        self.assertEqual(manifest["apiVersion"], "gateway.networking.k8s.io/v1")
        self.assertEqual(manifest["kind"], "UDPRoute")
```

- [ ] **Step 2: Run to verify they fail**

```bash
cd ../controller/rootfs && python -m pytest scheduler/tests/test_gateway.py -k "ga_v1" -v
```
Expected: FAIL — `AssertionError: 'gateway.networking.k8s.io/v1alpha2' != 'gateway.networking.k8s.io/v1'`

- [ ] **Step 3: Edit gateway.py** — in class `TCPRoute` and class `UDPRoute`, change `api_version = 'gateway.networking.k8s.io/v1alpha2'` to `api_version = 'gateway.networking.k8s.io/v1'`.

- [ ] **Step 4: Run the full scheduler gateway suite**

```bash
cd ../controller/rootfs && python -m pytest scheduler/tests/test_gateway.py -v
```
Expected: all PASS (new assertions + existing patch/delete tests).

- [ ] **Step 5: Run the API gateway tests** (regression)

```bash
cd ../controller/rootfs && python -m pytest api/tests/test_gateway.py -v
```
Expected: PASS (no apiVersion assertions existed; model behavior unchanged).

- [ ] **Step 6: Commit** in `../controller`

```bash
cd ../controller && git add rootfs/scheduler/resources/gateway.py rootfs/scheduler/tests/test_gateway.py && \
git commit -m "feat: serve TCPRoute/UDPRoute at Gateway API GA v1"
```

---

### Task 3: controller — network-usage metering and reserved names

**Files:**
- Modify: `../controller/charts/controller/files/network-usage-template.promql`
- Modify: `../controller/charts/controller/files/metrics.json` (four `istio_*` entries)
- Modify: `../controller/charts/controller/files/reserved-name-patterns.txt` (`^istio(?:-[\w-]+)?$` → `^envoy-gateway(?:-[\w-]+)?$`)
- Test: `../controller/rootfs/api/tests/test_cert_manager.py` and any config/template checks remain green.

**Interfaces:**
- Produces: `network-usage-template.promql` returns rx/tx byte rates `by (namespace,pod)` over app namespaces using Envoy dataplane metrics; `metrics.json` allowlists the same metric names. Metric names are finalized against a live dataplane in the verification step below.

- [ ] **Step 1: Choose and pin the Envoy metrics.** Candidate byte counters (verify against a live dataplane's `/stats/prometheus`; see Task 6): `envoy_http_downstream_cx_rx_bytes_total` / `envoy_http_downstream_cx_tx_bytes_total` for HTTP and `envoy_tcp_downstream_cx_rx_bytes_total` / `envoy_tcp_downstream_cx_tx_bytes_total` for L4. If EG's default metrics subset does not include them, enable them through the `EnvoyProxy/eg` telemetry settings (Task 4 manifest already sets `enableRequestResponseSizesStats: true`); do not invent names.

- [ ] **Step 2: Rewrite network-usage-template.promql**, preserving the rx/tx shape and the `{{namespaces}}` / `{{duration}}` template variables:

```promql
label_replace(
  sum(increase(<rx_metric>{namespace=~"{{namespaces}}"}[{{duration}}])) by (namespace,pod),
  "direction", "rx", "", ""
)
or
label_replace(
  sum(increase(<tx_metric>{namespace=~"{{namespaces}}"}[{{duration}}])) by (namespace,pod),
  "direction", "tx", "", ""
)
```

- [ ] **Step 3: Update metrics.json** — remove the four `istio_*` allowlist entries; add entries for the chosen Envoy metrics with the labels actually present (`namespace`, `pod`, plus any metric-specific labels observed live). Validate JSON parses: `python3 -m json.tool charts/controller/files/metrics.json >/dev/null`.

- [ ] **Step 4: Update reserved-name-patterns.txt** and verify the file still contains `^drycc(?:-[\w-]+)?$` and now `^envoy-gateway(?:-[\w-]+)?$` instead of the istio line.

- [ ] **Step 5: Run controller config/template tests**

```bash
cd ../controller/rootfs && python -m pytest api/tests/test_cert_manager.py api/tests/test_gateway.py -v
```
Expected: PASS.

- [ ] **Step 6: Commit** in `../controller`

```bash
cd ../controller && git add charts/controller/files/ && \
git commit -m "feat: meter network usage via Envoy dataplane metrics; reserve envoy-gateway names"
```

---

### Task 4: workflow install.sh — rewrite install_gateway for Envoy Gateway

**Files:**
- Modify: `workflow/install.sh:7` (`GATEWAY_CLASS="istio"` → `"eg"`)
- Modify: `workflow/install.sh:528-595` (whole `install_gateway` function)

**Interfaces:**
- Consumes: `helm_upgrade` helper (install.sh:108), official EG charts (docker.io, or daocloud mirror in cn mode), `kubectl` server-side apply.
- Produces: CRDs (Gateway API standard + EG's own) rendered from the `envoy-gateway-crds` chart and applied via `kubectl apply --server-side` (the chart is not helm-installed — its rendered CRDs exceed the 1MB release Secret limit); one helm release `envoy-gateway` in namespace `envoy-gateway-system`; cluster-scoped `GatewayClass/eg` + `EnvoyProxy/eg`; `GATEWAY_CLASS` still flows into generated values at install.sh:671 and install.sh:694 (unchanged call sites).

- [ ] **Step 1: Rewrite the function** to exactly this shape (removing the istio repo, the three istio releases, `PILOT_*`, the standard-channel detection/deletion block, the GitHub release lookup, and the mirror URL selection):

```bash
function install_gateway() {
  options=${1:-""}
  echo -e "\\033[32m---> Start install gateway...\\033[0m"

  # Gateway API standard-channel CRDs (version bundled by the EG release,
  # includes the safe-upgrades policy) plus Envoy Gateway's own CRDs.
  # Rendered and applied, not helm-installed: the rendered CRDs exceed the
  # 1MB helm release Secret limit (verified live), so EG's documented
  # helm template | kubectl apply pattern is used.
  helm template envoy-gateway-crds oci://docker.io/envoyproxy/gateway-crds-helm \
    --version ${ENVOY_GATEWAY_VERSION} \
    --set crds.gatewayAPI.enabled=true \
    --set crds.gatewayAPI.channel=standard \
    --set crds.envoyGateway.enabled=true \
    | kubectl apply --server-side --force-conflicts -f -

  # Envoy Gateway controller. Each Gateway gets its own Envoy dataplane
  # in the Gateway's namespace (GatewayNamespace mode). The chart's
  # bundled crds/ subchart is install-only and never upgrades CRDs, so
  # it stays disabled.
  helm_upgrade envoy-gateway oci://docker.io/envoyproxy/gateway-helm \
    -n envoy-gateway-system \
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

- [ ] **Step 2: Syntax + static render checks**

```bash
cd /home/duanhongyi/Sources/workflow && bash -n install.sh install-cli.sh uninstall.sh && echo "syntax OK"
```
Also render the two charts with the same values and assert: EG chart has `GatewayNamespace` in the rendered ConfigMap and no CRD output; the CRD chart renders 10 standard-channel GAPI CRDs + VAP/binding + 8 `gateway.envoyproxy.io` CRDs and zero `x-k8s.io` objects.

- [ ] **Step 3: Idempotency check** — re-running the function must be a no-op semantically: both releases go through `helm_upgrade` (install-or-upgrade), the manifest is `kubectl apply --server-side`. Confirm by reading that no `kubectl delete` or channel detection remains in the function.

- [ ] **Step 4: Commit** in `workflow`

```bash
cd /home/duanhongyi/Sources/workflow && git add install.sh && \
git commit -m "feat: replace Istio with Envoy Gateway (GatewayNamespace mode, GA standard channel)"
```

---

### Task 5: workflow — chart wiring and docs

**Files:**
- Modify: `workflow/charts/workflow/values.yaml` (gatewayClass default comment), `workflow/charts/workflow/Chart.yaml` (dependency version bump once gateway v1.1.0 / controller chart are published)
- Modify: `workflow/README.md`, `workflow/AGENTS.md` (any Istio-baseline statements)
- Modify: `workflow/docs/specs/2026-12-01-envoy-gateway-migration-design.md` (§7 registry statuses once implemented)

**Interfaces:**
- Consumes: Task 1's chart version `v1.1.0`; Task 4's `GATEWAY_CLASS=eg`.

- [ ] **Step 1: Update values/docs** — replace Istio references with Envoy Gateway; note the dataplane runs per-Gateway in its namespace.

- [ ] **Step 2: Bump the umbrella dependency** to gateway `v1.1.0` (and the controller chart version carrying Tasks 2–3) when those are published; if the chart publish is a separate pipeline step, record the pending bump in the design doc registry notes instead of editing Chart.yaml prematurely.

- [ ] **Step 3: Update the spec registry** — set the rows implemented by this delivery to `implemented` (with verification notes) only after the corresponding verification actually ran.

- [ ] **Step 4: Commit** in `workflow`

```bash
cd /home/duanhongyi/Sources/workflow && git add charts/workflow README.md AGENTS.md docs/specs/ && \
git commit -m "docs: Envoy Gateway baseline in chart wiring and design registry"
```

---

### Task 6: End-to-end verification

**Files:** none (verification only).

**Sources:** official charts (`oci://docker.io/envoyproxy/...`, pinned `ENVOY_GATEWAY_VERSION`) and official images (no registry override). On the test cluster, docker.io OCI chart pulls time out, so the daocloud mirror (`oci://docker.m.daocloud.io/envoyproxy/...`, same digest) is used for the live run; container images already resolve through the containerd daocloud mirror.

- [ ] **Step 1: Static suite** — `bash -n install.sh install-cli.sh uninstall.sh`; gateway chart render assertions (Task 1 Step 3); controller test suites (Tasks 2–3).

- [ ] **Step 2: Live install (requires explicit user approval to run install.sh)** — on a fresh/wiped test cluster, run `bash install.sh`. Assert: EG controller pod Running; `kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath` shows `channel=standard` and no `gateway.networking.x-k8s.io` CRDs exist; `GatewayClass/eg` accepted.

- [ ] **Step 3: Dataplane + routes** — deploy a test app via the controller with HTTP, TCP, and UDP routes. Assert the Envoy dataplane pod and LoadBalancer Service appear **in the app namespace**, MetalLB assigns an IP, `Gateway.status.addresses` is populated, and all three protocols pass traffic.

- [ ] **Step 4: Platform reachability + certs** — controller/passport/grafana/storage reachable through the platform Gateway; cert-manager issues the certificate.

- [ ] **Step 5: Metrics** — query the dataplane `/stats/prometheus`, confirm the byte-counter names chosen in Task 3, and confirm the updated network-usage promql returns non-zero usage for the app namespace in VictoriaMetrics.

- [ ] **Step 6: Idempotency** — re-run `install_gateway` (or `upgrade`) once and confirm no conflicts and no CRD ownership change (`kubectl get crd ... -o jsonpath='{.metadata.managedFields}'` still shows the single helm owner).

---

## Self-Review Notes

- Spec coverage: §4.1→Task 4, §4.2→Task 1, §4.3→Tasks 2–3, §4.4→Task 6 prerequisite, §5→Task 4 Step 3 + Task 6 Step 6, §6→Task 6. Registry/doc ownership→Task 5.
- Type consistency: `api_version` / `manifest(namespace, name, parent_refs, rules)` match the controller's actual code; `GATEWAY_CLASS` call sites unchanged.
- The only intentionally deferred decision is the exact Envoy byte-counter metric names (Task 3 Step 1 + Task 6 Step 5 verify them live); everything else is pinned.
