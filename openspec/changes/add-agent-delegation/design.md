# Design

## Context

An outside agent creates a git worktree inside an owner share and chooses how to use it.

- **Direct work.** Select or create a plain container, call `instance.mounts.add`, and run a governed build in the mounted directory. Read the result, edit the code and choose the next command from the Mac. Each operation uses the external principal's own grants. The instance needs no agent image, runner, model grant or local agent gateway.
- **Delegate a task.** Select an authorized model and execute `agents.provision` with the instance, model, budget, optional mount and initial task. The approved plan provisions the agent, binds its instance UUID, attaches the mount, then delivers the task when the runner is ready. The outside agent can steer using the returned task ID and reviews the diff on the Mac. The provisioning contract owns ordering and recovery.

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

- `exos-agent-runner` starts through the common base’s gated hook after the provisioning checks in `add-agent-gateway` decision 7. It selects the verified executable from #24’s read-only view. It opens a WebSocket to `ws://127.0.0.1:7300/agent` on the instance's agent socket and keeps it open, so the agent gateway can deliver commands without the container listening.
- It drives the program in its own structured mode:
  - **pi:** `pi --mode rpc`, JSON lines on stdin and stdout, with `prompt`, `steer`, `follow_up`, `abort` and `get_state`, and events through `agent_settled`. pi's `models.json` points at `http://127.0.0.1:7300/llm/<provider>` with a placeholder key.
  - **Codex (API-key, local, or subscription mode):** `codex app-server`. In subscription mode it runs with `CODEX_HOME` pointing at the slot mount (`cli_auth_credentials_store = "file"`) and no relay base URL or placeholder API key.
  - **Claude Code (API-key or subscription mode):** `claude -p --input-format stream-json --output-format stream-json` (verifying the exact flag vector — including `--verbose` per the CLI reference — against the pinned binary in task 1.2), never the Agent SDK. In subscription mode it runs with `CLAUDE_CONFIG_DIR` pointing at the slot mount and no relay base URL or placeholder API key.
  - **Subscription mode gating:** tasks need the owner's approval each time (the owner's approval of `agents.provision` covers its initial `task` if provided, while every subsequent `agents.tasks.start` and any `agents.tasks.send` with `mode: follow_up` — which queues a new turn — requires fresh owner approval; `mode: steer` adjusts the currently approved active turn without starting a new turn), and the runner starts the program only for an approved task. When an adapter reports an authentication failure in subscription mode, core marks the task `failed` with `auth_failed`, invokes the program's status adapter and emits `agents.sign_in_required` if signed out.
- Core keeps task state. It sends commands to the agent gateway over the provider protocol, the gateway forwards them on the runner's WebSocket, and runner events come back the same way, signed as the instance.

### 3a. An adapter contract shaped on ACP

The Agent Client Protocol (ACP) is a JSON-RPC protocol for driving coding agents from a client, with adapters for pi, Codex and Claude Code. The runner's contract with its adapters uses ACP's concepts, so an ACP adapter can later replace a native one without changing task state, events or the gateway. The first release still drives pi natively.

- **Contract.** Each adapter implements the same operations:
  - open a session in the working directory;
  - prompt, carrying the task ID as the idempotency key;
  - steer and follow up, each delivered by the program's own mechanism;
  - cancel;
  - resume after a program restart.

  Each adapter emits the same updates: message and thought chunks, tool calls with their status, the plan, permission requests, and a final idle state with a stop reason. These follow ACP v2's `session/update` and stop-reason names. Core maps the stop reasons to task states:
  - `end_turn` becomes `settled`;
  - `cancelled` becomes `interrupted`;
  - `refusal`, `max_tokens` and `max_turn_requests` become `failed` with that reason.
- **Permission requests.**
  - The runner answers every request from the program itself and never leaves one waiting. A tool call inside the container is allowed, because the container is the sandbox and every governed action already goes through ExOS MCP under the agent's grants. Anything else is refused.
  - A request the runner cannot classify ends the turn as `failed` with `permission_unclassified`; the runner never approves by default.
  - ACP defines no timeout and its agents wait for an answer indefinitely, so the runner also cancels any request still open after 60 seconds.
- **Transport.** ACP between the runner and an adapter runs over stdio only. The runner keeps its outbound WebSocket to the agent gateway. ACP's remote transport (Streamable HTTP, still being specified) is not used, and the container still listens on nothing.
- **First release: pi native.** pi's own `pi --mode rpc` implements the contract. The ACP adapter for pi (`pi-acp`) is not used, for four reasons:
  - it is an individual's project, which describes itself as an MVP that may still break;
  - it does not pass MCP servers through to pi;
  - it does not select a model;
  - pi's RPC mode is official and has steer, follow-up, abort and state built in.
- **Codex later: evaluate `codex-acp`.** It is Apache-2.0 and maintained by the ACP project, and it drives the official `codex app-server`, which `CODEX_PATH` points at the approved view’s binary. It supports API keys, resume, model choice and steering through the non-standard `_session/steering` extension. When the Codex adapter is built (task 3.1), it is qualified against both `codex-acp` and a native app-server adapter, and the simpler one that passes the fixture transcripts ships.
- **Claude Code later: stays on stream-json.** The ACP adapter (`claude-agent-acp`) is built on the Claude Agent SDK, so it conflicts with this decision's "never the Agent SDK" and with `add-agent-gateway` decision 7's official, unmodified programs. It could only ever serve API-key mode, its README does not say how it signs in, and its steering supports only ACP v1. This is revisited only if Anthropic ships an ACP mode in Claude Code itself.
- **Read on 2026-12-12.** These are the ACP site's v1 and v2 protocol pages (overview, prompt lifecycle, session setup, transports) and its agents list, and the READMEs of `codex-acp`, `claude-agent-acp` and `pi-acp`. ACP v2 is not frozen, and steering is not yet standard. Adapters are pinned to the resolved catalogue program version, like the native ones.

### 4. Tasks

- `agents.tasks.start {agent, prompt, workdir?}` returns a task ID. One task runs per agent at a time; a second start is refused with `agent_busy`.
- On loss of the runner channel, core marks the active task `failed` with `runner_disconnected` and durably keeps the agent busy. The runner stops the program and its entire task process tree on channel loss. Before accepting work after reconnect or restart, reconcile the old task ID and instance UUID against the supervised process group. Require confirmation on the current connection that no prior task process remains. A fresh connection alone cannot clear the hold. Discard stale events and never replay the command.
- `agents.tasks.send {task, message, mode: steer | follow_up}` maps to the program's own steering or follow-up.
- `agents.tasks.interrupt {task}` aborts the current step and leaves the task `interrupted`.
- `agents.tasks.get {task, cursor?, wait_ms?}` returns events after the cursor (bounded), the state (`running`, `waiting`, `settled`, `failed`, `interrupted`) and, once settled, the final message and the files changed under `/work`. `wait_ms` up to 30 000 long-polls, so the outside agent does not spin.
- Only the principal recorded as the agent's `requested_by`, or the owner, may use these on that agent.

### 5. Task content and privacy

Prompts, steering messages and events are task content. Core keeps them sealed, at most 1 MiB per task, and deletes them 24 hours after first entry into any terminal state (`settled`, `failed` or `interrupted`). Reconnection and cleanup never reset that deadline. The journal records only metadata: task ID, principals, timings, state and sizes. Model traffic stays under the relay's rule: never stored.

### 6. Choosing a model

- `models.providers.list` returns the providers the caller may name in `agents.provision`: ID, kind, API, enabled models, `local` or `cloud`, `max_concurrency` and the requests now queued, and the caller's remaining budget per provider. It never returns keys, base URLs or addresses on the owner's network.
- It is a read operation under the `models.read` grant, which an outside agent can hold without any provisioning grant.
- ExOS does not rate models or decide which tasks suit them. The developer, or a skill they install (macus `add-agent-provisioning`, decision 8), makes that choice from this listing.

### 7. First release

The first release qualifies direct orchestration on a plain container and optional delegation to pi. The direct path requires governed create, exec and file access and share mounts.

- **In:** `add-agent-gateway` tasks 1.1, 1.2, 2.1 to 2.4, 3.1 to 3.3, the pi view from 4.1 and pi provisioning from 4.2; all of `add-batch-execution`; this change except the Codex and Claude Code adapters in task 3.1.
- **After:** sign-in slots (`add-agent-gateway` 1.3, 1.4 and 3.4), the Codex and Claude Code views and adapters (Codex evaluated over ACP, decision 3a), subscription-mode tasks and `add-agent-gateway` acceptance 4.3.
- pi covers both kinds of provider: owner-run servers such as a Mac Studio or DGX Spark serving Qwen4 35B-A3B, and cloud APIs with a key. Everything deferred is additive, so nothing in the first release changes when it lands.

## Risks

- **Writes reach the Mac.** A writable mount lets the agent change files the owner may later run on the Mac (a `Makefile`, a `package.json` script). Mitigation: writable mounts need approval, the worktree layout keeps `.git` out of reach, and the outside agent reviews the diff before merging or running anything.
- **Program protocol changes.** pi, Codex and Claude Code may change their structured modes, and ACP v2 is not frozen. Mitigation: one adapter per program in the runner behind the ACP-shaped contract (decision 3a), pinned to the resolved program version, with fixture transcripts.
- **A stuck permission request.** ACP agents wait for an answer indefinitely. Mitigation: the runner answers every request itself, refuses what it cannot classify and cancels after 60 seconds (decision 3a).
- **Long tasks and model servers.** A delegated task can hold a slot on a small model server for a long time. Mitigation: the relay's per-server `max_concurrency` and queue.

## Migration

Mounts require a host share. Runner and model operations require the local agent gateway. Disabling it leaves governed external container operations available.

## Open Questions

- Whether `agents.tasks.get` should also offer an MCP progress stream for clients that support it.
- Whether Macus should later offer a delegated agent to the owner's editor (Zed and other ACP clients) as an ACP agent, relaying through the agent gateway.
- Whether the runner should offer a read-only git status of `/work` in task results when `.git` is not reachable.
