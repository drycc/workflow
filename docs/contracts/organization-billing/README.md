# Organization Billing Open Contract

This directory publishes the open wire contract for Usage ingestion between a
commercial Controller (the producer) and the Dashboard (the receiver). The
Workflow repository owns the contract; component repositories implement it:

- the Dashboard v2 receiver implements `POST /v1/clusters/{cluster_uuid}/usage/`
  (closed-source; see the dashboard repository);
- the Controller durable delivery path (usage outbox, planned) implements the
  producer side.

The contract is deliberately open: it constrains the wire only and carries no
backend-stack, database, or payment-provider decisions.

## Endpoint and identity

```text
POST {WORKFLOW_MANAGER_URL}/usage/
```

`WORKFLOW_MANAGER_URL` is Cluster-scoped and includes the Cluster UUID, for
example `https://dashboard.example.test/v1/clusters/{cluster_uuid}`. **Cluster
identity comes from the Controller service credential**: the shared Passport
authenticates the request and the matched Cluster-scoped route supplies the
Cluster context. The Usage payload carries no Cluster field, and per-Cluster
Passport deployments or OAuth Applications are not required to identify the
Cluster.

Authentication is the Controller service credential (bearer). `401`/`403` are
authentication or authorization failures, `429` is retryable throttling, and
`5xx` is retryable upstream failure. Other `4xx` responses are permanent and
are not automatically retried.

## Request

The body is a JSON array of **1-1000** Usage events
(`usage-event.schema.json`; the batch shape is pinned in its `definitions`
as `usageBatch`). The 1-1000 bound is the **producer** contract — the
Controller delivery path must batch within it; the Dashboard receiver
accepts any JSON array length and does not reject an oversized array. One
event:

- required fields exactly `app_id`, `workspace`, `name`, `type`, `unit`,
  `usage`, `kwargs`, `timestamp`, `identifier`; no additional top-level fields;
- `app_id`/`workspace` are UUID strings (the canonical external Workspace
  identity is `(cluster_uuid, workspace_uuid)`);
- `type` is one of `limits | network | volume | gateway`; `unit` is
  `number | bytes`;
- `usage` is a non-negative integer within int64; `timestamp` is a
  non-negative Unix epoch integer; `kwargs` is a free-form object;
- `identifier` is the stable producer event id matching `^[0-9a-f]{64}$`.

Deduplication identity is `(cluster_uuid, identifier)`: redelivery after a
lost acknowledgement must reuse the same identifier with an identical
payload.

## Response

`202` with `{"results": [...]}` — one row per unique submitted identifier,
first-seen order (`usage-ingest-result.schema.json`). Statuses:

| status | meaning | `reason` |
| --- | --- | --- |
| `accepted` | newly persisted and attributed to an Organization | absent |
| `pending` | newly persisted but unassigned (unknown workspace, no covering binding, ambiguous binding) | present |
| `duplicate` | identical event already persisted; the original result is returned | absent |
| `rejected` | permanent rejection (payload mismatch for a known identifier, schema violation) | present |

Error handling is two-layered:

- **Envelope errors** (malformed JSON, a non-array body) are `400` with no
  event accepted.
- **Per-event violations** are `rejected` rows inside a `202` after every
  other event in the batch is durably handled. Invalid Usage identity is
  persisted with a reason, never silently discarded and never treated as
  zero usage.

The acknowledgement is sent only after durable persistence succeeds.

## Attribution semantics

Attribution resolves to the WorkspaceBinding whose `[effective_from,
effective_to)` interval covers the event's `timestamp` (`workspace-binding-examples.json`
pins the interval, exclusivity, and non-overlap invariants). Late or
out-of-order delivery does not rewrite history; a later binding never
back-bills earlier activity. Unbinding, Organization archival, and local
Workspace deletion do not cascade into other Clusters, and no global
Workspace finalizer exists.

## Files

| file | role |
| --- | --- |
| `usage-event.schema.json` | event + batch schema (producer contract) |
| `usage-ingest-result.schema.json` | 202 envelope schema (receiver contract) |
| `usage-examples.json` | request/response scenarios incl. duplicate, changed-payload, pending, late, cross-cluster identifier |
| `workspace-binding-examples.json` | binding interval, rebind, cross-cluster, and lifecycle fixtures |
| `test_contract.py` | standard-library contract tests over all of the above |

## Verify

```bash
python3 -m unittest docs/contracts/organization-billing/test_contract.py -v
```
