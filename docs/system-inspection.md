# Linux host sample

`system.sample` version `"1"` takes `{}`. It reads the Linux procfs visible to the ExOS service. In a container that view can include host-wide counters and interfaces in the container's network namespace. Grant `host.inspect` only to principals allowed to see that view.

## Enable and call

The registry starts empty. Register the handler from trusted Linux host code after each registry start. Registration performs no sampling.

```elixir
:ok = ExOS.Capability.Registry.register(ExOS.Inspection.Linux)
```

For a gateway, include the following entries in the existing [dispatcher policy](capability-dispatch.md) and [execution grants](execution-intake.md#host-authorization). Substitute the provisioned gateway, principal and target.

```elixir
config :exos, ExOS.Dispatcher, %{
  {"macus", "owner", "exos-vz-1", "system.sample", "1"} => ["host.inspect"]
}

config :exos, ExOS.Executions, %{
  {"macus", "owner", "exos-vz-1"} => %{read_own: true, submit: [{"system.sample", "1", %{}}]}
}
```

Sign a new `POST /executions` with API version `"1"` and sorted scopes `["executions.read", "executions.submit", "host.inspect"]`. Use a new dispatch ID for each new reading.

```json
{
  "dispatch_id": "host_read_42",
  "steps": [{"step_id":"sample","operation_id":"system.sample","contract_version":"1","input":{}}]
}
```

Only the original successful response includes the sample. A workspace-only caller cannot discover or invoke the operation. Non-Linux systems return `unavailable`.

## Interpret a sample

`sampled_at_ms` records Unix time in milliseconds at the end of collection. The handler reads counters twice with a 250 ms pause. Each interval measures elapsed monotonic time between the midpoints of that source's reads. Integer ratios round down. One basis point is 0.01%.

| Group | Fields and meaning |
| --- | --- |
| CPU | `cpu_busy_basis_points` over `cpu_interval_us` microseconds. From the aggregate [procfs stat counters](https://docs.kernel.org/filesystems/proc.html), use the first eight tick deltas, excluding idle and I/O wait from busy ticks. Steal counts towards busy time. Guest counters overlap user and nice and are omitted. |
| Memory | `memory_total_bytes` and `memory_available_bytes` use MemTotal and MemAvailable from /proc/meminfo multiplied by 1024. `memory_used_bytes` is their difference. |
| Disk | `disk_peak_busy_basis_points` over `disk_interval_us`. Take the largest increase in [diskstats I/O milliseconds](https://docs.kernel.org/admin-guide/iostats.html) across devices and partitions, capped at 100% of elapsed time. This estimates I/O activity. |
| Network | `network_rx_bytes_per_second` and `network_tx_bytes_per_second` over `network_interval_us`. Sum [interface byte deltas](https://docs.kernel.org/networking/statistics.html) in /proc/net/dev excluding lo. Layered interfaces can count traffic more than once. |
| Uptime | `uptime_ms` converts the first [uptime value](https://man7.org/linux/man-pages/man5/proc_uptime.5.html) to milliseconds. The source has centisecond precision. |

Every group has a boolean flag, for example `network_available`. A false flag omits the group's numeric fields. Zero means a measured zero. Missing or malformed sources, reads over 256 KiB, counter regressions, changed device sets and unusable intervals affect only the relevant group. No eligible network interfaces or disk rows means that group is unavailable.

## Live comparison

An ARM64 NixOS 25.11 environment under OrbStack ran the sampler with Elixir 1.18.6 and OTP 28. An independent calculation using the same pairs of timestamped procfs reads matched all 11 numeric measurement and interval fields.

| Source | Reference reading | Returned measurement |
| --- | --- | --- |
| CPU | 3 busy ticks of 411 in 255,752 µs | 72 basis points |
| Memory | 16,817,954,816 total and 14,043,488,256 available bytes | 2,774,466,560 used bytes |
| Disk | 0 ms increase in 255,842 µs | 0 basis points |
| Network | 0 bytes received and transmitted in 255,886 µs | 0 B/s in both directions |
| Uptime | 658810.77 seconds | 658,810,770 ms |

The [fixture tests](../test/exos/inspection/linux_test.exs) exercise nonzero disk and network activity. Service health and BEAM measurements follow in task 5.2.
