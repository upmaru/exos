# Tasks

Prerequisites: `add-governed-incus-providers` and `add-execution-journal` qualified. Build the catalogue, base and attachment primitives before integrating with `add-agent-gateway` in section 6.

## 1. Spikes (no product code)

- [ ] 1.1 In the appliance, attach a chroot store's `nix/store` read-only at `/nix/store` to an unprivileged Debian, Ubuntu and Alpine container with an idmapped mount, and to a VM over virtiofs. Run `git`, `node`, `erl` and `mix` from the closure in each. Record kernel and filesystem requirements. Verification: a recorded transcript per guest.
- [ ] 1.2 Measure realising the reference profile (`git`, `nodejs` 22, `elixir` 1.18) from `cache.nixos.org`: download size, store size, wall time, and attach time once cached. Verification: numbers recorded in design decision 1.
- [ ] 1.3 Confirm a guest with the read-only mount and no daemon socket cannot add to or modify the store, and that `npm -g` and `mix archive.install` work into the home directory. Verification: refusal transcript.
- [ ] 1.4 Build a hard-linked view of the reference closure in `/var/lib/exos-toolchains/views`, mount it in a container, and confirm paths outside it are absent. Measure view build time by file count. Verification: transcript and timings.
- [ ] 1.5 From an empty agent store on the real pinned nixpkgs, list every derivation a first assembly builds locally (expect the `buildEnv` builder and its `replaceVars` script). Verification: derivation list recorded as the seed set.
- [ ] 1.6 Boot a minimal Nix-built rootfs with no `/nix/store`, mount a view containing pi and run it. Verification: transcript.
- [ ] 1.7 Repeat the ARM64 smoke test in the actual read-only guest view on each supported architecture. Verify the upstream Claude Code executable hash, loader, version, sign-in methods and discovery under the recorded home. Confirm a patched payload or missing loader fails closed and review product conditions before enablement.

## 2. Realiser

- [ ] 2.1 `exos-toolchains` service with its own user, the chroot agent store in `/var/lib/exos-toolchains`, a private Unix socket and the Nix module `services.exos.toolchains`. Verification: NixOS VM test that only the service user can write the store and that `/var/lib/exos` and the database directory keep no group or world access.
- [ ] 2.2 Catalogue for the pinned nixpkgs and manifest validation. Verification: unit tests for unknown tools, unlisted version lines and attribute-path input refused.
- [ ] 2.3 Resolution with evaluation limits, cache metadata queries and known, estimated and unknown sizes. Verification: equal manifests give equal store paths; evaluation timeout reported; a source build reports `unknown`.
- [ ] 2.4 Realisation: substitution with trusted keys, environment assembly without the build grant, `build_required` for other derivations, sandboxed builds with limits, space reservation and `store_full`. Seed the assembly builder from the system closure at startup. Verification: from an empty agent store on the real pinned nixpkgs, a first attach with everything cached and no build grant succeeds; one uncached package gives `build_required`; an untrusted key is refused; two concurrent reservations over the limit admit one.
- [ ] 2.5 Build the common store-independent base with gated hook and qualify versioned catalogue metadata for the pinned pi view first, then Codex and Claude Code. Check user, home, skill root, executable digest, conflicts, loader and version against the resolved view.

## 3. Attach

- [ ] 3.1 Per-instance views and the `exos-incus` disk device and environment files for containers and VMs; `store_present` for a non-empty guest store. Verification: portable test against an Incus test project, one container per reference distribution; an executable outside the closure is absent; a guest with its own store is refused unchanged.
- [ ] 3.2 `instance.toolchain.attach` and `detach` as governed plans binding the full resolution, with `resolution_changed` at dispatch, `instance_running` for live replace or detach, and journal records. Verification: a profile changed after approval is refused; a refused live replacement leaves A usable for a late library load; stop, replace A with B, start and B works; a failed attach leaves the previous toolchain in place.
- [ ] 3.3 Governed commands and agent runners receive the toolchain environment. Verification: `incus_instance_exec` of `node --version` without a login shell.

## 4. Profiles and collection

- [ ] 4.1 `toolchains.profiles.put`, `delete` and `list`, owner-only, with prebuild. Verification: an agent principal is refused; a prebuilt profile attaches without network.
- [ ] 4.2 Root release on deletion, detach, replacement and profile change; failed-attach cleanup; startup reconciliation of reservations, views and roots; collection by threshold and `toolchains.collect`. Verification: two instances share a closure and deleting one keeps the other's view; deleting both lets collection remove the closure and views; a realiser crash mid-attach leaves nothing behind after restart.

## 5. Policy, catalogue and docs

- [ ] 5.1 `toolchains.attach` and `toolchains.build` grants, cache configuration as owner policy, operation contracts in the provider cassette. Verification: search and execute through a test gateway.
- [ ] 5.2 Docs: catalogue, profiles, caches and limits. Run `mise run check`.

## 6. Provisioning

- [ ] 6.1 `toolchain` input on `agents.provision`, with toolchain grants checked for the requesting principal before instance creation, the resolution bound into the plan, and attach before the runner starts. Verification: a missing grant creates nothing; one approval covers instance, toolchain and task; a failed attach reports the task as `not_run`.
- [ ] 6.2 Verify #13’s ordered plan with and without #23 skills. Test implicit agent-only authority, missing build grants, stale metadata, attach before boot, slot isolation before install, runner held until all gates pass, and preserved agent identity on stopped tools changes. Verification: each agent boots and runs with no tools, then after a stopped replacement with the reference toolchain, then after detaching tools back to agent-only.

## 7. Acceptance (explicit opt-in, isolated project)

- [ ] 7.1 On the Macus appliance: provision pi with the reference profile, and attach the same profile to stock Debian, Ubuntu and Alpine containers and a VM; build a small Elixir and Node project in each; confirm the second attach downloads nothing.
