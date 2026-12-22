# Restricted Linux processes

ExOS ships one opt-in foreground capability, `ExOS.Process.Echo`. The registry
and policy start empty. A trusted local adapter can invoke `process.echo` through
the [single-use approval flow](capability-dispatch.md). For signed calls, the host must also
[bind the approval to the dispatch](execution-intake.md#approved-writes).

## Provision and approve

1. Provision a [dedicated workspace](workspace.md). Install a reviewed, standalone
   native `echo` outside all workspaces. Protect its directory, loader and
   libraries from the service account and workspace users. Use its real absolute
   path without symlinks, for example the binary inside a pinned Nix store
   output. Obtain the lowercase SHA-256 from the trusted build. Never derive an
   approval from a caller-supplied file or accept an interpreter, script,
   multi-call launcher or renamed shell as an installation.
2. Set the application environment under `ExOS.Process.Echo` to
   `%{path: absolute_path, sha256: reviewed_digest}`. Register the module with
   `ExOS.Capability.Registry.register/1`. Keep the installation and workspace
   mapping stable for outstanding plans.
3. Grant the requester `process.echo` version `2` with permission `process.echo`.
   Grant a different approver `approvals.decide` for the same operation and
   version. Each grant must include both resources in one binding, for example
   `%{"workspace" => "project", "sha256" => reviewed_digest}`. A binary upgrade
   requires updating both grants and approving a fresh plan.
4. Use the verified identities and the exact input for preview and execution.

```elixir
alias ExOS.Capability.Approvals
alias ExOS.Dispatcher

input = %{
  "workspace" => "project", "directory" => ".", "sha256" => reviewed_digest,
  "first" => "two words", "second" => "*.txt"
}
{:ok, %{result: plan}} = Dispatcher.dry_run(requester, "process.echo", "2", input)
# A separate operator reviews the whole plan before this decision.
{:ok, :approve} = Approvals.decide(approver, plan, :approve)
{:ok, %{result: result}} =
  Dispatcher.dispatch(requester, "process.echo", "2", input, plan.approval_id)
%{"reason" => "exited", "exit_status" => 0} = result
{Base.decode64!(result["stdout_base64"]), Base.decode64!(result["stderr_base64"])}
```

## Execution boundary

A trusted binding declares up to eight ordered arguments using
`ExOS.Process.Program`. Only the binding supplies fixed options. Named operands
are nonnegative integers or literal UTF-8 strings of at most 255 code points
without NUL or leading `-`. The closed schema rejects extra fields such as
environment, path and raw argv. The helper request allows 4096 bytes total
for the digest, installation path, operands and delimiters. The
[reporting fixture](../test/exos/process/program_test.exs) checks actual argument
boundaries, working directory and the complete child environment.

The Linux helper needs OpenSSL development headers and libcrypto at build time.
It rejects root, resolves the working directory beneath the granted root
(`.` selects the root), and uses `fchdir` on the verified directory. It checks
the ELF file type, size (up to 16 MiB), permissions and SHA-256 before launching
from the same descriptor with `execveat`. There is no PATH lookup or shell.
The child inherits the non-root service identity with no new privileges,
a 0077 umask, null stdin, and only `LANG=C` and `LC_ALL=C`.
The working directory does not confine a program's filesystem access.
Only provision reviewed programs that handle these operands as data.

## Version 2 results

Update both grants to version 2 and request a new plan. The input stays the
same. Version 1 grants and approvals cannot authorize this result contract.

A completed dispatch means the helper observed and reported the outcome.
Check the returned fields before treating the command as successful.

| Field | Meaning |
| --- | --- |
| `stdout_base64`, `stderr_base64` | First 3072 bytes of each stream, independently Base64 encoded. Decode before use. |
| `stdout_truncated`, `stderr_truncated` | True only if more bytes arrived on that stream. Excess data is drained and discarded. |
| `exit_status` | Program exit code from 0 to 255, or -1 if terminated by a signal. |
| `signal` | Linux signal number, or 0 for an ordinary exit. |
| `reason` | `exited` (including nonzero codes), `signalled`, `timeout`, `cpu_limit` (SIGXCPU), or `file_size_limit` (SIGXFSZ). |

Policy and schema checks precede approval. The binding rechecks the pin,
operands and directory on execution, so an invalid request can consume an
approval without launching.

The deadline and wait status are independent. If a program exits just as
the helper enforces the timeout, `reason` remains `timeout` and the result
preserves its actual exit code with signal 0.

A failed setup or exec returns `unavailable`. A program that actually exits
with status 126 returns `exited` and 126. The outer dispatch budget still
applies to the encoded response and the entire operation. If the worker
or the outcome is lost after admission, treat `indeterminate` as requiring
operator review before retrying.

## Linux limits and cleanup

The helper measures two seconds of monotonic wall time starting immediately
before fork. It polls both output pipes and the Port even when one stream
fills or both streams close. The host sets these inherited per-process limits
before exec. Callers cannot override them.

| Resource | Limit |
| --- | --- |
| CPU time | 1 second soft, 2 seconds hard |
| Address space | 128 MiB |
| Open descriptor numbers | 0–63 |
| Regular file size | 1 MiB per file |
| Core dumps | Disabled |

Allocation and descriptor limits can return errors to the program. The
result reports its actual exit or terminating signal. These limits apply to
individual processes. They do not bound aggregate memory across the tree.
Keep the allowlist restricted to reviewed, short-lived programs.

The one-shot helper acts as a Linux child subreaper and requires readable
`/proc/thread-self/children`. It terminates and reaps remaining descendants
even after a session change, on ordinary exit, signal, timeout or Port loss.
A normal result is published only after cleanup and final pipe draining.

## Operator allowlist

The allowlist has three parts. Trusted host code registers the reviewed
bindings, configures the workspace roots and executable pins, and grants
each operation to specific identities. This example shows the complete
shape for one workspace. Supply the real path and digest from a trusted
build. Merge these entries with existing policy when provisioning a host.

```elixir
alias ExOS.Capability.{Approvals, Registry}
alias ExOS.Process.{Control, Echo}
alias ExOS.Workspace.Resolver

Application.put_env(:exos, Resolver, %{"project" => "/srv/exos/project"})
Application.put_env(:exos, Echo, %{path: absolute_path, sha256: reviewed_digest})
resources = %{"workspace" => "project", "sha256" => reviewed_digest}
grant = fn permission -> [%{permissions: [permission], resources: resources}] end

Application.put_env(:exos, ExOS.Dispatcher, %{
  {"local", "worker", "pi", "process.echo", "2"} => grant.("process.echo"),
  {"local", "worker", "pi", "process.list", "1"} => grant.("process.list"),
  {"local", "worker", "pi", "process.inspect", "1"} => grant.("process.inspect"),
  {"local", "worker", "pi", "process.terminate", "1"} => grant.("process.terminate")
})
Application.put_env(:exos, Approvals, %{
  {"local", "owner", "pi", "process.echo", "2"} => grant.("approvals.decide"),
  {"local", "owner", "pi", "process.terminate", "1"} => grant.("approvals.decide")
})
for module <- [Echo | Control.modules()], do: :ok = Registry.register(module)
```

The authenticated caller also needs the corresponding scopes. Omit
unneeded capabilities and grants. The approver must be a distinct
principal on the same target. The registry starts empty after a runtime
restart. Re-register only reviewed bindings.

## Inspect and stop a running child

The launching call waits for the terminal outcome. Use a second concurrent
dispatch while it runs. Leave at least two global and per-principal worker
slots available. Short calls such as `echo` may finish before inspection.
The two-second deadline stays in effect throughout inspection and approval.

| Operation | Input in addition to workspace and SHA-256 | Result |
| --- | --- | --- |
| `process.list` | None | Up to 32 sorted live `handles` and a `truncated` flag |
| `process.inspect` | `handle` | Handle, elapsed wall time in milliseconds (`elapsed_ms`), leader CPU time in microseconds (`cpu_us`) and estimated resident memory (`resident_bytes`) |
| `process.terminate` | `handle` and separate approval of the exact plan | Handle and `terminated: true` after the helper confirms SIGKILL and reaps the remaining tree |

The handle is the launch correlation ID. The launching worker publishes it
through the live registry after exec. A handle is visible only within the
same gateway, principal, target, workspace and executable digest. The
helper takes measurements of its own unreaped leader on demand. List
results expose no host PIDs, arguments or environment variables.

For termination, preview `process.terminate` version `1` with the selected
handle and both resources. After the separate approval, dispatch that
same input with the approval ID. The original launch returns its usual
version 2 result with reason `signalled` and signal 9. The handle connects
that result to its original audit correlation ID.

A handle can expire between listing, preview and execution. Missing,
out-of-scope and expired handles cannot be used to select another process.
If a launch has ended, obtain a fresh listing. Neither an OS PID nor a
caller-selected signal is accepted. The management service and unrelated
host processes never enter the registry.
