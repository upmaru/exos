# Execution intake

The private gateway can submit one step and recover its receipt after losing a response. HTTP 202 means ExOS has committed the receipt and its journal event. This slice performs **no provider calls**. The initial stage is `recorded`. A lookup or redelivery after the original deadline closes an unsubmitted step as `not_submitted` in the same database as the journal. Later requests cannot reopen that step.

## Send a request

Use a fresh [gateway assertion](../openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) with `api_version` set to `"1"`, the apex host and the selected target. Enrollment generations are refused until enrolled policy exists. The router must obtain an admission and pass the assertion and journal sequence to the controller once. Each submission and each status lookup needs a separate admission.

Send `POST /executions` with a signed inline JSON body. The gateway resolves routing and idempotency keys before forwarding. Keep the dispatch ID stable across retries and unique within the gateway.

```json
{
  "dispatch_id": "dispatch_build_42",
  "steps": [{
    "step_id": "create",
    "operation_id": "incus_instance_create",
    "contract_version": "1",
    "input": {"name": "build-42"}
  }]
}
```

The body must contain exactly one step and no extra envelope fields. The receiver checks framing, length and digest before JSON parsing. Duplicate object keys are refused. The controller reads only body fields, ignoring query parameters for execution arguments.

Read the returned `Location` using `GET /executions/{id}` with an empty signed body. Both responses include the execution ID, original deadline, latest receipt journal sequence, stage and step ID. A fresh assertion for the same body bytes, gateway, caller and target recovers the same receipt. Different bytes or ownership for that dispatch ID produce a conflict without an execution ID. Status lookup outside the caller's history returns 404.

## Host authorization

No grants ship by default. To exercise receipt creation in an isolated development host, configure an exact allowlist using the gateway, principal and target from its seed and signed claims.

```elixir
config :exos, ExOS.Executions, %{
  {"macus", "owner", "exos-vz-1"} => %{
    read_own: true,
    submit: [{"incus_instance_create", "1", %{"name" => "build-42"}}]
  }
}
```

The caller needs the signed scope `executions.read` and a current own-history grant for all receipt access. Creating a receipt also requires `executions.submit` and an exact match for operation, contract version and input. Redelivery with read access recovers existing work only. Removing the read grant blocks both lookup and redelivery.

The table stores the dispatch binding, step and operation identifiers, selected contract version, request digest, deadline and journal reference. Raw arguments are absent from the receipt and journal. A provider cannot reconstruct a command from a receipt. Production dispatch requires the governed policy, plan, approval and storage work in [ExOS #5](https://github.com/upmaru/exos/pull/5) and [ExOS #9](https://github.com/upmaru/exos/pull/9).
