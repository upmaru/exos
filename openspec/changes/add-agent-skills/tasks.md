# Tasks

Start after upmaru/exos#11, #12, #5, #9, #13, #7 and #22 supply provider projects, gateway assertions, governed Incus operations and policy, the journal, `agents.provision` with the ExOS #24 view, the confined launcher with file rules and the signed gateway catalog. Coordinate the shared MCP result schema and approval preview with upmaru/macus#93 before enabling discovery. Portable checks are unit tests and NixOS VM tests. Hardware acceptance runs on isolated Macus appliance state and is recorded separately.

## 1. Qualification

- [ ] 1.1 Qualify pi first, then Codex and Claude Code in their pinned #24 views. Verify skill discovery including `<home>/.agents/skills`. Record user, home and skill root in each versioned catalogue entry and verify the resolved record. Keep dated fixtures per catalogue and program version and correct the folder table if needed.
- [ ] 1.2 Confirm the confined launcher can create folders, write files with mode and owner, read a marker and rename a folder without replacing an existing one, under kernel file rules. Verification: VM test record, including a refused replace and a denied write.
- [ ] 1.3 Measure generating and loading one source document of 500 skills with 1024-character descriptions, and searching it. Verification: recorded size and timings, and profile validation in tests. Include multibyte descriptions, maximal names, digit-leading names, two sources, exact search and a bounded version manifest.

## 2. exos-skills provider

- [ ] 2.1 Create `providers/exos-skills` on Cowboy with its `exos-provider/1` socket, Nix module and systemd sandbox. Verification: VM test of the unit's user, capabilities and writable paths.
- [ ] 2.2 Git fetch with the pinned `git`, fixed arguments, `ls-remote` resolution, depth-1 fetch of one commit, private-address refusal, size and time limits, omitted ref resolution and refresh of the recorded branch. Verification: tests against a local fixture server for hooks, submodules, LFS pointers, a private address, an oversized repository and a slow one.
- [ ] 2.3 Share sources through a read-only bind, and `no_shares` on hosts without shares. Verification: VM tests with and without a share, including a symlink escape after registration.
- [ ] 2.4 Skill validation, front-matter reader and digest, with fixtures for every rule in design decision 5. Verification: unit tests, including that one refused skill leaves the rest of the source stored.
- [ ] 2.5 Content-addressed store with immutable objects, group-read access for `exos-incus` and durable pins for sources, plans, uncertain results, installations and saved manifests. Verification: race collection against planning, simulate restart and a 31-day refresh, then release all pins and verify the full 30-day grace period.

## 3. Core

- [ ] 3.1 `skills` context with `skill_sources` and `skills` tables, and `skills.sources.add|refresh|remove` as owner-only operations whose refusal for every other principal is journaled. Verification: tests including an owner grant naming `skills.*` given to an agent.
- [ ] 3.2 Extend the schema validator for bounded structured inputs and results. Extend #22 with a versioned install family, per-source cassettes, reversible aliases, private visibility scopes, atomic generations and authorized metadata in the maintained MCP result schema. Verification: search through a test gateway and through `exos-agent-gateway` shows the same skills for the same grants and none to an ungranted principal. Compare ranked and exact search before and after refresh, withdrawal, restart, a generation race and revocation. Validate metadata without schemas.
- [ ] 3.3 The `skills` input to `agents.provision`: resolution, refusals, binding into the plan digest, ordering before access and task, and failure reporting. Verification: tests for each refusal, the exact preview shared with macus#93, replaced UUIDs, overlapping mounts, a source refreshed after approval and an install failure leaving the task `not_run`.
- [ ] 3.4 `skill.<source>.<encoded_name>` execution for provisioned agents and plain containers, `skills.installed`, policy grants with allowed sources, and the instance-agent default. Verification: tests for each outcome and refusal in the spec.
- [ ] 3.5 Journal entries for fetches, refreshes and installs without file contents. Verification: journal tests and a log scan for skill content.
- [ ] 3.6 Implement `skills.sources.list` and paged `skills.list` under `skills.read`. Verification: read-only non-owner, redaction, 500 entries, byte limits, filtering, invalid and stale cursors and a caller missing the signed scope.

## 4. exos-incus delivery

- [ ] 4.1 Staged, verified write and no-replace rename through the confined launcher, the marker, serialization per folder, the deadline and staging cleanup. Verification: VM tests for `installed`, `unchanged`, all three conflicts, independent integrity and source states, denied verification, `invalid_target`, `denied_by_file_rule`, `store_corrupt`, a VM refused, a container stopped mid-write and `outcome_unknown` after a dropped reply with no second rename.
- [ ] 4.2 Isolate #13 subscription skill roots by instance UUID. Verification: VM tests of attach order, non-root UID/GID ownership, zero skills, sign-in, mount loss, container restart mount ordering, revocation (`EBUSY` cleanup + non-credential slot scrub), out-of-band deletion, slot reuse by a different holder, `slot_attached` refusal on copy/snapshot, and stripped copy/restore. Confirm no marker, staging data, hook or transcript reaches or survives on the slot.

- [ ] 4.3 Test #13’s combined plan with a profile and skills, changed resolution before dispatch, a mismatched active view, successful live install without a view change and a failed install before runner start. Verify no replay and task `not_run` on failure.

## 5. Hardware acceptance (isolated Macus appliance state, explicit opt-in)

- [ ] 5.1 Through Macus, add a git source and a share source, search for a skill as an explicitly scoped external agent, and provision pi with two skills and a task. Confirm pi discovers only those skills before the task starts, and that the journal records their digests.
- [ ] 5.2 Install a skill into a running Codex and a Claude Code agent and confirm each program discovers it. Refresh the source, confirm `skills.installed` reports `other`, and confirm a delegated agent without a grant cannot install a skill into itself.
