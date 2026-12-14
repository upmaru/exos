# Proposal

## Why

An agent starting a task in an instance needs its tools: git, Node, Erlang and Elixir, Python, whatever the task requires. Today an instance has only what its image shipped. A NixOS guest depends on its own store, and a plain Debian, Ubuntu or Alpine container has nothing, and the only way to add tools would be a governed command running the distribution's package manager. That path differs by distribution and release, is slow, gives different results over time, and makes every workspace download the same packages again.

Nix runs on any Linux distribution. Its packages carry their whole dependency closure, including their own C library, so a closure built on the appliance works unchanged in a Debian, Ubuntu or Alpine container, or in a minimal root filesystem with no package manager at all. The owner decided on 2026-12-13 to use Nix everywhere: one route for every guest OS, with no package manager or Nix installation inside the guest.

## What Changes

- **A toolchain manifest.** Callers describe what a workspace needs as a list of tools and versions, such as `git`, `nodejs` 22 and `elixir` 1.18, chosen from an ExOS tool catalogue, or by the name of an owner-defined profile. Agents never send Nix expressions or arbitrary package attributes.
- **Resolution to one pinned closure.** ExOS maps the manifest to attributes of the nixpkgs revision pinned for the ExOS release (or for the profile), and realises one `buildEnv` closure. It substitutes signed binaries from configured caches by default and always may assemble the environment locally from them, using a builder seeded from the appliance release so an empty store needs no build grant. Compiling any other package needs its own grant and has time and size limits. Space is reserved before realising.
- **An agent store on the appliance.** Closures live in a Nix store under its own state directory, `/var/lib/exos-toolchains`, kept apart from the appliance's system store, its daemon and ExOS's private `/var/lib/exos`. Each closure is realised once and shared by every workspace that uses it. GC roots are held per workspace and per profile.
- **A per-workspace view, mounted read-only.** For each workspace ExOS builds a view holding only its closure, hard-linked from the store, so a workspace can run only the tools it was given. It attaches the view as a read-only disk device at `/nix/store`, over virtiofs for VMs, and puts the closure's `bin` on `PATH` through a profile link and an environment file, and in the environment of governed commands and agent runners. The guest gets no `nix-daemon` socket and cannot add to the store. Instances that already have their own non-empty `/nix/store`, such as NixOS guests, are refused.
- **Agents through the same view.** `pi`, `codex` and `claude-code` become catalogue entries. `agents.provision` puts the agent and its tools into one view on a minimal base image with no store, following the order in `add-agent-gateway` (upmaru/exos#13). Pin each unmodified executable and its user, home and skill root in the resolution used by upmaru/exos#23. Claude Code uses the same Nix route with a digest-checked upstream binary and no guest installer.
- **Named profiles as the reusable build.** The owner defines profiles such as `elixir-dev`. ExOS realises them ahead of use, so a workspace that names one starts in seconds. The cached artifact is the closure, not a published image.
- **Operations.** `toolchains.catalog` and `toolchains.resolve` (read-only plan: closure path, download and store size, builds needed), `toolchains.profiles.put`, `delete` and `list` (owner-only), `instance.toolchain.attach` and `instance.toolchain.detach`, and a `toolchain` input on `agents.provision`. The approved plan binds the full resolution (profile digest, revision, architecture, closure path, method and required grants), so a changed profile needs fresh approval. Replacing or detaching a toolchain needs a stopped instance; on a running one it is refused with `instance_running`. Roots are released on deletion, detach and replacement, and failed attaches, abandoned reservations and orphaned views are cleaned up.

## Capabilities

### New Capabilities

- `workspace-toolchains`: the tool catalogue and manifest, resolution and pinning, realisation limits, the agent store, read-only attachment into containers and VMs, profiles, garbage collection and the operations.

### Modified Capabilities

None in main specs. The `toolchain` input and agent delivery on `agents.provision` share one approval with `add-agent-gateway` (upmaru/exos#13) and optional `add-agent-skills` (upmaru/exos#23).

## Impact

- **Prerequisites:** governed Incus providers and policy (`add-governed-incus-providers`), the execution journal (`add-execution-journal`). The catalogue, common base and attachment primitives precede `add-agent-gateway`. Combined provisioning tests use it.
- **Providers:** `exos-incus` gains the read-only store disk device and the environment file write. A new toolchain realiser runs Nix against the agent store as its own service user, outside ExOS core.
- **Nix:** `services.exos.toolchains` (store location, caches and their keys, size limits), the pinned nixpkgs input, the assembly builder seed set in the appliance closure, and the minimal agent base rootfs.
- **Policy:** a `toolchains.attach` grant for standalone changes and explicit toolchain inputs, a separate `toolchains.build` grant for source builds, and owner-only profile and cache configuration. Appliance egress to the configured caches.
- **Macus:** relays the operations through MCP. Opsmaru does the same for its hosts.
- **Not in this change:** non-Nix fallbacks such as mise or distribution packages, publishing baked Incus images, writable per-workspace stores, NixOS guests, live toolchain replacement, macOS targets and secrets of any kind.
