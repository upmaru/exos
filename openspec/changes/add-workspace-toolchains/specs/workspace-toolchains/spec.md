# workspace toolchains

## Purpose

Provides the tools a task needs to any Linux workspace from one pinned Nix closure, realised once on the host and attached read-only, without installing anything in the guest.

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

ExOS SHALL resolve a manifest against the nixpkgs revision pinned for the release, or the revision a profile pins, into one environment closure whose store path identifies it. `toolchains.resolve` SHALL return the revision, attributes, store path, download size, unpacked size and the derivations that would need building, without fetching or building. Equal manifests on the same revision SHALL resolve to the same store path. Evaluation SHALL have time and memory limits and SHALL fail with `evaluation_failed` when they are exceeded.

#### Scenario: Plan before attaching

- **WHEN** a caller runs `toolchains.resolve` for a manifest whose closure is not in the store
- **THEN** the result lists the store path and download size and the store is unchanged

### Requirement: Bounded realisation

ExOS SHALL realise closures by substitution from owner-configured caches whose public keys it trusts, with `cache.nixos.org` as the default. A substitute not signed by a trusted key SHALL be refused. Building a derivation from source SHALL require the `toolchains.build` grant and SHALL run sandboxed with CPU time, wall time and output size limits; without the grant, a plan needing a build SHALL be refused with `build_required` listing the derivations. A realisation that would exceed the agent store's size limit SHALL fail with `store_full` before downloading. Each closure SHALL be realised at most once and shared by every workspace that uses it.

#### Scenario: Build without grant

- **WHEN** a manifest needs a derivation that no configured cache has and the caller lacks `toolchains.build`
- **THEN** the plan is refused with `build_required` naming that derivation

#### Scenario: Second workspace

- **WHEN** a second workspace attaches a toolchain already realised
- **THEN** nothing is downloaded or built

### Requirement: Separate agent store

Toolchains SHALL live in an agent store separate from the host's system store and daemon, written only by the toolchain realiser service under its own user. ExOS core SHALL NOT run Nix. The agent store SHALL hold only software substituted from configured caches or built from public sources; profiles SHALL NOT reference local paths or fetchers that use credentials.

#### Scenario: Profile with a local path

- **WHEN** the owner puts a profile whose attributes reference a local path
- **THEN** the profile is refused and nothing is realised

### Requirement: Read-only attachment

`instance.toolchain.attach` SHALL attach the agent store to the instance read-only at `/nix/store`, by idmapped mount for unprivileged containers and virtiofs for VMs, and SHALL write `/etc/exos/toolchain.env`, `/etc/profile.d/exos-toolchain.sh` and the link `/nix/var/exos/toolchain` to the closure. For a guest whose own `/nix/store` is not empty, the attach plan SHALL use the copy method into the guest's store instead and SHALL say so. ExOS SHALL NOT expose a Nix daemon socket or a writable store to the guest. Governed commands and agent runners SHALL receive the toolchain environment directly. Attaching SHALL be an admitted, journaled plan that records the manifest, revision, closure path and method. Where the host cannot provide the mount, attach SHALL fail with `mount_unsupported` and change nothing.

#### Scenario: Stock Alpine container

- **WHEN** the reference toolchain is attached to a stock Alpine container
- **THEN** `node --version` and `mix --version` run in it through a governed command without anything installed by its package manager

#### Scenario: Guest writes to the store

- **WHEN** a process in the workspace tries to create a file under `/nix/store`
- **THEN** the write fails and the store is unchanged

#### Scenario: Replace a toolchain

- **WHEN** a different toolchain is attached to an instance that has one
- **THEN** the link and environment file point to the new closure, the old closure's root for that instance is released, and a failed replacement leaves the previous toolchain in place

### Requirement: Owner profiles

Only the owner SHALL put or delete profiles. A profile SHALL hold a name, an optional nixpkgs revision and either catalogue tools or nixpkgs attributes. A profile marked prebuild SHALL be realised when it is put, so that attaching it needs no download. Agents SHALL be able to name a profile in any toolchain request they are permitted to make.

#### Scenario: Agent writes a profile

- **WHEN** an agent calls `toolchains.profiles.put`
- **THEN** it is refused as not permitted and journaled

#### Scenario: Prebuilt profile

- **WHEN** a workspace attaches the prebuilt profile `elixir-dev` while the appliance has no network
- **THEN** the attach succeeds

### Requirement: Garbage collection

ExOS SHALL hold a GC root for each attached instance and each profile, release it when the instance or profile is deleted or the toolchain detached, and collect unrooted paths when the store passes its threshold or on owner request. Collection SHALL NOT remove a path any running instance uses.

#### Scenario: Collection while running

- **WHEN** collection runs while an instance uses a toolchain
- **THEN** that toolchain's closure remains

### Requirement: Toolchain on provisioning

`agents.provision` SHALL accept an optional `toolchain` input, bind it into the plan digest, and attach it before the agent's runner starts. A failed attach SHALL report the created instance and the failed step, and any initial task SHALL be reported as `not_run`.

#### Scenario: One approval

- **WHEN** an external agent provisions pi with a toolchain and an initial task and the owner approves
- **THEN** the instance, toolchain and task run under that single approval and the journal records the closure path
