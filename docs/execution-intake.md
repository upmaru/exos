# Execution intake

The private gateway can submit one step and recover its receipt after losing a response. For a dotted ExOS operation ID, the request that creates the receipt calls the [shared dispatcher](capability-dispatch.md) after the commit. The gateway can request registered reads and [approved writes](#approved-writes). Only the host can bind a decision to a dispatch. Legacy provider IDs such as `incus_instance_create` still receive receipts only and never invoke a provider.

## Send a request

Use a fresh [gateway assertion](../openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) with `api_version` set to `"1"`, the apex host and the selected target. Enrollment generations are refused until enrolled policy exists. The router must obtain an admission and pass the assertion and journal sequence to the controller once. Each submission and each status lookup needs a separate admission.

Send `POST /executions` with a signed inline JSON body. The gateway resolves routing and idempotency keys before forwarding. Keep the dispatch ID stable across retries and unique within the gateway.

```json
{
  "dispatch_id": "dispatch_read_42",
  "nonce": "3q2-7wAAECAwQFBgcICQoL",
  "steps": [{
    "step_id": "read",
    "operation_id": "fixture.read",
    "contract_version": "1",
    "input": {"profile": "alpha"}
  }]
}
```

**Generate a fresh `nonce` for every submission** from at least 128 random bits, as 22–128 characters of unpadded base64url. The journal keeps the signed body digest, and the nonce stops it from confirming a guess at the input. ExOS stores the nonce only inside the sealed request and cannot tell whether it was random. Repeat it with the rest of the body when you retry a dispatch.

The host needs a [journal reader key](gateway-access.md#provision-a-journal-reader-key). Without one, ExOS refuses a new submission with a retryable `503 reader_key_unavailable` before it creates a receipt. Provision the key, then send the same dispatch again.

The body must contain exactly one step and no extra envelope fields. The receiver checks framing, length and digest before JSON parsing. Duplicate object keys are refused. The controller reads only body fields, ignoring query parameters for execution arguments.

## Read the response

HTTP 202 acknowledges a durable receipt. Inspect `stage` to determine the outcome. A successful first submission also returns the schema-validated `result` at the top level. The [test fixture](../test/support/gateway_read_fixture.ex) returns `{"value":"private-result"}`. The execution ID doubles as the dispatch correlation ID, so operators can [look up the capability audit](capability-dispatch.md#operator-lookup) with it.

Read the returned `Location` using `GET /executions/{id}` with an empty signed body. Both responses include the execution ID, original deadline, latest receipt journal sequence, stage and step ID. A fresh assertion for the same body bytes, gateway, caller and target recovers the same receipt. Changed bytes or ownership for that dispatch ID produce a conflict without an execution ID. Status lookup outside the caller's history returns 404.

**Only the original successful response carries the result.** Status and redelivery return metadata only, even if the first response was lost. They never start work. A caller who lost it can [read the sealed result](#read-the-journal) from the journal. To intentionally obtain another reading, submit a new dispatch ID. The journal keeps the signed request and the response [sealed to the reader key](capability-dispatch.md#sealed-content). The receipt holds neither.

| Stage | Meaning |
| --- | --- |
| `recorded` | The unique receipt committed. No capability intent has committed yet. |
| `running` | An intent committed. The handler may have started. |
| `succeeded` | The dispatcher validated the result and committed the outcome. |
| `denied` | Authorization, validation, approval or admission prevented invocation. |
| `failed` | The operation failed with a recorded error. |
| `indeterminate` | A write may have taken effect or restart found an intent without a verifiable outcome. |
| `not_submitted` | A lookup observed a still-recorded step past its original deadline. |

The receipt transition commits with its corresponding journal event. A failed intent write prevents invocation. A failed outcome write withholds the result. Restart reconciliation updates unfinished intents without replay. A terminal receipt cannot reopen.

For a dispatched request, POST returns a structured `error.code` with the correlation ID on failure. Invalid arguments give 400, approval requirements 403, hidden or absent operations 404, limits 429, a reader key withdrawn after the receipt 503, storage that ran low 503 and failed or indeterminate operations 500. Authorized status lookups return HTTP 200 with the recorded stage. Unsupported API versions fail before receipt creation.

Two answers mean that the host cannot record new work. Both are HTTP 503 with `"retryable": true`, and nothing was started.

| Code | Meaning |
| --- | --- |
| `journal_unavailable` | The journal database cannot be written |
| `storage_low` | Free space is below the [floor](linux-bootstrap.md#journal-storage), and removing old content did not help. A receipt that already exists can still be read and recovered |

## Read the journal

These private routes take a signed request with API version `"1"` and an empty body.

| Route | Returns |
| --- | --- |
| `GET /journal?after=17` | `entries` after the sequence, the next `after` and `more`. If older entries were removed, `pruned_through` is the last one |
| `GET /journal/{sequence}/content` | The entry's `content` reference, `content_sha256` and `sealed`, the `exos-seal/1` envelope |
| `GET /journal/checkpoint` | A signed checkpoint, for an operator on the host |

What a caller sees depends on current host grants as well as the signed scopes.

| Caller | Needs | Entries | Content |
| --- | --- | --- | --- |
| Submitter | `executions.read` and `read_own` | Their own executions. Entries that name an approval are left out | Their own requests, output and results, including those of approved operations |
| Approver | `approvals.decide` and an approval grant for the same resources | A request by someone else, while they could still decide it | With the content grant |
| Operator | `journal.read`, and the [audit grant](capability-dispatch.md#operator-lookup) or a [policy that names them](deployment-policy.md#who-the-owner-can-name) | Every entry on the target | With the content grant |

The content grant is `journal.content.read`, both as a signed scope and in the caller's `ExOS.Capability.Audit` entry. It makes no further entries visible. Only host configuration can give it, so an agent cannot. For an operator:

```elixir
config :exos, ExOS.Capability.Audit, %{
  {"macus", "owner", "pi"} => ["journal.read", "journal.content.read"]
}
```

The gateway opens the envelope with its [reader key](gateway-access.md#provision-a-journal-reader-key) and returns the plaintext only to the caller who asked. The seal's context is `journal/{host_id}/{content_id}`, with the ID from the `content` reference.

| Status | Code | Meaning |
| --- | --- | --- |
| 400 | `invalid_cursor` | The sequence or query is malformed |
| 403 | `journal_forbidden` | The caller has no read grant |
| 403 | `journal_content_forbidden` | The entry is visible but the content grant is missing |
| 404 | `journal_content_not_found` | No such entry, no content, or an entry the caller cannot see. The answer does not say which |
| 410 | `journal_content_removed` | The content was removed. The entry and its digest remain |
| 503 | `journal_unavailable` | The journal could not be read, or the entry or its content fails verification |

## Follow execution progress

After the [signed WebSocket upgrade](linux-bootstrap.md#forwarding-to-core), join `activity:{target}` for your executions on that target or `executions:{id}` for one of your receipts. Both require API version `"1"`, the signed scope `executions.read` and a current `read_own` grant for the socket's gateway, principal and target. A missing receipt and a receipt outside that history both yield `unknown_route`. Workload topics remain admission-only pending provider support.

Send a fresh signed `JOIN` with empty headers and body in each join payload. Omit `after` for live updates starting immediately after admission. To resume, send the last processed journal sequence as an integer. For example, this payload on `activity:exos-vz-1` requires the signed path `/activity:exos-vz-1?after=17`.

```json
{"assertion":"<signed JOIN>","after":17}
```

The channel pushes an `execution` event for each visible transition after the cursor, in ascending sequence order. A typical payload is

```json
{"sequence":20,"execution_id":"019b7f41-e442-7072-b0d1-7ef86f2c4314","stage":"running"}
```

Save the sequence after processing each event. Jumps in the sequence are normal because the journal also contains unrelated entries. Use `after: 0` for all visible history if nothing was removed, or start a single-execution stream at the `journal_sequence` from a status response. Events omit arguments, results and raw audit metadata.

Before the deadline, send `renew` with a fresh assertion for the **original join path**, including its original cursor if present. Renewal preserves the live position. A rejected renewal cannot extend the deadline. After disconnection, rejoin with a fresh assertion bound to your last processed cursor.

Replay and live delivery read the same committed journal in windows of 64 entries. The channel checks access before each push and polls every 250 ms when caught up, so revocation closes even an idle stream. Expiry also has an independent timer. Removing or replacing the signing key invalidates the active join.

### Recover from a gap

Old journal entries can be [removed](linux-bootstrap.md#journal-storage). If your `activity:{target}` cursor is below the last removed sequence, you may have missed events. ExOS then sends this error and no event:

```json
{"error":{"code":"activity_gap","message":"entries after the cursor were removed","retryable":false,"pruned_through":60}}
```

| When | You receive |
| --- | --- |
| At join | An `error` reply with this payload. The topic is not joined |
| While joined | A `gap` push with this payload, then the channel closes |

A cursor equal to `pruned_through` is not a gap. The number is the one `GET /journal` returns. The error depends only on your cursor and that number, so it does not say whether an event of yours was removed.

To recover:

1. Discard what you derived from earlier events.
2. Rejoin after `pruned_through` with a fresh assertion. Removal never splits an execution, so this replays each retained one from its start, together with events committed in the meantime. If you get another gap, start again.

An execution that the replay does not contain is no longer retained. It had ended, with a known outcome.

Submit nothing again. An `executions:{id}` stream is always complete from any cursor. If the execution was removed, the answer is `unknown_route`.

## Host authorization

No grants or handlers ship enabled. The example assumes the test read is registered on an isolated host. Configure the exact intake allowlist and the independent resource grant using the gateway, principal and target from the seed and signed claims.

```elixir
config :exos, ExOS.Executions, %{
  {"macus", "owner", "exos-vz-1"} => %{
    read_own: true,
    submit: [{"fixture.read", "1", %{"profile" => "alpha"}}]
  }
}

config :exos, ExOS.Dispatcher, %{
  {"macus", "owner", "exos-vz-1", "fixture.read", "1"} => [
    %{permissions: ["fixture.read"], resources: %{"profile" => "alpha"}}
  ]
}
```

The caller needs the signed scope `executions.read` and a current own-history grant for all receipt access. Creating a receipt also requires `executions.submit` and an exact match for operation, contract version and input. Redelivery with read access recovers existing work only. Removing the read grant blocks both lookup and redelivery.

Sign this submission with `["executions.read", "executions.submit", "fixture.read"]`. Only inputs that pass intake reach schema and resource checks. The dispatcher checks the live registration, operation permissions and complete resource binding before invocation, even after a successful search. ExOS withholds the payload if the signed deadline passes or access is revoked before release.

## Approved writes

In standalone mode a trusted host adapter coordinates the [independent approval](capability-dispatch.md#preview-and-approve-a-destructive-operation). Use a fresh dispatch ID for the proposed action. Before submission, preview the exact operation with the authenticated requester and have a different authorized principal review and approve the full plan. Bind that decision to the dispatch ID in the requester's existing `ExOS.Executions` grant for the gateway, principal and target.

```elixir
%{
  read_own: true,
  submit: [{operation, version, input}],
  approved: %{dispatch_id => plan.approval_id}
}
```

The gateway signs the usual single-step body with the additional scope `executions.mutate`. It never sends an approval field. The host rechecks the plan digest, expiry, binding and grants. Only the first successful claim consumes the decision and records the intent and running receipt in one transaction. The binding must remain in place through result delivery. Remove spent or expired bindings from host configuration. A binding alone cannot authorize a write.

A denied dispatch stays denied. After a denial, use a new dispatch ID for a newly reviewed action. After an uncertain outcome, recover the original receipt and investigate before attempting another write. Own-history journal pages omit records containing an approval ID. Operators can inspect those records through the audit route. Streamed uploads still require a trusted local adapter.

Native provider submission remains separate work in [ExOS #5](https://github.com/upmaru/exos/pull/5).
