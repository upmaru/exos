# Tasks

Start after upmaru/exos#10, #11, #12, #5 and #9 supply gateway-only core, provider projects and the router, gateway assertions, governed Incus operations and the journal. Portable checks are unit tests and NixOS VM tests. Hardware acceptance runs on isolated Macus appliance state and is recorded separately.

## 1. Qualification

- [ ] 1.1 Qualify the per-instance channel in a NixOS VM test: an Incus proxy device with `bind=instance`, `listen=tcp:127.0.0.1:7300` and a Unix `connect` reaches a test socket, other containers cannot reach it, and removing the device closes connections. Verification: VM test record, including the refusal for an instance VM.
- [ ] 1.2 Qualify container isolation from guest vsock: a container cannot open `AF_VSOCK` under the profile ExOS applies. Verification: VM test that the socket call fails.
- [ ] 1.3 Qualify the login adapters: capture `codex login --device-auth` and Claude Code's login output as fixtures and parse URL, code and expiry. Verification: fixture tests, including an off-allowlist URL.

## 2. Agent gateway

- [ ] 2.1 Create `providers/exos-agent-gateway` with per-instance sockets, identity from the socket, UUID checks and `404` for unknown paths. Verification: tests for ignored bearer tokens, renamed and re-created instances, and closing sessions on disable.
- [ ] 2.2 Add the seed entry with `principal_prefix` and scope allowance, and core's refusals. Verification: core tests for `principal_not_allowed` and `scope_not_allowed`, both journaled.
- [ ] 2.3 Serve `/mcp` with `search` and `execute` forwarding to core. Verification: the same search returns the same visible operations through Macus and through the agent gateway for the same principal's grants; `exos_unavailable` when core is stopped.
- [ ] 2.4 Add `services.exos.agentGateway` to Nix. Verification: a VM test that the router configuration has no agent gateway route and no TCP listener exists.

## 3. Model relay

- [ ] 3.1 Add the `models` context to core: recipient key, sealed providers, grants, admissions and usage. Verification: tests for unsealed keys, missing grants, exhausted budgets and that core's database holds only ciphertext.
- [ ] 3.2 Add the relay to the agent gateway with streaming pass-through for Anthropic, OpenAI and OpenAI-compatible APIs. Verification: fixture upstreams for streamed and non-streamed replies, placeholder replacement, and that no prompt text appears in logs or journal.
- [ ] 3.3 Forward `local-` providers over vsock 8447. Verification: VM test with a stub host listener; refusal on a host without Macus.
- [ ] 3.4 Add subscription sign-in: auth volume, `agents.sign_in.start`, allowlists, `agents.sign_in_required` and `agent_account_linked`. Verification: fixture tests, and a VM test that a snapshot and a published image omit the volume.

## 4. Provisioning

- [ ] 4.1 Build the three agent images with Nix. Verification: image inspection finds no secret and the configured URLs.
- [ ] 4.2 Add `agents.provision`, `agents.access.enable`/`disable` and `agents.revoke` as governed operations with the baseline policy. Verification: tests for every baseline refusal, `incompatible_model`, a failed step, and `requested_by`.
- [ ] 4.3 On isolated Macus appliance state, provision pi on a relayed model and Codex on a ChatGPT subscription, run a task in each through MCP, then revoke both. Verification: hardware acceptance record with journal entries and usage.
