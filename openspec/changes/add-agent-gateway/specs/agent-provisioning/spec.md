# agent provisioning

## Purpose

Lets the owner, or an agent with the owner's approval, start a coding agent inside an instance with a chosen program and model, and keeps instance agents under a narrow baseline policy.

## ADDED Requirements

### Requirement: Pinned agent view

ExOS SHALL use the qualified common base or a compatible adopted container with a gated runner hook and no conflicting store. [ExOS #24](https://github.com/upmaru/exos/pull/24) SHALL supply the official, unmodified program and requested tools through one read-only Nix view. ExOS SHALL verify the approved executable and view before launch, including sign-in and status commands. Provisioning SHALL write only non-secret configuration: the MCP URL `http://127.0.0.1:7300/mcp` and, in relay mode only, the model base URL, the model name and a placeholder credential. In subscription mode, provisioning SHALL configure `CLAUDE_CONFIG_DIR` (for Claude Code, writing a clean non-secret `.claude.json` per container) or `CODEX_HOME` with `cli_auth_credentials_store = "file"` (for Codex) pointing at the slot mount, and SHALL NOT write a relay model base URL or placeholder API key (`ANTHROPIC_API_KEY`, `ANTHROPIC_BASE_URL`, `OPENAI_API_KEY`, `OPENAI_BASE_URL`). When adopting an existing container in subscription mode, the approval preview SHALL explicitly flag that pre-existing container code can read the borrowed slot credential.

#### Scenario: No secret in the image

- **WHEN** the common base or a provisioned agent's root filesystem is inspected
- **THEN** it contains no provider key, gateway key or subscription token.

#### Scenario: Claude Code from the approved view

- **WHEN** a Claude Code agent is provisioned
- **THEN** the shipped image contains no Claude Code
- **AND** the view supplies the unchanged, digest-verified Anthropic executable with all authentication methods intact. No in-guest installer runs.

### Requirement: Provision as one plan

`agents.provision` SHALL take `program` (`pi`, `codex` or `claude-code`), `instance` (new with project and name, or an existing container), `model` (relay with provider and model, or subscription with `chatgpt` or `claude` and an optional slot), `budget` (required for relay mode; MUST be omitted or null for subscription mode, refusing a non-null relay budget with `unsupported_for_subscription`) and an optional `task`. It SHALL also accept an optional `mount` with the standalone mount's `source`, `path` and `readonly` fields. When governed instance egress is active and `model` is a subscription, planning SHALL include the program's required provider host grants in the approval preview and plan digest. It SHALL accept an optional `toolchain` (catalogue tools or profile) and bind the full #24 resolution including `toolchain.agent` and base fingerprint or adoption UUID to every plan, approval and journal entry. Omission SHALL select the fixed agent-only view. Explicit inputs require `toolchains.attach`. Builds beyond seeded assembly require `toolchains.build`. ExOS SHALL recheck grants and resolution before effects, refusing drift with `resolution_changed`. It SHALL refuse a program and model pair whose API kinds do not match with `incompatible_model`. The plan SHALL record `requested_by`.

#### Scenario: Subscription budget refused

- **WHEN** a caller requests `agents.provision` in subscription mode with a non-null relay `budget`
- **THEN** ExOS refuses the plan with `unsupported_for_subscription` before any step runs.

#### Scenario: Agent metadata changes

- **WHEN** the catalogue changes the pinned version or skill root after approval
- **THEN** dispatch refuses with `resolution_changed` before creating or modifying an instance.

### Requirement: Ordered provisioning

ExOS SHALL execute one ordered plan: create or adopt a stopped container, attach the resolved view, start the container with the runner held, begin refusing new native `/files` and `/sftp` sessions on the container (`slot_attached`), close any pre-existing native SFTP sessions on the container, scrub and attach any subscription slot under a unique `slot_lease_id` (owned by the resolved agent user) and isolate its skill root, write mode-appropriate non-secret configuration, install the approved skills, enable access and attach the model grant (relay mode) or required provider egress grants tagged to this execution (subscription mode under governed egress), run the sign-in check, attach any approved worktree, then start the runner and wait for readiness before dispatching the initial task. An approval consumed at dispatch to admit `agents.provision` SHALL remain valid for that execution until its `waiting_for_sign_in` deadline (default 30 minutes) rather than lapsing with the 5-minute pending-approval TTL, and ExOS SHALL persist a restart-safe execution plan digest (`SHA-256` of the canonical plan carrying a 128-bit random `plan_nonce` stored only in sealed journal content) rather than relying on the volatile boot HMAC key. If a borrowed slot reports signed out or unknown during the sign-in check, ExOS SHALL durably park the execution in `waiting_for_sign_in` across restarts, emit `agents.sign_in_required` carrying `{slot_id, holder_uuid, slot_lease_id}`, and hold worktree attachment, runner startup and initial task dispatch until `agent_account_linked` is confirmed for that exact lease. While ExOS stays up, it MAY resume automatically from volatile memory upon `agent_account_linked`; after a restart, because ExOS cannot decrypt sealed journal content, ExOS SHALL keep the execution parked in `waiting_for_sign_in` with `needs_resume_inputs: true` until the policy-designated owner principal (carrying its own owner principal in `exos-assertion/1`, such as `macus-owner:<uid>`) re-presents `{execution_id, slot_lease_id, plan, plan_nonce}` via `agents.provision.resume` (refusing changed inputs with `plan_mismatch` while keeping the execution parked until valid inputs arrive or the deadline expires). When valid inputs arrive via `agents.provision.resume` **before** `agent_account_linked` is confirmed, ExOS SHALL verify them against the persisted restart-safe plan digest, hold them in volatile memory, clear `needs_resume_inputs` (`false`), and keep the execution parked in `waiting_for_sign_in` without failing it (a subsequent restart before sign-in sets `needs_resume_inputs: true` again). Once both valid inputs are held and `agent_account_linked` is confirmed for that exact `slot_lease_id` (in either order), ExOS SHALL atomically reauthorize the durable execution state (before deadline), consumed approval record and approver authority, persisted restart-safe plan digest, current caller grants, mount authorization, egress policy, bound instance UUID, active view, slot isolation and current `slot_lease_id`, preventing duplicate dispatch or resumption after revocation or reassignment. A delayed `agent_account_linked` event whose `slot_lease_id` does not match an active wait SHALL be ignored and SHALL leave any active `waiting_for_sign_in` execution unchanged. On deadline expiry (`sign_in_timeout`, including when resume inputs are not provided before the deadline), cancellation, revocation or failed resume reauthorization (`reauthorization_failed`), ExOS SHALL terminate the execution with the initial task `not_run`, disable agent access, detach and scrub (or quarantine) the slot, and release ONLY the egress grants added by this execution while preserving pre-existing grants on adopted instances. ExOS SHALL reject a running adoption with `instance_running` without stopping it and refuse mounts masking the view, runner hook, slot or skill root. Failure or revocation before task dispatch SHALL stop later steps, preserve completed receipts (including any held slot so the owner can revoke/release it), identify the failed step and report any initial task as `not_run`. No dispatched step SHALL be replayed.

#### Scenario: Resume inputs presented before sign-in continue the wait across restart

- **WHEN** ExOS restarts during `waiting_for_sign_in` (`needs_resume_inputs: true`) and the policy-designated owner principal calls `agents.provision.resume` with valid `{execution_id, slot_lease_id, plan, plan_nonce}` **before** the owner has signed in
- **THEN** ExOS verifies the digest, holds the inputs in volatile memory, clears `needs_resume_inputs`, and keeps the execution parked in `waiting_for_sign_in` (so sign-in remains open)
- **AND** once `agent_account_linked` is later confirmed for that lease, ExOS runs full atomic reauthorization and executes worktree attachment, runner startup and initial task dispatch exactly once (and if a second restart occurs before sign-in, `needs_resume_inputs` returns to `true`).

#### Scenario: Signed-out slot parks, survives restart, verifies owner-supplied inputs after sign-in and resumes once

- **WHEN** `agents.provision` borrows a signed-out Codex slot with a nonempty worktree mount and initial task, ExOS restarts more than five minutes later while still within the `waiting_for_sign_in` deadline, and `agent_account_linked` is confirmed before inputs are re-presented
- **THEN** ExOS keeps the execution parked in `waiting_for_sign_in` (`needs_resume_inputs: true`) with its consumed approval and restart-safe execution plan digest intact, refuses any altered plan or nonce with `plan_mismatch` without ending the wait, and when the policy-designated owner principal re-presents the original `{execution_id, slot_lease_id, plan, plan_nonce}` via `agents.provision.resume`, ExOS verifies the digest and reauthorizes every gate, then executes worktree attachment, runner startup and initial task dispatch exactly once without replaying completed steps.

#### Scenario: Unavailable resume inputs time out cleanly after restart

- **WHEN** ExOS restarts during `waiting_for_sign_in` and the gateway never re-presents valid resume inputs before the deadline expires
- **THEN** ExOS transitions the execution to `sign_in_timeout` with the initial task `not_run`, releases only this execution's egress grants, and scrubs and releases (or quarantines) the slot.

#### Scenario: Revocation or timeout during sign-in wait cleans up without resuming

- **WHEN** the owner revokes the holder or the `waiting_for_sign_in` deadline expires before sign-in completes
- **THEN** ExOS marks the execution terminal (`cancelled` or `sign_in_timeout`) with the initial task `not_run`, releases only the egress grants added by this execution, scrubs and releases (or quarantines) the slot, and never resumes or dispatches the task.

#### Scenario: Stale sign-in event for an earlier lease is ignored

- **WHEN** `codex-2` is waiting in `waiting_for_sign_in` on slot 1 under a new `slot_lease_id` and a delayed `agent_account_linked` arrives for `codex-1`'s superseded `slot_lease_id`
- **THEN** ExOS ignores the stale event and leaves `codex-2`'s `waiting_for_sign_in` execution unchanged.

#### Scenario: Combined plan

- **WHEN** a pi plan includes a profile, skills, a worktree and an initial task
- **THEN** the view is attached before boot, skills are installed before access, and the approved mount receipt and runner readiness precede task dispatch.

#### Scenario: One approval for pi and its workspace

- **WHEN** the caller requests pi with a mount and an initial task
- **THEN** ExOS SHALL check all requested actions under the caller's grants before dispatch and bind the caller, target, create or adopt choice, program, model, budget, mount source, destination, access mode and initial task including working directory to one plan digest. Changing an approved input requires fresh approval.
- **AND** ExOS SHALL provision pi, attach the approved mount to the bound instance UUID using the standalone mount rules, then start the task once the runner is ready. The execution SHALL expose the task ID to the caller.

#### Scenario: Instance identity changes

- **WHEN** a requested new name is taken before create, or an instance approved for adoption has been replaced
- **THEN** ExOS SHALL refuse to use the conflicting instance and SHALL leave the mount and task unstarted.

#### Scenario: Mount fails after creation

- **WHEN** pi was provisioned and the mount fails
- **THEN** ExOS SHALL report the created instance, the failed mount and the task as `not_run`.

#### Scenario: Reply lost after task dispatch

- **WHEN** the caller recovers the same execution after losing a reply
- **THEN** ExOS SHALL return the recorded task ID if known, or report an uncertain dispatch as `unknown`, without starting a second task.

#### Scenario: Codex on OpenAI

- **WHEN** an external agent requests Codex on an OpenAI model in a new instance and the owner approves
- **THEN** the instance runs Codex configured for the relay and MCP URLs
- **AND** the journal records the requesting principal as `requested_by`.

#### Scenario: Incompatible pair

- **WHEN** Claude Code is requested with an OpenAI-only model
- **THEN** the plan is refused with `incompatible_model` before any step runs.

#### Scenario: Step fails

- **WHEN** enabling access fails after the instance was created
- **THEN** the plan reports the created instance and the failed step
- **AND** nothing is rolled back silently or retried.

### Requirement: Optional skills in the provisioning plan

When `add-agent-skills` (upmaru/exos#23) is available, `agents.provision` SHALL accept up to 32 `skills` entries with an original `<source>/<name>` key in `skill` and an optional `digest`. ExOS SHALL authorize and resolve the selection before dispatch and bind the ordered `{source, name, revision, digest}` entries to the same approval preview and plan digest as the other inputs. A changed selection SHALL require fresh approval. An omitted or empty selection SHALL skip skill resolution and installation.

#### Scenario: Base provisioning remains independent

- **WHEN** a caller provisions pi without requesting skills and no skills provider is installed
- **THEN** the existing provisioning, mount and task checks still apply and no skill grant or provider is required.

#### Scenario: Unsupported selection

- **WHEN** the caller requests skills but the extension is unavailable
- **THEN** ExOS refuses before any step and never silently drops the selection.

#### Scenario: Install before access

- **WHEN** an approved plan includes skills
- **THEN** ExOS installs the approved digests on the running container bound by adoption UUID or creation receipt, after any slot isolation and before enabling agent access
- **AND** a failed install reports the instance and per-skill outcomes, marks the initial task `not_run` and stops the plan without enabling access or replaying dispatched work.

### Requirement: Access and revocation operations

ExOS SHALL provide `agents.access.enable`, `agents.access.disable`, `agents.provision.resume`, `agents.sign_in.start`, `agents.sign_in.verify`, `agents.slots.create`, `agents.slots.delete`, `agents.slots.bindings.put`, `agents.slots.bindings.list`, `agents.slots.bindings.delete` and `agents.revoke`, all restricted exclusively to the exact authenticated principal designated as owner by active ExOS policy (with `agents.slots.bindings.put` binding only to the calling designated owner and refusing any attempt to bind an agent to another owner principal with `not_permitted`). `agents.revoke` SHALL disable agent access, terminate any active sign-in PTY session for the holder, stop the agent and task process tree (force-stopping the container if a slot mount is busy), remove the model grant, release ONLY the provider egress host grants added by this agent's provisioning execution (preserving pre-existing grants on adopted instances), detach the private skill root and slot, scrub non-credential entries from the slot and release it (or transition it to `quarantined` if detach or scrub fails) without deleting the volume. `agents.slots.delete` SHALL refuse a slot that has a holder and otherwise delete its volume (including a `quarantined` slot).

#### Scenario: Revoke everything

- **WHEN** the owner revokes `instance:default/codex-1`
- **THEN** its MCP and relay requests fail
- **AND** its slot is detached and free for the owner's next agent.

### Requirement: Instance agent baseline

Only the owner SHALL grant anything to an `instance:` principal. By default an instance agent SHALL NOT hold `agents.provision`, SHALL NOT grant approvals or change policy, MAY read its own instance without approval, and SHALL need the owner's approval to stop, delete or restore its own instance. Operations on other instances SHALL follow the baseline for external agents.

#### Scenario: Agent tries to spawn an agent

- **WHEN** an instance agent without an owner grant calls `agents.provision`
- **THEN** it is refused as not permitted and the refusal is journaled.

#### Scenario: Agent stops its own instance

- **WHEN** an instance agent requests to stop its own instance
- **THEN** the request waits for the owner's approval.

#### Scenario: Agent grants an approval

- **WHEN** an instance agent tries to approve a pending plan
- **THEN** the approval is refused and the plan stays pending.
