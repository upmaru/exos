# Restricted Linux processes

Task 7.1 adds one opt-in foreground capability, `ExOS.Process.Echo`. The registry
and policy start empty. A trusted local adapter can invoke `process.echo` through
the [single-use approval flow](capability-dispatch.md). HTTP execution intake
still accepts reads only.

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
3. Grant the requester `process.echo` version `1` with permission `process.echo`.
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
{:ok, %{result: plan}} = Dispatcher.dry_run(requester, "process.echo", "1", input)
# A separate operator reviews the whole plan before this decision.
{:ok, :approve} = Approvals.decide(approver, plan, :approve)
{:ok, %{result: result}} =
  Dispatcher.dispatch(requester, "process.echo", "1", input, plan.approval_id)
Base.decode64!(result["stdout_base64"])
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
a 0077 umask, null stdin and stderr, and only `LANG=C` and `LC_ALL=C`.
The working directory does not confine a program's filesystem access.
Only provision reviewed programs that handle these operands as data.

A successful invocation returns up to 3072 bytes of stdout as Base64. Policy
and schema checks precede approval. The binding rechecks the pin, operands and
directory on execution, so an invalid request can consume an approval without
launching. Treat an indeterminate result as requiring operator review before
retrying. Separate streams, exit reporting, resource budgets and descendant
cleanup belong to task 7.2. Keep long-running programs disabled.
