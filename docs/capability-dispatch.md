# Read-only capability dispatch

Trusted Elixir adapters can describe and invoke registered reads through `ExOS.Dispatcher`. The release starts with an empty registry and no grants. The example uses the [test fixture](../test/exos/dispatcher_test.exs). No production operation is enabled.

[HTTP execution intake](execution-intake.md) still records receipts only. Keep agent calls on that path until resource policy, approvals, journaling and result retention are wired into dispatch. An intake grant cannot authorize a handler.

## Register a read

Implement `ExOS.Capability` and call `ExOS.Capability.Registry.register(MyRead)` from trusted host code. The registry binds the module privately to its validated `descriptor/0`. Return exactly these public fields.

| Field | Contract |
| --- | --- |
| `operation_id` | Stable, dotted lowercase name such as `fixture.read`. Each segment starts with a letter. Digits, underscores and hyphens may follow. |
| `contract_version` | An explicit version string such as `"1"`. Change it whenever callers or grants need to distinguish a new contract. |
| `description` | Nonblank public UTF-8 text, at most 1024 bytes. |
| `input_schema`, `result_schema` | Closed JSON objects as defined below. |
| `permissions` | One or more distinct scope names. All are required. |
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

The adapter authenticates the caller and derives identity and scopes independently of JSON input. The host provisionally grants an exact gateway, principal, target, operation and version the listed permissions. This is suitable only for resource-independent fixture reads. Configure the host separately from any client request.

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

Discovery returns only the public descriptor or `{:error, :unavailable}`. Dispatch resolves the live binding and rechecks both the host grant and caller scopes on every call. Missing, hidden, withdrawn and version-mismatched operations return `:unavailable`. Only authorized callers receive `:invalid_input` for an invalid argument object.

The handler receives `execute(%{gateway: ..., principal: ..., target: ..., correlation_id: ...}, input)`. Return `{:ok, result}` with a schema-valid object or `{:error, declared_code}`. Malformed output, undeclared errors and exceptions become `:failed`. Keep secrets out of declared fields and logs.

Every dispatch generates a UUIDv7 correlation ID and returns one of these shapes.

- `{:ok, %{correlation_id: id, result: %{"ready" => true, "count" => 2}}}`
- `{:error, %{correlation_id: id, code: :not_found}}`

Eight supervised workers can run concurrently. A full pool or a five-second timeout returns `:limit_exceeded`. The dispatcher never retries a handler. Correlation identifies one attempt and provides no durable receipt or replay guarantee.
