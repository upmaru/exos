# workspace toolchains

## Purpose

Provides the tools a task needs, including the agent itself, to any Linux workspace from one pinned Nix closure, realised once on the host and exposed read-only through a per-workspace view, without installing anything in the guest.

## ADDED Requirements

### Requirement: Toolchain manifest

A toolchain request SHALL be either a list of tools, each a name and a version line from the ExOS tool catalogue, or the name of an owner profile. ExOS SHALL refuse a tool or version line the catalogue does not list with `unknown_tool`, and SHALL refuse any Nix expression, flake reference or attribute path from a non-owner principal. `toolchains.catalog` SHALL return the catalogue for the running release.

#### Scenario: Catalogue request

- **WHEN** an agent requests `git`, `nodejs` 22 and `elixir` 1.18
- **THEN** ExOS accepts the manifest and resolves it against the pinned nixpkgs

#### Scenario: Attribute path from an agent

- **WHEN** an agent requests the attribute `pkgs.someOverlay.tool`
- **THEN** the request is refused before evaluation and nothing is fetched

### Requirement: Pinned resolution

ExOS SHALL resolve a manifest against the nixpkgs revision pinned for the release, or the revision a profile pins, into one environment closure. `toolchains.resolve` SHALL return, without downloading or building, the profile name and digest when a profile was named, the nixpkgs revision, the target architecture, the attributes, the environment's store path, the derivations to build, the grants the plan requires, and sizes. Each size SHALL be marked `known` (from the store or cache metadata), `estimated` (environment assembly) or `unknown` (a source build). Querying configured caches for metadata SHALL be permitted during resolution. Equal manifests with the same resolved agent, revision and architecture SHALL resolve to the same store path. Evaluation SHALL have time and memory limits and SHALL fail with `evaluation_failed` when they are exceeded.

#### Scenario: Plan before attaching

- **WHEN** a caller runs `toolchains.resolve` for a manifest whose packages are cached upstream but not in the store
- **THEN** the result lists the store path, known package sizes from cache metadata and an estimated assembly size, and the store is unchanged

#### Scenario: Source build size

- **WHEN** a resolution needs a derivation no configured cache has
- **THEN** its size is reported as `unknown` and the derivation is listed

### Requirement: Bounded realisation

ExOS SHALL realise packages by substitution from owner-configured caches whose public keys it trusts, with `cache.nixos.org` as the default, and SHALL refuse a substitute not signed by a trusted key. Assembling the environment with the fixed ExOS `buildEnv` builder from already-realised inputs SHALL be permitted without `toolchains.build`, with no network and a wall-time limit. Building any other derivation SHALL require `toolchains.build` and SHALL run sandboxed with CPU time, wall time and output size limits; without the grant, a resolution needing one SHALL be refused with `build_required` listing the derivations. Before realising, ExOS SHALL reserve the known and estimated sizes against the store limit and refuse with `store_full` if they do not fit, and concurrent reservations SHALL NOT together exceed the limit. A realisation that crosses the limit while building SHALL stop with `store_full`. Each closure SHALL be realised at most once and shared.

The appliance release SHALL carry the assembly builder and all its dependencies for the pinned nixpkgs and architecture, and the realiser SHALL seed them into the agent store at startup, verifying their hashes, so that an empty agent store can assemble without `toolchains.build`. For a profile pinning another revision with no seed set, assembly SHALL count as a build.

#### Scenario: Cold store, everything cached upstream

- **WHEN** the agent store starts empty on the real pinned nixpkgs, every requested package is a signed substitute and the caller lacks `toolchains.build`
- **THEN** the seeded builder assembles the environment, nothing else is built locally, and the first attach succeeds

#### Scenario: One package needs compiling

- **WHEN** one package has no substitute and the caller lacks `toolchains.build`
- **THEN** the plan is refused with `build_required` naming that derivation and nothing is downloaded

#### Scenario: Concurrent requests near the limit

- **WHEN** two realisations whose reservations each fit but together exceed the store limit start at once
- **THEN** one proceeds and the other is refused with `store_full`

### Requirement: Separate agent store

Toolchains SHALL live in an agent store in its own state directory, `/var/lib/exos-toolchains`, separate from the host's system store and daemon and from `/var/lib/exos`, written only by the toolchain realiser service under its own user. `/var/lib/exos` SHALL remain private to ExOS. ExOS core SHALL NOT run Nix. The agent store SHALL hold only software substituted from configured caches or built from public sources; profiles SHALL NOT reference local paths or fetchers that use credentials.

#### Scenario: Directories stay private

- **WHEN** the realiser writes to its store
- **THEN** it succeeds while `/var/lib/exos` and the ExOS database directory keep no group or world access

#### Scenario: Profile with a local path

- **WHEN** the owner puts a profile whose attributes reference a local path
- **THEN** the profile is refused and nothing is realised

### Requirement: Per-workspace view

For each attachment ExOS SHALL build a read-only view containing only the attached closure, with files hard-linked from the agent store, and SHALL mount that view, not the store. A workspace SHALL NOT be able to list or execute any store path outside its attached closure.

#### Scenario: Another workspace's tool

- **WHEN** workspace A has a toolchain with `python` and workspace B's toolchain has none, and B executes A's `python` by its absolute store path
- **THEN** the path does not exist in B and execution fails

### Requirement: Read-only attachment

`instance.toolchain.attach` SHALL attach the instance's view read-only at `/nix/store`, by idmapped mount for unprivileged containers and virtiofs for VMs, and SHALL write `/etc/exos/toolchain.env`, `/etc/profile.d/exos-toolchain.sh` and the link `/nix/var/exos/toolchain` to the closure. An instance that has no ExOS-managed attachment and whose own `/nix/store` exists and is not empty SHALL be refused with `store_present` and left unchanged. ExOS SHALL NOT expose a Nix daemon socket or a writable store to the guest. Governed commands and agent runners SHALL receive the toolchain environment directly. Where the host cannot provide the mount, attach SHALL fail with `mount_unsupported` and change nothing.

#### Scenario: Stock Alpine container

- **WHEN** the reference toolchain is attached to a stock Alpine container
- **THEN** `node --version` and `mix --version` run in it through a governed command without anything installed by its package manager

#### Scenario: Guest with its own store

- **WHEN** attach targets an instance whose `/nix/store` holds paths
- **THEN** it is refused with `store_present` and no device or file is added

#### Scenario: Guest writes to the store

- **WHEN** a process in the workspace tries to create a file under `/nix/store`
- **THEN** the write fails and the store is unchanged

### Requirement: Approval binds the resolution

For attach, replace, detach and every `agents.provision`, the approval preview, plan digest and journal SHALL bind the target and applicable current and proposed resolutions including profile name and digest when present, nixpkgs revision, architecture, resolved attributes, closure path, attach method (`view_mount`), required builds and grants. Agent plans SHALL include `toolchain.agent` even when the caller omits `toolchain`. At dispatch ExOS SHALL resolve again and SHALL refuse with `resolution_changed`, running nothing, when the result differs from the approved one. The journal SHALL record the approved resolution.

#### Scenario: Profile changed after approval

- **WHEN** the owner approves an attach naming `elixir-dev` and then updates `elixir-dev` before dispatch
- **THEN** dispatch is refused with `resolution_changed` and the instance is unchanged until a fresh plan is approved

### Requirement: Replace and detach only when stopped

Replacing or detaching a toolchain SHALL require a stopped instance. On a running instance ExOS SHALL refuse with `instance_running` and change no device, file or root. On a stopped instance, replacement SHALL swap the device source, link, environment file and the instance's root in one plan, taking effect at the next start, and a failed replacement SHALL leave the previous attachment in place.

#### Scenario: Live replacement refused

- **WHEN** a process started under toolchain A is running and a replacement with B is requested
- **THEN** it is refused with `instance_running`, and the process can still load a library unique to A afterwards

#### Scenario: Replace after stopping

- **WHEN** the instance is stopped, A is replaced with B and the instance is started
- **THEN** B's tools are on `PATH` and A's paths are absent from `/nix/store`

### Requirement: Owner profiles

Only the owner SHALL list, put or delete profiles. A profile SHALL hold a name, an optional nixpkgs revision and either catalogue tools or nixpkgs attributes, and SHALL have a content digest. A profile marked prebuild SHALL be realised when it is put, so that attaching it needs no download. Agents SHALL be able to name a profile in any toolchain request they are permitted to make.

#### Scenario: Agent writes a profile

- **WHEN** an agent calls `toolchains.profiles.put`
- **THEN** it is refused as not permitted and journaled

#### Scenario: Prebuilt profile

- **WHEN** a workspace attaches the prebuilt profile `elixir-dev` while the appliance has no network
- **THEN** the attach succeeds

### Requirement: Roots and cleanup

ExOS SHALL hold a GC root for each attachment, each profile and the seed set. It SHALL release an attachment's root and delete its view when the instance is deleted or the toolchain detached or replaced, and a profile's root when the profile is deleted or replaced by a new definition. A failed attach SHALL remove any view, device, file and root it created. Reservations SHALL be released when their realisation ends, fails or is abandoned. At startup the realiser SHALL release reservations with no running realisation and remove orphan views and release only unowned roots, preserving live attachments, profiles and the seed set, journaling what it removed. Collection SHALL remove only unrooted paths and views, when the store passes its threshold or on owner request.

#### Scenario: Shared closure

- **WHEN** two instances use the same closure and one is deleted
- **THEN** the other's view and closure remain, and after the second is deleted with no remaining roots, collection removes the closure and both views

#### Scenario: Restart after a crash

- **WHEN** the realiser restarts after failing mid-attach
- **THEN** the half-built view, its root and its reservation are removed and the instance has no partial attachment

### Requirement: Agents delivered through the view

For `pi`, `codex` and `claude-code`, the catalogue SHALL pin catalogue version, program and exact version, executable path and SHA-256, user, home and skill root. ExOS SHALL include these in `toolchain.agent`, bind them to the UUID and verify the unmodified executable in the attached closure. The skill root SHALL be below home. ExOS SHALL reject tool collisions and SHALL NOT substitute an in-guest installer. Claude Code SHALL require upstream byte equality, a qualified loader and preservation of built-in authentication methods.

#### Scenario: Patched Claude Code

- **WHEN** the available package would rewrite the executable or the guest lacks the required loader
- **THEN** the combination is unavailable before creation, with no fallback to a mutable version.

### Requirement: Agent lifecycle

ExOS SHALL attach one read-only view with the agent and requested tools to a compatible base with a gated runner hook. The runner SHALL use the verified executable through the toolchain link. A stopped tools change SHALL preserve the pinned agent and update the recorded resolution with the view. Detaching tools SHALL restore the agent-only view. A request that cannot preserve the agent SHALL fail without changing the attachment.

#### Scenario: Agent before and after tools

- **WHEN** pi is provisioned on the minimal base image without tools, then stopped, replaced with pi plus the reference toolchain, and started again
- **THEN** pi runs in both states and `node --version` succeeds only in the second

### Requirement: Toolchain on provisioning

`agents.provision` SHALL accept optional `toolchain` and require `toolchains.attach` for explicit inputs. Omission SHALL select only the fixed agent view under the provisioning grant. Any build beyond seeded assembly SHALL require `toolchains.build`. ExOS SHALL check the requesting principal’s grants before creation and bind all steps, including any #23 skill pins, to one approval. ExOS SHALL follow #13’s provisioning order. Create or adopt a stopped container, attach the resolved view, start the container with the runner held, attach any subscription slot and isolate its skill root, install the approved skills, enable access and attach the model grant, check sign-in, attach any approved worktree, then start the runner and wait for readiness before dispatching the initial task. Failure before task dispatch SHALL report completed effects, the failed step and any initial task as `not_run`, without replay.

#### Scenario: Implicit agent view

- **WHEN** a caller with provisioning authority and no toolchain grants requests pi alone and no build beyond seeded assembly is required
- **THEN** the approved plan attaches the pinned pi view before boot without granting standalone attach authority.

#### Scenario: Missing grant

- **WHEN** an agent without `toolchains.attach` provisions pi with a toolchain
- **THEN** the plan is refused before any instance is created

#### Scenario: One approval

- **WHEN** an external agent with the grants provisions pi with a toolchain and an initial task and the owner approves
- **THEN** the instance, toolchain and task run under that single approval and the journal records the resolution
