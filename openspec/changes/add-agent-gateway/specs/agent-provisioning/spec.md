# agent provisioning

## Purpose

Lets the owner, or an agent with the owner's approval, start a coding agent inside an instance with a chosen program and model, and keeps instance agents under a narrow baseline policy.

## ADDED Requirements

### Requirement: Agent images

ExOS SHALL build `exos-agent/pi`, `exos-agent/codex` and `exos-agent/claude-code` images with Nix. Programs SHALL be official releases and SHALL NOT be patched. The `exos-agent/claude-code` image SHALL NOT contain Claude Code; provisioning SHALL install it in the instance with Anthropic's official installer. Provisioning SHALL write only non-secret configuration: the MCP URL `http://127.0.0.1:7300/mcp`, the model base URL, the model name and a placeholder credential.

#### Scenario: No secret in the image

- **WHEN** an agent image or a provisioned agent's root filesystem is inspected
- **THEN** it contains no provider key, gateway key or subscription token.

#### Scenario: Claude Code installed in the instance

- **WHEN** a Claude Code agent is provisioned
- **THEN** the shipped image contains no Claude Code
- **AND** the instance runs the build Anthropic's official installer placed there, unmodified.

### Requirement: Provision as one plan

`agents.provision` SHALL take `program` (`pi`, `codex` or `claude-code`), `instance` (new with project and name, or an existing container), `model` (relay with provider and model, or subscription with `chatgpt` or `claude` and an optional slot), `budget` and an optional `task`. For pi on a relayed model it SHALL also accept an optional `mount` with the standalone mount's `source`, `path` and `readonly` fields. It SHALL run as one plan: create or adopt the instance, borrow and isolate a slot for subscription mode, install any approved skills, enable agent access, attach the model grant, and emit `agents.sign_in_required` if the slot is signed out. It SHALL refuse a program and model pair whose API kinds do not match with `incompatible_model`. The plan SHALL record `requested_by`.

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

ExOS SHALL provide `agents.access.enable`, `agents.access.disable`, `agents.sign_in.start`, `agents.slots.create`, `agents.slots.delete` and `agents.revoke`, all owner-only by default. `agents.revoke` SHALL disable agent access, remove the model grant and release the agent's slot without deleting it. `agents.slots.delete` SHALL refuse a slot that has a holder and otherwise delete its volume.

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
