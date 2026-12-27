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

For a program using a ChatGPT or Claude subscription, ExOS SHALL keep its credential on a slot: a custom storage volume `agent-auth-slot-<slot-id>` created by `agents.slots.create` for one program and owned by the exact authenticated principal designated as owner by active ExOS policy (NEVER determined from descriptive principal names or `ExOS.Principal.kind/1`) who created it, prepared with the resolved agent user's UID/GID and mounted at the program's configuration directory (`CODEX_HOME` for Codex with `cli_auth_credentials_store = "file"`, `CLAUDE_CONFIG_DIR` for Claude Code) of at most one instance at a time under a unique `slot_lease_id`. `exos-assertion/1` SHALL remain unchanged: ExOS SHALL retain the verified caller as `requested_by`. Only the exact authenticated principal designated as owner by active ExOS policy SHALL hold owner authority for slot administration, binding changes, sign-in, post-restart resume and revocation; a bearer principal named `owner` without that exact policy designation SHALL gain zero owner authority. A designated owner principal SHALL always match its own slots; for external agent callers, ExOS SHALL resolve the slot owner exclusively from owner-managed policy bindings (`agents.slots.bindings.put` — accepting only the calling designated owner and refusing any attempt to bind an agent to another owner principal with `not_permitted` — `agents.slots.bindings.list`, `agents.slots.bindings.delete`), with no agent bound by default and with bindings NEVER conferring owner authority. ExOS SHALL lend a slot only to agents bound to the slot's owner, refusing unbound callers or callers bound to another owner principal with `no_free_slot`.

ExOS SHALL isolate any skill directory covered by the slot with storage private to the holder's instance UUID before running the program (including sign-in or an empty selection), verify that mount order survives container restarts, and refuse activation with `invalid_target` if isolation cannot be established. Skill files, markers and staging data SHALL stay off the reusable slot. In addition, after stopping the holder's process tree and detaching the slot on release, and again before attaching the slot to a new holder, ExOS SHALL retain ONLY pure credential files (`auth.json` for Codex; `.credentials.json` for Claude Code — NEVER mixed-purpose files such as `.claude.json`), validate each retained entry as a regular file without following links (`O_NOFOLLOW` / `lstat`), delete all other entries, and NEVER read, parse, copy or log credential bytes. If detach fails (even after force-stop), or if scrub fails or detects a non-regular or linked retained entry, ExOS SHALL transition the slot to `quarantined` and MUST NOT return it to the free pool or lend it again.

Both governed `exos-incus` operations and native `/1.0` (`exos-incus-gateway`, per `workload-providers`) SHALL refuse every direct operation on any `agent-auth-slot-*` custom storage volume by default (`slot_volume_reserved`) — including `/files`, `/sftp`, `/nbd`, direct or profile-derived attachment, rename, volume copy, volume snapshot, volume backup, volume export and delete; before attaching a slot to a container, ExOS SHALL first begin refusing ALL native HTTP `/1.0/instances/{name}/files` requests and ALL new native instance `/1.0/instances/{name}/sftp` upgrades on that container (`slot_attached`), THEN close any pre-existing native instance SFTP sessions, THEN attach the slot (continuing to refuse `/files` and `/sftp` while held, eliminating symlink bypasses and pre-attach races); the governed file launcher (`add-governed-instance-access`) SHALL enforce active slot mount paths as mandatory `no_access` exclusions regardless of broader file grants; both gateways SHALL refuse instance `copy` and `snapshot create` on any instance currently holding a slot with `slot_attached`; and both SHALL strip any `agent-auth-slot-*` disk device and UUID-private skill overlay from copied or restored instance configs. Owner-initiated native `/1.0/instances/{name}/exec` remains permitted as an accepted risk whose ordinary terminal stream is sealed normally under `workload-providers`. Startup reconciliation SHALL refuse to start any container referencing a slot it does not currently hold in ExOS's slot registry. ExOS SHALL release and scrub (or quarantine on failure) the slot when its holder is revoked or deleted (including out-of-band native container deletion observed by the Incus event follower), and SHALL refuse provisioning with `no_free_slot` when none is free.

`agents.sign_in.start` SHALL accept `{slot_id, holder_uuid, slot_lease_id}` from the owner's confirmation and SHALL atomically verify that the slot is currently leased to that exact `holder_uuid` and `slot_lease_id` before launching anything (refusing any reassignment or revocation with `lease_changed` and opening no PTY). It SHALL then verify the UUID-private skill overlay, start ONLY the verified official program's interactive login command (`codex login --device-auth`; `claude auth login` or `/login` — never a general shell and never `claude setup-token`) inside the holder with a PTY, bind a short-lived, single-use attach token in memory only to `{session_id, owner_principal, holder_instance_uuid, slot_id, slot_lease_id, expires_at}`, and return `{session_id, websocket_path: "/agents/sign-in/{session_id}/pty", token, expires_at}` once in the live response without storing the token in sealed journal content, durable execution results, recovery payloads, events or logs. Apex admission (`ExOS.Admission.Routes`) SHALL admit strictly `GET /agents/sign-in/{session_id}/pty` under context `agents` for the policy-designated owner holding scope `agents.sign_in` (returning `404 unknown_route` for any other `/agents/...` path). Clients SHALL pass the attach token in the `x-exos-sign-in-token` header (covered by `headers_sha256` per `gateway-assertions` and `ExOS.Assertion.Headers`, never in URLs); ExOS core SHALL atomically validate and consume the token against owner, holder UUID, slot lease, expiry and revocation before bridging raw PTY frames to `exos-incus` over the private provider socket, and SHALL disconnect immediately if revoked while connected. ExOS SHALL record metadata only for sensitive sign-in sessions and SHALL NOT seal, store, parse, log or broadcast PTY bytes on `/live` or activity topics.

ExOS SHALL learn a slot's state only from the program's own status command (`codex login status`, `claude auth status --json`), run at provisioning, on sign-in session close or `agents.sign_in.verify`, and after an authentication failure. ExOS SHALL emit `agents.sign_in_required` with the slot, program, account label, holder, `slot_lease_id` and reason (`never_signed_in`, `signed_out`, `auth_failed`, or `expiring_soon` ONLY when the status command reports an actual non-refreshable session expiry within seven days, never for short-lived auto-refreshing access tokens). When the status command confirms an authenticated subscription session, ExOS SHALL journal `agent_account_linked` (carrying slot, holder UUID and `slot_lease_id`, never a credential) and clear `agents.sign_in_required`. While a slot has no holder, ExOS SHALL report its cached `{state, last_checked_at, expires_at}` from the last holder check. ExOS SHALL NOT relay subscription traffic, read or copy subscription credentials, or copy credentials from outside the slot.

#### Scenario: Slot reuse does not transfer skills, hooks, `.claude.json` or transcripts

- **WHEN** an agent with skills, modified `settings.json` hooks, `.claude.json` MCP/trust entries, `CLAUDE.md` or `config.toml` overrides, and session transcripts under `projects/` or `sessions/` releases its slot and another instance borrows it without requesting skills
- **THEN** ExOS retains only the verified regular credential file (`auth.json` or `.credentials.json`, never following symlinks) and scrubs all other entries on release and before borrow without reading credential bytes
- **AND** provisioning writes fresh non-secret per-container config while the subscription sign-in remains active.

#### Scenario: Failed scrub or symlinked credential quarantines slot

- **WHEN** a holder replaces `.credentials.json` with a symbolic link or scrubbing fails during release
- **THEN** ExOS transitions the slot to `quarantined` and refuses to lend it to any subsequent instance.

#### Scenario: Isolation fails

- **WHEN** the private skill directory cannot be established
- **THEN** ExOS refuses activation with `invalid_target` before launching the program.

#### Scenario: Sign in once via admitted sensitive PTY WebSocket, reuse across containers

- **WHEN** the owner attaches via CLI or app to `GET /agents/sign-in/{session_id}/pty` with an owner assertion (`agents.sign_in` scope) and single-use `x-exos-sign-in-token` header, completes `codex login --device-auth`, revokes `codex-1`, and provisions `codex-2` in subscription mode
- **THEN** `codex-2` borrows slot 1 and Codex is already signed in
- **AND** wrong-owner, expired, replayed or non-owner agent attaches are refused, and revoking `codex-1` while attached disconnects the PTY immediately.

#### Scenario: One holder at a time

- **WHEN** slot 1 is held by `codex-1` and is the only Codex slot, and another Codex agent is provisioned in subscription mode
- **THEN** the plan is refused with `no_free_slot` before any step runs.

#### Scenario: Slot volume, holder `/files`, SFTP and governed launcher protect credentials

- **WHEN** any native or governed request attempts any direct operation on `agent-auth-slot-*` (`/files`, `/sftp`, `/nbd`, attach, profile-derived attach, rename, copy, snapshot, backup, export or delete), requests any native HTTP `/1.0/instances/codex-1/files` (including via a symlinked parent path) or `/1.0/instances/codex-1/sftp` while slot 1 is attaching or held (or held an SFTP session prior to attach), runs a governed file read under a broad `/**` grant targeting the slot path, or attempts instance `copy` or `snapshot create` on `codex-1` while it holds slot 1
- **THEN** native `/files` and `/sftp` refusal begins before pre-existing SFTP sessions are closed and before attach, governed launcher and native `/files` / `/sftp` / volume operations refuse with zero credential bytes returned or sealed via those routes
- **AND** restoring an older snapshot or copying a container never attaches an `agent-auth-slot-*` device or exposes any file from the slot.

#### Scenario: Owner cannot bind an agent to another owner's slots

- **WHEN** designated owner A calls `agents.slots.bindings.put` attempting to bind an external agent to designated owner B's slots
- **THEN** ExOS refuses with `not_permitted` and records no binding.

#### Scenario: Slot reassigned before sign-in start is refused

- **WHEN** the owner confirms sign-in for `{slot_id, holder_uuid: codex-1, slot_lease_id: lease-1}` and slot 1 is reassigned to `codex-2` (`lease-2`) before `agents.sign_in.start` executes
- **THEN** ExOS refuses with `lease_changed` and opens no PTY for `codex-2`.

#### Scenario: Out-of-band holder deletion releases and scrubs slot

- **WHEN** the owner deletes `codex-1` directly via native `incus delete` without running `agents.revoke`
- **THEN** ExOS's event follower observes the deletion, scrubs non-credential files from slot 1 and marks slot 1 free (or `quarantined` on failure) with its cached `last_checked_at` state.

#### Scenario: Sign-in attach token and PTY content are never kept

- **WHEN** the owner executes `agents.sign_in.start` and completes `claude auth login` over `GET /agents/sign-in/{session_id}/pty`
- **THEN** the journal records metadata only (session start, end, exit status and byte counts), while an ordinary `incus exec` terminal session continues to be sealed as control
- **AND** neither the single-use attach token nor any PTY byte appears in sealed journal content, durable execution results, recovery payloads, logs or `/live`.

#### Scenario: Signed out later without false expiry alerts

- **WHEN** the program's status command reports signed out at agent start or after an authentication failure
- **THEN** ExOS emits `agents.sign_in_required` naming the slot, holder, `slot_lease_id` and reason
- **AND** a short-lived auto-refreshing access token expiry alone does NOT emit `expiring_soon`.

#### Scenario: Unbound, foreign-owner or undesignated `owner` bearer refused

- **WHEN** an external agent with no ExOS slot binding (the default), an agent bound to another owner principal, or a bearer credential named `owner` not designated as owner by active ExOS policy requests subscription mode or calls an owner-only slot operation
- **THEN** subscription provisioning is refused with `no_free_slot`, owner-only operations are refused as not permitted, and `requested_by` preserves the verified caller principal.
