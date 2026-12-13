# Tasks

Start after upmaru/exos#10, #11, #12, #5 and #9 supply gateway-only core, provider projects and the router, gateway assertions, governed Incus operations and the journal. Portable checks are unit tests and NixOS VM tests. Hardware acceptance runs on isolated Macus appliance state and is recorded separately.

First release (`add-agent-delegation`, design decision 7): 1.1, 1.2, 2.1 to 2.4, 3.1 to 3.3, and 4.1 and 4.2 for pi only. Sign-in slots (1.3, 1.4, 3.4), the Codex and Claude Code views and acceptance 4.3 follow.

## 1. Qualification

- [ ] 1.1 Qualify the per-instance channel in a NixOS VM test: an Incus proxy device with `bind=instance`, `listen=tcp:127.0.0.1:7300` and a Unix `connect` reaches a test socket, other containers cannot reach it, and removing the device closes connections. Verification: VM test record, including the refusal for an instance VM.
- [ ] 1.2 Qualify container isolation from guest vsock: a container cannot open `AF_VSOCK` under the profile ExOS applies. Verification: VM test that the socket call fails.
- [ ] 1.3 Qualify slots and status adapters: attach one custom volume to one container at a time, check `incus copy`, snapshot restore and image publish carry no slot, and capture `codex login status` and `claude auth status` output as fixtures. Verification: VM test record and fixture tests, including an unreadable status reported as unknown. Verify private skill roots before sign-in, fail closed on a missing mount and reuse the slot in a second instance without exposing the first holder’s files.
- [ ] 1.4 Re-read the providers' terms pages cited in design decision 6 and record any change before implementing task 3.4. Verification: a dated note in the change.

## 2. Agent gateway

- [ ] 2.1 Create `providers/exos-agent-gateway` with per-instance sockets, identity from the socket, UUID checks and `404` for unknown paths. Verification: tests for ignored bearer tokens, renamed and re-created instances, and closing sessions on disable.
- [ ] 2.2 Add the seed entry with `principal_prefix` and scope allowance, and core's refusals. Verification: core tests for `principal_not_allowed` and `scope_not_allowed`, both journaled.
- [ ] 2.3 Serve `/mcp` with `search` and `execute` forwarding to core. Verification: the same search returns the same visible operations through Macus and through the agent gateway for the same principal's grants; `exos_unavailable` when core is stopped. Test `/agent` upgrade, readiness, one pi task and its events, stale connection rejection on revocation and refusals for unrelated paths.
- [ ] 2.4 Add `services.exos.agentGateway` to Nix. Verification: a VM test that the router configuration has no agent gateway route and no TCP listener exists.

## 3. Model relay

- [ ] 3.1 Add the `models` context to core: the X-Wing recipient key, `exos-seal/1` sealed providers, grants, admissions and usage. Publish seal test vectors for Macus. Verification: tests for unsealed keys, a key sealed for another provider, a classical seal, missing grants, exhausted budgets, and that core's database holds only ciphertext.
- [ ] 3.2 Add the relay to the agent gateway with streaming pass-through for Anthropic, OpenAI and OpenAI-compatible APIs. Verification: fixture upstreams for streamed and non-streamed replies, placeholder replacement after admission and no prompt text in logs or journal. Test the method and path allowlist per API, wrong APIs, stored resources, management paths, ambiguous paths, overrides and redirects, including zero credential use on refusal.
- [ ] 3.3 Forward `local-` providers over vsock 8447 with `max_concurrency` queuing. Verification: VM test with a stub host listener, a queued and a `provider_busy` request, and a refusal on a host without Macus.
- [ ] 3.4 Add sign-in slots: `agents.slots.create`/`delete`, borrowing and release, sensitive sign-in sessions, status checks, `agents.sign_in_required` and `agent_account_linked`. Verification: tests for `no_free_slot`, another person's slot, release on revoke and delete, a copy and restore without the slot, and a journal with no sign-in session content.

## 4. Provisioning

- [ ] 4.1 Qualify #24’s common base, gated hook and agent-only views. Verify the pinned program, digest, user, skill root, configured URLs and absence of secrets. For Claude Code test upstream byte equality, loader support, product conditions and built-in sign-in without an installer.
- [ ] 4.2 Add `agents.provision`, `agents.access.enable`/`disable` and `agents.revoke` as governed operations with the baseline policy. Verification: tests for every baseline refusal, `incompatible_model`, a failed step, and `requested_by`. For pi, verify #24’s implicit and explicit toolchain grants, rejection of a changed resolution or running adoption, stopped attach before boot, runner held through all prerequisites, one grant-checked plan, create/adopt identity binding, mount before initial task dispatch, no start on mount failure, and recovery without duplicate task delivery. Test base pi without a skills provider and reject unsupported selections before dispatch. With an exos#23 fixture, verify the ordered preview and plan digest, install before access and no task on install failure.
- [ ] 4.3 On isolated Macus appliance state, provision pi on a relayed model and Codex on a ChatGPT subscription, sign in slot 1 from the Terminal, run a task in each through MCP, revoke Codex, provision a second Codex agent and confirm it starts signed in without inheriting the first holder’s skills. Verification: hardware acceptance record with journal entries, usage and no sign-in content.
