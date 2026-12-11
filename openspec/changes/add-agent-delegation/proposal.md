# Proposal

## Why

The main reason to run an agent inside an instance is delegation. An outside agent such as Claude Code or Codex on the owner's Mac hands a task to a pi agent that uses a different model, typically one the owner runs themselves on a Mac Studio or DGX Spark, steers it while it works, and takes the result back. `add-agent-gateway` gives instance agents identity, MCP and models, but nothing yet lets an outside agent hand over a task, steer it, or share the code it is working on.

Sharing code applies to both kinds of agent: an outside agent working on files on the Mac wants an instance to build and test the same files, and a delegated agent must edit files the outside agent can then review. Incus disk devices already mount host paths into instances, and Macus already shares owner-chosen Mac folders into the appliance over VirtioFS and maps Docker bind mounts through them.

## What Changes

- **Mounts as governed operations.** `instance.mounts.add` and `instance.mounts.remove` attach a folder from a host share to an instance as an Incus disk device. Sources must lie inside a share, read-only unless the share is writable, and a writable mount needs the owner's approval by default.
- **Tasks for instance agents.** `agents.tasks.start`, `agents.tasks.send` (steer or follow up), `agents.tasks.interrupt` and `agents.tasks.get` let the principal that provisioned an agent give it work, steer it and read its progress and result.
- **A runner in each agent image.** `exos-agent-runner` connects out through the instance's agent socket and drives the program in its own structured mode: pi's RPC mode, Codex's app-server and Claude Code's stream-json mode. The container never accepts connections.
- **Choosing a model.** `models.providers.list` shows an outside agent the providers it may provision on: their models, whether each is local or a cloud API, and how many requests a local server takes at a time. It shows no keys or addresses. The developer decides what to delegate and to which model; ExOS does not judge tasks.
- **The outside agent orchestrates.** It prepares the work on the Mac (for example a git worktree per task), then mounts it, provisions or starts the agent and starts the task. These can be one batch (`add-batch-execution`) with one approval.

## First release

Delegation to pi is the first release of the agent work in this pull request: the agent gateway, the relay for API and owner-run model servers, the pi image, provisioning, mounts, the runner with its pi adapter, tasks and batch execution. Codex and Claude Code agents, their runner adapters and sign-in slots follow. Design decision 7 lists the tasks on each side.

## Capabilities

### New Capabilities

- `instance-mounts`: mounting host-share folders into instances.
- `agent-tasks`: the runner, task operations, steering, progress, results and their retention.

### Modified Capabilities

None in main specs. Builds on `add-agent-gateway` and `add-batch-execution` in this pull request.

## Impact

- **Prerequisites:** `add-agent-gateway`, `add-batch-execution`, and upmaru/exos#5 for governed Incus device operations.
- **Macus:** maps Mac paths to share paths with the same rules it uses for Docker bind mounts, exposes these operations through MCP, and shows delegation on the Agents graph (macus `add-agent-provisioning`).
- **Hosts without Macus:** have no shares; mounts are refused with `no_shares`, and code moves through git.
