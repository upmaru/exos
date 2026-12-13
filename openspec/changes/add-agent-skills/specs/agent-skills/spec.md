# agent skills

## Purpose

Lets the owner choose where agent skills come from, lets agents find the skills that fit a task through the catalogue, and installs exactly those skills, whole and verified, into the agents ExOS runs.

## ADDED Requirements

### Requirement: Owner-registered skill sources

ExOS SHALL provide `skills.sources.add`, `skills.sources.refresh` and `skills.sources.remove`, which only the designated owner may run and which no grant SHALL extend to another principal, and `skills.sources.list`, which needs `skills.read`. A `git` source SHALL take an HTTPS `url`, a `ref` and an optional `path`, and SHALL be pinned to the full commit SHA `ref` resolves to when it is added or refreshed. A `share` source SHALL take a `path` inside a host share and SHALL be pinned to a snapshot of that folder's content; on a host without shares it SHALL be refused with `no_shares`. A source ID SHALL match `^[a-z][a-z0-9_]{0,31}$` and SHALL hold at most 500 skills. No operation other than these SHALL accept a skill source location.

#### Scenario: Owner adds a repository

- **WHEN** the owner adds source `team` with `url` `https://github.com/example/skills`, `ref` `main` and `path` `skills`
- **THEN** ExOS records the full commit SHA `main` resolved to and the skills found under `skills/`, and they become searchable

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

ExOS SHALL accept a skill as a folder whose name equals the `name` in its `SKILL.md` front matter. `name` SHALL match `^[a-z0-9]+(-[a-z0-9]+)*$` with at most 64 characters, and `description`, after folding, SHALL be 1–1024 characters without control characters. ExOS SHALL interpret only `name` and `description` and SHALL store all files byte for byte. A skill SHALL hold at most 256 files, 16 MiB in all and 8 MiB per file, with relative paths of at most 255 bytes and depth of at most 8. Symbolic links, devices, sockets, FIFOs and a file named `.exos-skill.json` SHALL refuse the skill, and `.git/` SHALL be ignored. A skill's digest SHALL be `sha256:` and the SHA-256 of a manifest of one line per file sorted by path bytes, `<mode> <size> <sha256 hex> <path>`, with mode `0755` for a file with any execute bit and `0644` otherwise. A refused skill SHALL be reported with its reason and SHALL NOT stop the other skills of the source.

#### Scenario: Skill with a symbolic link

- **WHEN** a source holds a skill whose folder contains a symbolic link
- **THEN** that skill is refused naming the link's path and the source's other skills are stored

#### Scenario: Agent-specific keys

- **WHEN** a `SKILL.md` has `allowed-tools` and a nested `metadata` map
- **THEN** the skill is accepted and `SKILL.md` is stored unchanged

### Requirement: Skills in the catalogue

For each source, core SHALL load one generated document into its catalogue, replacing that source's previous document in one transaction when the source is added, refreshed or removed. It SHALL hold one operation per skill, `skill.<source>.<name>` with `-` replaced by `_`, whose summary is the skill's name and description cut to 120 characters, whose description is the skill's description, and whose metadata carries the source, revision, digest, file count and byte count. Search results SHALL never carry skill files. Search SHALL show a skill only to a principal allowed to install skills from its source, through every gateway, including `exos-agent-gateway`.

#### Scenario: Search finds a skill

- **WHEN** an external agent with `skills.install` searches through Macus for "fill PDF forms" and source `team` holds `pdf-forms` described that way
- **THEN** the results include `skill.team.pdf_forms` with its description, revision and digest, and no file contents

#### Scenario: Source not granted

- **WHEN** a principal's `skills.install` grant allows only source `team`
- **THEN** search does not show skills from any other source, and installing one is refused

### Requirement: Installing with agent provisioning

`agents.provision` SHALL accept `skills`, a list of at most 32 entries each naming `<source>/<name>` with an optional digest. Planning SHALL resolve each to the source's current digest and SHALL refuse the plan with `skill_not_found`, `digest_changed`, `duplicate_skill_name` or `not_permitted` before any step runs. The resolved names, sources, revisions and digests SHALL be bound into the plan digest. The plan SHALL install the skills into the program's skill folder after the instance is created or adopted and before agent access is enabled and the first task starts. If an install fails, the plan SHALL report the instance, each skill's outcome and the task as `not_run`, and SHALL NOT roll back or retry.

#### Scenario: pi with two skills and a task

- **WHEN** an external agent provisions pi with skills `team/pdf-forms` and `team/sql-review` and an initial task, and the owner approves
- **THEN** both skills are in pi's skill folder with their approved digests before the task starts, and no other skill is installed

#### Scenario: Source refreshed after approval

- **WHEN** a source is refreshed between planning and execution and a skill's digest changes
- **THEN** ExOS installs the approved digest if it is still stored, otherwise fails that skill with `digest_changed` and reports the task as `not_run`

### Requirement: Installing a single skill

Executing `skill.<source>.<name>` SHALL install that skill into an instance. For an agent provisioned by `agents.provision`, ExOS SHALL take the program, home, user and skill folder from the agent record and its image manifest. For a plain container, the caller SHALL supply `program` (`pi`, `codex`, `claude-code` or `agents`), an absolute normalized `home` and `user`. An `expected_digest` that differs from the current one SHALL fail with `digest_changed`. A skill named `synced` SHALL be refused for `claude-code`.

#### Scenario: Plain container without a destination

- **WHEN** the caller installs a skill into a container that ExOS did not provision and omits `program`
- **THEN** the call is refused with an input error and nothing is written

### Requirement: Whole-or-nothing delivery

`exos-incus` SHALL deliver a skill only into a running container, refusing virtual machines with `unsupported_instance_type`. It SHALL write through the confined launcher under the owner's file rules, create missing parts of the skill folder below `home` with the agent's user, and fail with `invalid_target` when an existing part is a symbolic link or not a folder. It SHALL return `unchanged` when the target folder's `.exos-skill.json` marker holds the same digest, and `conflict` with reason `different_digest` or `unmanaged` otherwise, without changing the folder. It SHALL write files into a staging folder that no program reads as a skill, verify each against the stored manifest while writing, write the marker, and rename the staging folder into place with a rename that never replaces an existing folder. A mismatch SHALL fail with `store_corrupt`, a denied write with `denied_by_file_rule`, and a failure before the rename SHALL remove the staging folder. Installs into the same folder and skill name SHALL be serialized, and each SHALL have a 120-second deadline.

#### Scenario: Install into a virtual machine

- **WHEN** a skill is installed into an instance that is a virtual machine
- **THEN** it fails with `unsupported_instance_type` and nothing is written

#### Scenario: Folder the owner created

- **WHEN** the target folder exists without a marker
- **THEN** the result is `conflict` with reason `unmanaged` and the folder is unchanged

#### Scenario: Interrupted write

- **WHEN** the container stops while files are being written
- **THEN** no folder with the skill's name appears and the install fails

### Requirement: Uncertain outcomes

An install error raised after the rename was sent SHALL be reported as `outcome_unknown` with the target path and digest. ExOS MUST NOT repeat a dispatched install. `skills.installed` SHALL let the caller resolve it.

#### Scenario: Lost reply

- **WHEN** the launcher connection drops after the rename request was sent
- **THEN** the result is `outcome_unknown`, no second rename is sent, and `skills.installed` reports whether the skill is present

### Requirement: Installed skills read

`skills.installed` SHALL list an instance's skill folder for a program and return, for each folder with a valid marker, the skill, revision, digest and `source_state` (`current`, `other` or `absent`), and SHALL list folders without a marker by name as `unmanaged`. It SHALL return at most 1000 entries and SHALL NOT return file contents. It SHALL need `skills.read` and read access to the instance.

#### Scenario: Source moved on

- **WHEN** a skill was installed and its source was later refreshed to a different digest
- **THEN** `skills.installed` reports it with `source_state` `other`

### Requirement: Skill install policy

`skills.install` SHALL be granted per principal with an optional list of allowed sources, and every install SHALL check it on execution. An `instance:` principal SHALL hold no `skills.install` unless the owner grants it.

#### Scenario: Delegated agent adds a skill to itself

- **WHEN** an instance agent without an owner grant executes `skill.team.pdf_forms` for its own instance
- **THEN** the call is refused as not permitted and journaled

### Requirement: Skill journaling

Each fetch and refresh SHALL journal the source, the resolved commit or snapshot digest and the skill digests. Each install SHALL journal the instance UUID, program, folder, source, revision, skill name, digest and outcome. Journals, logs and events MUST NOT contain skill file contents.

#### Scenario: Reproduce a workspace's skills

- **WHEN** the owner reads the journal for an agent's instance
- **THEN** each installed skill appears with its source, revision and digest, enough to install the same content again
