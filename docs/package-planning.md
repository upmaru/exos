# Pinned package previews

An operator can expose a bounded set of packages to a profile. Task 8.1 provides three read-only capabilities. They use the existing [dispatcher and resource grants](capability-dispatch.md). Activation, generations on disk and rollback are later tasks.

## Build the index

On a Linux builder, run `nix build --no-update-lock-file .#package-index -o result-index`. The flake projects Git, jq and ripgrep from its locked nixpkgs input into a JSON file. It records the system, source revision, NAR hash, versions and descriptions. Only the index needs to be built. No package selection or expression from an agent reaches Nix.

Use the output for the intended target architecture. Only a trusted provisioner should supply the index and the corresponding lock file. The NAR hash identifies the nixpkgs source. It does not authenticate arbitrary JSON. Keep both files outside writable workspaces.

## Configure a profile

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

## Request a preview

| Version 1 operation | Required input | Result |
| --- | --- | --- |
| `package.search` | `profile`, `query` | Sorted names matching a case-insensitive substring. An empty query lists all names. |
| `package.metadata` | `profile`, exact `name`, `revision` from search | Version and description at that revision. |
| `package.plan` | Same selection as metadata | Target, base generation, selected name and version, change, approval requirement and plan digest. |

All results include the profile, system, revision and NAR hash. The host rejects an index over 64 KiB, more than 32 package names, or a mismatch with the configured lock or system. A stale revision or unavailable snapshot returns `unavailable`. An unknown exact name returns `not_found`. Extra input fields such as `base_generation` are rejected.

The preview reports `install` with approval required or `unchanged` for an existing selection at this pin. `plan_sha256` covers the canonical result before adding the digest. It is a comparison key only. The dispatcher records the read, while the profile and approval state remain unchanged.

## Verification

Run `mix test test/exos/package_test.exs` for scoped dispatch and failure cases. The NixOS service test runs [the real-index check](../nix/tests/package.exs) in the packaged release. To exercise the built index locally on ARM64 Linux, run

```sh
EXOS_TEST_SYSTEM=aarch64-linux EXOS_TEST_LOCK=flake.lock EXOS_TEST_INDEX=result-index \
  mix run --no-start nix/tests/package.exs
```

The ARM64 and x86-64 Linux outputs from nixpkgs `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9` resolved Git 2.54.0. Each produced identical previews on repeated calls and rejected an unknown package.
