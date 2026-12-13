# Tasks

Start after upmaru/exos#11, #12, #5, #9, #13 and #7 supply provider projects, gateway assertions, governed Incus operations and policy, the journal, `agents.provision` with agent images, and the confined launcher with file rules. Portable checks are unit tests and NixOS VM tests. Hardware acceptance runs on isolated Macus appliance state and is recorded separately.

## 1. Qualification

- [ ] 1.1 For the image versions of pi, Codex and Claude Code, confirm in a container which user-level folders each program discovers skills from, including `<home>/.agents/skills`, and record each image's home, user and folder in its manifest. Verification: a dated record and a fixture per program; correct the design's folder table if it differs.
- [ ] 1.2 Confirm the confined launcher can create folders, write files with mode and owner, read a marker and rename a folder without replacing an existing one, under kernel file rules. Verification: VM test record, including a refused replace and a denied write.
- [ ] 1.3 Measure generating and loading one source document of 500 skills with 1024-character descriptions, and searching it. Verification: recorded size and timings, and profile validation in tests.

## 2. exos-skills provider

- [ ] 2.1 Create `providers/exos-skills` on Cowboy with its `exos-provider/1` socket, Nix module and systemd sandbox. Verification: VM test of the unit's user, capabilities and writable paths.
- [ ] 2.2 Git fetch with the pinned `git`, fixed arguments, `ls-remote` resolution, depth-1 fetch of one commit, private-address refusal, size and time limits. Verification: tests against a local fixture server for hooks, submodules, LFS pointers, a private address, an oversized repository and a slow one.
- [ ] 2.3 Share sources through a read-only bind, and `no_shares` on hosts without shares. Verification: VM test with and without a share.
- [ ] 2.4 Skill validation, front-matter reader and digest, with fixtures for every rule in design decision 5. Verification: unit tests, including that one refused skill leaves the rest of the source stored.
- [ ] 2.5 Content-addressed store with immutable objects, group-read access for `exos-incus` and removal of unreferenced objects after 30 days. Verification: tests for concurrent fetches of the same content and for removal.

## 3. Core

- [ ] 3.1 `skills` context with `skill_sources` and `skills` tables, and `skills.sources.add|refresh|remove|list` as owner-only operations whose refusal for every other principal is journaled. Verification: tests including an owner grant naming `skills.*` given to an agent.
- [ ] 3.2 Generated catalogue documents, one per source, loaded in one transaction on every change, with visibility by grant and source. Verification: search through a test gateway and through `exos-agent-gateway` shows the same skills for the same grants and none to an ungranted principal.
- [ ] 3.3 The `skills` input to `agents.provision`: resolution, refusals, binding into the plan digest, ordering before access and task, and failure reporting. Verification: tests for each refusal, a source refreshed after approval and an install failure leaving the task `not_run`.
- [ ] 3.4 `skill.<source>.<name>` execution for provisioned agents and plain containers, `skills.installed`, policy grants with allowed sources, and the instance-agent default. Verification: tests for each outcome and refusal in the spec.
- [ ] 3.5 Journal entries for fetches, refreshes and installs without file contents. Verification: journal tests and a log scan for skill content.

## 4. exos-incus delivery

- [ ] 4.1 Staged, verified write and no-replace rename through the confined launcher, the marker, serialization per folder, the deadline and staging cleanup. Verification: VM tests for `installed`, `unchanged`, both conflicts, `invalid_target`, `denied_by_file_rule`, `store_corrupt`, a VM refused, a container stopped mid-write and `outcome_unknown` after a dropped reply with no second rename.

## 5. Hardware acceptance (isolated Macus appliance state, explicit opt-in)

- [ ] 5.1 Through Macus, add a git source and a share source, search for a skill as an external agent, and provision pi with two skills and a task. Confirm pi discovers only those skills before the task starts, and that the journal records their digests.
- [ ] 5.2 Install a skill into a running Codex and a Claude Code agent and confirm each program discovers it. Refresh the source, confirm `skills.installed` reports `other`, and confirm a delegated agent without a grant cannot install a skill into itself.
