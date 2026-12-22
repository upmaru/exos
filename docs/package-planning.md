# Pinned packages and profile generations

An operator can expose a bounded set of packages to a profile. Discovery, planning, listing and approved changes use the existing [dispatcher and resource grants](capability-dispatch.md). Each live profile selects from its own set of operator-built Nix bundles.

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
alias ExOS.Package.{Generations, Install, Metadata, Plan, Preview, Profile, Remove, Rollback, Search, Update}

profiles =
  for {name, bundle} <- [{"legacy", lua53}, {"dev", lua54}], into: %{} do
    key = {"vm", name}
    alternatives = if name == "legacy", do: [{lua54, pin}], else: []
    {:ok, config} = Profile.provision("/var/lib/exos", key, bundle, system, pin, alternatives)
    {key, config}
  end

Application.put_env(:exos, Package, profiles)
handlers = [Search, Metadata, Plan, Package.List, Install, Generations, Preview, Update, Remove, Rollback]
for handler <- handlers, do: :ok = Registry.register(handler)
```

Pass the locked nixpkgs record for each bundle. A profile can have up to 32 bundles, including its initial bundle. Each must match the configured system. The example allows only `legacy` to switch between Lua versions. A pin ID is the SHA-256 of the canonical JSON pair containing the immutable bundle path and exact index text. This distinguishes different selections built from the same nixpkgs revision.

Reopen with the same settings on restart. The active generation determines which catalog supplies search, metadata, installation and list results. Provisioning uses a digest of the target and profile for the directory name. Each generation links selected names to immutable outputs. The generation ID covers the resolved bundle and sorted names. A single rename publishes `current`, so a trusted adapter can resolve e.g. `current/git/bin/git` inside that profile. Installation grants no executable or adapter permission. ExOS never changes the system profile, invokes Nix on a request or accepts a filesystem path from an agent.

## Operations

| Version 1 operation | Required input | Result |
| --- | --- | --- |
| `package.search` | `profile`, `query` | Sorted names matching a case-insensitive substring. An empty query lists all names. |
| `package.metadata` | `profile`, exact `name`, `revision` from search | Version and description at that revision. |
| `package.plan` | Same selection as metadata | Target, base generation, selected name and version, change, approval requirement and plan digest. |
| `package.list` | `profile` | Generation and sorted `name=version` selections. |
| `package.install` | Same selection as metadata plus `plan_sha256` | Active generation, name, version and `change` (`install` or `unchanged`). Requires a live profile and one-use approval. |
| `package.generations` | `profile`, `after` | Active generation and pin, allowed pin IDs and up to 32 valid retained generation IDs in lexical order. Start with `""`, then pass the last ID until the page is empty. |
| `package.preview` | `profile`, `change`, `selection` | Base and destination generations, destination pin and full package list, target, approval requirement and plan digest. |
| `package.update` | `profile`, `pin`, `plan_sha256` | Switch every installed name together to an operator-allowed pin. Fails if any name or output is missing. |
| `package.remove` | `profile`, `name`, `plan_sha256` | Remove one installed name at the active pin. |
| `package.rollback` | `profile`, `generation`, `plan_sha256` | Select a validated retained generation in the same profile and restore its pin and membership. |

All results include the profile, system, revision and NAR hash. The host rejects an index over 64 KiB, more than 32 package names, or a mismatch with the configured lock or system. A stale revision or unavailable snapshot returns `unavailable`. An unknown exact name returns `not_found`. Extra input fields such as `base_generation` are rejected.

The install preview reports `install` with approval required or `unchanged` for an existing selection at this pin. `plan_sha256` covers the canonical result before adding the digest. The dispatcher records the read, while the profile and approval state remain unchanged.

For an install, submit the selection and digest to `Dispatcher.dry_run/4`. A separately authorized owner reviews the pinned plan and matching preview, then calls `Approvals.decide/3`. Pass the approval ID separately to `Dispatcher.dispatch/5`. The handler recomputes the plan under a local per-profile lock. A stale digest, invalid selection state or missing output fails closed. For an unchanged plan, skip installation.

## Update, remove and restore

1. Save the active generation from `package.generations`. Choose a destination from `pins`. Call `package.preview` with `change` set to `update` and `selection` set to the chosen pin ID. Review all resulting versions. An update can move to any authorized pin, including an older one.
2. Submit the preview digest, profile and chosen pin to `package.update` through the same dry-run, decision and dispatch sequence as installation. Confirm the resulting generation and packages.
3. Preview `remove` with the package name as `selection`. Use that name and the new digest with `package.remove`.
4. Preview `rollback` with the saved generation ID as `selection`. Use that ID and digest with `package.rollback`. Verify the restored selection with `package.list` and the pin with `package.generations`.

Each write requires its own grant and fresh approval. Rollback is a separate approved operation. The dispatcher cannot automatically undo a write. Previewing the current generation as a destination returns `unavailable`.

### Retention and scope

ExOS keeps complete generation directories, including empty selections, without automatic pruning. Returning to a selection reuses its generation. Keep every referenced bundle rooted in Nix and allowed in the profile for the qualification window. Profile links alone do not protect Nix outputs from garbage collection. A missing or disallowed bundle, invalid directory or redirected package link prevents restoration. Reopening fails if the active generation cannot be verified.

Rollback changes the profile's package links and source selection only. It leaves workspace files, clones, running processes, grants, the host and other profiles untouched. The [Git adapter](#enable-the-git-adapter) follows the verified active generation on each lookup.

## Enable the Git adapter

Git installation and adapter enablement are independent. A trusted host registers the `git.version` contract, enables specific **bundle pin IDs** for a target and profile, and grants the operation to a principal. The adapter currently supports Git 2.54.0 from the qualified bundle. Obtain the reviewed pin ID from `package.generations` and keep it in trusted configuration. An update to a different bundle needs explicit authorization for that pin too.

For example, in a fresh runtime with the live `vm/dev` profile already provisioned, the following grants a version read to one agent. The example assumes `reviewed_pin` is supplied by the operator.

```elixir
alias ExOS.Capability.Registry
alias ExOS.Package.Adapter
alias ExOS.{Dispatcher, Git}

:ok = Registry.register(Git.Version)
Application.put_env(:exos, Adapter, %{{"vm", "dev", "git"} => [reviewed_pin]})

grant = %{permissions: ["git.version"], resources: %{"profile" => "dev"}}
key = {"local", "agent", "vm", "git.version", "1"}
policy = Application.get_env(:exos, Dispatcher, %{})
Application.put_env(:exos, Dispatcher, Map.put(policy, key, [grant]))
```

The adapter configuration is a complete map. Preserve other profiles when changing it. Remove the entry to disable the adapter for this profile. Each entry accepts up to 32 allowed pins. The caller also needs the signed `git.version` scope. The operation takes only `profile` and returns the active `version`, `pin` and `generation` from the verified catalog. It never launches Git. No executable path is returned.

ExOS reserves the `git.*` namespace for profile-bound operations. The registry stores contract definitions. The catalog filters these against live profile availability and complete caller grants before ranking, including on a cached index. A metadata-only snapshot, a missing or non-executable Git binary, an incompatible version, a pending activation or a withdrawn grant hides the operation and blocks dispatch. The final check and handler run under the same per-profile lock as activation. A handler receives the immutable bundle executable in its private context. It never has to search the host PATH or resolve a movable profile link.

After a service restart the operator reopens profiles, restores trusted configuration and grants, and registers handlers again. Availability comes from the verified current generation. No independent adapter state is persisted. The [lifecycle test](../test/exos/package/adapter_test.exs) uses a test-only handler to exercise workspace grants and approval withdrawal.

## Clone an approved repository

Search for `git.clone` after enabling the [Git adapter](#enable-the-git-adapter) on Linux. An authorized caller gets a closed schema and a usage example. The source is the lowercase SHA-256 of a reviewed offline bundle. The operator supplies this ID to the agent. This first operation accepts only a complete v2 SHA-1 Git bundle containing the single ref `refs/heads/main`. It accepts no URL, local path, credentials, extra options or alternate transport.

### Provision a source

In a trusted repository, run `git bundle create --version=2 /secure/demo.bundle refs/heads/main`. Review **all** bundled history and contents for disclosure and expanded size before granting access. Use small fixtures with a bounded checkout on a quota-controlled filesystem. The input limit of 1 MiB applies to compressed bytes. Provision the profile and a dedicated workspace on the same filesystem, with the private profile outside every workspace. The operator owns the roots and their ancestors.

For a fresh host with the Git profile already enabled, load the reviewed bytes and provide the exact same resource binding to the requester and independent approver. Preserve any existing bindings when adding to a running host.

```elixir
alias ExOS.Capability.{Approvals, Registry}
alias ExOS.Git.Clone
alias ExOS.Workspace.Resolver

bytes = File.read!("/secure/demo.bundle")
source = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
Application.put_env(:exos, Clone, %{{"vm", source} => bytes})
Application.put_env(:exos, Resolver, %{"project" => "/srv/exos/project"})
:ok = Registry.register(Clone)
resources = %{"profile" => "dev", "workspace" => "project", "source" => source}

for {policy, principal, permission} <- [
      {ExOS.Dispatcher, "agent", "git.clone"},
      {Approvals, "owner", "approvals.decide"}
    ] do
  key = {"local", principal, "vm", "git.clone", "1"}
  grants = [%{permissions: [permission], resources: resources}]
  Application.put_env(:exos, policy, Map.put(Application.get_env(:exos, policy, %{}), key, grants))
end
```

Restore trusted sources and registrations on restart. Removing the source or changing its bytes invalidates its previous digest. The caller and reviewer also need their corresponding authenticated scopes.

### Search and execute

Search with `{"query":"git.clone"}`. Replace the digest below with your granted source. Use these exact arguments for the [preview, independent approval and single-use execution](capability-dispatch.md).

```json
{"profile":"dev","workspace":"project","source":"f95450dacfca191edaa736221481eceb9b167a1f41accf3427d52ca9af3a47a9","destination":"demo"}
```

The [packaged fixture](../nix/tests/git.exs) returns `{"revision":"72b1930baaa387ef03df18c020991b9ae2247b08","destination":"demo"}`. With a separate `workspace.read` grant, read `demo/.git/HEAD` and `demo/README.md` and decode the Base64 results. This verifies a detached checkout. Profile rollback leaves it intact.

Choose one new top-level name of 1–128 ASCII letters, digits, dots, underscores or hyphens starting with a letter or digit. The service checks that the name is absent before launching Git. The [supervised helper](../c_src/git.h) runs only the selected Git with fixed arguments, a clean environment, no hooks, templates or recursive submodules, and the existing two-second wall and 1 MiB per-file limits. Git works in a fresh private directory. ExOS checks the detached HEAD against the approved ref, removes the private remote configuration, rechecks authorization and publishes using a single no-replace rename under the original workspace root. A changed root or competing creation fails closed. After an interrupted call, inspect the destination and audit record before retrying. A hard stop can leave a private `clone-<correlation ID>` staging directory for operator cleanup while the service is stopped.

## Activation and restart recovery

One local runtime owns a profile. The operator must keep the profile on a filesystem that supports atomic rename within the directory. Writers take the same per-profile lock for installation, removal, updates, rollback and reopening. A competing writer gets `unavailable`. Obtain a new plan and approval for a change that still needs to be made. Readers resolve `current` once and validate its complete set of package links against the operator's catalog.

The worker creates a private `pending` symlink before staging. Its text records the base and destination generation IDs, whether the destination is new or retained, and the dispatch correlation ID. ExOS reads that text without following it. After preparing a complete directory, the worker verifies the outputs, the proposed link and the base again, then renames the proposed link over `current`. This rename is the activation point.

Reopening a profile and entering the next write both reconcile unfinished work under the lock.

| Observed state | Recovery |
| --- | --- |
| Valid base still active | Discard the abandoned staging data and any newly prepared, unpublished directory. Preserve an existing rollback target. |
| Valid destination active | Keep the destination and finish cleanup. |
| Invalid marker, unverifiable current generation or any other selection | Refuse the write. Preserve the evidence for operator inspection. |

The host can observe `[:exos, :package, :activation, phase]` telemetry with the dispatch correlation ID. The normal phases are `:prepared` and `:published`. Reconciliation reports `:aborted` or `:committed`. The audit journal still reports `indeterminate` for an intent left without an outcome at restart. Recovery never replays that intent or reauthorizes a spent approval.

### Retry an install

Check `package.plan` first. If it reports `unchanged`, no further action is needed. If a caller resubmits an install with a separate valid approval, the handler accepts either the current unchanged digest or the original digest when adding exactly that name to the retained base at the same pin yields the active selection. It returns `unchanged` with the active generation and leaves the link in place. Unrelated digests and conflicting stale plans fail closed.

The recovery guarantee covers worker and runtime termination on the single-writer host. Storage loss, sudden power loss and multiple runtimes sharing a profile are outside this qualification.

## Verification

Run `mix test test/exos/package_test.exs` for scoped dispatch and failure cases. The NixOS service test runs [the real-index check](../nix/tests/package.exs) in the packaged release. To exercise the built index locally on ARM64 Linux, run

```sh
EXOS_TEST_SYSTEM=aarch64-linux EXOS_TEST_LOCK=flake.lock EXOS_TEST_INDEX=result-index \
  mix run --no-start nix/tests/package.exs
```

The [profile test](../nix/tests/profiles.exs) runs with disposable state and the packaged release. On ARM64 Linux it installed, listed and ran Lua 5.3.6 in `legacy` and 5.4.7 in `dev`, denied a cross-profile request and left both `/run/current-system` and host Lua lookup unchanged. It updated `legacy` to 5.4.7, removed Lua, restored the pre-update generation and ran 5.3.6 again. The other profile still ran 5.4.7. Both real bundles use the same nixpkgs revision. A separate dispatcher test changes the revision and NAR hash and checks that rollback restores both. The NixOS service check repeats the Lua sequence as the service user on x86-64.

The [packaged Git test](../nix/tests/git.exs) uses two release processes with the same private state. It checks opt-in after installation, restart, permission revocation, restoration and rollback to the empty generation. The trusted test harness runs the selected executable with `--version` and checks that the reported metadata matches Git 2.54.0 on ARM64 Linux. The hosted x86-64 NixOS test repeats the sequence as the service user.

The [recovery test](../nix/tests/recovery.exs) runs three release processes against one disposable profile and journal. The first two halt immediately before and after the rename. The next invocation checks the selection, restart outcome and spent approval. The final invocation runs Lua and verifies the retry left the link inode unchanged. The [NixOS service test](../nix/tests/service.nix) runs this sequence under the service account.

On ARM64 Linux, an intentionally failing operator-side Nix build exited 42. The previous Lua 5.3.6 selection still ran at generation `f56bce1d3b4af3d37f9586c9015cea4e96cb6fed1d5a7c43fb9ce66c9ffbc22e`. Nix logs record build failures before provisioning. Dispatcher tests separately verify the journal outcome for a missing package output and the unchanged profile if an output disappears after staging.

The ARM64 and x86-64 Linux outputs from nixpkgs `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9` resolved Git 2.54.0. Each produced identical previews on repeated calls and rejected an unknown package.
