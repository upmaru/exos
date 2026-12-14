# Workspace paths

`ExOS.Workspace.Resolver` is an internal Linux backend. It registers no gateway
operation. A handler must first authorize the workspace ID and the action through
the dispatcher. The host supplies the ID-to-directory mapping. An empty mapping
denies all lookups.

```elixir
config :exos, ExOS.Workspace.Resolver, %{"project" => "/srv/workspaces/project"}
```

Provision a dedicated directory for each workspace. Keep its root and ancestors
under operator control. Keep credentials, policy, the SQLite journal and other
workspaces outside that tree. The root grants access to its contents, so never
bind a shared host directory. Prevent untrusted processes from moving protected
files into the workspace or moving workspace objects into protected locations.
A dedicated filesystem provides the strongest separation for links and renames.

## What a lookup proves

`Resolver.resolve("project", "src/input", "build/output")` inspects both paths
under one open root. Pass `nil` for an unused endpoint. Paths must be relative
and contain no empty, dot, parent or NUL components. Each name is limited to
255 bytes and the full path to 4095 bytes.

The helper runs as the service account in a one-shot Erlang Port. It uses
[Linux openat2](https://man7.org/linux/man-pages/man2/openat2.2.html) to resolve
each complete path beneath the root without following symlinks or crossing
mounts. It inspects the resulting descriptors with `fstat`. Only directories and
single-link regular files qualify. For a missing destination leaf, it checks
absence in the opened parent and reports the parent's identity. It never creates
the destination. Returned device and inode numbers describe that lookup only.

**Never check a path here and reopen it by name in Elixir.** Future file actions
must resolve and use both objects in the same helper request. For new files,
perform exclusive creation with the same root-relative constraints. A prior
missing result cannot authorize a later write. Two lookups do not form an
atomic snapshot.

## Build and verification

Linux builds require a C compiler and Linux headers with `openat2`. Mix compiles
the helper into `priv/workspace` for the release. The helper receives bounded
paths on standard input, has a three-second alarm and reports only object
identities or a fixed error. Unsupported hosts or missing kernel support fail
closed. There is no fallback to ordinary path operations.

Run `mix test test/exos/workspace/resolver_test.exs` on Linux. The tests race
lookups against directory replacement and run a test-only descriptor I/O probe
after a deterministic switch to an outside directory. The probe requires
`/proc/self/fd` and is excluded from the release.
