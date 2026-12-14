# Workspace files

Linux hosts can opt into six version 1 capabilities. ExOS starts with no registrations,
workspace roots or grants. A trusted host adapter registers the desired modules
through `ExOS.Capability.Registry.register/1`. `ExOS.Workspace.modules/0` lists all six.
Grant each operation separately using its ID as its permission and the workspace ID
as its only resource. The caller's authenticated scopes must also include that ID.

## Provision a workspace

Give the ExOS service account access to a dedicated directory. Keep the root and its
ancestors under operator control. Keep credentials, policy, the journal and other
workspaces outside that tree. Prevent untrusted processes from moving protected
files into the workspace or workspace objects into protected locations. A dedicated
filesystem separates links and renames. Keep the ID binding stable for the lifetime
of grants and outstanding approvals. Use a fresh ID when changing the root.

The following configuration grants one local caller read access to a project.

```elixir
config :exos, ExOS.Workspace.Resolver, %{"project" => "/srv/workspaces/project"}

config :exos, ExOS.Dispatcher, %{
  {"local", "alice", "pi", "workspace.read", "1"} => [
    %{permissions: ["workspace.read"], resources: %{"workspace" => "project"}}
  ]
}
```

With that configuration, trusted host code can register and call the read handler.

```elixir
:ok = ExOS.Capability.Registry.register(ExOS.Workspace.Read)
input = %{"workspace" => "project", "path" => "src/input"}
ExOS.Dispatcher.dispatch(caller, "workspace.read", "1", input)
```

The [dispatcher](capability-dispatch.md) checks the exact principal, target,
operation, version and workspace. For writes, directory creation and mode changes,
use `dry_run/4`, a separate approver's `Approvals.decide/3` and `dispatch/5` with the
single-use approval ID. The approver sees the complete input, including any file
bytes encoded in Base64. The journal records metadata and a plan digest. Preview
does no filesystem I/O. Approval covers the named path and arguments, with the
object resolved at execution time. HTTP execution intake supports reads only.

## Operations and limits

Every call takes `workspace` and `path` as UTF-8 strings. Use a relative path of up
to 4095 bytes, with components of 1 to 255 bytes. Empty, dot, parent and NUL
components are invalid. A single `.` selects the root for list and metadata only.

| Operation | Module under ExOS.Workspace | Input and result |
| --- | --- | --- |
| `workspace.list` | `List` | Returns up to 32 immediate names in `entries`, sorted within the returned subset. `truncated` indicates additional names. Names can include links or special files. Listing never follows them. |
| `workspace.read` | `Read` | Returns a complete regular file of 0–3072 bytes in `content_base64`. No partial reads. |
| `workspace.metadata` | `Metadata` | Returns `type` (`regular` or `directory`), four octal digits in `mode` and the filesystem's size in `bytes`. Directory size excludes child contents. |
| `workspace.write` | `Write` | Pass standard padded `content_base64` of up to 4096 characters (3072 bytes decoded). Creates a regular file with mode 0600 or overwrites an existing regular file in place. Returns `bytes` written. |
| `workspace.mkdir` | `Mkdir` | Creates one absent directory with mode 0700 under an existing parent. Returns `created: true`. |
| `workspace.chmod` | `Chmod` | Pass and receive `mode` as a string. Allowed values are `0400` and `0600` for files, `0500` and `0700` for directories. |

The service umask can further restrict creation modes. Existing-file writes are
bounded, in-place operations. They provide no rollback or atomic replacement.
A failed write can leave partial content. Streaming and interrupted upload
recovery are separate work.

## Failure outcomes

| Dispatcher code | Meaning |
| --- | --- |
| `invalid_input` | Missing or unknown field, wrong type or schema length exceeded. |
| `unavailable` | Missing grant or binding, unsupported host, unsafe path, unsupported object or mode, invalid Base64, non-UTF-8 listing, creation conflict or OS refusal. |
| `not_found` | Missing source or missing parent. |
| `limit_exceeded` | Read exceeds 3072 bytes or a dispatcher budget was exhausted. |
| `approval_required` | Missing, expired, changed or reused approval. |
| `failed` | Read worker or helper failed. |
| `journal_unavailable` | The dispatcher could not record the required decision. |
| `indeterminate` | An admitted mutation may have taken effect. Check the workspace and audit correlation before deciding whether to try again. |

## Object boundaries and verification

The one-shot Port uses [Linux openat2](https://man7.org/linux/man-pages/man2/openat2.2.html)
beneath one open root. It rejects symlink traversal, mount crossings, multiply
linked regular files and special objects. For existing objects the helper checks
the descriptor with `fstat` and reopens that descriptor via `/proc/self/fd` for I/O.
Mode changes use the pinned descriptor through procfs without requiring read
access, so the owner can restore permissions on an unreadable file.
New files use exclusive creation beneath the root. Directory creation uses the
checked parent descriptor and a single leaf name. No operation runs a shell.

`ExOS.Workspace.Resolver.resolve/3` remains an inspection API. Its device and inode
numbers describe that lookup only. Never use a prior lookup to authorize another
open. Resolve and operate within the same helper request.

Linux builds require a C compiler and headers with `openat2`. Mix packages the
helper in `priv/workspace`. Runtime requires Linux with `openat2` and procfs.
The helper has a three-second alarm. Run
`mix test test/exos/workspace_test.exs test/exos/workspace/resolver_test.exs`
on Linux for the approval, round-trip, denial, limit and replacement tests.
