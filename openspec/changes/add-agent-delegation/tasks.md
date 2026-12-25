# Tasks

Direct orchestration depends on governed Incus create and access. Runner and model tasks depend on `add-agent-gateway`. Portable checks are unit tests and NixOS VM tests. Hardware acceptance runs on isolated Macus appliance state and is recorded separately. For the first release (design decision 7), task 3.1 needs only the pi adapter; the Codex and Claude Code adapters follow.

## 1. Qualification

- [ ] 1.1 Qualify share mounts: an Incus disk device from `/mnt/tama-shares/<name>/<folder>` with `shift` into a container, ownership, live changes both ways, a read-only share, and a symbolic link leaving the share. Verification: VM test record with a VirtioFS stand-in.
- [ ] 1.2 Qualify the program adapters against #24’s pinned view versions and the ACP-shaped contract (design decision 3a): pi `--mode rpc` (`prompt`, `steer`, `follow_up`, `abort`, `agent_settled`), Codex through both `codex-acp` and native `codex app-server`, and Claude Code stream-json (verifying the exact CLI flag vector, including `--verbose`, against the pinned binary). Verification: fixture transcripts per program, mapped to the contract's updates and stop reasons.

## 2. Mounts

- [ ] 2.1 Add `instance.mounts.add` and `instance.mounts.remove` with the source checks, read-only rule and approval baseline. Verification: tests for every refusal and `no_shares`.

## 3. Runner and tasks

- [ ] 3.1 Build `exos-agent-runner` with the adapter contract, the three adapters and the outbound WebSocket. Verification: tests that boot holds the runner until the approved view and provisioning prerequisites are verified, it opens no listener, reconnects without replaying commands, maps each stop reason to its task state, handles subscription-mode invocation without relay URLs or placeholder keys and maps subscription auth errors to `auth_failed` with status re-check, allows in-container tool permissions, refuses unclassified ones with `permission_unclassified`, and cancels a request open after 60 seconds.
- [ ] 3.2 Add the task operations, long-poll, `requested_by` checks and `agent_busy`. Verification: tests for steering, follow-up, interrupt, `runner_disconnected` and a foreign principal. Disconnect with a live child, restart core, reconnect and verify `agent_busy` until confirmed tree exit, stale event rejection and no replay.
- [ ] 3.3 Add sealed task content with the 1 MiB cap and 24-hour deletion. Verification: tests that content expires 24 hours from each of `settled`, `failed` and `interrupted`, including across restart and delayed cleanup, and the journal holds metadata only.
- [ ] 3.4 Add `models.providers.list`. Verification: tests that it omits keys, URLs and addresses, reports queue depth and remaining budget, and refuses without `models.read`.

## 4. Acceptance

- [ ] 4.1 With explicit opt-in and isolated Macus state, disable the instance agent gateway and configure no model provider. From the Mac create or select a plain container, mount a shared worktree, run a governed build with a known failure, inspect its result, fix the source through governed file access and rerun successfully. Record the external principal, mount decision and both command outcomes; confirm the correction is visible on the Mac.
- [ ] 4.2 With explicit opt-in and isolated Macus state, register a local model server. From the Mac submit one `agents.provision` request for pi with a writable worktree at `/work` and an initial task. Approve once, verify the provision and mount receipts precede task dispatch, steer using the returned task ID and review the diff. Record the approval, ordered receipts, usage and outcome.
