# Design

## Context

- **Where tools come from today.** An instance has what its image shipped. `add-agent-gateway` builds `exos-agent/pi`, `exos-agent/codex` and `exos-agent/claude-code` with Nix. A stock Debian, Ubuntu or Alpine image has none of a task's tools.
- **Nix on other distributions.** Nix store paths contain their full runtime closure, including glibc, so they run unchanged on any Linux kernel and userland, including Alpine's musl. A store path is only valid at the store directory it was built for, `/nix/store`.
- **The appliance.** ExOS runs on NixOS inside the appliance and already has a system store and daemon. Its NixOS module makes `/var/lib/exos` private to the `exos` user (mode `0700`), and production startup refuses group or world access to the database directory. Instances are Incus containers and VMs on the same host, and Incus can attach host directories read-only, with idmapped mounts for unprivileged containers and virtiofs for VMs.
- **Environments are local builds.** nixpkgs' `buildEnv` sets `preferLocalBuild = true` and `allowSubstitutes = false`, so a new combination of packages is always assembled locally, even when every package is available as a signed substitute.
- **Governance.** Every mutation is an admitted, journaled plan whose canonical form is approved (`add-governed-incus-providers`). Governed commands (`add-governed-instance-access`) refuse VMs.

## Goals and non-goals

**Goals:** one way to provide tools to every Linux workspace, reproducible from the journal; fast starts by building once and sharing; nothing installed or written into the guest beyond a mount and an environment file; a workspace can run only the tools its approved toolchain contains; agents limited to a catalogue and owner profiles.

**Non-goals:** distribution package managers, mise or other non-Nix fallbacks, published images, letting workspaces install into the store, guests that bring their own Nix store, macOS targets.

## Decisions

### 1. One route: closures from the appliance

- **Chosen:** ExOS realises the closure on the appliance and mounts a view of it. The guest needs no Nix, no package manager and no network.
- **Rejected: run apt or apk through governed exec.** Package names and versions differ per distribution and release, results drift over time, every workspace downloads again, and it needs governed exec, which refuses VMs.
- **Rejected: install Nix inside each guest.** It works on any distribution, but each workspace downloads its own closures, sandboxed builds need nested user namespaces, and the guest would hold a writable store.
- **Rejected: bake an Incus image per toolchain.** Images are large, snapshot whatever provisioning left behind, and need rebuilding on every base-image update. A mounted closure is independent of the base image. Baked images stay a possible later optimisation for non-Nix setup.

### 2. Catalogue and manifest

- A manifest is `{tools: [{name, version}]}` or `{profile: name}`. Names come from the ExOS tool catalogue, which maps each name and supported version line (for example `nodejs` 20, 22 and 24; `elixir` 1.17 and 1.18 with a matching Erlang) to attributes of the pinned nixpkgs. A version is a line the catalogue lists, never a free-form string.
- The catalogue is versioned with the ExOS release and returned by `toolchains.catalog`.
- Owner profiles may name any attribute of the pinned nixpkgs, and may pin another nixpkgs revision. Agents may use profiles but not write them.
- Agents never submit Nix expressions, flake references or attribute paths.
- **What the catalogue controls.** It controls what may be installed into a workspace. Because each workspace sees only its own closure (decision 6), that is also exactly what the workspace can execute from the store.

### 3. Resolution, sizes and pinning

- `toolchains.resolve` returns a resolution without side effects: the profile digest if a profile was named, the nixpkgs revision, the target architecture, the attribute list, the environment's store path computed by evaluation, the derivations to build, the grants the plan needs, and sizes.
- **Sizes** are reported per path as `known` (from the store or from cache metadata, as `nix path-info` reports for a binary cache), `estimated` (the environment assembly, from its inputs) or `unknown` (a source build). Querying configured caches for metadata is allowed during resolution; nothing is downloaded.
- Equal manifests on the same revision and architecture give the same store path.
- Evaluation runs in the realiser (decision 5) with a time and memory limit, against the pinned revision only, with no network beyond the configured caches.

### 4. Realisation: substitutes, assembly and builds

- **Substitution** from owner-configured caches is the default. A cache is a URL and its trusted public key; `cache.nixos.org` and its key are the default. A path not signed by a trusted key is refused.
- **Assembly** of the environment is always permitted without `toolchains.build`. It is limited to the fixed ExOS `buildEnv` builder, runs only once every input is already realised, has no network, and has a wall-time limit. It is the only local build allowed without the grant.
- **Builds** of any other derivation need `toolchains.build`, run with Nix's sandbox in the realiser, and have CPU time, wall time and output size limits. Without the grant, a resolution that needs one is refused with `build_required` listing the derivations.
- **Space.** Before realising, the realiser reserves the sum of known and estimated sizes against the store limit and refuses with `store_full` if the reservation does not fit. Reservations are held per realisation, so concurrent requests near the limit cannot both pass. Unknown sizes are enforced during the build by the output size limit, and the store limit is checked again as paths are added; a realisation that crosses it stops, reports `store_full` and leaves only complete, rooted paths.

### 5. The agent store and the realiser

- The agent store lives in its own state directory, `/var/lib/exos-toolchains`, owned by the realiser's user. It is a local chroot store whose logical store directory is `/nix/store`. It is not the appliance's system store and not under `/var/lib/exos`, which stays private to `exos`.
- A realiser service, `exos-toolchains`, is the only writer. ExOS core calls it over a private Unix socket. Core never runs Nix.
- The store holds only software substituted from configured caches or built from public sources. Profiles cannot reference local paths or fetchers with credentials.

### 6. Per-workspace views

- For each attachment the realiser builds a read-only view, `/var/lib/exos-toolchains/views/<instance-uuid>/nix/store`, containing only the attached closure: one directory per store path, with files hard-linked from the agent store on the same filesystem. Hard links cost only metadata, as in Nix's own store optimisation.
- The workspace mounts its view, not the store, so it can neither list nor execute any path outside its approved closure.
- A view is immutable once built. Replacing a toolchain builds a new view.

### 7. Attaching to a workspace

- **Mount.** `exos-incus` adds a disk device `exos-toolchains` with the instance's view as source, path `/nix/store`, `readonly=true`; idmapped for unprivileged containers, virtiofs for VMs. Where the host cannot provide it, attach fails with `mount_unsupported` and changes nothing.
- **Existing stores.** An instance whose `/nix/store` exists and is not empty is refused with `store_present`. ExOS agent images are built with an empty `/nix/store` for this reason. Copying into a guest's own store is not part of this change.
- **Environment.** ExOS writes `/etc/exos/toolchain.env` (`PATH` and the toolchain path), `/etc/profile.d/exos-toolchain.sh` sourcing it, and the link `/nix/var/exos/toolchain` to the closure. Governed commands and agent runners get the same variables directly in their environment.
- **No daemon.** The guest gets no `nix-daemon` socket and no writable store. Global installs (`npm -g`, `mix archive.install`) go to the user's home.

### 8. Replacement, detachment and collection

- Replacing a toolchain on a running instance mounts the new view at `/nix/store` and switches the link and environment file in one plan. The old view stays reachable to processes that already hold it open, and its GC root is **retained until the instance next stops**. Only then is it released. Detaching on a running instance does the same: the device and files are removed, the root stays until the next stop.
- GC roots are held per attachment (including retained ones) and per profile. Collection removes only unrooted paths and views, when the store passes its threshold or on owner request, so a running task can still load a late dependency after replacement.

### 9. Approval binds the resolution

- For `instance.toolchain.attach` and for the `toolchain` input of `agents.provision`, the canonical plan contains the resolution, not just the input: profile name and digest, nixpkgs revision, architecture, closure path, attach method (`view_mount`), derivations to build and the grants they require.
- At dispatch ExOS resolves again. If anything in the bound resolution differs, for example because the owner changed the profile, the dispatch is refused with `resolution_changed` and needs fresh approval. Nothing runs from a plan that differs from the approved one.

### 10. Operations and policy

| Operation | Required | Notes |
| --- | --- | --- |
| `toolchains.catalog` | read | tools and version lines of this release |
| `toolchains.resolve` | read | resolution only |
| `toolchains.profiles.list` | read | |
| `toolchains.profiles.put`, `delete` | owner | realises when prebuild is set |
| `instance.toolchain.attach`, `detach` | `toolchains.attach`, and `toolchains.build` when the resolution needs it | approval per policy |
| `agents.provision` with `toolchain` | provisioning grants plus the same toolchain grants | checked for the requesting principal before any instance is created; one approval covers the plan |
| `toolchains.collect` | owner | garbage collection |

Every attach records the bound resolution in the journal, so the workspace can be rebuilt exactly.

## Risks and trade-offs

- **FHS assumptions.** A few programs expect fixed system paths. The catalogue lists only tools qualified on the reference images.
- **Idmapped mounts and hard links** need a supported kernel and filesystem, and the views must share a filesystem with the store. Spike 1.1 qualifies both; without them, attach is refused.
- **View build time** grows with closure file count. Spike 1.2 measures it; views for prebuilt profiles can be built once and copied by hard link per instance.
- **Retained roots** keep old closures until an instance stops, so long-running instances that switch toolchains often hold more space. The store limit bounds it.
- **Agent images must ship an empty store.** An image built otherwise is refused until rebuilt.

## Migration

New capability; nothing existing changes. Workspaces created before it have no toolchain until one is attached.
