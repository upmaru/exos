# agent tasks

## Purpose

Lets the agent that provisioned an instance agent hand it work, steer it, and collect its progress and result.

## ADDED Requirements

### Requirement: Runner

Every agent image SHALL include `exos-agent-runner`, which SHALL connect out to the instance's agent socket, SHALL NOT listen for connections, and SHALL drive the program in its structured mode: pi in RPC mode, Codex through `codex app-server`, and Claude Code through its stream-json mode. The runner SHALL NOT use Anthropic's Agent SDK. For an agent in subscription mode, the runner SHALL start the program only for a task the owner approved.

#### Scenario: No listener

- **WHEN** the ports and sockets an agent container listens on are inspected
- **THEN** the runner listens on none.

#### Scenario: pi task

- **WHEN** a task starts on a pi agent
- **THEN** the runner sends it to pi as an RPC `prompt` and reports pi's events until `agent_settled`.

### Requirement: Task operations

ExOS SHALL provide `agents.tasks.start`, `agents.tasks.send` with mode `steer` or `follow_up`, `agents.tasks.interrupt` and `agents.tasks.get` with an optional cursor and a long-poll wait of at most 30 seconds. Only the agent's `requested_by` principal or the owner SHALL use them on that agent. One task SHALL run per agent at a time; a second start SHALL be refused with `agent_busy`. `agents.tasks.get` SHALL return bounded events after the cursor, the state, and once settled the final message and the files changed under the working directory.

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

#### Scenario: Runner gone

- **WHEN** the runner's connection drops while a task runs
- **THEN** the task becomes `failed` with `runner_disconnected`, and nothing is replayed.

### Requirement: Provider listing

ExOS SHALL provide `models.providers.list` under the `models.read` grant, returning for each provider the caller may provision on its ID, kind, API, enabled models, whether it is `local` or `cloud`, its `max_concurrency`, the requests queued and the caller's remaining budget. It SHALL NOT return keys, base URLs or owner network addresses, and ExOS SHALL NOT rank providers or judge tasks.

#### Scenario: Picking a local server

- **WHEN** Claude on the Mac lists providers with the `models.read` grant
- **THEN** it sees `local-spark` with `qwen4-35b-a3b`, `local`, at most 2 at a time and 0 queued, and no URL or address.

#### Scenario: Without the grant

- **WHEN** a principal without `models.read` lists providers
- **THEN** ExOS refuses with `scope_not_allowed`.

### Requirement: Task content retention

ExOS SHALL keep task prompts, messages and events sealed, at most 1 MiB per task, SHALL delete them 24 hours after the task settles, and SHALL journal only task metadata.

#### Scenario: After a day

- **WHEN** 24 hours pass after a task settles
- **THEN** `agents.tasks.get` returns its state and metadata but no content, and the journal never held content.
