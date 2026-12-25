# model relay

## Purpose

Lets programs inside enabled instances use the owner's model providers without holding their keys, within budgets the owner sets, and lets subscription-only programs sign in without copying the owner's credentials.

## ADDED Requirements

### Requirement: Sealed provider keys

Core SHALL publish the agent gateway's X-Wing (ML-KEM-768 + X25519) public key at `GET /models/recipient`. `PUT /models/providers/{id}` SHALL accept a provider key only sealed to that key in the `exos-seal/1` envelope, bound to the provider ID, with the base URL, API kind, enabled models and prices. Core SHALL store and forward the ciphertext without the means to decrypt it. The gateway SHALL store the decrypted key encrypted with its systemd credential. No route, log, event or journal entry SHALL contain a key; the journal SHALL record its fingerprint.

#### Scenario: Key provisioned

- **WHEN** Macus provisions an Anthropic key sealed to the recipient key
- **THEN** the gateway can call Anthropic with it
- **AND** core's database and journal hold only ciphertext and a fingerprint.

#### Scenario: Unsealed key refused

- **WHEN** a provider key is sent in plaintext, sealed to another key, sealed for another provider ID, or sealed with a classical-only scheme
- **THEN** core refuses it with `invalid_sealed_key` and stores nothing.

#### Scenario: Provider removed

- **WHEN** `DELETE /models/providers/{id}` is accepted
- **THEN** the gateway deletes the key and relay requests for that provider fail with `provider_unavailable`.

### Requirement: Pass-through relay

Under `/llm/<provider-id>` the relay SHALL allow only POST to these exact suffixes for the registered API.

- Anthropic accepts `/v1/messages`.
- OpenAI accepts `/v1/responses` and `/v1/chat/completions`.
- OpenRouter, OpenAI-compatible and local providers accept `/v1/chat/completions`.

The relay SHALL reject other methods, paths, queries, method overrides and ambiguous encodings before admission, credential injection or upstream contact. It SHALL target only the registered provider, never follow redirects, replace the placeholder credential only after admission and stream replies without buffering. The relay SHALL NOT translate between provider APIs.

#### Scenario: Streamed reply

- **WHEN** Claude Code in an enabled instance streams a Messages request through `/llm/anthropic/v1/messages`
- **THEN** events reach the program as the provider sends them
- **AND** the program never receives the provider key.

#### Scenario: Wrong API for provider

- **WHEN** a request in one provider's API is sent to a provider of another API kind
- **THEN** the relay refuses the incompatible route with `404 not_found` before attaching a key.

#### Scenario: Calls beyond inference

- **WHEN** an instance requests a stored response, a management endpoint or a non-POST method on a permitted path
- **THEN** the relay returns `404 not_found` without requesting a reservation, attaching a key or opening an upstream connection.

### Requirement: Model grants and budgets

Before forwarding, the gateway SHALL obtain a reservation from `POST /models/admissions` for the principal, provider, model and output token limit. Core SHALL refuse with `model_not_granted` when the principal holds no grant for the model and `budget_exhausted` when its daily or total budget, in tokens or cost, is spent, and SHALL raise a waiting-for-owner notice for `budget_exhausted`. After the response the gateway SHALL report usage to `POST /models/usage`. Usage SHALL exceed a budget by at most the requests in flight when it ran out.

#### Scenario: Budget exhausted

- **WHEN** an agent's daily budget is spent and it sends another request
- **THEN** it receives `budget_exhausted` without the provider being called
- **AND** the owner sees a notice naming the agent and budget.

#### Scenario: Grant revoked

- **WHEN** the owner revokes an agent's model grant
- **THEN** its next relay request fails with `model_not_granted`.

### Requirement: Usage without content

The journal SHALL record, for each relayed request, the principal, provider, model, token counts, cost, duration and outcome. Prompts, replies and tool payloads SHALL NOT be stored, logged, emitted or journaled.

#### Scenario: Journal inspection

- **WHEN** the owner reads the journal entries for an agent's model calls
- **THEN** they show models, tokens and cost
- **AND** no prompt or reply text.

### Requirement: Owner-run model servers

For a provider registered as `local-<id>`, the gateway SHALL forward relay requests over guest-to-host vsock port 8447 to Macus, which forwards only to that provider's owner-registered URL, a loopback address or an address on the Mac's local network. The gateway SHALL hold at most the provider's `max_concurrency` requests in flight, queue the rest in arrival order until their deadline, and then refuse with `provider_busy`. Hosts without Macus SHALL refuse `local-` providers with `provider_unavailable`.

#### Scenario: Ollama on the Mac

- **WHEN** pi in an enabled instance uses provider `local-ollama`
- **THEN** its requests reach the owner's Ollama endpoint on the Mac through Macus.

#### Scenario: Model server on the network

- **WHEN** pi uses provider `local-spark`, registered as `http://spark.local:8000/v1` with `max_concurrency` 2, and three requests arrive together
- **THEN** two reach the server and the third waits, then proceeds when one finishes
- **AND** the instance has no route to `spark.local` itself.

### Requirement: Subscription sign-in slots

For a program using a ChatGPT or Claude subscription, ExOS SHALL keep its credential on a slot: a custom storage volume `agent-auth-slot-<slot-id>` created by `agents.slots.create` for one program and owned by the `person:` principal who created it, prepared with the resolved agent user's UID/GID and mounted at the program's configuration directory (`CODEX_HOME` for Codex with `cli_auth_credentials_store = "file"`, `CLAUDE_CONFIG_DIR` for Claude Code) of at most one instance at a time. ExOS SHALL resolve an external agent caller's verified owning person principal and lend a slot only to agents belonging to the slot's owner, refusing all other callers with `no_free_slot`.

ExOS SHALL isolate any skill directory covered by the slot with storage private to the holder's instance UUID before running the program (including sign-in or an empty selection), verify that mount order survives container restarts, and refuse activation with `invalid_target` if isolation cannot be established. Skill files, markers and staging data SHALL stay off the reusable slot. In addition, after stopping the holder's process tree and detaching the slot on release, and again before attaching the slot to a new holder, ExOS SHALL scrub every directory entry and subdirectory on the slot volume not in the program's qualified credential filename allowlist (`auth.json` for Codex; `.credentials.json` plus any minimal qualified account metadata file for Claude Code), operating on directory entries only and NEVER reading, parsing, copying or logging credential bytes.

Both governed `exos-incus` operations and native `/1.0` (`exos-incus-gateway`) SHALL refuse instance `copy` and `snapshot create` on any instance currently holding a slot with `slot_attached`, and SHALL strip any `agent-auth-slot-*` disk device and UUID-private skill overlay from copied or restored instance configs. Startup reconciliation SHALL refuse to start any container referencing a slot it does not currently hold in ExOS's slot registry. ExOS SHALL release and scrub the slot when its holder is revoked or deleted (including out-of-band native container deletion observed by the Incus event follower), and SHALL refuse provisioning with `no_free_slot` when none is free.

`agents.sign_in.start` SHALL verify the UUID-private skill overlay, start ONLY the verified official program's interactive login command (`codex login --device-auth`; `claude auth login` or `/login` — never a general shell and never `claude setup-token`) inside the holder with a PTY, and return a short-lived, single-use, owner-bound attach descriptor for an ExOS-owned sensitive PTY WebSocket (`GET /agents/sign-in/{session_id}/pty`). ExOS SHALL mark that session sensitive and SHALL NOT journal, seal, store, parse, log or broadcast its content on `/live` or activity topics; only start, end and exit metadata SHALL be journaled.

ExOS SHALL learn a slot's state only from the program's own status command (`codex login status`, `claude auth status --json`), run at provisioning, on sign-in session close or `agents.sign_in.verify`, and after an authentication failure. ExOS SHALL emit `agents.sign_in_required` with the slot, program, account label, holder and reason (`never_signed_in`, `signed_out`, `auth_failed`, or `expiring_soon` ONLY when the status command reports an actual non-refreshable session expiry within seven days, never for short-lived auto-refreshing access tokens). When the status command confirms an authenticated subscription session, ExOS SHALL journal `agent_account_linked` without credentials and clear `agents.sign_in_required`. While a slot has no holder, ExOS SHALL report its cached `{state, last_checked_at, expires_at}` from the last holder check. ExOS SHALL NOT relay subscription traffic, read or copy subscription credentials, or copy credentials from outside the slot.

#### Scenario: Slot reuse does not transfer skills, hooks or transcripts

- **WHEN** an agent with skills, modified `settings.json` hooks, `CLAUDE.md` or `config.toml` overrides, and session transcripts under `projects/` or `sessions/` releases its slot and another instance borrows it without requesting skills
- **THEN** ExOS scrubs all non-credential entries on release and before borrow without reading credential bytes
- **AND** the new holder sees none of the previous holder's skills, hooks, config overrides or transcripts, while the subscription sign-in remains active.

#### Scenario: Isolation fails

- **WHEN** the private skill directory cannot be established
- **THEN** ExOS refuses activation with `invalid_target` before launching the program.

#### Scenario: Sign in once via sensitive PTY WebSocket, reuse across containers

- **WHEN** the owner attaches via CLI or app to the `agents.sign_in.start` sensitive PTY WebSocket in `codex-1`, completes `codex login --device-auth`, revokes `codex-1`, and provisions `codex-2` in subscription mode
- **THEN** `codex-2` borrows slot 1 and Codex is already signed in
- **AND** no `agents.sign_in_required` is emitted.

#### Scenario: One holder at a time

- **WHEN** slot 1 is held by `codex-1` and is the only Codex slot, and another Codex agent is provisioned in subscription mode
- **THEN** the plan is refused with `no_free_slot` before any step runs.

#### Scenario: Copy and snapshot refused while held and stripped on restore

- **WHEN** the owner or an agent attempts `copy` or `snapshot create` on `codex-1` while it holds slot 1
- **THEN** both governed and native `/1.0` gateways refuse with `slot_attached`
- **AND** restoring an older snapshot or copying a container never attaches an `agent-auth-slot-*` device or exposes any file from the slot.

#### Scenario: Out-of-band holder deletion releases and scrubs slot

- **WHEN** the owner deletes `codex-1` directly via native `incus delete` without running `agents.revoke`
- **THEN** ExOS's event follower observes the deletion, scrubs non-credential files from slot 1 and marks slot 1 free with its cached `last_checked_at` state.

#### Scenario: Sign-in content is not kept

- **WHEN** the owner completes `claude auth login` over the `agents.sign_in.start` sensitive PTY WebSocket
- **THEN** the journal records the session's start, end and exit status only
- **AND** no PTY byte is stored, sealed, parsed, logged or sent on `/live`.

#### Scenario: Signed out later without false expiry alerts

- **WHEN** the program's status command reports signed out at agent start or after an authentication failure
- **THEN** ExOS emits `agents.sign_in_required` naming the slot, holder and reason
- **AND** a short-lived auto-refreshing access token expiry alone does NOT emit `expiring_soon`.

#### Scenario: Another person's slot

- **WHEN** an external agent bound to one person principal requests subscription mode and only another person's slots are free
- **THEN** the plan is refused with `no_free_slot`.
