# agent tasks

## Purpose

Lets the agent that provisioned an instance agent hand it work, steer it, and collect its progress and result.

## ADDED Requirements

### Requirement: Runner

The qualified base SHALL provide a gated `exos-agent-runner` hook. Only after provisioning prerequisites and view verification SHALL the runner start and select the pinned executable from `/nix/var/exos/toolchain/bin`. It SHALL connect out to `ws://127.0.0.1:7300/agent` on the instance’s agent socket, SHALL NOT listen for connections, and SHALL drive the program in its structured mode: pi in RPC mode, Codex through `codex app-server`, and Claude Code through its qualified stream-json mode (verifying required flags such as `--verbose` against the pinned binary). The runner SHALL NOT use Anthropic's Agent SDK. For an agent in subscription mode, the runner SHALL run the official CLI with `CLAUDE_CONFIG_DIR` or `CODEX_HOME` pointing at the slot mount and no relay base URL or placeholder API key, and SHALL start the program only for a task the owner approved (where `agents.provision` approval covers an initial `task` if provided, and each subsequent `agents.tasks.start` or `mode: follow_up` new turn requires owner approval). On an authentication failure in subscription mode, core SHALL mark the task `failed` with `auth_failed`, run the status adapter and emit `agents.sign_in_required` if the slot is signed out.

#### Scenario: No listener

- **WHEN** the ports and sockets an agent container listens on are inspected
- **THEN** the runner listens on none.

#### Scenario: pi task

- **WHEN** a task starts on a pi agent
- **THEN** the runner sends it to pi as an RPC `prompt` and reports pi's events until `agent_settled`.

### Requirement: Adapter contract

The runner SHALL drive every program through one adapter contract shaped on the Agent Client Protocol: open a session, prompt with the task ID as the idempotency key, steer, follow up, cancel and resume. Each adapter SHALL emit message chunks, tool calls, the plan, permission requests and a final idle state with an ACP stop reason. Core SHALL map `end_turn` to `settled`, `cancelled` to `interrupted`, and `refusal`, `max_tokens` and `max_turn_requests` to `failed` with that reason.

The runner SHALL answer every permission request itself:
- it SHALL allow a tool call inside the container and refuse anything else;
- a request it cannot classify SHALL end the turn as `failed` with `permission_unclassified`;
- it SHALL cancel any request still open after 60 seconds.

ACP between the runner and an adapter SHALL run over stdio only, and the runner SHALL keep its outbound connection to the agent socket. In the first release, the pi adapter SHALL use pi's RPC mode and SHALL NOT use an ACP adapter for pi.

#### Scenario: Same task events for any adapter

- **WHEN** a pi task settles through pi's RPC mode
- **THEN** its events end with an idle state and stop reason `end_turn`, and the task becomes `settled`
- **AND** a task run through an ACP adapter that settles produces the same event shapes and state.

#### Scenario: Permission request

- **WHEN** a program asks permission to run a shell command inside its container
- **THEN** the runner allows it without involving the owner, and the command's effects outside the container still go through ExOS MCP under the agent's grants.

#### Scenario: Unclassified permission request

- **WHEN** a program asks a permission the runner cannot classify
- **THEN** the runner refuses it, the turn ends, and the task becomes `failed` with `permission_unclassified`.

### Requirement: Task operations

ExOS SHALL provide `agents.tasks.start`, `agents.tasks.send` with mode `steer` or `follow_up`, `agents.tasks.interrupt` and `agents.tasks.get` with an optional cursor and a long-poll wait of at most 30 seconds. Only the agent's `requested_by` principal or the owner SHALL use them on that agent. In subscription mode, `agents.tasks.send` with `mode: follow_up` starts a new turn and SHALL require fresh owner approval, whereas `mode: steer` adjusts the active owner-approved turn. One task SHALL run per agent at a time; a second start SHALL be refused with `agent_busy`. `agents.tasks.get` SHALL return bounded events after the cursor, the state, and once settled the final message and the files changed under the working directory.

#### Scenario: Delegate and steer

- **WHEN** Claude on the Mac starts a task on `pi-1`, then sends a steer message while it runs
- **THEN** pi receives the message as steering before its next model call
- **AND** `agents.tasks.get` returns pi's progress and, once settled, its final message and changed files.

#### Scenario: Someone else's agent

- **WHEN** a principal that is neither the owner nor `pi-1`'s `requested_by` starts or steers a task on it
- **THEN** ExOS refuses and journals the refusal.

#### Scenario: Interrupt

- **WHEN** the outside agent interrupts a running task
- **THEN** the program aborts its current step and the task state becomes `interrupted`.

### Requirement: Disconnect recovery

On channel loss the runner SHALL stop the active program and its task descendants. Core SHALL persist an admission hold across restarts until the current runner confirms the prior task’s process tree has exited for the bound instance UUID and task ID. A reconnect alone SHALL NOT clear the hold. Core SHALL reject stale connection events.

#### Scenario: Runner gone

- **WHEN** the runner's connection drops while a task runs
- **THEN** the task becomes `failed` with `runner_disconnected`, and nothing is replayed.

#### Scenario: Runner reconnects before cleanup

- **WHEN** the runner reconnects while an earlier task still has a running child
- **THEN** another start returns `agent_busy` until the current runner confirms the entire previous task tree has exited
- **AND** cleanup leaves the failed outcome intact and a new task may then be admitted.

### Requirement: Provider listing

ExOS SHALL provide `models.providers.list` under the `models.read` grant, returning for each provider the caller may provision on its ID, kind, API, enabled models, whether it is `local` or `cloud`, its `max_concurrency`, the requests queued and the caller's remaining budget. It SHALL NOT return keys, base URLs or owner network addresses, and ExOS SHALL NOT rank providers or judge tasks.

#### Scenario: Picking a local server

- **WHEN** Claude on the Mac lists providers with the `models.read` grant
- **THEN** it sees `local-spark` with `qwen4-35b-a3b`, `local`, at most 2 at a time and 0 queued, and no URL or address.

#### Scenario: Without the grant

- **WHEN** a principal without `models.read` lists providers
- **THEN** ExOS refuses with `scope_not_allowed`.

### Requirement: Task content retention

ExOS SHALL keep task prompts, messages and events sealed, at most 1 MiB per task, SHALL delete them 24 hours after first entering any terminal state (`settled`, `failed` or `interrupted`), and SHALL journal only task metadata.

#### Scenario: After a day

- **WHEN** 24 hours pass after a task reaches `settled`, `failed` or `interrupted`, including a disconnect failure with cleanup pending
- **THEN** `agents.tasks.get` returns its state and metadata but no content, and the journal never held content.
