# Execution intake

The private gateway can submit one step and recover its receipt after losing a response. For a dotted ExOS operation ID, the request that creates the receipt calls the [shared dispatcher](capability-dispatch.md) after the commit. The gateway can request registered reads, [governed writes](#governed-writes) and [approved writes](#approved-writes) of ExOS core. Only the host can bind a decision to a dispatch of a core write. An operation of a provider has an ID without a dot. Its [reads](#reads-of-a-provider) run in the same way, without an entry in the host configuration. Its writes, such as `incus_instance_create`, are [governed writes](#what-the-provider-gets), and are there while their provider is active.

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

Read the returned `Location` using `GET /executions/{id}` with an empty signed body. Both responses include the execution ID, original deadline, latest receipt journal sequence, stage and step ID. Status lookup returns 404 for an execution that the caller may not read. An [operator](#read-the-journal) may read every execution on the target.

**Only the original successful response carries the result.** Status and [redelivery](#repeat-a-submission) return metadata only, even if the first response was lost. They never start work. A caller who lost it can [read the sealed result](#read-the-journal) from the journal, except for a [read of a provider](#reads-of-a-provider). To intentionally obtain another reading, submit a new dispatch ID. The journal keeps the signed request and the response [sealed to the reader key](capability-dispatch.md#sealed-content). The receipt holds neither.

| Stage | Meaning |
| --- | --- |
| `recorded` | The unique receipt committed. Nobody has been asked for an approval, and no capability intent has committed yet. |
| `awaiting_approval` | A [governed write](#governed-writes) waits for the decision of another principal. Nothing was sent. |
| `running` | An intent committed. The handler may have started, or the provider may have the plan. `native_operation_id` is there once the backend of a provider took a write. |
| `succeeded` | The dispatcher validated the result and committed the outcome. |
| `denied` | Authorization, validation, approval or admission prevented invocation. A governed write never has this stage. |
| `failed` | The operation failed with a recorded error. |
| `indeterminate` | A write may have taken effect, or restart found an intent without a verifiable outcome. ExOS never repeats it. A write of a provider can still get its [real end](#what-the-provider-gets) later. |
| `not_submitted` | The step never started and never will. `reason` says why. |

With `not_submitted`, and only then, a `reason` stands beside the `stage`, in the receipt, in its step, in the feed and in the snapshot. An operation of ExOS core only ever has `expired`.

| Reason | Meaning |
| --- | --- |
| `approval_denied` | An approver denied it |
| `capacity_exceeded` | The create exceeds the [capacity of the target](#capacity-of-a-target). Only an operator sees the amounts in the journal |
| `expired` | Nobody decided in time, or it was too late to start |
| `not_permitted` | A scope, the policy, the host's entry in a mode that needs one, or the approval did not allow it. ExOS does not say which. An operator finds the cause in the journal under the execution ID |
| `plan_refused` | The provider answered that it cannot do this |
| `provider_unavailable` | The provider did not answer, or not in time. An approved plan was not sent, or the provider was too busy to take it |
| `provider_refused` | The provider refused the approved plan, or its backend did, and nothing changed. A provider that restarted refuses a plan from before |
| `limit_exceeded` | Too many writes were waiting or running, or too little storage was free |
| `restarted` | ExOS restarted before the write started |

The contract also has `refusal_limit`. Nothing gives it yet.

The receipt transition commits with its corresponding journal event. A failed intent write prevents invocation. A failed outcome write withholds the result. Restart reconciliation updates unfinished intents without replay. A receipt that ended does not change again. Only an `indeterminate` write of a provider can still become `succeeded`, `failed` or `not_submitted`.

For a dispatched request to ExOS core, POST returns a structured `error.code` with the correlation ID on failure. Invalid arguments give 400, approval requirements 403, hidden or absent operations 404, limits 429, a reader key withdrawn after the receipt 503, storage that ran low 503 and failed or indeterminate operations 500. A recorded governed write always answers 202, whatever its stage. Authorized status lookups return HTTP 200 with the recorded stage. Unsupported API versions fail before receipt creation.

Two answers mean that the host cannot record new work. Both are HTTP 503 with `"retryable": true`, and nothing was started.

| Code | Meaning |
| --- | --- |
| `journal_unavailable` | The journal database cannot be written |
| `storage_low` | Free space is below the [floor](linux-bootstrap.md#journal-storage), and removing old content did not help. A receipt that already exists can still be read and recovered |

### Repeat a submission

Send the same body again with a fresh assertion if you lost the answer. ExOS looks up the dispatch ID before it checks any permission, so the answer tells you what exists.

| Answer | Meaning |
| --- | --- |
| 202 with the receipt | It is recorded, and you may read it. This needs `executions.read` and no permission to submit. For an operation that is not governed the host also has to list the caller with `read_own` |
| 403 `execution_not_readable` | It is recorded, but you may not read it. The answer names neither the execution nor its stage |
| 409 `dispatch_conflict` | The dispatch ID belongs to another principal, target or body, or its history was removed |
| 403 `execution_forbidden` | Nothing is recorded under this dispatch ID |

**After `execution_forbidden`, an earlier delivery that is still on its way can be recorded until its own signed deadline.** After that deadline nothing can be.

`execution_not_readable` is also the answer to a first submission whose result you may no longer read when it is ready.

## Reads of a provider

An operation such as `incus_instance_get` that an active [provider](provider-protocol.md#activation-in-core) offers as a read needs no host grant and no entry in `submit`. The [deployment policy](deployment-policy.md) names who may run it and in which projects, as its `namespaces`. The caller signs `executions.submit`, `executions.read` and the scopes of the operation's contract. [Search](catalog.md) finds a read exactly if the caller may run it in at least one project.

ExOS decides before it creates a receipt. These refusals have no execution ID, and the provider is not asked.

| Status | Code | Meaning |
| --- | --- | --- |
| 403 | `execution_forbidden` | A scope is missing, the policy does not allow the read in this project or only with an approval, or no active provider offers the operation in this version. The answer does not say which |
| 400 | `invalid_input` | The input does not fit the contract. Only a caller who may run the read gets this |
| 400 | `project_required` | The input names no `project` and the caller may use several. `projects` has up to 32 of their names, and `more` says whether there are others |

```json
{"error":{"code":"project_required","message":"name one of the projects","retryable":false,"projects":["agents","staging"],"more":false}}
```

If the caller may use only one project, ExOS adds it to the input. Every entry of the read has the project in its field `namespace`.

ExOS checks the policy again when it records the intent. If the policy was withdrawn in between, the execution ends as `denied` with the code `unavailable`. After the intent ExOS asks the provider once and never again, even if the answer is lost.

| Code | Status | When |
| --- | --- | --- |
| `not_found` | 404 | The provider says that the object does not exist |
| `unavailable` | 404 | The provider cannot be reached, or it changed or went away before it was asked |
| `limit_exceeded` | 429 | The provider is busy, the result is larger than the contract allows, or the caller has no free [slot](capability-dispatch.md#configure-admission-limits) |
| `failed` | 500 | Everything else, such as a lost answer or a result that does not fit the contract |

**The result is not stored.** It is only in the response to the first submission, and a lost one has to be read again with a new dispatch ID. The outcome has its [size and digest](capability-dispatch.md#results-of-provider-reads).

The caller can read the receipt, events and journal entries of these executions with `executions.read` alone, also after the policy stops naming them. A caller who has none yet can already list and follow, as long as the policy names them for some operation. So an agent that the owner [connects later](deployment-policy.md#agents-that-the-owner-names-later) needs nothing in the host configuration. Without executions, a name in the policy and `read_own`, the answer is `403`.

## Read the journal

These private routes take a signed request with API version `"1"` and an empty body.

| Route | Returns |
| --- | --- |
| `GET /journal?after=17` | `entries` after the sequence, the next `after` and `more`. If older entries were removed, `pruned_through` is the last one |
| `GET /journal/{sequence}/content` | The entry's `content` reference, `content_sha256` and `sealed`, the `exos-seal/1` envelope |
| `GET /journal/checkpoint` | A signed checkpoint, for an operator on the host. Sign the host ID as the target |

What a caller sees depends on current host grants as well as the signed scopes.

| Caller | Needs | Entries | Content |
| --- | --- | --- | --- |
| Submitter | `executions.read` and `read_own` | Their own executions. Entries that name an approval are left out | Their own requests, output and results, including those of approved operations |
| Submitter without `read_own` | `executions.read`, and an earlier governed execution or a policy that names them | Their own [governed writes](#governed-writes) and [reads of a provider](#reads-of-a-provider) | Their own requests and results of these |
| Approver of ExOS core | `approvals.decide` and an approval grant for the same resources | A request by someone else, while they could still decide it | With the content grant |
| Approver of [governed writes](#decide-a-governed-write) | `approvals.decide` and a policy that names them for the project | The same | The preview of that request, without the content grant |
| Operator | `journal.read`, and the [audit grant](capability-dispatch.md#operator-lookup) or a [policy that names them](deployment-policy.md#who-the-owner-can-name) | Every entry on the target | With the content grant |
| Operator whom the policy names for the host ID | `journal.read`, with the host ID as the signed target | Every entry of the journal, whatever its target | The same as without that name |

**To verify the chain, a gateway needs every entry.** Only the last kind of caller always gets them all. The view of any other can have gaps. The [deployment policy](deployment-policy.md#who-the-owner-can-name) gives this right, and it ends with the name.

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

After the [signed WebSocket upgrade](linux-bootstrap.md#forwarding-to-core), join `activity:{target}` for everything you may read on that target or `executions:{id}` for one execution. Both require API version `"1"` and a current grant for the socket's gateway, principal and target. An execution that does not exist and one that you may not read both yield `unknown_route`. Workload topics remain admission-only pending provider support.

| Caller | Needs | Receives |
| --- | --- | --- |
| Submitter | `executions.read`, and `read_own` for executions of core. Without `read_own`, an earlier governed execution or a policy that names them | `execution` events of their own executions |
| Operator | `journal.read` and an operator grant, as for [the journal](#read-the-journal) | `execution` and `approval` events of every caller on the target |
| Approver | `approvals.decide`, and for a governed write a [policy that names them](deployment-policy.md#who-the-owner-can-name), otherwise an approval grant for the same resources | On `activity:{target}`, the `pending` event of a request by someone else, while they can still decide it |

The operator view needs the signed scope and the grant together. With only one of them, a caller sees what their other grants allow.

**A gateway signs `journal.read` only for a view that it shows to the owner, never for an agent.** An agent that acts for a principal with the operator grant would otherwise read the executions and approvals of every caller. For such an agent, sign `executions.read` alone, which shows that principal's own executions.

Send a fresh signed `JOIN` with empty headers and body in each join payload. Omit `after` for live updates starting immediately after admission. To resume, send the last processed journal sequence as an integer. For example, this payload on `activity:exos-vz-1` requires the signed path `/activity:exos-vz-1?after=17`.

```json
{"assertion":"<signed JOIN>","after":17}
```

The channel pushes an `execution` event for each visible transition after the cursor, in ascending sequence order. A typical payload is

```json
{"sequence":20,"execution_id":"019b7f41-e442-7072-b0d1-7ef86f2c4314","stage":"running"}
```

With `not_submitted` it also has the [`reason`](#read-the-response). A write of a provider can have a second `running` event, with the `native_operation_id`. Its later events have that ID too.

An `approval` event reports a request for a decision. The first has everything needed to show it. Later ones, for operators only, have just `sequence`, `approval_id` and the `status` `approved`, `denied` or `expired`.

```json
{"sequence":21,"approval_id":"019b7f42-0b1e-7c55-8d0e-2f6d3c0a9b77","status":"pending","operation_id":"fixture.remove","contract_version":"1","plan_sha256":"9c1f…","expires_at":1798335374543}
```

The request of a [governed write](#governed-writes) also has the `execution_id` and the `step_id`. It is the same journal entry that moves the execution to `awaiting_approval`, and nobody gets two events for one entry on `activity:{target}`. The submitter gets the `execution` event. An operator gets the `approval` event, with the new `stage` of the execution in it. An approver's event has no `stage`. On `executions:{id}` everybody gets the `execution` event.

Treat a request as closed at `expires_at`. For a governed write ExOS records the expiry, or any other end of the write, in both. For another request an expiry is recorded only if someone acts on it afterwards. The preview is sealed content: read it at `GET /journal/{sequence}/content`. This needs the content grant, except for the approver of a governed write. No event names the project.

Save the sequence after processing each event. The same number orders the feed and the events of one execution. Jumps in the sequence are normal because the journal also contains unrelated entries. Use `after: 0` for all visible history if nothing was removed, or start a single-execution stream at the `journal_sequence` from a status response. Events omit arguments, results and raw audit metadata.

Before the deadline, send `renew` with a fresh assertion for the **original join path**, including its original cursor if present. Renewal preserves the live position. A rejected renewal cannot extend the deadline. After disconnection, rejoin with a fresh assertion bound to your last processed cursor.

Replay and live delivery read the same committed journal in windows of 64 entries. The channel checks access before each push and polls every 250 ms when caught up, so revocation closes even an idle stream. Expiry also has an independent timer. Removing or replacing the signing key invalidates the active join.

### When your grants change

Once you may no longer read an event, it is not pushed, even if it was committed before the change. The same holds for an approver when a request is decided, expires or loses its operation. Only a push that ExOS had already sent can still arrive. A change of the policy counts as a change for every approver whom it names. If no grant is left, the channel closes. If another one remains, the channel stays open with what that one allows. A renewal with other scopes has the same effect.

**The channel does not tell you that your view became narrower.** The missing events look like a quiet target, and `renew` succeeds as usual. What you received before stays in your view until you replace it.

To notice the change, read a new [snapshot](#read-a-snapshot) at each renewal. Replace your view with it, then apply the events that you received after its `sequence`. An assertion lasts at most five minutes by default, so an outdated view lasts no longer than that. A snapshot continuation from before the change gets `410 snapshot_expired`.

A wider view is not announced either. Events that the stream has already passed are not sent again, so you need a new snapshot for those too.

### When ExOS cannot read its database

A failed read is not a lost grant. The channel stays open, sends nothing and tries again every 250 ms. Once reads work again, it continues after the last event it sent. Your deadline and a replaced signing key still close it at once.

If reads keep failing for more than 5 seconds, ExOS pushes `unavailable` and then closes the channel:

```json
{"error":{"code":"journal_unavailable","message":"the journal cannot be read or written at the moment","retryable":true}}
```

Wait a moment, then rejoin with a fresh assertion after the last sequence you processed. You miss nothing. If you have not received an event yet, repeat the cursor of your join. If you joined without one, read a [snapshot](#read-a-snapshot) and rejoin after its `sequence`.

A join or `renew` during a failed read gets the same error as its reply. A refused `renew` leaves the channel open until its deadline. Try again with a fresh assertion, because the first one may be used up.

**A grant that is withdrawn during a failure closes the channel only when reads work again, or with the `unavailable` push.** That is usually 5 to 7 seconds later at most, because a read can take a moment to fail. No event is sent in between.

The same applies if ExOS cannot read the deployment policy, which may name you as an operator. This only affects callers who sign `journal.read` without an operator grant in the host configuration, or with the host ID as the target. Their HTTP reads get `503 journal_unavailable` until then.

### Replay over HTTP

Send a signed `GET` with an empty body. Omitting `after` means `after=0`.

| Route | Replays |
| --- | --- |
| `GET /activity?after=17` | What `activity:{target}` pushes |
| `GET /executions/{id}/events?after=17` | What `executions:{id}` pushes |

```json
{"events":[{"event":"execution","payload":{"sequence":20,"execution_id":"019b7f41-e442-7072-b0d1-7ef86f2c4314","stage":"running"}}],"after":81,"more":true}
```

`event` and `payload` are the name and payload of the push. Continue from the returned `after` while `more` is true. A page can be empty and still have more after it. A malformed cursor gets `400 invalid_cursor`, a caller without a read grant `403 execution_forbidden` and an execution you may not read `404 execution_not_found`.

### Read a snapshot

`GET /executions` returns what you may read on the target as of one journal sequence, by the same rules as the feed.

```json
{
  "sequence": 128,
  "approvals": [{"sequence":21,"approval_id":"…","status":"pending","operation_id":"fixture.remove","contract_version":"1","plan_sha256":"9c1f…","expires_at":1798335374543}],
  "executions": [{"execution_id":"…","stage":"running","deadline":1798335134543,"journal_sequence":120,"correlation_id":"…","steps":[{"step_id":"read","stage":"running"}]}],
  "next": "XCP.…"
}
```

It has every pending approval, then every execution that is `recorded`, `awaiting_approval`, `running` or `indeterminate`, then the 64 that finished last. Approvals have the payload of a `pending` event, and executions that of `GET /executions/{id}`.

A page has at most 32 items and can have fewer. While `next` is not null, request `GET /executions?next=<next>` with a fresh assertion. Every page shows the state at the same `sequence`, whatever was committed since. Only a pending approval can be missing from a later page, if it has expired or if you are its approver and can no longer decide it.

**Replace your view only after the last page**, then follow the feed after `sequence`. A page can be requested again after a lost response.

A continuation is valid for five minutes after the first page, and only for the same caller, target and grants. When the time has passed, the grants have changed, ExOS has restarted or entries were removed, the answer is `410 snapshot_expired`. Discard the pages you have and start again without `next`. If no grant is left, the answer is `403 execution_forbidden`.

### Recover from a gap

Old journal entries can be [removed](linux-bootstrap.md#journal-storage). If your `activity:{target}` cursor is below the last removed sequence, you may have missed events. ExOS then sends this error and no event:

```json
{"error":{"code":"activity_gap","message":"entries after the cursor were removed","retryable":false,"pruned_through":60}}
```

| When | You receive |
| --- | --- |
| At join | An `error` reply with this payload. The topic is not joined |
| While joined | A `gap` push with this payload, then the channel closes |
| At `GET /activity` | HTTP 410 with this payload |

A cursor equal to `pruned_through` is not a gap. The number is the one `GET /journal` returns. The error depends only on your cursor and that number, so it does not say whether an event of yours was removed.

To recover:

1. Discard what you derived from earlier events.
2. Read all pages of a [snapshot](#read-a-snapshot).
3. Rejoin after its `sequence` with a fresh assertion. This delivers events committed in the meantime. If you get another gap, start again.

You can also rejoin after `pruned_through` instead. Removal never splits an execution, so this replays each retained one from its start, including finished ones that the snapshot leaves out. An execution that this replay does not contain is no longer retained. It had ended, with a known outcome.

Submit nothing again. An `executions:{id}` stream is always complete from any cursor. If the execution was removed, the answer is `unknown_route`.

## Host authorization

This section is about operations of ExOS core. [Reads of a provider](#reads-of-a-provider) need none of it, and [governed writes](#governed-writes) have an entry of their own.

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

A submitter needs the signed scope `executions.read` and a current own-history grant for all receipt access. Creating a receipt also requires `executions.submit` and an exact match for operation, contract version and input. Without the read grant, a lookup answers 404 and a [repeated submission](#repeat-a-submission) `execution_not_readable`.

Sign this submission with `["executions.read", "executions.submit", "fixture.read"]`. Only inputs that pass intake reach schema and resource checks. The dispatcher checks the live registration, operation permissions and complete resource binding before invocation, even after a successful search. ExOS withholds the payload if the signed deadline passes or access is revoked before release.

## Governed writes

A write of a [governed operation](capability-dispatch.md#governed-operations) needs no entry for its caller and no list of inputs. The agent chooses the input within the operation's contract and the [deployment policy](deployment-policy.md), and another principal approves each write. The [mode of the policy](deployment-policy.md) decides what else names the projects in which the operation is open:

| Mode | Projects |
| --- | --- |
| `baseline` | Those of the grants in the active baseline that name the operation and the target. The host configuration needs no entry, and an entry there opens and closes nothing |
| `standalone`, `enrolled` | Those of the host's entry for the gateway, target, operation and contract version, up to 64 of them |

**Before upgrading a baseline host**, compare the `namespaces` in its baseline grants for each operation and target with the projects in the old `ExOS.Capability.Governance` entries. A missing entry used to close every project for that gateway, target, operation and version. A narrower entry used to close the projects it left out. The upgrade opens those projects wherever the baseline grants them. Narrow the baseline first if any must stay closed.

Also check the gateways trusted by the seed and the registered contract versions. The old host entry no longer pins a gateway or a contract version. A name in a baseline grant’s `principals` matches through every trusted gateway. On a host with several gateways, leave `principals` empty in the baseline’s create grants and use `new_principals` with the intended gateway and prefix. Review a new version before enabling it. Requests still have to match the registered contract version, and both policy documents must allow the write.

Only the last two modes need this entry:

```elixir
config :exos, ExOS.Capability.Governance, %{
  {"macus", "exos-vz-1", "fixture.create", "1"} => ["agents"]
}
```

Send the usual single-step body, signed with `executions.submit`, `executions.read`, `executions.mutate` and the scopes of the contract. ExOS checks it before it records anything or contacts the provider. A refusal creates no execution.

| Status | Code | Meaning |
| --- | --- | --- |
| 403 | `execution_forbidden` | A scope, a policy grant for the project or, in a mode that needs one, the host's entry is missing. The answer does not say which |
| 400 | `project_required` | Only the project is missing. `projects` has up to 32 names that the policy allows and, in a mode that needs one, the host's entry has too, in ascending order, and `more` is `true` if there are others. ExOS never chooses one, even if there is only one |
| 400 | `invalid_input` | The input does not fit the contract or is over its size limit |

A write that passes gets its receipt. ExOS then has the provider resolve the plan, checks it against the policy and asks for an approval. The answer comes once that is done: a 202 with stage `awaiting_approval`, or `not_submitted` with a [`reason`](#read-the-response). Nobody is asked about a refused plan. Follow the execution for what happens next.

The approval request has the ID of the execution. The [deployment policy](deployment-policy.md#who-the-owner-can-name) names who can [decide it](#decide-a-governed-write), and the requester never can. If the policy names nobody else for the project, the write ends at once with `not_permitted`. Only an operator finds the cause, `no_approver`, in the journal. ExOS core has no governed write of its own. The [Incus provider](incus-provider.md) has `incus_instance_create`.

After an approval ExOS checks the scopes, the policy, the approval and, in a mode that needs one, the host's entry once more. The write starts only if all of them still hold. An operation of ExOS core has its plan resolved again, and it has to be the approved one. A provider gets the approved plan itself. No other approval counts, neither one that a [local adapter](capability-dispatch.md#preview-and-approve-a-destructive-operation) obtained nor one in the host configuration.

**A write waits at most until the deadline of its assertion, and never longer than five minutes for a decision.** Up to 16 writes per gateway and principal, and 64 in all, can wait or run at a time. One more ends at once with `limit_exceeded`.

**A restart of ExOS ends every write that has not started, also an approved one.** ExOS keeps the input and the plan only in memory. The writes end with `restarted` before ExOS serves a request. A write that is `running` at a provider goes on. A restart of the gateway changes nothing.

A write that ended never starts again, and a [repeated submission](#repeat-a-submission) returns its end. To try again, submit it under a new dispatch ID, which needs a new approval.

The caller can read the receipt and events of these executions with `executions.read` alone, also after the policy stops naming them. A write that still waits at that moment never starts. It ends as `not_submitted`, at the latest when its time runs out, even if somebody approves it.

### Capacity of a target

A baseline can set a memory and disk limit for each target. ExOS counts every namespace that the **current baseline** grants on that target, including those that no owner grant names. Removing the last baseline grant for a namespace removes both its reported usage and its outstanding reservations from this calculation. The instances there can still use host resources. Check them separately before lowering the space kept free.

Planning and the first usage read share one timeout. A missing or incomplete report can leave the question without a comparison. If a comparison becomes stale before ExOS can record it, the request ends with `provider_unavailable`. After an approval, ExOS always needs a fresh, complete report for a capped target. It counts running memory, disk for all instances and any creates still outstanding when the read began.

On a baseline target, admission records a create's three known amounts even before a capacity is set. This lets a new limit account for running and indeterminate creates. If a prior amount is unknown, ExOS refuses the new create with `not_permitted`. An operator can look up the `capability_denied` entry by the new execution ID in the journal. The reason `reservation_unknown` gives the earlier intent's sequence in `reservation_intent`. Check that operation's receipt. The reservation counts until its outcome is definite. A reason of `reservation_unavailable` means the journal could not establish the outstanding reservations.

### What the provider gets

A write of a provider follows the same rules. The grants name its operation ID. Only in `standalone` and `enrolled` must the host's entry name it too. Every operation of a provider that is not marked as a read is a governed write. Its contract [declares the field](provider-protocol.md#the-namespace) that names its project. It is there only while [its provider is active](provider-protocol.md#activation-in-core) for the target.

ExOS sends the approved plan once, after the intent is in the journal. In between it checks again that the same provider is active with the same generation, and that the scopes, the approval and a host's entry that the mode needs still hold. The policy was checked for the last time [when the intent was recorded](deployment-policy.md#at-admission). One that activates after that does not stop this write. The provider has 60 seconds to start the work and starts nothing later.

**ExOS never sends a plan a second time.** After a lost answer, a restart or a timeout it only reads the provider's [receipt](provider-protocol.md#receipts), every two seconds, until the end is known:

| What the receipt says | Stage |
| --- | --- |
| The provider has it, or cannot be reached | `running` |
| The backend took it | `running` with `native_operation_id` |
| The work ended | `succeeded` or `failed` |
| The backend refused it and nothing changed | `not_submitted` with `provider_refused` |
| The provider does not know what became of it | `indeterminate` |
| There is no receipt, and the 60 seconds are over | `indeterminate` |
| No end after 24 hours | `indeterminate` |

If ExOS could not even connect to the provider, or the provider answered with an error that says it submitted nothing, the write ends as `not_submitted`. Any other answer, or none, is no proof of that.

**Once ExOS knows the `native_operation_id`, only a receipt with exactly this ID can end the write.** A receipt without an ID, with a malformed one or with another one changes nothing. ExOS then asks again, as if there were no end yet.

**`indeterminate` holds until the provider can say how the work ended.** ExOS keeps asking for the receipt, for a few of these writes every minute and without an end. A provider that comes back after 30 hours with the receipt of this very step still ends the write as `succeeded`, `failed` or `not_submitted`, and the feed shows that as another `execution` event. A missing receipt, or one with another target or generation, changes nothing. ExOS sends nothing again in any case. Until then, look on the backend whether the instance is there before you ask for another one.

An `indeterminate` write never leaves the journal by age, and neither does anything that is newer. After a correction it stays for the whole retention time again. Its sealed request can go earlier, like that of any write that ended.

`native_operation_id` comes from the provider. It has at most 128 letters, digits and the characters `.`, `_`, `:` and `-`. ExOS leaves out an ID of another form.

The provider's result is sealed in the journal. The receipt and the events never have it.

### Decide a governed write

An approver finds the request in the [feed](#follow-execution-progress) or the [snapshot](#read-a-snapshot). Its `sequence` leads to the preview at `GET /journal/{sequence}/content`, which the gateway opens with its reader key and shows. The gateway does not have to store either.

`omitted` in the preview names the settings whose values the provider keeps back, such as `environment.DB_PASSWORD`. **Show these names to the approver.** `plan_sha256` covers the hidden values too, so a request with another value needs its own approval.

Send the decision with exactly these fields, signed as the approver with the scope `approvals.decide`:

```http
POST /executions/{execution_id}/approvals

{"step_id":"create","plan_sha256":"9c1f…","decision":"approve"}
```

`decision` is `approve` or `deny`. **Sign `approvals.decide` only for a person whom you authenticated for this decision**, never for an agent, an MCP call or a schedule.

```json
{"execution_id":"019b7f41-e442-7072-b0d1-7ef86f2c4314","step_id":"create","decision":"approve"}
```

A 200 means only that the decision is recorded. An approved write then starts by itself, and its execution says how it went. The first case that applies gives the answer:

| Status | Code | Meaning |
| --- | --- | --- |
| 400 | `invalid_decision` | The JSON body is not an object with exactly these fields and values |
| 200 | | You repeated your own recorded decision. This also works after the expiry and after a restart, and starts nothing |
| 403 | `approval_refused` | You cannot decide this. The answer is the same for a missing scope, an unknown execution, one of another gateway or target, one that asked for no decision, your own request, and an approver whom the policy does not name for it. An operator finds the case in the journal under `refused_because` |
| 409 | `plan_mismatch` | The step or `plan_sha256` is another one. The request still waits |
| 409 | `already_decided` | Somebody decided first. `error.decision` has their decision |
| 409 | `approval_closed` | The request expired, the write ended, or ExOS no longer has its plan |
| 409 | `plan_not_allowed` | The policy no longer allows this plan, so the approval ended the write as `not_submitted`. A denial never gets this answer |
| 503 | `journal_unavailable`, `reader_key_unavailable` | Nothing was decided. Retry |

After a lost answer send the same decision again with a fresh assertion. After a restart of ExOS a first decision on an older request gets `approval_closed`, because its write has ended. Whoever could not decide it before still gets `approval_refused`.

## Approved writes

This applies to the writes of ExOS core. In standalone mode a trusted host adapter coordinates the [independent approval](capability-dispatch.md#preview-and-approve-a-destructive-operation). Use a fresh dispatch ID for the proposed action. Before submission, preview the exact operation with the authenticated requester and have a different authorized principal review and approve the full plan. Bind that decision to the dispatch ID in the requester's existing `ExOS.Executions` grant for the gateway, principal and target.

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
