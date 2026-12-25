# Governed instance access

## Purpose

Defines how agents run commands and read and write files in governed Incus containers, how command grants and file rules express what they may do, and how ExOS enforces those rules in the kernel and reports them.

## ADDED Requirements

### Requirement: Governed commands and file operations

While governed mode is active for a target, ExOS SHALL provide `incus_instance_exec`, `incus_instance_file_read` and `incus_instance_file_write` to gateway agents only through the governed execution resource, with the same target selection, idempotency key, durable receipt, approvals and outcome stages as governed create. ExOS SHALL submit an admitted command at most once and SHALL NOT rerun a command whose outcome is indeterminate.

#### Scenario: Agent runs tests

- **WHEN** an agent with a command grant for a container runs `mix test` with a working directory under a `read_write` root
- **THEN** ExOS records an execution, runs the command once and returns its exit status and bounded output to the agent

#### Scenario: Reply lost after admission

- **WHEN** the gateway loses the reply after ExOS admitted a command and the agent repeats the same idempotency key
- **THEN** the agent receives the original execution and its recorded stage, and the command does not run a second time

#### Scenario: Command without a grant

- **WHEN** an agent runs a command in an instance that no command grant covers
- **THEN** ExOS refuses it with `not_submitted` and starts no process

### Requirement: Command grants and file rules

Policy SHALL grant commands by target, project or instance, permitted user and group IDs and maximum duration, and MAY require approval for argument vectors that match a pattern. Argument patterns SHALL only decide whether approval is needed. Policy SHALL express file rules as absolute path patterns with the decision `read_write`, `read`, `read_only` or `no_access`, where `*` matches within one segment, a whole `**` segment matches zero or more segments, and a leading `~` expands to the home directory of the user the step runs as, bound in the plan. A path no rule covers SHALL be `no_access`. Among matching rules from one source, a file rule (last segment not `*` or `**`) SHALL beat a tree rule, then more segments without wildcards, then more segments other than `**`, then more literal characters SHALL win, and a remaining tie SHALL resolve to the more restrictive decision. The effective decision SHALL be the more restrictive of the baseline result and the owner result.

#### Scenario: Secret inside a writable project

- **WHEN** the owner grants `read_write` on `/srv/app/**` and the baseline sets `**/.env` to `no_access`
- **THEN** agent processes can change `/srv/app/lib/app.ex` and cannot read `/srv/app/.env`

#### Scenario: File rule within one source beats a tree rule

- **WHEN** the owner's grants contain `/srv/app/**` as `read_write` and `**/.env` as `no_access`
- **THEN** agent processes cannot read `/srv/app/.env`

#### Scenario: Narrower tree widens access

- **WHEN** the owner's grants contain `/srv/**` as `read` and `/srv/app/**` as `read_write`
- **THEN** agent processes can change `/srv/app/lib/app.ex` and cannot change `/srv/README`

#### Scenario: Owner names a file the baseline protects

- **WHEN** the owner grants `read` on `/srv/app/.env` and the baseline sets `**/.env` to `no_access`
- **THEN** agent processes cannot read `/srv/app/.env`, because the baseline result is stricter

#### Scenario: Home directory pattern

- **WHEN** a rule sets `~/.ssh/**` to `no_access` and a command runs as a user whose home is `/home/dev`
- **THEN** agent processes cannot read `/home/dev/.ssh/id_ed25519` and the plan records `/home/dev` as the expansion

#### Scenario: Read-only system files

- **WHEN** a rule sets `/etc/**` to `read_only`
- **THEN** an agent process can read `/etc/os-release` and an attempt to change `/etc/hosts` fails

#### Scenario: Argument pattern requires approval

- **WHEN** a command grant requires approval for argument vectors matching `rm -rf *`
- **THEN** ExOS pauses the step as `awaiting_approval` with the plan preview before starting any process

### Requirement: Kernel-enforced file rules

ExOS SHALL enforce the effective file rules in the kernel for the whole process tree of every governed command and governed file operation. The confinement SHALL apply to files created after admission, SHALL NOT be removable by confined processes including root inside the container, and SHALL NOT affect processes in the instance that ExOS did not start. ExOS SHALL NOT decide file access by inspecting command text. If confinement cannot be established, ExOS SHALL refuse the step without running it.

#### Scenario: Secret read through an interpreter

- **WHEN** an agent runs `python3 -c "print(open('.env').read())"` in a directory where `.env` is `no_access`
- **THEN** the open fails with a permission error and no bytes of `.env` reach the agent

#### Scenario: Redirection through a link

- **WHEN** a confined process creates a symlink or hard link to a `no_access` file under a `read_write` root and opens it
- **THEN** the open fails and the file's contents are not disclosed

#### Scenario: File created after admission

- **WHEN** a confined command creates `config/.env.local` and a later command in the same tree tries to read it while `**/.env.*` is `no_access`
- **THEN** the read fails

#### Scenario: Escape attempt

- **WHEN** a confined process running as root in the container tries to unmount, create a new mount or user namespace, trace another process or read through `/proc/<pid>/root`
- **THEN** the attempt fails and the confinement stays in place

#### Scenario: Workload process unaffected

- **WHEN** the instance's own server process reads `/srv/app/.env` while agent rules make it `no_access`
- **THEN** the server reads it normally

#### Scenario: Confinement unavailable

- **WHEN** the launcher cannot be attached or cannot establish its confinement
- **THEN** ExOS closes the step as `not_submitted` and no command runs

### Requirement: One enforcement point for file operations

Governed file reads and writes SHALL run through the same confined launcher and rules as governed commands and SHALL NOT use the Incus file API. A read SHALL return a bounded byte range of one regular file. A write SHALL create or replace one regular file with bounded content and mode, and SHALL honor an optional expected digest of the current content. On any container holding an active `add-agent-gateway` subscription sign-in slot, the active slot mount path (`CODEX_HOME` or `CLAUDE_CONFIG_DIR`) SHALL be a mandatory kernel-enforced `no_access` exclusion in the confined launcher regardless of any broader file grant, returning zero credential bytes and journaling no credential content.

#### Scenario: Broad file grant cannot read active subscription slot

- **WHEN** an external agent holds a broad `read_write` file grant (such as `/**` or `/home/**`) on a container holding an active subscription slot and calls `incus_instance_file_read` or a governed command targeting `~/.codex/auth.json` or `~/.claude/.credentials.json`
- **THEN** the confined launcher refuses access with zero credential bytes returned or journaled.

#### Scenario: Read of a protected file through the file operation

- **WHEN** an agent calls `incus_instance_file_read` for `/srv/app/.env` where it is `no_access`
- **THEN** ExOS refuses it and returns no bytes

#### Scenario: Conditional write after a lost reply

- **WHEN** an agent repeats a write whose expected digest no longer matches because the first attempt succeeded
- **THEN** ExOS reports the recorded outcome of the original execution and writes nothing further

### Requirement: Exact plans

Before deciding a governed command, ExOS SHALL prepare a canonical plan that confirms the instance is a running container and resolves the argument vector, working directory, environment names and value digests, user, group, stdin digest, duration and effective file rules. Before deciding a governed file read, ExOS SHALL bind the instance, user, canonical path, byte offset and length, and effective rule. Before deciding a governed file write, ExOS SHALL bind the instance, user, canonical path, content digest and length, file mode, the expected current digest or its explicit absence, and effective rule. An approval SHALL bind the plan digest. The provider SHALL refuse a submission whose plan digest differs from the admitted one.

#### Scenario: Rules change after approval

- **WHEN** the owner narrows a file rule after a command was approved but before admission
- **THEN** ExOS rechecks current policy at admission and either admits under the new rules with a new plan digest or refuses the stale approval

#### Scenario: Conditional write made unconditional

- **WHEN** a file write was approved with an expected current digest and is resubmitted without one, or with a different mode
- **THEN** the plan digest differs, the approval does not apply and the provider refuses the submission

#### Scenario: Read range changed

- **WHEN** a file read was approved for the first 4 KiB of a file and is resubmitted for the whole file
- **THEN** the plan digest differs and the approval does not apply

### Requirement: Output journaled and never broadcast

ExOS SHALL return command output and file contents to the submitter, and SHALL record them with environment values and stdin as sealed content in the execution journal of `add-execution-journal`, readable only under its content-read grant. Output, file contents, environment values and stdin SHALL NOT appear in execution events, the activity feed, journal metadata, logs or telemetry.

#### Scenario: Owner watches the activity feed

- **WHEN** an agent's command prints a token and the owner follows the target activity feed
- **THEN** the feed shows the argument vector, exit status and byte counts, and not the token

#### Scenario: Owner opens the output

- **WHEN** the owner, holding the journal content-read grant, opens that command's result
- **THEN** the gateway decrypts the journaled output and the owner sees the full output, including the token

### Requirement: Refusals reported as events

ExOS SHALL record each policy refusal and each kernel refusal during a governed command as an event on its step, with the path and the rule that refused it, and the confined process SHALL see an ordinary permission error.

#### Scenario: Refused read appears in the activity feed

- **WHEN** a confined command tries to read `.env`
- **THEN** the step's events include a refusal naming the path and the `**/.env` rule, and the owner's feed shows it

### Requirement: Containers only

ExOS SHALL refuse governed commands and file operations on virtual machines before preparation, stating that file rules cannot be enforced inside a guest kernel.

#### Scenario: Command in a virtual machine

- **WHEN** an agent runs a command in an instance of type virtual machine
- **THEN** ExOS refuses it with `not_submitted` and the reason, and nothing runs
