# agent skills

## Purpose

Lets the owner choose where agent skills come from, lets agents find the skills that fit a task through the catalogue, and installs exactly those skills, whole and verified, into the agents ExOS runs.

## ADDED Requirements

### Requirement: Owner-registered skill sources

ExOS SHALL provide `skills.sources.add`, `skills.sources.refresh` and `skills.sources.remove`, which only the designated owner may run and which no grant SHALL extend to another principal, and `skills.sources.list`, which needs `skills.read`. A `git` source SHALL take an HTTPS `url`, an optional `ref` and an optional `path`, and SHALL be pinned to the full commit SHA `ref` resolves to when it is added or refreshed. A `share` source SHALL take a `path` inside a host share and SHALL be pinned to a snapshot of that folder's content; on a host without shares it SHALL be refused with `no_shares`. A source ID SHALL match `^[a-z][a-z0-9_]{0,31}$` and SHALL hold at most 500 skills. No operation other than these SHALL accept a skill source location.

#### Scenario: Owner adds a repository

- **WHEN** the owner adds source `team` with `url` `https://github.com/example/skills`, `ref` `main` and `path` `skills`
- **THEN** ExOS records the full commit SHA `main` resolved to and the skills found under `skills/`, and they become searchable

#### Scenario: Default branch and refresh

- **WHEN** the owner omits `ref`
- **THEN** ExOS resolves the remote symbolic HEAD, records its branch for refresh and pins the full commit SHA
- **AND** an unresolved ref returns `ref_unresolved` without publishing a partial revision

#### Scenario: Share path changes before refresh

- **WHEN** the registered relative path now leaves its share through a symbolic link
- **THEN** ExOS refuses refresh with `mount_source_not_allowed` and preserves the last snapshot

#### Scenario: Agent tries to add a source

- **WHEN** an external or instance agent calls `skills.sources.add`, even with an owner grant naming `skills.*`
- **THEN** the call is refused as not permitted and journaled, and nothing is fetched

#### Scenario: Refresh reports changes

- **WHEN** the owner refreshes `team` after the branch moved
- **THEN** the result lists the skills added, changed and removed with old and new digests, the new commit takes effect, and skills already installed in instances are unchanged

#### Scenario: Share source without shares

- **WHEN** the owner adds a `share` source on a host with no shares
- **THEN** it is refused with `no_shares`

### Requirement: Sandboxed fetching and validation

The `exos-skills` provider SHALL fetch and validate sources as its own service and user, with no capabilities, no credentials and write access only to its store and a temporary folder. It SHALL run the pinned `git` with a fixed argument vector, without hooks, submodules, LFS, credential helpers or repository configuration, SHALL fetch only the resolved commit, and SHALL use HTTPS only. It SHALL refuse connections to loopback, link-local and private addresses unless the source has `allow_private_network` set by the owner. A fetch SHALL be limited to 64 MiB and 120 seconds. Installs SHALL use stored content and SHALL NOT fetch.

#### Scenario: Source points at the host network

- **WHEN** a git source URL resolves to a private address and `allow_private_network` is not set
- **THEN** the fetch fails without connecting and the source records the refusal

#### Scenario: Repository with a submodule and a hook

- **WHEN** the fetched commit declares a submodule and contains hook files
- **THEN** no submodule is fetched and no hook runs

### Requirement: Skill format and digest

ExOS SHALL accept a skill as a folder whose name equals the `name` in its `SKILL.md` front matter. `name` SHALL match `^[a-z0-9]+(-[a-z0-9]+)*$` with at most 64 characters, and `description`, after folding, SHALL be 1–1024 characters without control characters. ExOS SHALL interpret only `name` and `description` and SHALL store all files byte for byte. A skill SHALL hold at most 256 files, 16 MiB in all and 8 MiB per file, with relative paths of at most 255 bytes and depth of at most 8. Paths containing CR or LF, symbolic links, devices, sockets, FIFOs and a file named `.exos-skill.json` SHALL refuse the skill, and `.git/` SHALL be ignored. A skill's digest SHALL be `sha256:` and the SHA-256 of a manifest of one line per file sorted by path bytes, `<mode> <size> <sha256 hex> <path>`, with mode `0755` for a file with any execute bit and `0644` otherwise. Sizes SHALL be decimal, hashes lowercase hexadecimal and every record LF-terminated. A refused skill SHALL be reported with its reason and SHALL NOT stop the other skills of the source.

#### Scenario: Skill with a symbolic link

- **WHEN** a source holds a skill whose folder contains a symbolic link
- **THEN** that skill is refused naming the link's path and the source's other skills are stored

#### Scenario: Agent-specific keys

- **WHEN** a `SKILL.md` has `allowed-tools` and a nested `metadata` map
- **THEN** the skill is accepted and `SKILL.md` is stored unchanged

### Requirement: Skills in the catalogue

Core SHALL extend #22 with one generated Dex cassette per nonempty source and atomically replace or withdraw it with the associated resolver and records. It SHALL advertise one versioned `skills.install` contract in `GET /catalog` for authorized callers. The family ID alone SHALL NOT execute. Resolve a signed alias to its original skill key before authorization and reject a caller-supplied conflicting key. Its executable aliases SHALL be `skill.<source>.<encoded_name>`. Replace each hyphen in the skill name with `_`. For a leading digit, prepend `n__` to that result. Legal names have no underscores or consecutive hyphens, so only this prefix can produce `__`. For example, `team/3d-modeling` maps to `skill.team.n__3d_modeling` and `team/n-3d-modeling` to `skill.team.n_3d_modeling`. The original `<source>/<name>` remains the provisioning key. Core SHALL derive a private scope per alias from a complete policy binding before ranking or truncation. Exact lookup SHALL use the same visibility and resolve the correct cassette. No alias or direct family call SHALL bypass current source and instance policy.

Each gateway including `exos-agent-gateway` SHALL return the original description, operation ID, routing source and `skill` object with `source`, `name`, `revision`, `digest`, `files` and `bytes` even without input schemas. Results SHALL exclude skill files.

#### Scenario: Search finds a skill

- **WHEN** an external agent with `skills.install` searches through Macus for "fill PDF forms" and source `team` holds `pdf-forms` described that way
- **THEN** the results include `skill.team.pdf_forms` with its description, revision and digest, and no file contents

#### Scenario: Source not granted

- **WHEN** a principal's `skills.install` grant allows only source `team`
- **THEN** search does not show skills from any other source, and installing one is refused

#### Scenario: Distinct names and exact lookup

- **WHEN** a source named `team` holds `3d-modeling` and `n-3d-modeling`
- **THEN** both IDs validate in ExOS and Dex, exact lookup of either returns only its own contract and the original names round-trip

#### Scenario: Source replacement during a search

- **WHEN** an index generation changes during lookup
- **THEN** the call fails with `catalog_unavailable` instead of mixing old metadata with new grants
- **AND** a subsequent search after removal includes no entry from the withdrawn source

### Requirement: Bounded inventory

ExOS SHALL implement the following inventory contract under `skills.read`. `skills.list` accepts optional `source`, `limit` (1–50, default 20) and `cursor`. It returns `{items, next_cursor}` in ascending `(source, name)` byte order. Each item carries `{source, name, description, revision, digest, files, bytes, operation_id}`. Stop at the count or response byte budget, whichever comes first, without splitting an item. Return `limit_exceeded` if even one item cannot fit. `next_cursor` is null at the end. Bind opaque cursors to the caller, target, filter, effective grants and source generation. Reauthorize each page and refuse stale or mismatched cursors with `invalid_cursor`. The byte budget SHALL be the smaller of 65,536 bytes and the configured output budget. Both list operations SHALL filter to readable sources, hiding locations from non-owners. A read grant SHALL NOT confer install, search visibility for install operations or source mutation rights.

#### Scenario: More than one page

- **WHEN** a reader lists a source of 500 skills with a limit of 20 and follows each next cursor against an unchanged generation
- **THEN** every readable skill appears once with its original name, no files or locations, and unrelated sources are absent
- **AND** the version manifest does not grow by 500 entries

#### Scenario: Changed grants between pages

- **WHEN** an otherwise authorized reader reuses a cursor after its allowed sources change
- **THEN** ExOS refuses with `invalid_cursor` without returning another page

#### Scenario: Read-only source listing

- **WHEN** a non-owner with only `skills.read` calls `skills.sources.list` and then attempts a refresh
- **THEN** the first call returns permitted source metadata and the second is denied and journaled

### Requirement: Installing with agent provisioning

`agents.provision` SHALL accept `skills`, a list of at most 32 entries each naming `<source>/<name>` with an optional digest. Planning SHALL resolve each to the source's current digest and SHALL refuse the plan with `skill_not_found`, `digest_changed`, `duplicate_skill_name` or `not_permitted` before any step runs. The resolved entries SHALL appear in order as `skills` with `{source, name, revision, digest}` in the approval preview and SHALL be bound to the same plan digest as #24’s full `toolchain` resolution and #13’s target, requester, program, model, budget, mount and task. ExOS SHALL bind an adopted instance by UUID at preparation or a new one by its creation receipt and reject overlapping mounts before dispatch. The request SHALL preserve #13’s model, sign-in, mount and runner readiness requirements. The plan SHALL install the skills into the program's skill folder on the running container after the approved view and any private slot overlay are in place, before enabling access or starting the runner. If an install fails, the plan SHALL report the instance, each skill's outcome and the task as `not_run`, and SHALL NOT roll back or retry.

#### Scenario: pi with two skills and a task

- **WHEN** an external agent provisions pi with skills `team/pdf-forms` and `team/sql-review` and an initial task, and the owner approves
- **THEN** both skills are in pi's skill folder with their approved digests before the task starts, and no other skill is installed

#### Scenario: Provisioning fails on an adopted instance

- **WHEN** the approved UUID is still present but the second install conflicts
- **THEN** ExOS reports the first outcome, the conflict, remaining steps and task as `not_run` where skipped, and neither enables new access nor dispatches the task

#### Scenario: Source refreshed after approval

- **WHEN** a source is refreshed between planning and execution and a skill's digest changes
- **THEN** ExOS installs the approved digest if it is still stored, otherwise fails that skill with `digest_changed` and reports the task as `not_run`

### Requirement: Skills stay with the instance

Where a #13 subscription slot covers a skill directory, ExOS SHALL scrub non-credential entries from the slot before attach, attach the slot first and overlay an instance-private skill root bound to the holder UUID before any program launch, even with zero requested skills, and verify that mount order survives container restarts. ExOS SHALL verify that binding on every skill read and write, including staging. Failure SHALL block activation with `invalid_target`. Release SHALL stop the program and task process tree before detaching the private root and then the slot, and SHALL scrub non-credential entries from the slot before marking it free. No skill content or marker SHALL be stored on the slot.

#### Scenario: Slot changes hands

- **WHEN** a Claude Code or Codex agent installs a skill (and writes hooks or transcripts to its config directory), is revoked and another container borrows its slot with no skills requested
- **THEN** the second agent discovers none of the first agent's skills, hooks or transcripts and the first agent's private skill files remain isolated

#### Scenario: Missing private mount

- **WHEN** ExOS cannot confirm the private mount over a slot-backed skill path
- **THEN** it refuses to start the program or install there and leaves the slot untouched

### Requirement: Installing a single skill

Executing `skill.<source>.<encoded_name>` SHALL require approval bound to the resolved instance UUID, destination, source, revision and digest before installing that skill. For an agent provisioned by `agents.provision`, ExOS SHALL take the program, home, user and skill folder from the UUID-bound `toolchain.agent` record in the approved resolution. Standalone approval for a provisioned agent SHALL bind the exact agent version, executable digest and closure. ExOS SHALL verify that the active view and destination match the recorded resolution before writing and refuse mismatches with `invalid_target`. It SHALL NOT replace the view, write into `/nix/store` or consult a newer catalogue to choose a destination. For a plain container, the caller SHALL supply `program` (`pi`, `codex`, `claude-code` or `agents`), an absolute normalized `home` and `user`. An `expected_digest` that differs from the current one SHALL fail with `digest_changed`. A skill named `synced` SHALL be refused for `claude-code`.

#### Scenario: Agent view changed

- **WHEN** a standalone skill approval names a provisioned agent whose attached view has since changed
- **THEN** ExOS refuses with `invalid_target` before staging and leaves the running view and private skill root untouched.

#### Scenario: Plain container without a destination

- **WHEN** the caller installs a skill into a container that ExOS did not provision and omits `program`
- **THEN** the call is refused with an input error and nothing is written

### Requirement: Whole-or-nothing delivery

`exos-incus` SHALL deliver a skill only into a running container, refusing virtual machines with `unsupported_instance_type`. It SHALL write through the confined launcher under the owner's file rules, create missing parts of the skill folder below `home` with the agent's user, and fail with `invalid_target` when an existing part is a symbolic link or not a folder. It SHALL treat missing or invalid markers in existing destinations as `conflict/unmanaged`. For a valid marker it SHALL recompute the manifest of the entire tree except the root marker under the file rules, detecting added, missing, changed or nonregular files and changed normalized modes. A mismatch with the marker SHALL yield `conflict/modified`. Only an intact tree matching the requested digest SHALL return `unchanged`, otherwise an intact tree SHALL yield `conflict/different_digest`. Denied or incomplete verification SHALL fail closed. No existing destination SHALL be changed. It SHALL write files into a staging folder that no program reads as a skill, verify each against the stored manifest while writing, write the marker, and rename the staging folder into place with a rename that never replaces an existing folder. A mismatch SHALL fail with `store_corrupt`, a denied write with `denied_by_file_rule`, and a failure before the rename SHALL remove the staging folder. Installs into the same folder and skill name SHALL be serialized, and each SHALL have a 120-second deadline.

#### Scenario: Install into a virtual machine

- **WHEN** a skill is installed into an instance that is a virtual machine
- **THEN** it fails with `unsupported_instance_type` and nothing is written

#### Scenario: Folder the owner created

- **WHEN** the target folder exists without a marker
- **THEN** the result is `conflict` with reason `unmanaged` and the folder is unchanged

#### Scenario: Local modification despite an unchanged marker

- **WHEN** a user edits a script, adds a file or changes an execute bit without changing the marker
- **THEN** a repeat install returns `conflict/modified` and preserves the edit
- **AND** `skills.installed` reports `integrity: modified` even if `source_state` is `current`

#### Scenario: Interrupted write

- **WHEN** the container stops while files are being written
- **THEN** no folder with the skill's name appears and the install fails

### Requirement: Uncertain outcomes

An install error raised after the rename was sent SHALL be reported as `outcome_unknown` with the target path and digest. ExOS MUST NOT repeat a dispatched install. `skills.installed` SHALL let the caller resolve it.

#### Scenario: Lost reply

- **WHEN** the launcher connection drops after the rename request was sent
- **THEN** the result is `outcome_unknown`, no second rename is sent, and `skills.installed` reports whether the skill is present

### Requirement: Installed skills read

`skills.installed` SHALL list an instance's skill folder for a program and return, for each folder with a valid marker, the skill, revision, recorded digest, independently recomputed `integrity` (`verified` or `modified`) and `source_state` (`current`, `other` or `absent`), and SHALL list folders without a valid marker by name as `unmanaged`. It SHALL return at most 1000 entries and SHALL NOT return file contents. It SHALL need `skills.read` and read access to the instance.

#### Scenario: Source moved on

- **WHEN** a skill was installed and its source was later refreshed to a different digest
- **THEN** `skills.installed` reports it with `source_state` `other`

### Requirement: Skill install policy

Every install including provisioning SHALL require the verified `skills.install` scope and an active grant covering the source and target instance, rechecked at execution. A source restriction SHALL apply equally to search, planning and dispatch. An `instance:` principal SHALL hold no `skills.install` unless the owner grants it.

#### Scenario: Delegated agent adds a skill to itself

- **WHEN** an instance agent without an owner grant executes `skill.team.pdf_forms` for its own instance
- **THEN** the call is refused as not permitted and journaled

#### Scenario: Gateway scope missing

- **WHEN** a principal has a host grant but its signed assertion lacks `skills.install`
- **THEN** no install operation is visible and provisioning with a skill is refused before any step

### Requirement: Retain referenced objects

ExOS SHALL pin exact objects for active sources, live plans, uncertain outcomes, retained installation records and saved workspace manifests. Pins SHALL survive refresh, removal and restart. Collection SHALL require 30 consecutive days without a reference and a final atomic reference check. A retained digest SHALL confer no authority to install or restore.

#### Scenario: Saved workspace outlives a refresh

- **WHEN** a saved workspace still references an old revision 31 days after a refresh
- **THEN** its object remains available to an authorized restore and cannot be replaced by the current revision
- **AND** after the last reference is released, collection waits another 30 days

### Requirement: Skill journaling

Each fetch and refresh SHALL journal the source, the resolved commit or snapshot digest and the skill digests. Each install SHALL journal the instance UUID, program, folder, source, revision, skill name, digest and outcome. Journals, logs and events MUST NOT contain skill file contents.

#### Scenario: Reproduce a workspace's skills

- **WHEN** the owner reads the journal for an agent's instance
- **THEN** each installed skill appears with its source, revision and digest, identifying the exact content even after its last retention reference expires
