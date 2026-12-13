# Tasks

Prerequisites: `add-governed-incus-providers` and `add-execution-journal` qualified. Section 6 also needs `add-agent-gateway`.

## 1. Spikes (no product code)

- [ ] 1.1 In the appliance, attach a chroot store's `nix/store` read-only at `/nix/store` to an unprivileged Debian, Ubuntu and Alpine container with an idmapped mount, and to a VM over virtiofs. Run `git`, `node`, `erl` and `mix` from the closure in each. Record kernel and filesystem requirements. Verification: a recorded transcript per guest.
- [ ] 1.2 Measure realising the reference profile (`git`, `nodejs` 22, `elixir` 1.18) from `cache.nixos.org`: download size, store size, wall time, and attach time once cached. Verification: numbers recorded in design decision 1.
- [ ] 1.3 Confirm a guest with the read-only mount and no daemon socket cannot add to or modify the store, and that `npm -g` and `mix archive.install` work into the home directory. Verification: refusal transcript.

## 2. Realiser

- [ ] 2.1 `exos-toolchains` service with its own user, the chroot agent store, a private Unix socket and the Nix module `services.exos.toolchains`. Verification: NixOS VM test that only the service user can write the store.
- [ ] 2.2 Catalogue for the pinned nixpkgs and manifest validation. Verification: unit tests for unknown tools, unlisted version lines and attribute-path input refused.
- [ ] 2.3 Resolution with evaluation limits and `toolchains.resolve` output. Verification: equal manifests give equal store paths; evaluation timeout reported.
- [ ] 2.4 Realisation: substitution from configured caches with trusted keys, `build_required` without the build grant, sandboxed builds with limits, `store_full`. Verification: tests against a local test cache, including an untrusted key refused.

## 3. Attach

- [ ] 3.1 `exos-incus` disk device and environment files for containers and VMs, and the copy method for guests with their own store. Verification: portable test against an Incus test project, one container per reference distribution.
- [ ] 3.2 `instance.toolchain.attach` and `detach` as governed plans, with GC roots and journal records. Verification: replace, detach and a failed attach that leaves the previous toolchain in place.
- [ ] 3.3 Governed commands and agent runners receive the toolchain environment. Verification: `incus_instance_exec` of `node --version` without a login shell.

## 4. Profiles and collection

- [ ] 4.1 `toolchains.profiles.put`, `delete` and `list`, owner-only, with prebuild. Verification: an agent principal is refused; a prebuilt profile attaches without network.
- [ ] 4.2 Garbage collection by threshold and `toolchains.collect`. Verification: paths in use by a running instance survive collection.

## 5. Policy, catalogue and docs

- [ ] 5.1 `toolchains.attach` and `toolchains.build` grants, cache configuration as owner policy, operation contracts in the provider cassette. Verification: search and execute through a test gateway.
- [ ] 5.2 Docs: catalogue, profiles, caches and limits. Run `mise run check`.

## 6. Provisioning

- [ ] 6.1 `toolchain` input on `agents.provision`, bound into the plan digest and attached before the runner starts. Verification: one approval covers instance, toolchain and task; a failed attach reports the task as `not_run`.

## 7. Acceptance (explicit opt-in, isolated project)

- [ ] 7.1 On the Macus appliance: provision pi with the reference profile, and attach the same profile to stock Debian, Ubuntu and Alpine containers and a VM; build a small Elixir and Node project in each; confirm the second attach downloads nothing.
