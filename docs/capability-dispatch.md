# Capability dispatch

Trusted Elixir adapters can describe and invoke registered reads and approved destructive operations through `ExOS.Dispatcher`. The release starts with an empty registry and no grants. See [Linux host inspection](system-inspection.md) for an opt-in host read. The examples below use [read](../test/exos/dispatcher_test.exs) and [deletion](../test/exos/approvals_test.exs) fixtures.

[HTTP execution intake](execution-intake.md) dispatches reads and [independently approved inline writes](execution-intake.md#approved-writes) after committing a unique receipt. For the operations of ExOS core it checks both intake and capability grants, and a destructive one requires the trusted local approval flow. A [governed write](execution-intake.md#governed-writes) needs neither an entry for its caller nor a listed input, and waits for the decision of another principal. No submission can supply an approval.

This page is about the capabilities of ExOS core. A [read of a provider](execution-intake.md#reads-of-a-provider) is not registered here and needs no host grant. It uses the same slots, time limit and journal entries.

## Register a capability

Implement `ExOS.Capability` and call `ExOS.Capability.Registry.register(MyRead)` from trusted host code. The registry binds the module privately to its validated `descriptor/0`. Return the public fields below. Only `usage` and `governed` are optional, and `max_input_bytes` belongs to governed writes.

| Field | Contract |
| --- | --- |
| `operation_id` | Stable, dotted lowercase name such as `fixture.read`. Each segment starts with a letter. Digits, underscores and hyphens may follow. |
| `contract_version` | An explicit version string such as `"1"`. Change it whenever callers or grants need to distinguish a new contract. |
| `description` | Nonblank public UTF-8 text, at most 1024 bytes. |
| `usage` | Optional public instructions for [gateway search](catalog.md), up to 2048 bytes of nonblank UTF-8. Leave out private resource names, grants and credentials. ExOS supplies basic calling instructions if omitted. |
| `governed` | `true` if the [deployment policy](deployment-policy.md) decides on every call. Leave it out otherwise. See [governed operations](#governed-operations). |
| `max_input_bytes` | The size limit of the input as canonical JSON, from 1 through 1,048,576. A governed destructive operation requires it. No other one can have it. |
| `input_schema`, `result_schema` | Closed JSON objects as defined below. |
| `permissions` | One or more distinct scope names. All are required. |
| `resource_fields` | Distinct names of required string inputs that select resources. Use `[]` explicitly for a resource-independent read. |
| `namespace_field` | The one of the `resource_fields` that names the part of the target the operation acts in, or `nil` for none. The [deployment policy](deployment-policy.md#grants) compares it with its `namespaces`. An input `project` has to be this field. No operation of ExOS core has one yet. |
| `effects`, `idempotent`, `approval`, `rollback` | Reads require `:read_only`, `true`, `:none` and `:not_applicable`. Destructive operations require `:destructive`, `false`, `:required` and `:unsupported`. |
| `failure_codes` | A nonempty list of distinct handler failures drawn from `:not_found`, `:unavailable`, `:limit_exceeded`, `:failed`, `:incomplete` and `:transfer_limit`. |

Both schemas use string keys, with exactly `type: "object"`, `properties`, `required` and `additionalProperties: false`. List up to 32 properties. Each property declares a boolean, integer or string type. Strings also require `maxLength` from 1 through 4096 Unicode code points. Integers must fit the ExOS canonical JSON range of ±(2⁵³ − 1). Result schemas can also declare arrays of strings or integers. Use `type: "array"`, `maxItems` from 1 through 32 and an `items` schema of either `{"type": "integer"}` or a string with `maxLength` from 1 through 255. [Workspace operations](workspace.md) use arrays for directory names and search offsets. Unsupported keywords, other nested values and undeclared fields are rejected. For example, the fixture accepts this input schema.

```json
{
  "type": "object",
  "properties": {"name": {"type": "string", "maxLength": 8}},
  "required": ["name"],
  "additionalProperties": false
}
```

Registration returns `:ok`, `{:error, :invalid_capability}` or `{:error, :duplicate_operation}`. A rejected registration leaves the current binding intact. `Registry.withdraw(operation_id)` removes a binding for subsequent lookups. Already admitted reads may finish. Re-register trusted modules after a registry restart. Registration declares behavior and cannot sandbox code in the host VM.

### Package-backed operations

The [Git adapter](package-planning.md#enable-the-git-adapter) requires a `profile` resource and a permission matching the full operation ID for every `git.*` declaration. The registry resolves a handler only in a compatible, explicitly enabled profile. Registration alone never grants access. Normal scope checks, approvals and complete resource bindings still apply.

### Governed operations

An operation that changes or reads through a governed provider declares `governed: true` and implements `plan/2`. Registration refuses one without the other. `plan/2` gets the context and the input, contacts the provider if it has to, and returns what the call would do as the fields of [`ExOS.Policy.Request`](../lib/exos/policy/request.ex) except those about the caller. It must change nothing. It runs in a dispatch slot and within the time limit below. If it fails, takes too long or leaves a field out, the call is refused. Return `{:error, code}` with a code other than `:unavailable` if the provider answered that it cannot do this. The submitter then learns `plan_refused` instead of `provider_unavailable`.

A write returns `{:ok, plan, preview}`. The preview is a JSON object with what the approver may see. It names a value that may be a password instead of showing it. Without a preview nobody is asked and the submitter learns `plan_refused`. ExOS reads the fields described at [`c:ExOS.Capability.plan/2`](../lib/exos/capability.ex) to see whether the preview shows every restricted setting. If it hides one, nobody is asked either.

The handler does not receive the admitted plan yet, so nothing here proves that it submits exactly that. The [provider contract](../openspec/changes/add-governed-incus-providers/design.md) adds this before any real provider is registered.

The deployment policy applies on top of the scopes. For a read, the host grants and resource bindings on this page still decide who may call it. A governed write is [open in namespaces](execution-intake.md#governed-writes), which the baseline names in the mode `baseline` and a host entry without a caller in the others. An entry in `ExOS.Dispatcher` has no effect on it. Such a write therefore declares a `namespace_field`, and has no other field in `resource_fields`. The namespace in the plan has to be the one in the input. The same rule applies to discovery, the intake, local calls and admission. A destructive operation still needs an approval, even where the policy would not ask for one. The digest of the request covers the complete input, plan and preview, and the approval counts only while the provider resolves the call to that same plan and preview. The policy alone names the approvers. An entry in `ExOS.Capability.Approvals` has no effect on a governed write. An approver can approve only what the policy grants at that moment. They see the request in the [feed, the snapshot and the journal](execution-intake.md#decide-a-governed-write) while they can decide it.

### Approved binary input

A destructive handler that implements `execute_stream/4` receives the trusted
context, approved manifest, lazy binary source and a function to recheck
authorization. The adapter uses `ExOS.Dispatcher.dispatch_stream/6`. The handler
must verify all bytes against the manifest and call the check immediately
before publication. See [stream a file](workspace.md#stream-a-file).
Only report `:incomplete` or `:transfer_limit` for known pre-publication failures.
Use `:failed` when effects are uncertain so the journal records `:indeterminate`.

## Call from an adapter

The trusted adapter derives the caller from an authenticated local identity or a verified credential. Never build this map from client input. The host grants permissions for an exact gateway, principal, target, operation and contract version. The caller's scopes and a single grant must each contain all required permissions. Missing policy denies access.

For a resource-independent operation, declare `resource_fields: []` and configure a permission list. Existing descriptors must add the field before registration.

```elixir
config :exos, ExOS.Dispatcher, %{
  {"local", "alice", "pi", "fixture.read", "1"} => ["fixture.read", "host.inspect"]
}
```

```elixir
caller = %{gateway: "local", principal: "alice", target: "pi", scopes: ["fixture.read", "host.inspect"]}
{:ok, descriptor} = ExOS.Dispatcher.describe(caller, "fixture.read")
ExOS.Dispatcher.dispatch(caller, descriptor.operation_id, descriptor.contract_version, %{"name" => "example"})
```

`describe/2` returns only the public descriptor if at least one complete grant exists. It never returns granted resource names. Use `discover(caller, %{})` to list authorized resource-independent operations.

## Scope a read to resources

The [profile fixture](../test/exos/capability_policy_test.exs) declares `resource_fields: ["profile", "workspace"]`. Name every input that selects a protected resource. Changing the binding or meaning of these fields requires a new contract version. Each grant must supply exactly those fields together. Up to 64 grants may be supplied per key.

```elixir
config :exos, ExOS.Dispatcher, %{
  {"local", "alice", "pi", "fixture.profile", "1"} => [
    %{permissions: ["profile.read", "workspace.read"],
      resources: %{"profile" => "alpha", "workspace" => "one"}},
    %{permissions: ["profile.read", "workspace.read"],
      resources: %{"profile" => "beta", "workspace" => "two"}}
  ]
}
```

```elixir
caller = %{gateway: "local", principal: "alice", target: "pi", scopes: ["profile.read", "workspace.read"]}
resources = %{"profile" => "alpha", "workspace" => "one"}
[descriptor] = ExOS.Dispatcher.discover(caller, resources)
ExOS.Dispatcher.dispatch(caller, descriptor.operation_id, descriptor.contract_version, resources)
```

Discovery matches the complete resource map. The example denies `alpha` in workspace `two`. Resource IDs start with an ASCII letter, digit or underscore and may also contain dots, colons and hyphens. They must fit the schema and the 128-byte limit. Matching is literal and case-sensitive. Privileged helpers must independently constrain the actual objects they use.

Dispatch resolves the live binding and rechecks current grants and caller scopes on every call. It extracts resources from validated arguments. A grant revoked after discovery can no longer authorize a new call. Missing, hidden, withdrawn, mismatched and out-of-scope operations return `:unavailable`. A caller with access to the contract receives `:invalid_input` for a malformed argument object.

## Preview and approve a destructive operation

This section is about operations of ExOS core. A [governed write](execution-intake.md#decide-a-governed-write) is decided over HTTP and needs none of these grants.

A destructive descriptor must name at least one resource field. Its description and complete input must specify the intended effect. Include immutable resource identities or revisions when a name alone can refer to a different object at execution. Bind the handler to those identities and check them against the actual resources. Reserve `approved`, `approval` and `approval_id` for the dispatcher.

Configure separate grants for the requester and approver. Each grant covers one operation, contract version and resource combination on the target.

```elixir
config :exos, ExOS.Dispatcher, %{
  {"local", "alice", "pi", "fixture.delete", "1"} => [
    %{permissions: ["document.delete"], resources: %{"profile" => "alpha"}}
  ]
}

config :exos, ExOS.Capability.Approvals, %{
  {"local", "owner", "pi", "fixture.delete", "1"} => [
    %{permissions: ["approvals.decide"], resources: %{"profile" => "alpha"}}
  ]
}
```

The trusted adapter derives `requester` and `approver` from independent authenticated sessions. Their scopes must include `document.delete` and `approvals.decide`, respectively. The same principal cannot decide their own request, even if granted both permissions.

```elixir
input = %{"profile" => "alpha", "document" => "notes"}
{:ok, %{result: plan}} = ExOS.Dispatcher.dry_run(requester, "fixture.delete", "1", input)

# Display the complete plan privately. Only call this after the approver's explicit decision.
{:ok, :approve} = ExOS.Capability.Approvals.decide(approver, plan, :approve)

ExOS.Dispatcher.dispatch(requester, "fixture.delete", "1", input, plan.approval_id)
```

The dry run records the request without invoking the handler or changing the managed resource. Its correlation ID is the approval ID. A keyed digest binds the request ID, requester, gateway, target, operation, version, description, exact canonical input, effect, registered module, descriptor and expiry. Preserve the returned preview for review in the trusted adapter. ExOS stores the digest, lifecycle metadata and the sealed preview, which it cannot read back. Request a fresh preview if the original is lost. The digest key exists only in memory, so a restart also ends pending approvals.

Plans expire five minutes after creation. A host may shorten that interval with `config :exos, :approval_ttl_ms, 60_000`. Expiry also applies to approved plans. The first decision is final. Use `:deny` to refuse a plan. A missing, denied, mismatched, expired or spent approval returns `:approval_required` without invoking the handler.

The host refuses new requests, decisions and execution while its clock trails the latest recorded journal time. On a decision or consumption attempt, reaching the expiry with either clock time or the journal's highest timestamp permanently closes the plan. Moving the clock backward cannot reopen a recorded expiry.

Consumption and the mutation intent commit in one SQLite transaction. Only the winning dispatch can proceed. The worker rechecks the binding, permissions and expiry before invoking the handler. Once committed, an approval stays spent even if the worker stops or the outcome cannot be recorded. Investigate an `:indeterminate` result before attempting any further operation.

## Configure admission limits

These host defaults apply to local capability dispatch. Supply the complete map to override them.

```elixir
config :exos, ExOS.Capability.Budget, %{
  max_concurrent: 8,
  per_principal: 2,
  timeout_ms: 5_000,
  max_output_bytes: 65_536
}
```

All four values must be positive integers. The host permits up to 64 concurrent workers, a per-principal limit up to the host limit, a worker deadline up to 300,000 ms and an output limit up to 4,194,304 bytes. Invalid configuration makes dispatch and previews unavailable.

Each execution reserves a slot before recording intent or consuming approval. A principal shares its allowance across targets and gateways. At capacity the caller receives `:limit_exceeded` and the journal records a denial. No worker starts. A still-valid approval remains available for an explicit later call. A worker retains its slot and deadline even if its caller exits. Journal writes have separate deadlines.

The byte limit covers the canonical JSON encoding of the successful result or complete dry-run preview. An oversized preview creates no approval request. An oversized result or worker timeout returns `:limit_exceeded` for reads and `:indeterminate` after a destructive intent. Handlers must also bound their own resource use while producing results.

## Durable audit

Use the existing [execution journal](../openspec/changes/add-execution-journal/design.md) for intents, audit events and approval decisions. ExOS stores it through Ecto in the service account's private SQLite database, with WAL and full synchronous commits. Keep the directory, database and WAL files outside agent workspaces and inaccessible to workload accounts. The journal writer serializes commits. SQLite triggers block updates and deletes, and the hash chain supports local integrity checks. Protecting against a privileged rewrite or rollback requires independently retained checkpoints.

The journal is the source of truth for approval state. The `capability_approvals` projection links the request, decision and any consuming intent to their journal sequences. Each update commits with its event.

Before asking for a plan, ExOS checks that the caller may still use that namespace. Before asking a governed module to resolve a plan again, it also checks the approval, the policy installation and the approver's authority. A separate keyed digest in the request binds the caller, execution if present, approval ID, complete input, descriptor and module. A copied ID cannot send changed input to the planner. The writer still checks the full plan and current policy when it records the intent.

Each dispatch has one correlation ID. Entries include sequence, time and known gateway, principal and target. Decisions about [governed operations](#governed-operations) name the [policy](deployment-policy.md#at-admission) that made them. Metadata holds only identifiers and decisions, never argument values, grants, results or exception messages. The namespace of a call, such as an Incus project, stands in the field `namespace` of each of its entries.

### Sealed content

Arguments and results are stored as content sealed to the gateway's [reader key](gateway-access.md#provision-a-journal-reader-key). ExOS cannot open it. [Journal reads](execution-intake.md#read-the-journal) return the sealed bytes to an authorized caller.

- A local call keeps its operation, version and input with the intent or denial. A gateway's signed submission has its own `request` entry.
- `approval_requested` and `approval_decided` keep what the approver sees. For an operation of ExOS core that is the complete plan with its input. For a governed write it is the provider's preview with the requester, target, operation, version, effects and expiry, without the input.
- `capability_outcome` keeps the complete result, except for a [provider's read](#results-of-provider-reads). ExOS returns a result only after this entry commits.

Without a reader key a call or dry run returns `:reader_key_unavailable` before its intent. If the key is withdrawn while a handler runs, the outcome entry is marked `withheld` and the caller gets `:failed` for a read or `:indeterminate` for a destructive operation.

#### Results of provider reads

An agent can read often, and a result can have 256 KiB. Stored results would push older content out of the [limited space](linux-bootstrap.md#journal-storage), such as the request of an earlier create. So the outcome of a provider's read has no sealed content. Its metadata has the result's size and a digest:

```json
"result": {"length": 5120, "sha256": "9c1f…"}
```

Whoever has a copy of the result and can open the sealed request can check that the copy is genuine. The digest is the SHA-256 of these bytes: `exos-read-result/1`, a zero byte, the `nonce` of the request, a zero byte and the result as JSON. `length` counts the bytes of that JSON. It has no whitespace, and the keys of every object are in the order of their bytes. The [code](../lib/exos/providers/reads.ex) is short. The nonce is sealed, so the digest does not confirm a guess at the result.

| Event | When it is written |
| --- | --- |
| `approval_requested` | The dry run records its plan digest, its expiry and a keyed digest of its resources. |
| `approval_decided` | An authorized approver approves or denies the matching preview. |
| `approval_expired` | An attempt observes expiry and commits the terminal marker with the journal event. |
| `capability_denied` | Authorization, validation or admission fails. No handler runs. |
| `capability_intent` | The initial policy and input checks pass. The dispatcher waits for commit, then rechecks registration and authorization in the worker before calling the handler. |
| `capability_outcome` | The attempt ends. The entry links to the intent sequence and records a stable code such as `ok`, `revoked`, `failed` or `limit_exceeded`. |
| `capability_accepted` | The backend of a provider took a write. The entry has its `native_operation_id`. |
| `capability_reconciled` | A provider could say later how a write ended whose outcome was `indeterminate`. The entry names that outcome in `outcome_sequence`. There is at most one for each intent. |

Failure to commit an intent blocks the handler and returns `:journal_unavailable`. Failure to commit an outcome withholds the result and returns `:journal_unavailable` for a read or `:indeterminate` for a destructive operation. A caller exit or service interruption can also leave an intent without an outcome.

With too little [free storage](linux-bootstrap.md#journal-storage) a call or dry run returns `:storage_low` before its intent. An existing receipt can still be recovered.

### Recover after interruption

Before starting workers or accepting registrations, ExOS checks the journal for intents without outcomes. The current handlers provide no independent way to verify completion. For each incomplete intent, ExOS appends one `capability_outcome` with code `indeterminate`, recovery marker `restart`, the original correlation ID, intent sequence and any approval ID. A unique index prevents a second outcome. Recovery never invokes a handler or restores a spent approval.

An execution whose [streamed output](#stream-output) is still being collected is left out. It keeps running and ends with the outcome its producer reports.

If recovery cannot read or commit the journal, the runtime fails to start. Check the service logs, database access and free space, then restart with the intact journal. Missing dispatch policy logs a warning and denies operations until the host installs grants. Restore the trusted configuration and registrations before resuming work.

Use operator lookup to inspect the interrupted request. Compare the target's actual state with the intended change before deciding whether to request a fresh approval. An incomplete intent alone cannot prove whether the effect occurred.

### Stream output

A handler returns one bounded result. An operation that streams output instead needs a producer that can repeat what ExOS has not stored yet, even after ExOS restarts. No current operation streams, so this is the contract for the first one that does.

1. Implement [`ExOS.Journal.Producer`](../lib/exos/journal/producer.ex) and register it by name in host configuration: `config :exos, ExOS.Journal.Collector, producers: %{"provider" => MyProducer}`.
2. Call `ExOS.Journal.Collector.reserve/4` with the recorded execution before its intent. It reserves disk space for the whole output and refuses an unregistered producer.
3. Commit the intent, start the operation and call `start/1`. If the operation does not start, call `cancel/1`.

ExOS seals each chunk, writes it to disk and only then tells the producer to discard it. If it cannot, it stops reading, so the producer has to wait. Chunks enter the journal in order as `execution_output` entries, and the end of the output commits the `capability_outcome`.

If a chunk is lost, damaged or different from the one already recorded, ExOS writes a `journal` entry with event `output_gap`, the ordinal and the reason. It keeps all other chunks and ends the execution as `indeterminate`. Damaged records move to `spool/conflicts` in the state directory. ExOS never runs the operation again.

### Operator lookup

Give an operator a separate host grant on the target and require `journal.read` in the authenticated caller's scopes. For example, to grant the local owner access on `pi`, configure the host with the following entry.

```elixir
config :exos, ExOS.Capability.Audit, %{
  {"local", "owner", "pi"} => ["journal.read"]
}
```

The active [deployment policy](deployment-policy.md#who-the-owner-can-name) can name an operator reader instead of this grant. The scope is still required.

From trusted operator code, pass the correlation ID from the dispatch response.

```elixir
operator = %{gateway: "local", principal: "owner", target: "pi", scopes: ["journal.read"]}
{:ok, events} = ExOS.Capability.Audit.lookup(operator, correlation_id)
```

Lookup by approval ID returns the request, any decision and any recorded expiry. Lookup by dispatch correlation ID returns the denial or the intent and any recorded outcome in sequence order. The intent links back to the approval ID. Invalid IDs, missing records and unauthorized lookups return `{:error, :unavailable}`. This local API exposes only metadata. Gateways use the [journal routes](execution-intake.md#read-the-journal) instead, which can also return sealed content.

## Handle the outcome

The handler receives `execute(%{gateway: ..., principal: ..., target: ..., correlation_id: ...}, input)`. Return `{:ok, result}` with a schema-valid object or `{:error, declared_code}`. Malformed output, undeclared errors and exceptions become `:failed` for reads or `:indeterminate` after a destructive intent. Keep secrets out of declared fields and logs.

Every dispatch generates a UUIDv7 correlation ID and returns one of these shapes.

- `{:ok, %{correlation_id: id, result: %{"ready" => true, "count" => 2}}}`
- `{:error, %{correlation_id: id, code: :not_found}}`

The dispatcher never retries a handler. See [admission limits](#configure-admission-limits) for the distinction between capacity denial and a limit reached during execution.
