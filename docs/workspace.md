# Workspace files

Linux hosts can opt into twelve version 1 capabilities. ExOS starts with no registrations,
workspace roots or grants. A trusted host adapter registers the desired modules
through `ExOS.Capability.Registry.register/1`. `ExOS.Workspace.modules/0` lists all twelve.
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
operation, version and workspace. For all mutations, including copies,
use `dry_run/4` and a separate approver's `Approvals.decide/3`. Pass the single-use
approval ID to `dispatch_stream/6` for uploads or `dispatch/5` for other mutations. The approver sees the complete input, including any file
bytes encoded in Base64. The journal records metadata, a plan digest
and the [sealed](capability-dispatch.md#sealed-content) preview. Preview
does no filesystem I/O. Approval covers the named path and arguments, with the
object resolved at execution time. For inline calls, see [signed dispatch](execution-intake.md#approved-writes).

## Operations and limits

Every call takes `workspace` and `path` as UTF-8 strings. Use a relative path of up
to 4095 bytes, with components of 1 to 255 bytes. Empty, dot, parent and NUL
components are invalid. A single `.` selects the root for list and metadata only.

| Operation | Module under ExOS.Workspace | Input and result |
| --- | --- | --- |
| `workspace.list` | `List` | Returns up to 32 immediate names in `entries`, sorted within the returned subset. `truncated` indicates additional names. Names can include links or special files. Listing never follows them. |
| `workspace.read` | `Read` | Returns a complete regular file of 0–3072 bytes in `content_base64`. No partial reads. |
| `workspace.download` | `Download` | Read at a zero-based `offset` with `limit` of 1–3072 bytes. Returns `content_base64`, `next_offset`, `eof` and `truncated`. |
| `workspace.upload` | `Upload` | Approve a `bytes` count and `sha256` digest, then stream the body locally. Success returns `complete: true`, `bytes` and `sha256`. |
| `workspace.metadata` | `Metadata` | Returns `type` (`regular` or `directory`), four octal digits in `mode` and the filesystem's size in `bytes`. Directory size excludes child contents. |
| `workspace.search` | `Search` | Pass a literal `query` of 1–255 UTF-8 bytes. Returns `path`, zero-based byte `offsets` and `truncated`. |
| `workspace.copy` | `Copy` | Copy one regular file of up to 3072 bytes from `path` to a new `destination`. Returns both paths. The copy starts with mode 0600 subject to the service umask. |
| `workspace.move` | `Move` | Rename a regular file from `path` to a new `destination`. Returns both paths. The file keeps its contents and mode. |
| `workspace.delete` | `Delete` | Remove one regular file. Returns `path` and `deleted: true`. Directories and links are refused. |
| `workspace.write` | `Write` | Pass standard padded `content_base64` of up to 4096 characters (3072 bytes decoded). Creates a regular file with mode 0600 or overwrites an existing regular file in place. Returns `bytes` written. |
| `workspace.mkdir` | `Mkdir` | Creates one absent directory with mode 0700 under an existing parent. Returns `created: true`. |
| `workspace.chmod` | `Chmod` | Pass and receive `mode` as a string. Allowed values are `0400` and `0600` for files, `0500` and `0700` for directories. |

The service umask can further restrict creation modes. Existing-file writes with `workspace.write` are
bounded, in-place operations. They provide no rollback or atomic replacement.
A failed write can leave partial content. Use `workspace.upload` for atomic replacement.

## Copy, move, search and delete

Both endpoints use one granted workspace. The destination must be a relative
path under an existing directory. Its leaf must be absent. An existing file,
including the source itself, is never overwritten. The approval covers both
names. Copy reads the complete source within its byte limit before creating
the new file. Move renames the entry without transferring the file contents.

Search examines one regular file. It finds literal, case-sensitive,
non-overlapping matches in the first 3072 bytes and returns at most 32 offsets.
The helper reads one extra byte to detect longer files. `truncated` is true
when the file extends beyond that prefix or another match would exceed the
result limit. No matching text is returned. Grant `workspace.search` only to
principals allowed to learn whether specified content occurs in the file.

For example, a trusted adapter can preview deletion of a copy. Register
`ExOS.Workspace.Delete` and configure the caller and a separate approver as
described in [capability dispatch](capability-dispatch.md). Pass the complete
plan to that approver privately. Only run the last two calls after approval.

```elixir
input = %{"workspace" => "project", "path" => "src/copy"}
{:ok, %{result: plan}} = ExOS.Dispatcher.dry_run(caller, "workspace.delete", "1", input)

{:ok, :approve} = ExOS.Capability.Approvals.decide(approver, plan, :approve)
ExOS.Dispatcher.dispatch(caller, "workspace.delete", "1", input, plan.approval_id)
```

## Stream a file

Use `workspace.download` to read a regular file in ranges. Each request checks
the grant and resolves the path again. Start with offset zero and pass the
returned `next_offset` to the next request. Stop at `eof: true`, including when
the final chunk is exactly the requested size. An offset at or beyond EOF
returns an empty chunk. `truncated: true` means more bytes were available.
Each response contains standard Base64. The limit counts decoded bytes.
Ranges are independent reads. Verify the assembled SHA-256 against a trusted
digest to detect a file changing between calls.

For a streamed replacement, register `ExOS.Workspace.Upload` on Linux. Grant
`workspace.upload` and configure a separate approver for the same workspace.
The trusted local adapter supplies the body as a lazy enumerable of raw binary
chunks. The approval covers the destination, total byte count and lowercase
SHA-256 hex digest. The preview and journal never contain the streamed bytes.
A regular `dispatch/5` cannot submit this body. HTTP intake does not support streaming uploads.

```elixir
op = "workspace.upload"
manifest = %{
  "workspace" => "project",
  "path" => "artifacts/output.bin",
  "bytes" => expected_bytes,
  "sha256" => expected_sha256
}

{:ok, %{result: plan}} = ExOS.Dispatcher.dry_run(caller, op, "1", manifest)
# Show the manifest privately and obtain the separate approver's decision.
{:ok, :approve} = ExOS.Capability.Approvals.decide(approver, plan, :approve)

chunks = File.stream!(trusted_source_path, 3072)
ExOS.Dispatcher.dispatch_stream(caller, op, "1", manifest, plan.approval_id, chunks)
```

Upload accepts up to 8 MiB in at most 4096 chunks of 1–3072 bytes. Use an
empty enumerable for a zero-byte file. The worker pulls one chunk at a time
and waits for the helper to acknowledge each write. Use a source that signals
a disconnect by raising or exiting. The helper's three-second alarm covers
the whole request. The dispatcher's timeout and approval expiry also apply.

The helper stages an unnamed file in the destination directory using
[Linux O_TMPFILE](https://man7.org/linux/man-pages/man2/open.2.html). Unsupported
filesystems fail closed. After clean end of input, the worker checks the count,
digest, live grant, registration, approval and caller liveness before sending
the commit command. The helper checks the parent identity and syncs the file.
New files are linked exclusively. For an existing writable regular file the
helper links a verified sibling, checks both identities and uses an
[atomic rename](https://man7.org/linux/man-pages/man2/rename.2.html). The
published inode has mode 0600 subject to the service umask. Replacement
does not preserve the old inode's permissions, ownership or extended attributes.

Before commit, closing the Port discards staging and preserves the previous
file. Once commit has started, lost confirmation can mean the new file was
published. Inspect an indeterminate result before retrying. A crash between
link and rename may leave a complete `.exos-*` sibling for operator review.
There is no resume protocol. Each retry needs a fresh preview and approval.

## Failure outcomes

| Dispatcher code | Meaning |
| --- | --- |
| `invalid_input` | Missing or unknown field, wrong type or schema length exceeded. |
| `unavailable` | Missing grant or binding, unsupported host, unsafe path, unsupported object or mode, invalid Base64, oversized copy, invalid query, non-UTF-8 listing, creation conflict or OS refusal. |
| `not_found` | Missing source or missing parent. |
| `limit_exceeded` | Read exceeds 3072 bytes, a download range is invalid or a dispatcher budget was exhausted. |
| `transfer_limit` | Upload exceeds the byte or chunk budget or supplies an invalid chunk. |
| `incomplete` | The source stopped, size or digest differed, approval checks failed at commit, or staging was abandoned. No completed replacement was confirmed. |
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

Move and deletion act on single names relative to pinned parent directories.
They never follow a final symlink. The helper checks the source identity before
changing the directory entry. Move uses `RENAME_NOREPLACE` and checks the new
name against the pinned source. Delete verifies the pinned file lost its link.
These checks and the directory change are separate system calls. If a concurrent
writer prevents confirmation after the change, the result is `indeterminate`.
An approval selects a workspace path at execution time. It does not preserve
the file version that existed during preview.

`ExOS.Workspace.Resolver.resolve/3` remains an inspection API. Its device and inode
numbers describe that lookup only. Never use a prior lookup to authorize another
open. Resolve and operate within the same helper request.

Linux builds require a C compiler and headers with `openat2`. Mix packages the
helper in `priv/workspace`. Runtime requires Linux with `openat2` and procfs.
The helper has a three-second alarm. Run
`mix test test/exos/workspace_test.exs test/exos/workspace/resolver_test.exs`
on Linux for the approval, round-trip, denial, limit and replacement tests.
