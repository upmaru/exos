# Proposal

## Why

[`add-governed-incus-providers`](../add-governed-incus-providers/proposal.md) governs `incus_instance_create` and, while governed mode is active, closes exec and every other mutating Incus path to agent credentials. An agent that works on code through MCP, such as Claude Code running on the owner's Mac, therefore cannot run a command or read a file in a governed instance. Owners also need rules about what agents may see, for example that no agent reads a `.env` file, and those rules must hold whatever command the agent runs.

## What Changes

- Govern three agent operations on Incus containers through the `exos-incus` provider: running a noninteractive command (`incus_instance_exec`), reading a file and writing a file. They replace the closed paths for these operations and use the same execution resource, receipts, approvals, outcome stages and activity feed as governed create.
- Extend the allowlist policy with command grants and file rules. File rules name path patterns with the decisions read, read and write, read only or no access, and the narrowest matching rule wins. Baseline and owner grants both carry them.
- Enforce file rules in the kernel for the whole process tree of each governed command and each governed file operation. Enforcement applies to files created after admission, cannot be removed by the confined processes, and does not affect the instance's own workload processes. ExOS never decides file access by inspecting command text.
- Serve governed file reads and writes through the same confined launcher as commands rather than through the Incus file API, so one enforcement point covers both.
- Record command, path, decision, exit status and kernel refusals as execution events. Journal command output and file contents as sealed content, and keep them out of events, the feed and logs.
- Refuse governed commands and file operations on virtual machines in this change, because ExOS cannot enforce rules inside a guest kernel.

## Capabilities

### New Capabilities

- `governed-instance-access` covers governed commands and file operations in Incus containers, command grants and file rules, kernel enforcement, exact command and file plans, outcomes, output handling and activity events.

### Modified Capabilities

None. This change depends on the `deployment-policy` and `governed-provider-execution` capabilities that `add-governed-incus-providers` introduces, and adds its requirements in a separate capability so that change can be archived first.

## Impact

- Records output through `add-execution-journal`, which must ship first or alongside.
- Requires `add-governed-incus-providers` to be qualified: policy modes, the private execution API, receipts, approvals and the target activity feed.
- `providers/exos-incus/` gains the exec and file contracts, the confined launcher and the enforcement service. The enforcement mechanism needs a qualification spike before implementation (design decision 3).
- `opsmaru-incus` needs read-only preparation and prepared-plan submission for `incus_instance_exec`, as it does for create.
- Macus relays the new operations and events and shows file rules in its policy editor. Docker CLI traffic and the native `/1.0` operator path stay outside governance.
