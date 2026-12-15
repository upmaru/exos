# VM agent workflow

[Task 10.1](../openspec/changes/establish-raspberry-pi-mvp/tasks.md) remains open. The [MVP design](../openspec/changes/establish-raspberry-pi-mvp/design.md#open-questions) selects an operator-provisioned standalone gateway for the external agent. Opsmaru enrollment comes later. The reference run requires a real coding agent whose only tools are the gateway's MCP `search` and `execute`.

## Repeat the host preflight

Run `nix build -L --no-link --no-update-lock-file .#checks.x86_64-linux.service` on a Linux builder with KVM. The [service check](../nix/tests/service.nix) starts a separate instance of the packaged release under the service account with disposable state. It keeps the normal unit and its trust configuration separate. The [test client](../nix/tests/preflight.exs) uses a fresh ML-DSA-65 key and sends each operation through admission and delivery on that instance's Unix socket. The [operator fixture](../nix/tests/git.exs) provisions exact grants, creates the [host-side approval bindings](execution-intake.md#approved-writes) and sends signed mutations through the same socket. The fixture controls both requester and approver identities. Each write first returns 403 without approval. After approval, a new dispatch succeeds and a retry returns only the original receipt.

The following checkpoints passed on ARM64 Linux using the packaged release. The VM test emits lines prefixed with `preflight` for comparison.

| Step | Signed HTTP observation | Local fixture observation |
| --- | --- | --- |
| Enrollment | A catalog request with a generation returned 400 `unsupported_execution_api` | The remaining calls used a disposable seed without enrollment |
| Plan | `package.search` found Git at the locked revision. `package.plan` required approval | The entire local plan matched, including its digest and base generation |
| Install | Discovery required approval. The approved `package.install` activated Git 2.54.0 | The generation stayed unchanged until approval. The adapter required explicit opt-in |
| Clone | Search found `git.clone`. The approved call created `demo` at `72b1930baaa387ef03df18c020991b9ae2247b08` | The workspace stayed empty after the denied call |
| Verify | Two `workspace.read` calls returned the expected README bytes and detached HEAD. `system.sample` v2 reported Linux memory and uptime, a BEAM process count and a running service | Both file reads matched the local dispatcher |
| Process | Approved `process.echo` v2 ran in `demo` and exited zero | Both literal operands matched the exact expected output |
| Withdrawal | A fresh `git.clone` search returned no hits | The operator removed the permitted source |

## Qualification boundary

The test client exercises signed HTTP. It serves no MCP and cannot establish which tools an external coding agent can discover or call. Keep the standalone gateway outside core and keep the instance gateway private. The [enrollment check](../openspec/changes/define-gateway-assertions/tasks.md) remains separate.

## External run and evidence

1. Boot a fresh pinned reference VM and preserve its disk for task 10.2. Record the release, host generation, package pin, gateway and agent versions. Provision an independent operator channel, an empty profile, the reviewed [offline repository](package-planning.md#clone-an-approved-repository), the workspace and a [pinned process](processes.md). Keep keys and approval authority outside the agent.
2. Connect the agent through the standalone gateway using operator-provisioned trust without an enrollment generation. Capture the complete MCP tool list, including pagination. Stop if other tools or direct host access are available. Record the chosen execution API and use each discovered contract version.
3. Have the agent search for Git, plan the installation, request independent approval and execute the exact plan. Verify the returned generation and discover the enabled clone contract. Have it request approval and clone the granted source into a new directory.
4. Have the agent verify the two files via workspace reads, inspect Linux and BEAM and execute the approved process. Compare the revision and process outcome with the fixture above. Preserve the checkout and grants for reboot verification.
5. Capture the ordered tool names, operation IDs, decisions, receipt stages, generation, verified revision and safe correlation IDs. Omit assertions, keys, approval handles, private paths, file bytes, process streams and raw bodies. Keep an operator-readable pre-reboot correlation for task 10.2. A partial run leaves 10.1 unchecked.
