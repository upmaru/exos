# VM agent workflow

[Task 10.1](../openspec/changes/establish-raspberry-pi-mvp/tasks.md) remains open. The [MVP design](../openspec/changes/establish-raspberry-pi-mvp/design.md#open-questions) selects enrolled Opsmaru for the external agent. The reference run requires a real coding agent whose only tools are the gateway's MCP `search` and `execute`.

## Repeat the host preflight

Run `nix build -L --no-link --no-update-lock-file .#checks.x86_64-linux.service` on a Linux builder with KVM. The [service check](../nix/tests/service.nix) starts a separate instance of the packaged release under the service account with disposable state. It keeps the normal unit and its trust configuration separate. The [test client](../nix/tests/preflight.exs) uses a fresh ML-DSA-65 key and sends each operation through admission and delivery on that instance's Unix socket. The [operator fixture](../nix/tests/git.exs) provisions exact grants and runs mutations locally with distinct requester and approver identities. The fixture controls both identities.

The following checkpoints passed on ARM64 Linux using the packaged release. The VM test emits lines prefixed with `preflight` for comparison.

| Step | Signed HTTP observation | Local fixture observation |
| --- | --- | --- |
| Enrollment | A catalog request with a generation returned 400 `unsupported_execution_api` | The remaining calls used a disposable seed without enrollment |
| Plan | `package.search` found Git at the locked revision. `package.plan` required approval | The entire local plan matched, including its digest and base generation |
| Install | Discovery required approval. `package.install` returned 403 `approval_required` | The generation stayed unchanged until approval. Git 2.54.0 became available after install and adapter opt-in |
| Clone | Search found `git.clone`. Execution returned 403 and left the workspace empty | Local approval and dispatch created `demo` at `72b1930baaa387ef03df18c020991b9ae2247b08` |
| Verify | Two `workspace.read` calls returned the expected README bytes and detached HEAD. `system.sample` v2 reported Linux memory and uptime, a BEAM process count and a running service | Both file reads matched the local dispatcher |
| Process | `process.echo` v2 required approval and returned 403 | The approved standalone fixture ran in `demo` with two literal operands, exited zero and produced the exact expected output |
| Withdrawal | A fresh `git.clone` search returned no hits | The operator removed the permitted source |

## Remaining dependencies

The [catalog](catalog.md) and [execution API](execution-intake.md) currently reject enrollment generations. Execution intake permits reads and cannot deliver a destructive approval. The [enrollment check](../openspec/changes/define-gateway-assertions/tasks.md) depends on enrolled policy. The [governed provider plan](../openspec/changes/add-governed-incus-providers/tasks.md) places that integration after MVP qualification. Resolve this ordering before counting an enrolled run. A fixture signature or a local approval cannot demonstrate agent access through Opsmaru.

## External run and evidence

1. Boot a fresh pinned reference VM and preserve its disk for task 10.2. Record the release, host generation, package pin, gateway and agent versions. Provision an independent operator channel, an empty profile, the reviewed [offline repository](package-planning.md#clone-an-approved-repository), the workspace and a [pinned process](processes.md). Keep keys and approval authority outside the agent.
2. Connect the agent to the enrolled target. Capture the complete MCP tool list, including pagination. Stop if other tools or direct host access are available. Record the chosen execution API and use each discovered contract version.
3. Have the agent search for Git, plan the installation, request independent approval and execute the exact plan. Verify the returned generation and discover the enabled clone contract. Have it request approval and clone the granted source into a new directory.
4. Have the agent verify the two files via workspace reads, inspect Linux and BEAM and execute the approved process. Compare the revision and process outcome with the fixture above. Preserve the checkout and grants for reboot verification.
5. Capture the ordered tool names, operation IDs, decisions, receipt stages, generation, verified revision and safe correlation IDs. Omit assertions, keys, approval handles, private paths, file bytes, process streams and raw bodies. Keep an operator-readable pre-reboot correlation for task 10.2. A partial run leaves 10.1 unchecked.
