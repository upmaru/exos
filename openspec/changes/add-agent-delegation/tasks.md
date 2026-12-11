# Tasks

Start after `add-agent-gateway` and `add-batch-execution`. Portable checks are unit tests and NixOS VM tests. Hardware acceptance runs on isolated Macus appliance state and is recorded separately. For the first release (design decision 7), task 3.1 needs only the pi adapter; the Codex and Claude Code adapters follow.

## 1. Qualification

- [ ] 1.1 Qualify share mounts: an Incus disk device from `/mnt/tama-shares/<name>/<folder>` with `shift` into a container, ownership, live changes both ways, a read-only share, and a symbolic link leaving the share. Verification: VM test record with a VirtioFS stand-in.
- [ ] 1.2 Qualify the program adapters against pinned versions: pi `--mode rpc` (`prompt`, `steer`, `follow_up`, `abort`, `agent_settled`), `codex app-server`, and Claude Code stream-json. Verification: fixture transcripts per program.

## 2. Mounts

- [ ] 2.1 Add `instance.mounts.add` and `instance.mounts.remove` with the source checks, read-only rule and approval baseline. Verification: tests for every refusal and `no_shares`.

## 3. Runner and tasks

- [ ] 3.1 Build `exos-agent-runner` with the three adapters and the outbound WebSocket. Verification: tests that it opens no listener and reconnects without replaying commands.
- [ ] 3.2 Add the task operations, long-poll, `requested_by` checks and `agent_busy`. Verification: tests for steering, follow-up, interrupt, `runner_disconnected` and a foreign principal.
- [ ] 3.3 Add sealed task content with the 1 MiB cap and 24-hour deletion. Verification: tests that content expires and the journal holds metadata only.
- [ ] 3.4 Add `models.providers.list`. Verification: tests that it omits keys, URLs and addresses, reports queue depth and remaining budget, and refuses without `models.read`.

## 4. Acceptance

- [ ] 4.1 On isolated Macus appliance state with a model server registered as `local-<id>`: Claude on the Mac lists providers, creates a git worktree, then in one batch mounts it into a new instance, provisions pi on that server and starts a task; it steers once, reads the result and commits after reviewing the diff. Verification: hardware acceptance record with the batch, the plan approval, model usage and the journal.
