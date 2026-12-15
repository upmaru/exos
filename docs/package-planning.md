# Pinned package plans and profile installs

An operator can expose a bounded set of packages to a profile. Discovery, planning, listing and approved installs use the existing [dispatcher and resource grants](capability-dispatch.md). Each live profile selects from its own operator-built Nix bundle.

## Build the index

On a Linux builder, run `nix build --no-update-lock-file .#package-index -o result-index`. The flake projects Git, jq and ripgrep from its locked nixpkgs input into a JSON file. It records the system, source revision, NAR hash, versions and descriptions. Only the index needs to be built. No package selection or expression from an agent reaches Nix.

Use the output for the intended target architecture. Only a trusted provisioner should supply the index and the corresponding lock file. The NAR hash identifies the nixpkgs source. It does not authenticate arbitrary JSON. Keep both files outside writable workspaces.

## Configure a read-only snapshot

The following example runs in trusted host code in a fresh runtime. It assumes an empty profile named `dev` on the target `vm` and the built index above on ARM64. Supply the actual generation ID and installed names at this pin as a single snapshot. Refresh them together if the profile changes. The planner cannot infer a live profile from disk.

```elixir
alias ExOS.Capability.Registry
alias ExOS.Package
alias ExOS.Package.{Metadata, Plan, Search}

lock = File.read!("flake.lock") |> Jason.decode!()

profile = %{
  index: File.read!("result-index"),
  pin: lock["nodes"]["nixpkgs"]["locked"],
  system: "aarch64-linux",
  generation: "0",
  installed: []
}

Application.put_env(:exos, Package, %{{"vm", "dev"} => profile})
for handler <- [Search, Metadata, Plan], do: :ok = Registry.register(handler)
```

No handlers or grants are enabled by default. Reinstall trusted registrations after a registry restart. Grant each operation separately, including its matching signed scope and exact profile binding. For example, one entry in `ExOS.Dispatcher` policy is

```elixir
%{
  {"local", "agent", "vm", "package.plan", "1"} => [
    %{permissions: ["package.plan"], resources: %{"profile" => "dev"}}
  ]
}
```

Gateway calls also require the [execution intake allowlist](execution-intake.md#host-authorization).

## Provision live profiles

Build `nix build --no-update-lock-file .#package-bundle -o result-bundle` for the default catalog, or build `.#lua53` and `.#lua54` into separate result links to reproduce the two-profile test. Keep each output rooted in Nix for as long as its generations are needed. Pass the resolved immutable store directory from `readlink -f`, never a movable result link. The [catalog builder](../nix/catalog.nix) derives the index and binary outputs from the same package set.

Use a private, persistent directory owned by the service (0700), with trusted ancestors and no workspace access. Only one ExOS runtime may manage it. In a fresh runtime, use the following in place of the snapshot configuration. The operator provides the two resolved paths, matching lock and target system.

```elixir
alias ExOS.Capability.Registry
alias ExOS.Package
alias ExOS.Package.{Install, Metadata, Plan, Profile, Search}

profiles =
  for {name, bundle} <- [{"legacy", lua53}, {"dev", lua54}], into: %{} do
    key = {"vm", name}
    {:ok, config} = Profile.provision("/var/lib/exos", key, bundle, system, pin)
    {key, config}
  end

Application.put_env(:exos, Package, profiles)
for handler <- [Search, Metadata, Plan, Package.List, Install], do: :ok = Registry.register(handler)
```

Reopen with the same settings on restart. Provisioning uses a digest of the target and profile for the directory name. Each generation links selected names to immutable outputs. The generation ID covers the resolved bundle and sorted names. A single rename publishes `current`, so a trusted adapter can resolve e.g. `current/git/bin/git` inside that profile. Installation grants no executable or adapter permission. ExOS never changes the system profile, invokes Nix on a request or accepts a filesystem path from an agent.

## Operations

| Version 1 operation | Required input | Result |
| --- | --- | --- |
| `package.search` | `profile`, `query` | Sorted names matching a case-insensitive substring. An empty query lists all names. |
| `package.metadata` | `profile`, exact `name`, `revision` from search | Version and description at that revision. |
| `package.plan` | Same selection as metadata | Target, base generation, selected name and version, change, approval requirement and plan digest. |
| `package.list` | `profile` | Generation and sorted `name=version` selections. |
| `package.install` | Same selection as metadata plus `plan_sha256` | Newly active generation, name and version. Requires a live profile and one-use approval. |

All results include the profile, system, revision and NAR hash. The host rejects an index over 64 KiB, more than 32 package names, or a mismatch with the configured lock or system. A stale revision or unavailable snapshot returns `unavailable`. An unknown exact name returns `not_found`. Extra input fields such as `base_generation` are rejected.

The preview reports `install` with approval required or `unchanged` for an existing selection at this pin. `plan_sha256` covers the canonical result before adding the digest. The dispatcher records the read, while the profile and approval state remain unchanged.

For an install, submit the selection and digest to `Dispatcher.dry_run/4`. A separately authorized owner reviews the pinned plan and matching preview, then calls `Approvals.decide/3`. Pass the approval ID separately to `Dispatcher.dispatch/5`. The handler recomputes the plan under a local per-profile lock. A stale digest, invalid selection state or missing output fails closed. For an unchanged plan, skip installation. Removal, pin changes, rollback and recovery from interrupted writes remain follow-up work.

## Verification

Run `mix test test/exos/package_test.exs` for scoped dispatch and failure cases. The NixOS service test runs [the real-index check](../nix/tests/package.exs) in the packaged release. To exercise the built index locally on ARM64 Linux, run

```sh
EXOS_TEST_SYSTEM=aarch64-linux EXOS_TEST_LOCK=flake.lock EXOS_TEST_INDEX=result-index \
  mix run --no-start nix/tests/package.exs
```

The [profile test](../nix/tests/profiles.exs) runs with disposable state and the packaged release. On ARM64 Linux it installed, listed and ran Lua 5.3.6 in `legacy` and 5.4.7 in `dev`, denied a cross-profile request and left both `/run/current-system` and host Lua lookup unchanged. The NixOS service check repeats this as the service user on x86-64.

The ARM64 and x86-64 Linux outputs from nixpkgs `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9` resolved Git 2.54.0. Each produced identical previews on repeated calls and rejected an unknown package.
