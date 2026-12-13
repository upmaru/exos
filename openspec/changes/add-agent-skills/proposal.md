# Proposal

## Why

ExOS provisions coding agents inside instances: `agents.provision` in `add-agent-gateway` (upmaru/exos#13) creates a container from a Nix-built agent image (`exos-agent/pi`, `exos-agent/codex`, `exos-agent/claude-code`), attaches a model grant and mounts, and starts the first task. Those agents start with only the skills their folders hold. Each installed skill puts its name and description into the agent's context in every session, and most of a large collection has nothing to do with the task. The agent that orchestrates the work knows the task. It needs to find the few skills that fit and have them installed before the delegated agent starts.

The owner decided on 2026-12-13 that ExOS owns this. ExOS creates and provisions the instance, builds the agent images and so knows each program's skill folder and user, applies policy and keeps the journal. Its catalogue is already where every gateway's `search` comes from. Owning skills in ExOS also serves every gateway in the same way: Macus on a Mac, Opsmaru for cloud hosts, and `exos-agent-gateway` for agents inside instances. This supersedes the Macus-owned library first proposed in upmaru/macus#93.

## What Changes

- **Skill sources by reference.** The owner registers sources, and agents never do. A `git` source is a public HTTPS repository, a ref and an optional path, pinned to a full commit SHA when it is added or refreshed. A `share` source is a folder inside a host share that the gateway set up, such as a Macus share of a Mac folder. Owner-only `skills.sources.add`, `skills.sources.refresh` and `skills.sources.remove` manage them, and `skills.sources.list` reads them.
- **A new provider, `exos-skills`.** It fetches a source in a sandbox with no credentials, validates each skill folder in the [Agent Skills](https://agentskills.io) format, and stores each skill by content digest. Installs never fetch: they use stored content, so an install is reproducible and works offline.
- **Skills in the catalogue.** For each source, core generates one Dex document with one operation per skill, `skill.<source>.<name>`, described by the skill's own name and description. `search` through any gateway finds skills by relevance and returns names, descriptions, digests and sizes, never the files. Only principals allowed to install a skill can see it.
- **Install with provisioning.** `agents.provision` accepts a `skills` list. The plan resolves each one to a digest, binds the digests into the plan the owner approves, and installs them after the instance is ready and before the first task starts.
- **Install into an existing agent.** Executing `skill.<source>.<name>` installs that skill into a provisioned agent's folder, or into a plain container's folder when the caller names the program, home and user.
- **Whole or nothing, through the confined launcher.** `exos-incus` writes each skill through the same confined launcher as governed file writes (`add-governed-instance-access`), so the owner's file rules apply. It verifies every file against the stored digest, writes into a staging folder, and renames it into place without replacing anything. The same digest already present is `unchanged`; anything else at that path is a `conflict`. A lost reply is `outcome_unknown` and is never retried. Virtual machines are refused, as for other governed file operations.
- **`skills.installed`** lists the skills ExOS installed in an agent folder, with their digests and whether each still matches its source.
- **Journal.** Each install records the instance UUID, program, folder, source, commit or snapshot, skill name, digest and outcome. A workspace's skills can then be reproduced, as the roadmap's workspace manifests require.

## Capabilities

### New Capabilities

- `agent-skills`: skill sources, the `exos-skills` provider, the skill store, catalogue entries and their visibility, installation with `agents.provision` and on its own, delivery through `exos-incus`, `skills.installed`, policy, limits and journaling.

### Modified Capabilities

None in main specs. This change extends `agents.provision` from `add-agent-gateway` and uses the confined launcher and file rules from `add-governed-instance-access`. Its requirements live in their own capability so those changes can be archived first.

## Impact

- **Prerequisites:** upmaru/exos#11 (provider projects, `exos-provider/1`), #12 (gateway assertions), #5 (governed Incus providers and policy), #9 (execution journal), #13 (`agents.provision` and agent images) and #7 (confined launcher and file rules).
- **New provider:** `providers/exos-skills/` with its Nix module, systemd sandbox and pinned `git`.
- **Core:** the `skills` context (Ecto tables for sources and skills), the generated catalogue documents, the `skills.*` and `skill.*` operations, the `skills` input to `agents.provision`, and policy grants for installing.
- **exos-incus:** a staged write and no-replace rename of a verified skill bundle through the confined launcher, and a marker read for `skills.installed`.
- **Agent images:** each image manifest records the program's home, user and skill folder.
- **Macus:** upmaru/macus#93 shrinks to a client. `macus skills` commands run the owner-only source operations, and Macus maps Mac folders to share paths. Macus keeps no skill library, index or skill files.
- **Opsmaru:** registers git sources the same way. Its hosts have no shares, so `share` sources are refused with `no_shares`.
- **Not in this change:** private repositories and credentials, Nix flake sources, uploading a bundle through a gateway, installing into a project folder inside a checkout, removing a skill from an instance, and instance agents installing skills without an owner grant.
