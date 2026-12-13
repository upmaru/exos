# Read-only capability dispatch

Trusted Elixir adapters can describe and invoke registered reads through `ExOS.Dispatcher`. The release starts with an empty registry and no grants. The example uses the [test fixture](../test/exos/dispatcher_test.exs). No production operation is enabled.

[HTTP execution intake](execution-intake.md) still records receipts only. Keep agent calls on that path until approvals, sealed content and result retention are wired into dispatch. An intake grant cannot authorize a handler.

## Register a read

Implement `ExOS.Capability` and call `ExOS.Capability.Registry.register(MyRead)` from trusted host code. The registry binds the module privately to its validated `descriptor/0`. Return exactly these public fields.

| Field | Contract |
| --- | --- |
| `operation_id` | Stable, dotted lowercase name such as `fixture.read`. Each segment starts with a letter. Digits, underscores and hyphens may follow. |
| `contract_version` | An explicit version string such as `"1"`. Change it whenever callers or grants need to distinguish a new contract. |
| `description` | Nonblank public UTF-8 text, at most 1024 bytes. |
| `input_schema`, `result_schema` | Closed JSON objects as defined below. |
| `permissions` | One or more distinct scope names. All are required. |
| `resource_fields` | Distinct names of required string inputs that select resources. Use `[]` explicitly for a resource-independent read. |
| `effects`, `idempotent`, `approval`, `rollback` | Only `:read_only`, `true`, `:none` and `:not_applicable`, respectively. |
| `failure_codes` | A nonempty list of distinct handler failures drawn from `:not_found`, `:unavailable`, `:limit_exceeded` and `:failed`. |

Both schemas use string keys, with exactly `type: "object"`, `properties`, `required` and `additionalProperties: false`. List up to 32 properties. Each property declares a boolean, integer or string type. Strings also require `maxLength` from 1 through 4096 Unicode code points. Integers must fit the ExOS canonical JSON range of ±(2⁵³ − 1). Unsupported keywords, nested values and undeclared fields are rejected. For example, the fixture accepts this input schema.

```json
{
  "type": "object",
  "properties": {"name": {"type": "string", "maxLength": 8}},
  "required": ["name"],
  "additionalProperties": false
}
```

Registration returns `:ok`, `{:error, :invalid_capability}` or `{:error, :duplicate_operation}`. A rejected registration leaves the current binding intact. `Registry.withdraw(operation_id)` removes a binding for subsequent lookups. Already admitted reads may finish. Re-register trusted modules after a registry restart. Registration declares behavior and cannot sandbox code in the host VM.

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

## Durable audit

Use the existing [execution journal](../openspec/changes/add-execution-journal/design.md) for intents, audit events and future approval decisions. ExOS stores it through Ecto in the service account's private SQLite database, with WAL and full synchronous commits. Keep the directory, database and WAL files outside agent workspaces and inaccessible to workload accounts. The journal writer serializes commits. SQLite triggers block updates and deletes, and the hash chain supports local integrity checks. Protecting against a privileged rewrite or rollback requires independently retained checkpoints.

The journal is the source of truth for approval state. When task 3.3 enables approvals, record the actor, target, plan digest, expiry and decision there. Update the approval projection in the same transaction as the corresponding event. Consume a grant atomically with its protected mutation intent. The current dispatcher accepts only reads that require no approval.

Each dispatch has one correlation ID. Entries include sequence, time and known gateway, principal and target. The dispatcher records only identifiers and decisions, excluding argument values, grants, results and exception messages.

| Event | When it is written |
| --- | --- |
| `capability_denied` | The operation is unavailable or the arguments fail validation. No handler runs. |
| `capability_intent` | The initial policy and input checks pass. The dispatcher waits for commit, then rechecks registration and authorization in the worker before calling the handler. |
| `capability_outcome` | The attempt ends. The entry links to the intent sequence and records a stable code such as `ok`, `revoked`, `failed` or `limit_exceeded`. |

A failed append returns `:journal_unavailable`. Failure to commit the intent blocks the handler. Failure to commit the outcome withholds the result. A caller exit or service interruption can also leave an intent without an outcome. Treat that history as incomplete and never infer that the handler ran or retry automatically. Restart reconciliation belongs to task 3.4.

### Operator lookup

Give an operator a separate host grant on the target and require `journal.read` in the authenticated caller's scopes. For example, to grant the local owner access on `pi`, configure the host with the following entry.

```elixir
config :exos, ExOS.Capability.Audit, %{
  {"local", "owner", "pi"} => ["journal.read"]
}
```

From trusted operator code, pass the correlation ID from the dispatch response.

```elixir
operator = %{gateway: "local", principal: "owner", target: "pi", scopes: ["journal.read"]}
{:ok, events} = ExOS.Capability.Audit.lookup(operator, correlation_id)
```

Lookup returns the denial or the intent and any recorded outcome in sequence order. Invalid IDs, missing records and unauthorized lookups return `{:error, :unavailable}`. This local API exposes only dispatch metadata. Agent access and content retrieval remain outside this interface.

## Handle the outcome

The handler receives `execute(%{gateway: ..., principal: ..., target: ..., correlation_id: ...}, input)`. Return `{:ok, result}` with a schema-valid object or `{:error, declared_code}`. Malformed output, undeclared errors and exceptions become `:failed`. Keep secrets out of declared fields and logs.

Every dispatch generates a UUIDv7 correlation ID and returns one of these shapes.

- `{:ok, %{correlation_id: id, result: %{"ready" => true, "count" => 2}}}`
- `{:error, %{correlation_id: id, code: :not_found}}`

Eight supervised workers can run concurrently. A full pool or a five-second worker timeout returns `:limit_exceeded`. Journal writes have separate deadlines. The dispatcher never retries a handler. Correlation identifies one attempt and provides no replay guarantee.
