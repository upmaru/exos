# Design

## Context

**How agents load skills.** Claude Code, Codex and pi read the [Agent Skills](https://agentskills.io) format: a folder named after the skill, holding a `SKILL.md` whose YAML front matter has `name` (1–64 lowercase letters, digits and single hyphens, equal to the folder name) and `description` (1–1024 characters), then instructions and optional files. Each agent puts every installed skill's name and description into its context at session start and loads the rest only when it uses the skill. An unrelated skill therefore costs tokens in every session, and every installed skill is instructions and scripts the agent may follow.

**What ExOS already has, or plans.**

- Gateways authenticate callers, serve MCP `search` and `execute` from ExOS's catalogue (`GET /catalog`, `POST /catalog/search`) and sign assertions. Core evaluates policy, admits executions and journals them. Providers are separate services behind `exos-provider/1` (upmaru/exos#11, #12, #9).
- `agents.provision` creates or adopts a container from a Nix-built agent image, enables agent access, attaches a model grant, and for pi a mount and a first task, as one approved plan (`add-agent-gateway`, upmaru/exos#13). Instance agents call ExOS through `exos-agent-gateway` under a narrow baseline.
- Governed file writes in containers go through a confined launcher with kernel-enforced file rules. Virtual machines are refused (`add-governed-instance-access`, upmaru/exos#7).
- Mounts take sources inside host shares. Hosts without shares refuse them with `no_shares` (`add-agent-delegation`).

**Where each program looks.** Checked against each program's documentation on 2026-12-13:

| Program | User-level folder | Source |
| --- | --- | --- |
| `claude-code` | `<home>/.claude/skills/<name>/` | [Claude Code skills](https://code.claude.com/docs/en/skills) |
| `codex` | `<home>/.codex/skills/<name>/` per the [build guide](https://learn.chatgpt.com/docs/build-skills); the [reference](https://developers.openai.com/codex/skills) names only `.agents/skills` for repositories | spike 1.1 decides |
| `pi` | `<home>/.pi/agent/skills/<name>/`, and pi also reads `<home>/.agents/skills/` | [pi skills](https://pi.dev/docs/latest/skills) |
| `agents` | `<home>/.agents/skills/<name>/`, the shared folder | for plain containers only |

## Goals and non-goals

**Goals:** owner-controlled skill sources; finding skills through the existing `search` at the cost of names and descriptions; installing exactly the chosen skills before a delegated agent starts, or into a running one; installs that are reproducible, policy-checked, journaled and whole or nothing; the same behaviour behind every gateway.

**Non-goals:** agent-supplied sources or URLs, private repositories, Nix flake sources, uploads through a gateway, project-level installs, removing skills from instances, virtual machines, and translating skills between programs.

## Decisions

### 1. ExOS owns skills; gateways front them

- **Why ExOS:** it creates the instance, builds the images, applies policy and keeps the journal. It already serves the catalogue every gateway searches, and agents inside instances reach that catalogue without a gateway on the Mac. Opsmaru hosts get the same behaviour with no extra work.
- **What a gateway does:** it registers sources for its owner, maps its own paths to share paths (Macus maps Mac folders), and serves `search` and `execute` as it does for every other operation. No gateway stores, indexes or forwards skill files.
- **Superseded: a Macus-owned library** (the first version of upmaru/macus#93). It worked only on Macus, sent every skill through the gateway, and needed callers to name each program's home, user and folder, which ExOS already knows from its images.

### 2. Sources are references the owner registers

| Kind | Fields | Pinned to |
| --- | --- | --- |
| `git` | `url` (HTTPS), `ref` (branch, tag or commit), optional `path` | the full commit SHA `ref` resolved to |
| `share` | `path` inside a host share | a snapshot of the folder's content |

- **Layout.** `path` names either one skill folder or a folder whose direct children are skill folders. A source holds at most 500 skills.
- **Names.** A source ID matches `^[a-z][a-z0-9_]{0,31}$`. A skill is addressed as `<source>/<name>`, for example `team/pdf-forms`.
- **Owner only.** `skills.sources.add`, `skills.sources.refresh` and `skills.sources.remove` are owner-only, and no grant can give them to another principal. An agent can choose only among skills from registered sources, and never passes a URL or path. This closes the obvious injection route: a page or file an agent reads cannot make it install a skill from somewhere the owner did not choose.
- **Refresh.** `skills.sources.refresh` resolves `ref` again or re-reads the share. Its result lists the skills added, changed and removed, with old and new digests, and the new revision takes effect only when the refresh completes. Installed copies in instances do not change.
- **Remove.** `skills.sources.remove` removes the source and its catalogue document. Installed copies stay, and `skills.installed` reports them as `absent`.
- **Rejected: fetching at install time.** Installs would depend on the network, could differ between two agents, and could not be replayed. Fetching once and pinning a commit or snapshot gives reproducible installs.
- **Rejected: one read-only volume per skill, mounted into the folder.** It stores each skill once and cannot be modified, but every skill becomes a disk device in the instance's configuration, persists through copies and snapshots, and needs UID mapping. Worth revisiting for large shared skill sets.

### 3. `exos-skills` fetches and validates in a sandbox

A separate provider, as ExOS contains risky native integrations behind isolated services:

- **Service.** `providers/exos-skills/` on Cowboy over its private `exos-provider/1` socket, as its own systemd unit and user with no capabilities, a read-only system, and write access only to its store and a temporary folder.
- **Git.** It runs the Nix-pinned `git` with a fixed argument vector: no hooks, submodules, LFS, credential helpers or configuration from the repository. It resolves `ref` with `ls-remote` and fetches that one commit at depth 1. HTTPS only, with no credentials sent. Connections to loopback, link-local and private addresses are refused unless the owner set `allow_private_network` on that source, so a source URL cannot reach services on the host's network. A fetch is limited to 64 MiB and 120 seconds.
- **Shares.** Share sources are read through a read-only bind of the shares. Hosts without shares refuse them with `no_shares`.
- **Validation.** It applies the skill rules in decision 5 and writes each valid skill as an immutable object under its digest. It returns the manifest of every skill and the skills it refused, with reasons.
- **Store.** `/var/lib/exos-skills/objects/<sha256>/`, owned by `exos-skills` and readable by `exos-incus`'s group. Objects no current skill references are removed after 30 days.

### 4. Core keeps sources, skills and catalogue documents

- **Records.** Ecto tables `skill_sources` (ID, kind, location, ref, pinned revision, `allow_private_network`, status, timestamps) and `skills` (source, name, description, digest, file count, byte count). Natural keys are unique indexes, and primary keys are UUIDv7, as everywhere in ExOS.
- **Catalogue.** For each source, core generates one `tama-operations/2` document, source `exos_skills`, cassette `skills_<source>`, with one operation per skill:

| Field | Value |
| --- | --- |
| `operationId` | `skill.<source>.<name>`, with `-` replaced by `_` |
| `summary` | `<name>: <description>`, cut at a word boundary to 120 characters |
| `description` | the skill's description |
| `x-tama-scopes` | `skills.install` |
| `x-tama-destructive` | `false` |
| `x-exos-skill` | `{source, name, revision, digest, files, bytes}` |

  The generated document is loaded in one transaction whenever a source is added, refreshed or removed, so search never sees half a source. One document per source keeps each within Dex's 1024 operations.
- **Visibility.** Search shows a skill only to a principal whose grants allow installing skills from its source (decision 7). Search visibility is not authorization: `execute` and `agents.provision` check the grant again.

### 5. Skill rules

- **Folder.** The folder name equals `name`. Only regular files and folders: symbolic links, devices, sockets and FIFOs refuse the skill. `.git/` is ignored. `.exos-skill.json` is reserved.
- **Limits.** At most 256 files, 16 MiB in all and 8 MiB per file, relative paths of at most 255 bytes and a depth of at most 8.
- **Front matter.** Only `name` and `description` are read, by a strict reader: the block between the first two `---` lines, at most 64 KiB; plain, quoted and block scalars for those two keys; other keys skipped by indentation without being interpreted; tabs, anchors, aliases, tags and repeated keys refused with the line number.
- **Values.** `name` matches `^[a-z0-9]+(-[a-z0-9]+)*$` and is at most 64 characters. `description`, after folding, is 1–1024 characters without control characters.
- **Digest.** `sha256:` and the SHA-256 of a manifest with one line per file, sorted by path bytes: `<mode> <size> <sha256 hex> <path>`, where mode is `0755` for a file with any execute bit and `0644` otherwise.
- **Byte for byte.** Files are never rewritten. A skill written for one program may carry keys others ignore.

### 6. Installing

**Destination.** For an agent provisioned by `agents.provision`, ExOS reads the program, home and user from the agent record and its image manifest. For a plain container, the caller supplies `program` (`pi`, `codex`, `claude-code` or `agents`), `home` (an absolute normalized path) and `user`. Claude Code refuses a skill named `synced`, which it reserves for itself.

**With provisioning.** `agents.provision` accepts `skills`: up to 32 entries of `{skill: "<source>/<name>", digest?}`. Planning resolves each to its current digest and refuses `digest_changed` when a given digest differs, `skill_not_found` for an unknown skill, `duplicate_skill_name` when two entries share a name, and `not_permitted` when the caller may not install one. The resolved list of names, sources, revisions and digests is bound into the plan digest the owner approves. The plan installs skills after the instance is created or adopted and before agent access is enabled and the first task starts. If an install fails, the plan reports the instance, each skill's outcome and the task as `not_run`. Nothing is rolled back or retried.

**On its own.** Executing `skill.<source>.<name>` takes `instance`, the destination fields for a plain container, and an optional `expected_digest`. It installs one skill under the same rules and returns `{status, skill, digest, path, files, bytes}`.

**Delivery.** Core admits the install and sends `exos-incus` the destination, the skill's object reference and its manifest. `exos-incus`:

1. checks the instance is a running container, or refuses with `unsupported_instance_type` or `unavailable`;
2. through the confined launcher, under the owner's file rules, creates the missing parts of the skill folder below `home` with the agent's user, refusing `invalid_target` when an existing part is a symbolic link or not a folder;
3. reads `<folder>/<name>/.exos-skill.json`: the same digest returns `unchanged`; a different digest is `conflict` with reason `different_digest`; a folder without the marker is `conflict` with reason `unmanaged`;
4. writes the files into `<folder>/.exos-staging-<random>/<name>`, verifying each against the manifest as it streams, and fails with `store_corrupt` on a mismatch;
5. writes the marker `{source, name, revision, digest, installed_at}` and renames the staging folder to `<folder>/<name>` with a rename that never replaces an existing folder, then removes the empty staging folder.

A failure before the rename removes the staging folder. A file rule that denies a write fails the install with `denied_by_file_rule`. An error after the rename was sent is `outcome_unknown`; ExOS never repeats it, and the caller resolves it with `skills.installed`. Installs into the same folder and skill name are serialized. Each install has a 120-second deadline.

### 7. Policy

- **Grants.** `skills.install` is granted per principal with an optional list of allowed sources. With no list, every source is allowed. The owner's grants follow the existing baseline and owner-grant rules.
- **Instance agents.** By default an `instance:` principal holds no `skills.install`, so a delegated agent cannot add skills to itself or other instances. The owner may grant it, for example for its own instance only.
- **Approvals.** Installing with `agents.provision` is approved as part of that plan. A standalone install follows the principal's grant, which may require approval like any other operation.
- **Reading.** `skills.installed` needs `skills.read` and read access to the instance. `skills.sources.list` needs `skills.read`.

### 8. Reading what an instance holds

`skills.installed` takes an instance and a destination (implied for provisioned agents) and lists the skill folder through the confined launcher. For each folder with a valid marker it returns `{skill, revision, digest, source_state}`, where `source_state` is `current` when the source's current revision has that digest, `other` when it has a different one, and `absent` when the source or skill no longer exists. Folders without a marker are listed by name as `unmanaged`. It returns at most 1000 entries and never returns file contents.

### 9. Journal and reproducibility

Each install appends an entry with the instance UUID, program, folder, source, revision, skill name, digest and outcome. Fetches and refreshes record the source, resolved commit or snapshot digest and the skill digests. Skill contents are not journaled as sealed content: they are not secret, and the digest names them. Together with the image and mounts, these entries let a later workspace manifest reproduce a workspace's skills exactly.

## Risks and trade-offs

- **Skills are code.** A skill can tell the delegated agent to run its scripts. Owner-only sources, per-source grants, kernel file rules and install-time approval limit what reaches a workspace. ExOS does not review skill content.
- **Program folders move.** The folder table is a contract with fast-moving tools. Images pin program versions and record their folder in the manifest, and acceptance checks that each program actually discovers an installed skill.
- **Public repositories only.** Private sources need credential references and a delivery rule for secrets, so they wait for their own change.
- **Network reach.** A git source opens outbound HTTPS from the host. The private-address refusal stops a source URL from reaching the host's own network unless the owner allows it.

## Follow-ups

- Private git sources with credential references.
- Nix flake sources, which suit workspace manifests.
- Uploading a skill bundle through a gateway with a signed digest trailer, for hosts without shares or network.
- Removing a skill from an instance.
- Project-level installs into a mounted worktree.
