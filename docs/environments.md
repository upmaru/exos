# Discover execution environments

The gateway uses its existing [catalog](catalog.md) and [execution intake](execution-intake.md). Search for the two read-only contracts below and submit each as a single step with a fresh dispatch ID. ExOS serves no MCP endpoint. The signed assertion's `target` identifies the ExOS host. The input field `environment` selects a resource on that host.

| Operation (version 1) | Input | Result |
| --- | --- | --- |
| `environment.list` | `{}` | Sorted, unique IDs that are both configured and visible through `environment.describe` |
| `environment.describe` | `{"environment":"linux-dev"}` | One environment's identity, platform, readiness and permitted operation IDs |

A gateway with access to both [fixture environments](../test/exos/environment_test.exs) first receives `{"environments":["linux-dev","mac-desktop"]}`. Selecting the guest returns the following result.

```json
{
  "environment": "linux-dev",
  "os": "linux",
  "architecture": "x86_64",
  "kind": "guest",
  "ready": false,
  "operations": ["process.invoke"]
}
```

The fixture uses different architectures to test the distinction. The planned Apple silicon acceptance run uses an ARM64 guest. The operator supplies `ready` as a snapshot. A stopped guest can still report its supported operations. Search each ID for its current contract. Discovery grants no authority to execute, retry or redirect a workload.

## Provision a host

Install the following maps from trusted host code after startup. This example assumes an empty host configuration. On a shared host merge these entries into existing configuration and grants. Register the reads again after a registry restart.

```elixir
alias ExOS.Capability.Registry
host = "workstation"
inventory = %{
  "mac-desktop" => %{os: "macos", architecture: "arm64", kind: "host",
                     ready: true, operations: %{"application.launch" => "1"}},
  "linux-dev" => %{os: "linux", architecture: "x86_64", kind: "guest",
                   ready: false, operations: %{"process.invoke" => "1"}}
}

Application.put_env(:exos, ExOS.Environment, %{host => inventory})
:ok = Registry.register(ExOS.Environment.List)
:ok = Registry.register(ExOS.Environment.Describe)

inputs = for id <- Map.keys(inventory), do: %{"environment" => id}
permissions = ["environment.read"]
Application.put_env(:exos, ExOS.Dispatcher, %{
  {"local", "agent", host, "environment.list", "1"} => permissions,
  {"local", "agent", host, "environment.describe", "1"} =>
    for(input <- inputs, do: %{permissions: permissions, resources: input})
})

descriptions = for input <- inputs, do: {"environment.describe", "1", input}
Application.put_env(:exos, ExOS.Executions, %{
  {"local", "agent", host} =>
    %{read_own: true, submit: [{"environment.list", "1", %{}} | descriptions]}
})
```

Sign discovery requests with the sorted scopes `environment.read`, `executions.read` and `executions.submit`. Add any operation scopes whose availability the caller may see. The example above grants discovery alone, so both `operations` arrays start empty. To appear in a result, each workload operation must also be registered at the configured version, have all its required scopes and have a complete [host grant](capability-dispatch.md#scope-a-read-to-resources) binding the same `environment`. A legacy host-only operation cannot satisfy this check. The fixtures register stand-ins for the future providers.

## Selection rules

- IDs are case-sensitive, unique within a host and 1–128 ASCII bytes matching `[A-Za-z0-9_][A-Za-z0-9._:-]*` in full. Use the returned ID verbatim. The describe input requires exactly one `environment` string. There is no default target.
- Configure at most 32 environments per host, each with exactly the five fields above. Use `macos` or `linux`, `arm64` or `x86_64`, `host` or `guest`, a boolean and up to 32 operation ID to version pairs. macOS supports `application.launch` and `application.status` in this inventory. Linux uses `process.*` contracts. Native Linux uses `kind: "host"`.
- An invalid host inventory fails closed. An absent or unauthorized ID yields `unavailable` at dispatch. A list with no matching describe grants returns no IDs. The shared catalog contains schemas, never the inventory. Each read checks live grants. Receipt retries return metadata only.

[Task 1.2](../openspec/changes/support-macos-and-linux-environments/tasks.md) covers binding workload dispatch, approvals and audit to the selected ID. These reads do not launch Mac applications, contact guests or alter existing single-host inputs.
