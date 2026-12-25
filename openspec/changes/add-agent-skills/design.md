# Design

## Context

**How agents load skills.** Claude Code, Codex and pi read the [Agent Skills](https://agentskills.io) format: a folder named after the skill, holding a `SKILL.md` whose YAML front matter has `name` (1–64 lowercase letters, digits and single hyphens, equal to the folder name) and `description` (1–1024 characters), then instructions and optional files. Each agent puts every installed skill's name and description into its context at session start and loads the rest only when it uses the skill. An unrelated skill therefore costs tokens in every session, and every installed skill is instructions and scripts the agent may follow.

**What ExOS already has, or plans.**

- Gateways authenticate callers, serve MCP `search` and `execute` from ExOS's catalogue (`GET /catalog`, `POST /catalog/search`) and sign assertions. Core evaluates policy, admits executions and journals them. Providers are separate services behind `exos-provider/1` (upmaru/exos#11, #12, #9).
- `agents.provision` creates or adopts a container with the pinned agent view from [ExOS #24](https://github.com/upmaru/exos/pull/24), enables agent access, attaches a model grant, and for pi a mount and a first task, as one approved plan (`add-agent-gateway`, upmaru/exos#13). Instance agents call ExOS through `exos-agent-gateway` under a narrow baseline.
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

- **Why ExOS:** it creates the instance, resolves the agent view, applies policy and keeps the journal. It already serves the catalogue every gateway searches, and agents inside instances reach that catalogue without a gateway on the Mac. Opsmaru hosts get the same behaviour with no extra work.
- **What a gateway does:** it registers sources for its owner, maps its own paths to share paths (Macus maps Mac folders), and serves `search` and `execute` as it does for every other operation. No gateway stores, indexes or forwards skill files.
- **Superseded: a Macus-owned library** (the first version of upmaru/macus#93). It worked only on Macus, sent every skill through the gateway, and needed callers to name each program's home, user and folder, which ExOS already knows from the resolved catalogue entry.

### 2. Sources are references the owner registers

| Kind | Fields | Pinned to |
| --- | --- | --- |
| `git` | `url` (HTTPS), optional `ref` (branch, tag or commit), optional `path` | the full commit SHA `ref` resolved to |
| `share` | `path` inside a host share | a snapshot of the folder's content |

- **Default branch.** On add without `ref`, resolve the remote symbolic HEAD and record that branch as the tracking ref. A refresh follows the recorded ref. A missing or ambiguous resolution fails with `ref_unresolved` without changing any active revision. A full commit stays pinned.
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
- **Shares.** As in #13, accept only normalized paths relative to the shares root. Enforce containment in the selected share on every open during add and refresh, including after a path changes. Reject escapes with `mount_source_not_allowed`. Read through a read-only bind. Hosts without shares refuse them with `no_shares`.
- **Validation.** It applies the skill rules in decision 5 and writes each valid skill as an immutable object under its digest. It returns the manifest of every skill and the skills it refused, with reasons.
- **Store.** `/var/lib/exos-skills/objects/<sha256>/`, owned by `exos-skills` and readable by `exos-incus`'s group. Persist references for active sources, pending or executing plans, unresolved outcomes, retained installation records and saved workspace manifests. Pin the exact revision and objects atomically with planning and transfer pins to installation records before releasing the plan. Release on rejection, expiry or confirmed retirement of the last dependent record. Collect only after 30 continuous days without any reference, rechecking under the same lock as pin creation.

### 4. Core keeps sources, skills and catalogue documents

- **Records.** Ecto tables `skill_sources` (ID, kind, location, ref, pinned revision, `allow_private_network`, status, timestamps) and `skills` (source, name, description, digest, file count, byte count). Natural keys are unique indexes, and primary keys are UUIDv7, as everywhere in ExOS.
- **Registry.** Extend the [gateway catalog](https://github.com/upmaru/exos/blob/d97413a484b662959fa3eddc1eeed78bf6ab12a5/docs/catalog.md) from #22. Register one trusted, versioned `skills.install` capability with required instance and skill resource fields. Keep its contract version in the bounded `GET /catalog` manifest. The generated skill IDs are search and execution aliases of this family, never individual manifest entries. At signed execution intake resolve the alias to the family and inject the original skill key server-side before policy and approval. Reject conflicting selectors and direct family calls. Retain the alias and binding in the plan and journal. Extend the current flat schema validator explicitly for bounded lists, structured results and skill errors before registering these contracts.
- **Index.** Keep the existing `exos` cassette. Generate a `tama-operations/2` cassette `skills_<source>` under Dex source `exos_skills` per nonempty source, using the shared install schemas. A trusted resolver maps each public ID to its cassette, original skill key and active descriptor. Exact lookups use that cassette instead of assuming `exos`. Ranked search spans all cassettes. On a change, validate the new document within 1,024 operations and 4 MiB before publication. Publish the rows, resolver and index as one generation, unloading empty or removed sources. Rebuild from committed rows after restart. If generation checks fail, fail closed with `catalog_unavailable`. Failed refreshes leave the prior generation active.
- **IDs.** Replace each hyphen in the skill name with `_`. For a leading digit, prepend `n__` to that result. Legal names have no underscores or consecutive hyphens, so only this prefix can produce `__`. For example, `team/3d-modeling` maps to `skill.team.n__3d_modeling` and `team/n-3d-modeling` to `skill.team.n_3d_modeling`. The original `<source>/<name>` remains the provisioning key.
- **Visibility.** As in #22, give each indexed entry a private `x-tama-scopes` array containing its own operation ID. Derive the visible ID set from complete bindings, including source and instance restrictions, before ranking, exact lookup or computing truncation. Never pass raw bearer scopes to Dex. Resolve the returned private ID through the same generation and recheck authority before projecting the result. Execution checks the concrete target and source again.
- **Projection.** Use `x-tama-destructive: true` for installs. Use the name and description for the summary (120 characters maximum). Store the full validated description with the skill, using a UTF-8-safe excerpt within the 1,024-byte descriptor cap. Project the full description and metadata from the authorized skill row because Dex does not return arbitrary extensions. Search returns `skill` metadata `{source, name, revision, digest, files, bytes}` alongside the description and operation ID, even when input schemas are omitted. Extend the maintained MCP search result schema with this optional closed object before enabling skill discovery. Preserve the gateway routing source separately from `skill.source`.
- **Inventory.** `skills.list` accepts optional `source`, `limit` (1–50, default 20) and `cursor`. It returns `{items, next_cursor}` in ascending `(source, name)` byte order. Each item carries `{source, name, description, revision, digest, files, bytes, operation_id}`. Stop at the count or response byte budget, whichever comes first, without splitting an item. Return `limit_exceeded` if even one item cannot fit. `next_cursor` is null at the end. Bind opaque cursors to the caller, target, filter, effective grants and source generation. Reauthorize each page and refuse stale or mismatched cursors with `invalid_cursor`. Bound responses by the smaller of 65,536 bytes and the configured output budget. Keep inventory separate from the ten-hit ranked search and version negotiation.

For example, the public alias `skill.team.pdf_forms` uses cassette `skills_team` with routing source `exos_skills`. Macus passes the alias through `execute` intact. The original skill key is `team/pdf-forms`.

### 5. Skill rules

- **Folder.** The folder name equals `name`. Only regular files and folders: symbolic links, devices, sockets and FIFOs refuse the skill. `.git/` is ignored. `.exos-skill.json` is reserved.
- **Limits.** At most 256 files, 16 MiB in all and 8 MiB per file, relative paths of at most 255 bytes and a depth of at most 8. Reject CR and LF in paths so each manifest record occupies exactly one line.
- **Front matter.** Only `name` and `description` are read, by a strict reader: the block between the first two `---` lines, at most 64 KiB; plain, quoted and block scalars for those two keys; other keys skipped by indentation without being interpreted; tabs, anchors, aliases, tags and repeated keys refused with the line number.
- **Values.** `name` matches `^[a-z0-9]+(-[a-z0-9]+)*$` and is at most 64 characters. `description`, after folding, is 1–1024 characters without control characters.
- **Digest.** `sha256:` and the SHA-256 of a manifest with one line per file, sorted by path bytes: `<mode> <size> <sha256 hex> <path>`, where mode is `0755` for a file with any execute bit and `0644` otherwise. Encode sizes in decimal, hashes in lowercase hex and terminate every record with LF.
- **Byte for byte.** Files are never rewritten. A skill written for one program may carry keys others ignore.

### 6. Installing

**Destination.** Use the UUID-bound `toolchain.agent` record supplied by #24 (catalogue version, program and exact version, executable path and SHA-256, user, home and skill root). Validate the active view and destination against the approved resolution before writing. Never infer paths from the base image, the current catalogue or caller overrides. Standalone installs on running agents leave the read-only view untouched. For a plain container, the caller supplies `program` (`pi`, `codex`, `claude-code` or `agents`), `home` (an absolute normalized path) and `user`. Claude Code refuses a skill named `synced`, which it reserves for itself.

**Subscription slots.** #13 lends a configuration volume (`CLAUDE_CONFIG_DIR` / `CODEX_HOME`) to one holder at a time. For skill roots under `~/.claude` or `~/.codex`, scrub non-credential files on the slot before attach (validating retained credential entries as regular files without following links, and quarantining the slot on failure), mount the slot first with resolved agent user ownership, then cover its skill directory with storage private to the bound instance UUID. Establish this before any program launch, including sign-in, even for an empty selection, and verify the mount order survives container restarts. Never stage or store skills on a slot. Verify mount identity before every read or install. Stop the program and task process tree before detaching in reverse order, then scrub non-credential entries from the slot before releasing it (quarantining on detach or scrub failure). Refuse activation with `invalid_target` if isolation cannot be established. Reattach only the instance’s own skills after restart. Both governed and native `/1.0` gateways refuse every direct operation on `agent-auth-slot-*` volumes by default (`slot_volume_reserved`), refuse copy/snapshot while a slot is held (`slot_attached`) and strip slot and private skill devices on copy or restore.

**With provisioning.** `agents.provision` accepts `skills`: up to 32 entries of `{skill: "<source>/<name>", digest?}`. Planning resolves each to its current digest and refuses `digest_changed` when a given digest differs, `skill_not_found` for an unknown skill, `duplicate_skill_name` when two entries share a name, and `not_permitted` when the caller may not install one. The resolved list of names, sources, revisions and digests is bound into the plan digest the owner approves. The approval preview includes `skills` as an ordered array of `{source, name, revision, digest}`. Show every entry from that exact preview alongside the existing program, resolved toolchain and agent, model, budget, instance, mount, task and requester fields. A changed selection requires a fresh plan and approval. Never regenerate the preview from a later search. Bind adoption by UUID at planning and new instances by creation receipt. Follow #13’s provisioning order. Create or adopt a stopped container, attach the resolved view, start the container with the runner held, attach any subscription slot and isolate its skill root, install the approved skills, enable access and attach the model grant, check sign-in, attach any approved worktree, then start the runner and wait for readiness before dispatching the initial task. Reject a mount that would mask the selected skill root. If an install fails, the plan reports the instance, each skill's outcome and the task as `not_run`. Nothing is rolled back or retried.

**On its own.** Executing `skill.<source>.<encoded_name>` takes `instance`, the destination fields for a plain container, and an optional `expected_digest`. Require approval for this write under #22, binding the instance UUID, resolved destination, source, revision and digest. It installs one skill under the same rules and returns `{status, skill, digest, path, files, bytes}`.

**Delivery.** Core admits the install and sends `exos-incus` the destination, the skill's object reference and its manifest. `exos-incus`:

1. checks the instance is a running container, or refuses with `unsupported_instance_type` or `unavailable`;
2. through the confined launcher, under the owner's file rules, creates the missing parts of the skill folder below `home` with the agent's user, refusing `invalid_target` when an existing part is a symbolic link or not a folder;
3. checks any existing destination. Without a valid marker return `conflict/unmanaged`. Under the same file rules, enumerate the entire tree except the root marker and recompute the manifest, checking file set, types, normalized modes, sizes and bytes. If it differs from the marker, return `conflict/modified`. An intact tree returns `unchanged` only for the requested digest, otherwise `conflict/different_digest`. Never rewrite an existing folder. A denied or incomplete read cannot establish equality.
4. for an absent destination, writes the files into `<folder>/.exos-staging-<random>/<name>`, verifying each against the manifest as it streams, and fails with `store_corrupt` on a mismatch;
5. writes the marker `{source, name, revision, digest, installed_at}` and renames the staging folder to `<folder>/<name>` with a rename that never replaces an existing folder, then removes the empty staging folder.

A failure before the rename removes the staging folder. A file rule that denies a write fails the install with `denied_by_file_rule`. An error after the rename was sent is `outcome_unknown`; ExOS never repeats it, and the caller resolves it with `skills.installed`. Installs into the same folder and skill name are serialized. Each install has a 120-second deadline.

### 7. Policy

- **Gateway scopes.** The fixed `delegation` profile in macus#87 stays unchanged. Owners can explicitly issue a bearer credential with `skills.install` and/or `skills.read` through `macus server token issue --scope` alongside the required delegation scopes. Existing tokens gain nothing. Macus forwards only verified scopes, and ExOS intersects them with current policy. No bearer scope authorizes source mutations.
- **Grants.** `skills.install` is granted per principal with an optional list of allowed sources. With no list, every source is allowed. The owner's grants follow the existing baseline and owner-grant rules.
- **Instance agents.** By default an `instance:` principal holds no `skills.install`, so a delegated agent cannot add skills to itself or other instances. The owner may grant it, for example for its own instance only.
- **Approvals.** Installing with `agents.provision` is approved as part of that plan. Standalone installs require their own approval. Recheck authorization at admission even for a pinned digest.
- **Reading.** `skills.installed` needs `skills.read` and read access to the instance. `skills.sources.list` and `skills.list` need `skills.read` and filter to readable sources. Only the owner receives source locations. The three source mutations never accept bearer authority.

### 8. Reading what an instance holds

`skills.installed` takes an instance and a destination (implied for provisioned agents) and lists the skill folder through the confined launcher. For each folder with a valid marker it returns `{skill, revision, digest, integrity, source_state}`, where `source_state` is `current` when the source's current revision has that digest, `other` when it has a different one, and `absent` when the source or skill no longer exists. Compare the observed tree with the recorded digest as in decision 6. Report `integrity` as `verified` or `modified` independently of the source. Report invalid or missing markers as `unmanaged`. Fail closed on inaccessible files. A marker is an instance claim, never proof of who installed the skill. Only matching host receipts establish provenance. It returns at most 1000 entries and never returns file contents.

### 9. Journal and reproducibility

Each install appends an entry with the instance UUID, program, folder, source, revision, skill name, digest and outcome. Fetches and refreshes record the source, resolved commit or snapshot digest and the skill digests. Keep contents out of the journal, including files from private shares. A saved manifest pins objects under decision 3. A later authorized restore may select the manifest’s historical digest after refresh, subject to current source and target policy. Ordinary installs resolve the current revision. A journal reference alone does not prevent collection. Missing retained content fails with `digest_changed`, never a silent substitution.

## Risks and trade-offs

- **Skills are code.** A skill can tell the delegated agent to run its scripts. Owner-only sources, per-source grants, kernel file rules and install-time approval limit what reaches a workspace. ExOS does not review skill content.
- **Program folders move.** The folder table is a contract with fast-moving tools. Qualify each catalogue version against the exact executable in the view, including the unmodified Claude Code payload. Recheck discovery when a version changes.
- **Public repositories only.** Private sources need credential references and a delivery rule for secrets, so they wait for their own change.
- **Network reach.** A git source opens outbound HTTPS from the host. The private-address refusal stops a source URL from reaching the host's own network unless the owner allows it.

## Follow-ups

- Private git sources with credential references.
- A future **workspace manifest** (roadmap phase 6) will reference the base identity, the full toolchain resolution including the agent, ordered `{source, name, revision, digest}` skill pins and the worktree mount (source reference, path and access mode). It excludes credentials and slot contents. A mount reference does not snapshot mutable files. Saving and restoring manifests is separate work.
- Nix flake sources, which suit workspace manifests.
- Uploading a skill bundle through a gateway with a signed digest trailer, for hosts without shares or network.
- Removing a skill from an instance.
- Project-level installs into a mounted worktree.
