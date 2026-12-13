# Design

## Context

- **Where tools come from today.** An instance has what its image shipped. `add-agent-gateway` builds `exos-agent/pi`, `exos-agent/codex` and `exos-agent/claude-code` with Nix. A stock Debian, Ubuntu or Alpine image has none of a task's tools.
- **Nix on other distributions.** Nix store paths contain their full runtime closure, including glibc, so they run unchanged on any Linux kernel and userland, including Alpine's musl. A store path is only valid at the store directory it was built for, `/nix/store`.
- **The appliance.** ExOS runs on NixOS inside the appliance and already has a system store and daemon. Instances are Incus containers and VMs on the same host, and Incus can attach host directories read-only, with idmapped mounts for unprivileged containers and virtiofs for VMs.
- **Governance.** Every mutation is an admitted, journaled plan. Governed commands (`add-governed-instance-access`) refuse VMs.

## Goals and non-goals

**Goals:** one way to provide tools to every Linux workspace, reproducible from the journal; fast starts by building once and sharing; nothing installed or written into the guest beyond a mount and an environment file; agents limited to a catalogue and owner profiles.

**Non-goals:** distribution package managers, mise or other non-Nix fallbacks, published images, letting workspaces install into the store, macOS targets.

## Decisions

### 1. One route: closures from the appliance

- **Chosen:** ExOS realises the closure on the appliance and mounts it. The guest needs no Nix, no package manager and no network.
- **Rejected: run apt or apk through governed exec.** Package names and versions differ per distribution and release, results drift over time, every workspace downloads again, and it needs governed exec, which refuses VMs.
- **Rejected: install Nix inside each guest.** It works on any distribution, but each workspace downloads its own closures, sandboxed builds need nested user namespaces, and the guest would hold a writable store.
- **Rejected: bake an Incus image per toolchain.** Images are large, snapshot whatever the provisioning left behind, and need rebuilding on every base-image update. A mounted closure is independent of the base image, so one realised closure serves every OS. Baked images stay a possible later optimisation for non-Nix setup.

### 2. Catalogue and manifest

- A manifest is `{tools: [{name, version}], profile?}`. Names come from the ExOS tool catalogue, which maps each name and supported version line (for example `nodejs` 20, 22 and 24; `elixir` 1.17 and 1.18 with a matching Erlang) to attributes of the pinned nixpkgs. A version is a version line the catalogue lists, never a free-form string.
- The catalogue is versioned with the ExOS release and returned by `toolchains.catalog`.
- Owner profiles may name any attribute of the pinned nixpkgs, and may pin another nixpkgs revision. Agents may use profiles but not write them.
- Agents never submit Nix expressions, flake references or attribute paths. This keeps the input structured and the plan reviewable.

### 3. Resolution and pinning

- `toolchains.resolve` returns the plan without side effects: the nixpkgs revision, the attribute list, the closure's store path computed by evaluation, its download and unpacked sizes, and whether any derivation would need building.
- The realised environment is one `buildEnv` of the resolved attributes. Its store path is the toolchain's identity; equal manifests on the same revision give the same path.
- Evaluation runs in the realiser (decision 5) with a time and memory limit, against the pinned revision only, with no network beyond the configured caches.

### 4. Realisation limits

- Substitution from the configured caches is the default. Caches are owner configuration: a URL and its trusted public key. `cache.nixos.org` and its key are the default.
- Building from source needs the `toolchains.build` grant, runs with Nix's sandbox in the realiser, and has a CPU time, wall time and output size limit. Without the grant, a plan that needs a build is refused with `build_required` and lists the derivations.
- The agent store has a total size limit. A realisation that would exceed it fails with `store_full` before downloading.

### 5. The agent store and the realiser

- The agent store is a separate Nix store at `/var/lib/exos/toolchains`, used as a local chroot store whose logical store directory is `/nix/store`. It is not the appliance's system store, so workspaces never see system paths, and nothing realised for agents can affect the host generation.
- A realiser service, `exos-toolchains`, owns the store as its own user and is the only writer. ExOS core calls it over a private Unix socket. Core never runs Nix.
- Paths in the store are public software from configured caches or built from public sources, so workspaces sharing the store read-only see only that. Nothing secret may be realised into it; profiles cannot reference local paths or fetchers with credentials.

### 6. Attaching to a workspace

- **Mount.** `exos-incus` adds a disk device `exos-toolchains` with the agent store's physical `nix/store` as source, path `/nix/store`, `readonly=true`. Unprivileged containers use an idmapped mount, VMs use virtiofs. A guest that already has `/nix/store` (an ExOS agent image) gets the mount at `/nix/store` only if its own store is empty; otherwise the toolchain is copied into the guest store with `nix copy` by the realiser through the agent image's own daemon, and the attach plan says which method applies.
- **Environment.** ExOS writes `/etc/exos/toolchain.env` (`PATH` and the toolchain path) and `/etc/profile.d/exos-toolchain.sh` sourcing it, and a profile link `/nix/var/exos/toolchain` to the closure. Governed commands and agent runners get the same variables directly in their environment, so they do not depend on shell startup files.
- **No daemon.** The guest gets no `nix-daemon` socket and no writable store. Tools that install globally (`npm -g`, `mix archive.install`) write to the user's home, which stays writable.
- **Replace and detach.** Attaching a new toolchain swaps the profile link and environment file in one plan and moves the GC root. Detaching removes the device, the files and the root. Running processes keep the paths they already opened.

### 7. Profiles and garbage collection

- A profile is `{name, nixpkgs?, attributes | tools, prebuild: true}`. `toolchains.profiles.put` resolves and, when `prebuild` is set, realises it immediately, so a later workspace that names it attaches without downloading.
- GC roots are held per attached instance and per profile. Deleting an instance or a profile releases its root. The realiser collects unrooted paths when the store passes a threshold or on owner request, never paths a running instance uses.

### 8. Operations and policy

| Operation | Scope | Notes |
| --- | --- | --- |
| `toolchains.catalog` | read | tools and version lines of this release |
| `toolchains.resolve` | read | plan only |
| `toolchains.profiles.list` | read | |
| `toolchains.profiles.put`, `delete` | owner | realises when prebuild is set |
| `instance.toolchain.attach`, `detach` | `toolchains.attach` | approval per policy |
| `agents.provision` `toolchain` input | as provisioning | one plan with the rest |
| `toolchains.collect` | owner | garbage collection |

Every attach records the manifest, nixpkgs revision, closure path and method in the journal, so the workspace can be rebuilt exactly.

## Risks and trade-offs

- **Shared store visibility.** A workspace can list every closure in the agent store. Acceptable because the store holds only public software; decision 5 forbids anything else.
- **FHS assumptions.** A few programs expect `/usr/bin/env`-style paths or system libraries at fixed places. Development toolchains rarely do; the catalogue only lists tools qualified on the reference images.
- **Idmapped mounts** need a supported kernel and filesystem on the appliance. Spike 1.1 qualifies them; without them, unprivileged containers cannot get the read-only mount and attach is refused with `mount_unsupported`.
- **Store growth.** Many profiles and versions grow the store. The size limit and collection keep it bounded.
- **ExOS agent images with their own store** need the copy method, which is slower than mounting. Building those images with an empty store is a follow-up worth considering.

## Migration

New capability; nothing existing changes. Workspaces created before it simply have no toolchain until one is attached.
