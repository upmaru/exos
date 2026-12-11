# Design

## Context

```
Claude Code on the Mac                                   appliance
  1. git worktree add ../app-pi-1        (its own work, on the Mac)
  2. execute steps:                       ── Macus /mcp ──▶ exOS core ── one plan, one approval
       instance.mounts.add  src/app-pi-1 → pi-1:/work (writable)
       agents.provision     pi on local-spark, instance pi-1
       agents.tasks.start   "make the failing tests pass"
  3. agents.tasks.get / send / interrupt  (polls, steers)
  4. reviews the diff in ../app-pi-1 and commits
                                                    pi-1 container
                                                      exos-agent-runner ⇄ pi --mode rpc
                                                      /work = /mnt/tama-shares/src/app-pi-1
                                                      models via 127.0.0.1:7300/llm/local-spark
```

## Goals

- One mechanism to share code with instances, for outside and inside agents alike.
- An outside agent can hand over a task, steer it and collect the result without a terminal.
- The instance never accepts inbound connections and never holds a secret.

## Non-Goals

- Copying or syncing files. Mounts are live views of share folders.
- Steering subscription agents unattended (see `add-agent-gateway`, design decision 6).
- Agents delegating to agents without the owner's grant.

## Decisions

### 1. Mounts come from host shares

- On Macus, shares are the owner's VirtioFS folders at `/mnt/tama-shares/<name>` in the appliance. `instance.mounts.add {instance, source, path, readonly}` takes a source relative to the shares root (for example `src/app-pi-1`). ExOS resolves it, refuses anything outside a share or reached through a symbolic link that leaves one, and adds an Incus disk device with `shift` so file ownership matches inside the container.
- A read-only share yields only read-only mounts. A writable mount needs the owner's approval by default; a read-only mount needs the `instance.mounts` grant only.
- Macus maps a Mac path to the source with the same `map_bind_source` rules it uses for Docker bind mounts, so Docker and agents follow one set of rules.
- Hosts without shares refuse with `no_shares`.

### 2. A worktree per task

The recommended preparation is a git worktree per delegated task, mounted alone. The delegated agent and the outside agent then never edit the same files, and the outside agent reviews before merging. The worktree's `.git` file points into the main repository, which is not mounted, so the delegated agent cannot plant git hooks that would later run on the Mac. The cost is that it cannot commit; the outside agent commits after review. ExOS does not enforce this layout but documents it, and the plan sheet shows the mounted path.

### 3. The runner

- `exos-agent-runner` ships in every agent image. It opens a WebSocket to `ws://127.0.0.1:7300/agent` on the instance's agent socket and keeps it open, so the agent gateway can deliver commands without the container listening.
- It drives the program in its own structured mode:
  - **pi:** `pi --mode rpc`, JSON lines on stdin and stdout, with `prompt`, `steer`, `follow_up`, `abort` and `get_state`, and events through `agent_settled`. pi's `models.json` points at `http://127.0.0.1:7300/llm/<provider>` with a placeholder key.
  - **Codex (API-key or local mode):** `codex app-server`.
  - **Claude Code (API-key mode):** `claude -p --input-format stream-json --output-format stream-json`, never the Agent SDK.
  - **Subscription mode:** tasks need the owner's approval each time, and the runner starts the program only for an approved task.
- Core keeps task state. It sends commands to the agent gateway over the provider protocol, the gateway forwards them on the runner's WebSocket, and runner events come back the same way, signed as the instance.

### 4. Tasks

- `agents.tasks.start {agent, prompt, workdir?}` returns a task ID. One task runs per agent at a time; a second start is refused with `agent_busy`.
- `agents.tasks.send {task, message, mode: steer | follow_up}` maps to the program's own steering or follow-up.
- `agents.tasks.interrupt {task}` aborts the current step and leaves the task `interrupted`.
- `agents.tasks.get {task, cursor?, wait_ms?}` returns events after the cursor (bounded), the state (`running`, `waiting`, `settled`, `failed`, `interrupted`) and, once settled, the final message and the files changed under `/work`. `wait_ms` up to 30 000 long-polls, so the outside agent does not spin.
- Only the principal recorded as the agent's `requested_by`, or the owner, may use these on that agent.

### 5. Task content and privacy

Prompts, steering messages and events are task content. Core keeps them sealed, at most 1 MiB per task, and deletes them 24 hours after the task settles. The journal records only metadata: task ID, principals, timings, state and sizes. Model traffic stays under the relay's rule: never stored.

## Risks

- **Writes reach the Mac.** A writable mount lets the agent change files the owner may later run on the Mac (a `Makefile`, a `package.json` script). Mitigation: writable mounts need approval, the worktree layout keeps `.git` out of reach, and the outside agent reviews the diff before merging or running anything.
- **Program protocol changes.** pi, Codex and Claude Code may change their structured modes. Mitigation: one adapter per program in the runner, pinned to the image's program version, with fixture tests.
- **Long tasks and model servers.** A delegated task can hold a slot on a small model server for a long time. Mitigation: the relay's per-server `max_concurrency` and queue.

## Migration

None. Hosts without the agent gateway or without shares refuse these operations.

## Open Questions

- Whether `agents.tasks.get` should also offer an MCP progress stream for clients that support it.
- Whether the runner should offer a read-only git status of `/work` in task results when `.git` is not reachable.
