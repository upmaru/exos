# Linux host sample

`system.sample` takes `{}`. Contract version `"2"` combines Linux measurements, ExOS service health and local BEAM counters in one read. Grant `host.inspect` only to principals allowed to see that information. In a container the service's procfs view can include host-wide counters and interfaces in the container's network namespace.

## Enable and call

The registry starts empty and holds one version per operation ID. Register the handler from trusted Linux host code after each registry start. Registration performs no sampling.

```elixir
:ok = ExOS.Capability.Registry.register(ExOS.Inspection.Host)
```

For a gateway, include the following entries in the existing [dispatcher policy](capability-dispatch.md) and [execution grants](execution-intake.md#host-authorization). Substitute the provisioned gateway, principal and target.

```elixir
config :exos, ExOS.Dispatcher, %{
  {"macus", "owner", "exos-vz-1", "system.sample", "2"} => ["host.inspect"]
}

config :exos, ExOS.Executions, %{
  {"macus", "owner", "exos-vz-1"} => %{read_own: true, submit: [{"system.sample", "2", %{}}]}
}
```

Sign a new `POST /executions` with API version `"1"` and sorted scopes `["executions.read", "executions.submit", "host.inspect"]`. Use a new dispatch ID for each new reading.

```json
{
  "dispatch_id": "host_read_42",
  "nonce": "3q2-7wAAECAwQFBgcICQoL",
  "steps": [{"step_id":"sample","operation_id":"system.sample","contract_version":"2","input":{}}]
}
```

Only the original successful response includes the sample. A workspace-only caller cannot discover or invoke the operation. Non-Linux systems return `unavailable`.

**Existing hosts** can retain the Linux-only contract by registering `ExOS.Inspection.Linux` and keeping `"1"` in both grants and the submitted step. The version 1 schema rejects additional fields. To switch a live registry, withdraw `system.sample` before registering the new handler, update both grants and refresh the gateway catalog. The execution API version stays `"1"`. Prior grants cannot release the expanded sample.

## ExOS service and BEAM fields

Version 2 reads these fields once after the Linux counters. The service check counts live registered processes under the ExOS supervisor. It covers the repository, PubSub, gateway keys, journal writer, capability runtime, dispatch workers supervisor, budget, registry, catalog and endpoint. The one-time migrator is excluded. This is a liveness check. A running process can still be unresponsive, lack a usable seed or have a failing dependency. An offline service requires the independent operator recovery route.

| Field | Meaning |
| --- | --- |
| `service_available` | True when the ExOS supervisor is live. Otherwise the three service fields below are omitted. |
| `service_state` | `running` when all expected registrations are live, `degraded` when any is missing. |
| `service_live_components` | Count of live registrations in the fixed set. |
| `service_expected_components` | Size of that set, currently 10. |
| `beam_process_count` | Current BEAM process count across the VM. |
| `beam_process_limit` | Maximum number of processes configured for this VM. |
| `beam_schedulers_online` | Number of normal BEAM schedulers online. |
| `beam_uptime_ms` | Milliseconds elapsed since this VM started, measured with the monotonic clock. Linux uptime continues across a VM restart. |
| `beam_memory_available` | False when allocation accounting is unsupported or outside the JSON integer range. The other counters remain available. |
| `beam_memory_bytes` | Total bytes allocated according to [Erlang memory accounting](https://www.erlang.org/docs/26/man/erlang.html#memory-1), when available. This value differs from operating system RSS. |

### Authorized and denied reads

In an isolated ARM64 Linux release, the local dispatcher returned these fields to an operator with a version 2 grant and `host.inspect`. The process limit and online schedulers matched the VM's `:erlang.system_info/1` readings. The measured VM uptime fell between readings taken before and after dispatch.

```json
{
  "service_available": true,
  "service_state": "running",
  "service_live_components": 10,
  "service_expected_components": 10,
  "beam_process_count": 498,
  "beam_process_limit": 1048576,
  "beam_schedulers_online": 16,
  "beam_uptime_ms": 590,
  "beam_memory_available": true,
  "beam_memory_bytes": 57606955
}
```

Stopping the catalog in that container changed the next sample to `degraded` with 9 live components. Restarting it restored `running`. A caller with only `workspace.read` saw an empty search result and received `unavailable` with a correlation ID and no metrics. The [signed gateway test](../test/exos/web/execution_controller_test.exs) gives a workspace principal receipt access and submission rights and verifies that the missing inspection grant still prevents disclosure.

## Linux fields in both versions

`sampled_at_ms` records Unix time in milliseconds at the end of collection. The handler reads counters twice with a 250 ms pause. Each interval measures elapsed monotonic time between the midpoints of that source's reads. Integer ratios round down. One basis point is 0.01%.

| Group | Fields and meaning |
| --- | --- |
| CPU | `cpu_busy_basis_points` over `cpu_interval_us` microseconds. From the aggregate [procfs stat counters](https://docs.kernel.org/filesystems/proc.html), use the first eight tick deltas, excluding idle and I/O wait from busy ticks. Steal counts towards busy time. Guest counters overlap user and nice and are omitted. |
| Memory | `memory_total_bytes` and `memory_available_bytes` use MemTotal and MemAvailable from /proc/meminfo multiplied by 1024. `memory_used_bytes` is their difference. |
| Disk | `disk_peak_busy_basis_points` over `disk_interval_us`. Take the largest increase in [diskstats I/O milliseconds](https://docs.kernel.org/admin-guide/iostats.html) across devices and partitions, capped at 100% of elapsed time. This estimates I/O activity. |
| Network | `network_rx_bytes_per_second` and `network_tx_bytes_per_second` over `network_interval_us`. Sum [interface byte deltas](https://docs.kernel.org/networking/statistics.html) in /proc/net/dev excluding lo. Layered interfaces can count traffic more than once. |
| Uptime | `uptime_ms` converts the first [uptime value](https://man7.org/linux/man-pages/man5/proc_uptime.5.html) to milliseconds. The source has centisecond precision. |

The five flags are `cpu_available`, `memory_available`, `disk_available`, `network_available` and `uptime_available`. A false flag omits the group's numeric fields. Zero means a measured zero. Missing or malformed sources, reads over 256 KiB, counter regressions, changed device sets and unusable intervals affect only the relevant group. No eligible network interfaces or disk rows means that group is unavailable.

## Live comparison

An ARM64 NixOS 25.11 environment under OrbStack ran the sampler with Elixir 1.18.6 and OTP 28. An independent calculation using the same pairs of timestamped procfs reads matched all 11 numeric measurement and interval fields.

| Source | Reference reading | Returned measurement |
| --- | --- | --- |
| CPU | 3 busy ticks of 411 in 255,752 µs | 72 basis points |
| Memory | 16,817,954,816 total and 14,043,488,256 available bytes | 2,774,466,560 used bytes |
| Disk | 0 ms increase in 255,842 µs | 0 basis points |
| Network | 0 bytes received and transmitted in 255,886 µs | 0 B/s in both directions |
| Uptime | 658810.77 seconds | 658,810,770 ms |

The [fixture tests](../test/exos/inspection/linux_test.exs) exercise nonzero disk and network activity. The [host tests](../test/exos/inspection/host_test.exs) cover runtime measurements, partial samples, versioned grants and workspace denial.
