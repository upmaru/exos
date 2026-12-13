# Proposal

## Why

An external agent can drive the entire job from the owner's Mac. It selects or creates a plain container, attaches its worktree and uses governed commands and file access to build, inspect and revise the code. The same workspace can also host a delegated coding task when the owner wants a runner such as pi.

Sharing code applies to both kinds of agent: an outside agent working on files on the Mac wants an instance to build and test the same files, and a delegated agent must edit files the outside agent can then review. Incus disk devices already mount host paths into instances, and Macus already shares owner-chosen Mac folders into the appliance over VirtioFS and maps Docker bind mounts through them.

## What Changes

- **Mounts as governed operations.** `instance.mounts.add` and `instance.mounts.remove` attach a folder from a host share to an instance as an Incus disk device. Sources must lie inside a share, read-only unless the share is writable, and a writable mount needs the owner's approval by default.
- **Tasks for instance agents.** `agents.tasks.start`, `agents.tasks.send` (steer or follow up), `agents.tasks.interrupt` and `agents.tasks.get` let the principal that provisioned an agent give it work, steer it and read its progress and result.
- **A gated runner on the common base.** `exos-agent-runner` connects out through the instance's agent socket and drives the program in its own structured mode: pi's RPC mode, Codex's app-server and Claude Code's stream-json mode. Its adapters share one contract shaped on the Agent Client Protocol (ACP), so an ACP adapter, such as `codex-acp` for Codex, can later replace a native one without changing tasks. The container never accepts connections.
- **Choosing a model.** `models.providers.list` shows an outside agent the providers it may provision on: their models, whether each is local or a cloud API, and how many requests a local server takes at a time. It shows no keys or addresses. The developer decides what to delegate and to which model; ExOS does not judge tasks.
- **Optional delegation.** The outside agent can submit one `agents.provision` plan with a worktree mount and an initial task. ExOS provisions pi, attaches the mount and then delivers the task after one approval.

## First release

The first release qualifies external orchestration on a plain container and optional delegation to pi. Delegation adds the agent gateway, the relay for API and owner-run model servers, the pinned pi view, provisioning, mounts, the runner with its pi adapter, tasks and batch execution. Codex and Claude Code agents, their runner adapters and sign-in slots follow. Design decision 7 lists the tasks on each side.

## Capabilities

### New Capabilities

- `instance-mounts`: mounting host-share folders into instances.
- `agent-tasks`: the runner, task operations, steering, progress, results and their retention.

### Modified Capabilities

None in main specs. Builds on `add-agent-gateway` and `add-batch-execution` in this pull request.

## Impact

- **Prerequisites:** Direct orchestration uses governed Incus create and access (`add-governed-incus-providers` and `add-governed-instance-access`) and share mounts. Delegation additionally uses `add-agent-gateway`. The provisioning plan is a single operation and does not depend on batch result references.
- **Macus:** maps Mac paths to share paths with the same rules it uses for Docker bind mounts, exposes these operations through MCP, and shows delegation on the Agents graph (macus `add-agent-provisioning`).
- **Hosts without Macus:** have no shares; mounts are refused with `no_shares`, and code moves through git.
