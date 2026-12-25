# Design

## Context

ExOS core verifies gateway-signed assertions, evaluates policy per operation and journals every action (upmaru/exos#10, #12, #9). Gateways authenticate callers and serve MCP. Providers under `providers/` are separate Mix projects on Cowboy, reached over private Unix sockets with the `exos-provider/1` protocol (upmaru/exos#11).

This change adds a third kind of gateway for agents inside the host's own instances, a model relay so their programs can reach models without holding keys, and the operations that provision them.

```
agent in container ── http://127.0.0.1:7300 ──┐  (Incus proxy device, bind=instance)
                                              ▼
            /run/exos-agent-gateway/instances/<uuid>.sock
                          exos-agent-gateway
            /agent ◀──runner WebSocket──▶ task commands and events
              /mcp ──signed assertion──▶ ExOS core (/catalog, /executions)
              /llm ──admission/usage───▶ ExOS core (/models)
                   ──real key──────────▶ provider API (or vsock 8447 → Macus → Mac model)
```

## Goals

- An agent inside an enabled container reaches ExOS and its models without leaving the appliance.
- The instance is the identity. No secret is placed in the instance for MCP or relayed models.
- Core's contract stays the same: it verifies assertions, enforces policy and journals.
- Only the owner enables, grants and revokes instance agents.

## Non-Goals

- Serving MCP to anything outside the host.
- Exposing `/runtime`, `/live`, native `/1.0` or the Docker API to instances.
- Translating between model APIs.
- Relaying, reading, storing or copying subscription credentials, or the sign-in links and codes that produce them.
- Running Anthropic's Agent SDK, or any program other than the official CLI, on a subscription.
- Lending one person's subscription to another person's agents.
- Instance VMs (open question).

## Decisions

### 1. A separate gateway service, not MCP in core

`exos-agent-gateway` is a provider project under `providers/`, with its own release, Nix output, systemd unit, user and state directory. It uses Cowboy and Plug like the other providers.

- **Why not core:** containers run untrusted agent code. Keeping MCP and model traffic parsing in its own process keeps core's surface to REST and Channels for gateways, matching upmaru/exos#10.
- **Why not Macus:** a call from a container to a sibling resource would cross the VM boundary twice, and the appliance would have to vouch for the instance to Macus.

### 2. Per-instance channels are the identity

- The gateway creates `/run/exos-agent-gateway/instances/<instance-uuid>.sock` (mode 0660, group of the Incus daemon's proxy forkers only) before the device is attached.
- `agents.access.enable` adds the device `exos-agent` to the container: `type=proxy`, `bind=instance`, `listen=tcp:127.0.0.1:7300`, `connect=unix:/run/exos-agent-gateway/instances/<uuid>.sock`.
- A connection's socket path maps to the instance UUID, and the gateway checks the UUID still names `<project>/<name>` before each request. Rename, delete or re-create drops access.
- The gateway never accepts bearer tokens, cookies or client certificates. A request carrying one is served exactly as without it.
- VMs are refused with `unsupported_instance_type`, because Incus proxy devices that listen inside a VM work only in NAT mode on the instance address.

### 3. Signing limits

The gateway signs assertions with the same format as Macus (`define-gateway-assertions`), using its own key in the seed. The seed entry for it carries `principal_prefix: "instance:"` and a scope allowance. Core refuses its assertions with `principal_not_allowed` or `scope_not_allowed` otherwise. A leaked key can therefore never act as the owner or as Macus.

Each assertion carries the instance principal and the gateway's allowance. Core evaluates the principal's policy grants per operation as it does for every gateway.

### 4. Instance routes

- `/mcp`: Streamable HTTP with exactly `search` and `execute`. The gateway forwards to `POST /catalog/search` and `POST /executions` and may use tama-dex's tool definitions as data. It holds no index of its own.
- `/agent` accepts only a WebSocket upgrade from the enabled instance channel. Bind the runner session to the socket’s UUID and current connection generation. Deliver admitted tasks after readiness, return task events to core and fence stale connections on disconnect or revocation. `add-agent-delegation` defines recovery.
- `/llm/<provider-id>/...` serves only the inference routes below.
- Every other path returns `404 not_found` without contacting core.

### 5. Model relay: pass-through with sealed keys

- **Pass-through.** Each provider is reached in its own API: Anthropic Messages, OpenAI Responses and Chat Completions, OpenRouter, or an OpenAI-compatible endpoint. The relay never rewrites one API into another. Provisioning offers only program and model pairs that speak the provider's API.
- **Allowed inference requests.** Match the exact method and suffix after the registered provider ID. Allow only `POST /v1/messages` for Anthropic, `POST /v1/responses` and `POST /v1/chat/completions` for OpenAI, and `POST /v1/chat/completions` for OpenRouter, OpenAI-compatible and local providers. Narrow this list to the configured API. Reject other targets, queries, overrides and ambiguous encodings before admission or key use. Build the upstream request from the registered base and fixed operation path, accounting for any configured version prefix exactly once. Do not follow redirects. Add a key only after grant and budget admission.
- **Sealed keys.** Core publishes the gateway's X-Wing public key at `GET /models/recipient`, as `{"alg": "X-Wing", "key": <base64url>}`. X-Wing is a hybrid KEM that combines ML-KEM-768 with X25519 (`adopt-post-quantum-crypto`). Macus seals each provider key to it in the `exos-seal/1` envelope and sends `PUT /models/providers/{id}` with the ciphertext, base URL, enabled models and prices.
- **The `exos-seal/1` envelope.**
  - The sealer encapsulates to the recipient key with X-Wing.
  - It derives a 32-byte key with HKDF-SHA-256 from the shared secret. The info is `exos-seal/1`, a zero byte and the context, which is the provider ID.
  - It encrypts with AES-256-GCM under a random 12-byte nonce, with the context as associated data.
  - The envelope is `exos-seal/1.<encapsulation>.<nonce>.<ciphertext and tag>`, each part base64url.
  - Binding the provider ID means a sealed key cannot be moved to another provider. The gateway refuses any other version prefix or algorithm, so there is no classical fallback. Core stores and forwards the ciphertext but cannot read it. The gateway decrypts, then stores the key in its state directory encrypted with a systemd credential. The journal records a key fingerprint, never the key.
- **Admission and usage.** Before forwarding, the gateway calls `POST /models/admissions` with the principal, provider, model and the request's output token limit. Core checks the principal's model grant and budget and returns a reservation or `budget_exhausted`, `model_not_granted` or `provider_unavailable`. After the response, or after the stream's final usage event, the gateway reports `POST /models/usage` with tokens and cost. A budget may be exceeded by at most the request in flight.
- **Privacy.** Prompts, replies and tool payloads are never stored, logged or journaled. The journal gets model, token counts, cost, duration and outcome.
- **What the program sees.** A base URL such as `http://127.0.0.1:7300/llm/anthropic`, a model name and a fixed placeholder token. The relay replaces the placeholder with the real key.
- **Owner-run model servers.** For providers registered as `local-<id>` (Ollama or LM Studio on the Mac, or vLLM, llama.cpp or SGLang on a Mac Studio or DGX Spark on the owner's network), the gateway forwards over guest-to-host vsock port 8447 to Macus, which forwards only to that provider's owner-registered URL: a loopback address or an address on the Mac's local network. Instances never get a route to the owner's network, and nothing an agent sends can add or change a URL. This is Macus-only.
- **Concurrency per server.** Each provider has `max_concurrency` (default 2 for `local-` providers, unlimited for cloud APIs). The gateway queues requests beyond it in arrival order, up to the request's deadline, and reports `provider_busy` when the deadline passes. Macus applies the same limit as a backstop.

### 6. Subscription sign-in slots

ChatGPT and Claude plans issue no API key, so the relay cannot serve them. What the providers publish (read 2026-12-11) sets the rules:

- Anthropic allows "an end user ... signing in to the unmodified Claude Code binary with their own Claude subscription", documents interactive headless browser login with a pasted code, and finds no limit on machines. It forbids third-party developers to offer Claude.ai login, to route requests through plan credentials for their users, or to "collect, store, or intermediate Claude.ai credentials or session tokens"; requires the binary to be unmodified; points Agent SDK use to API keys; and says plan limits assume "ordinary, individual usage" (code.claude.com/docs/en/legal-and-compliance, /authentication). Note: `claude setup-token` prints a token to stdout for an environment variable without saving `.credentials.json` to disk, so slot sign-in uses interactive OAuth login (`claude auth login` / `/login`) rather than `claude setup-token`.
- OpenAI documents ChatGPT sign-in for the Codex CLI, `codex login --device-auth` for remote machines (enabled by the owner in ChatGPT security settings), and treats `~/.codex/auth.json` as a password whose tokens refresh in use. It recommends API keys for automation and warns against sharing one `auth.json` across machines or concurrent jobs (learn.chatgpt.com/docs/auth, /codex/auth/ci-cd-auth).

So:

- **Slots and Linux config paths.** The owner creates a slot per program and account (`agents.slots.create`, for example "Codex · slot 1"). A slot is a custom storage volume `agent-auth-slot-<slot-id>` owned by the resolved `toolchain.agent.user` UID/GID (`initial.uid`/`initial.gid` or host-prepared ownership before attach) and mounted at the program's configuration directory so POSIX atomic `rename()` during token refresh works natively:
  - **Codex:** mounted at `CODEX_HOME` (`~/.codex`), with `CODEX_HOME` set and `cli_auth_credentials_store = "file"` configured so tokens always write to `auth.json` rather than falling back to a desktop keyring.
  - **Claude Code:** mounted at `CLAUDE_CONFIG_DIR` (`~/.claude`), with `CLAUDE_CONFIG_DIR` explicitly set to that absolute path in the container environment so account and credential files stay inside the slot volume rather than splitting across `~/.claude.json` outside it.
  - Deleting the slot deletes the volume and with it the sign-in.
- **Instance skills stay private, pure-credential scrub, and quarantine.** When the configuration volume covers a skill directory, attach the slot first and overlay that directory with storage bound to the instance UUID before any program launch, including sign-in, even for an empty selection. Verify the mount order survives container restarts, and refuse activation with `invalid_target` if isolation fails. No skill files, staging data or markers may reach the slot. In addition, because the configuration directory also holds session transcripts (`projects/`, `sessions/`, `history.jsonl`), caches and executable/mixed-purpose configuration (`settings.json`, `.claude.json`, `hooks/`, `CLAUDE.md`, `commands/`, `agents/`, `config.toml`, `instructions.md`), ExOS retains **only** pure credential files on the slot volume (`auth.json` for Codex; `.credentials.json` for Claude Code) and MUST NOT allowlist mixed-purpose files such as `.claude.json` (which also stores MCP servers and project trust decisions); provisioning instead writes fresh, non-secret per-container configuration (including clean `.claude.json` / `config.toml` settings) after attach. Scrubbing runs both **on release** (after stopping the holder's task/agent process tree and detaching the private skill mount and slot, before marking the slot free) and **before attaching** to the next holder. Scrubbing validates every retained entry without following links (`O_NOFOLLOW` / `lstat`) as a regular file, deletes all other entries, and never reads, parses, copies or logs credential bytes. If detaching fails (even after force-stop), or if scrubbing fails or finds a non-regular/symlinked retained entry, ExOS moves the slot to **`quarantined`** (never returning it to the free pool or lending it again) and surfaces the failure until the owner inspects or deletes it.
- **One holder at a time, volume reservation, and copy/snapshot/delete enforcement.** Provisioning in subscription mode borrows a free slot for that program under a unique `slot_lease_id` and attaches it to the agent's container. ExOS records the holder and lease and never attaches a slot to a second instance. Because Incus allows both instance-level and direct volume operations:
  - Both governed `exos-incus` operations and native `/1.0` (`exos-incus-gateway`) **reserve every `agent-auth-slot-*` custom storage volume** (`slot_volume_reserved`), refusing direct volume attachment, profile-derived attachment (creating or editing profiles referencing a slot volume), volume copy, volume snapshot, volume backup and volume export.
  - Both governed `exos-incus` and native `/1.0` refuse instance `copy` and `snapshot create` while a slot is attached (`slot_attached`), requiring `agents.revoke` first.
  - As belt-and-suspenders protection, both `exos-incus` and `exos-incus-gateway` strip any `agent-auth-slot-*` disk device (and UUID-private skill overlay) from copied or restored instance configs, and startup reconciliation refuses to start any container whose `devices` or profiles reference a slot it does not currently hold in ExOS's slot registry.
  - Revoking the agent stops the container's agent and task process tree before detaching the private skill mount and then the slot (force-stopping the container if the mount returns `EBUSY`), scrubs the slot, and releases it (or quarantines it if detach or scrub fails). ExOS's Incus event follower also reconciles out-of-band native container deletion by scrubbing and releasing (or quarantining) any slot held by that instance UUID so slots cannot leak permanently. With no free slot, provisioning is refused with `no_free_slot`. Parallel subscription agents need one slot each, signed in once.
- **Admitted ExOS-owned sensitive PTY WebSocket for sign-in.** `agents.sign_in.start` (owner-only, accepting `{slot}` or `{instance}` for a current holder) launches **only** the verified official login command from the pinned view (`codex login --device-auth`; `claude auth login` or `/login` — never a general shell) inside the bound holder container with a PTY, after verifying the UUID-private skill overlay is active. Core stores a short-lived, single-use attach token **in memory only** (never in SQLite, sealed journal content, durable execution results, recovery payloads, events or logs) bound to `{session_id, owner_principal, holder_instance_uuid, slot_id, slot_lease_id, expires_at}`, and returns `{session_id, websocket_path: "/agents/sign-in/{session_id}/pty", token, expires_at}` once in the live response (recording metadata only in the execution journal per `execution-journal`). Apex admission (`ExOS.Admission.Routes`) adds `agents` to `@contexts`, admitting strictly `GET /agents/sign-in/{session_id}/pty` as a WebSocket upgrade for the designated owner holding scope `agents.sign_in` (every other `/agents/...` path returns `404 unknown_route`). The client passes the attach token in the `x-exos-sign-in-token` request header (covered by `headers_sha256`, never in the URL/query string). On upgrade, ExOS core atomically validates and consumes the single-use token against `{owner_principal, holder_instance_uuid, slot_id, slot_lease_id, not expired, not revoked}` and bridges raw binary PTY I/O and resize frames over the private provider Unix socket to `exos-incus`'s `/provider/sign-in/{session_id}/pty` WebSocket, disconnecting immediately if the holder or slot lease is revoked while connected. Any owner client — `macus agents sign-in` CLI, `Macus.app`, Omacus on Linux, or central Opsmaru — attaches without requiring native `/1.0` Incus access or a desktop GUI. Per `workload-providers`, sensitive sign-in PTY streams are normatively exempt from stream sealing: only open, close, owner principal, slot ID, holder UUID, exit status and byte counts are journaled, and zero PTY bytes reach sealed content, logs or `/live`.
- **Status checks, completion and cached idle state.** ExOS learns a slot's state only from the program's own status command (`codex login status`, `claude auth status --json`), run at provisioning (step 7), when a sign-in session closes (or when the owner triggers `agents.sign_in.verify`), and after an authentication failure during a task. When the status adapter confirms an authenticated subscription session, ExOS journals `agent_account_linked` (with slot, holder UUID, slot lease ID and program, never a credential), clears `agents.sign_in_required`, and triggers reauthorized resume for any matching waiting plan. Because OAuth access tokens auto-refresh every few hours while refresh tokens are opaque/long-lived, ExOS emits `agents.sign_in_required` with `reason: "expiring_soon"` **only** when the status command reports an actual non-refreshable session expiry within seven days; otherwise `expires_at` is `null` and sign-in is requested on `never_signed_in`, `signed_out` or `auth_failed`. Because status commands require a mounted running container, ExOS caches `{state, last_checked_at, expires_at}` from the last holder check and serves that cached state with `last_checked_at` while a slot is unattached (`holder: null`).
- **Ordinary, own use, trusted person binding, budgets and egress.** A slot belongs to the `person:` principal who created it. `exos-assertion/1` is unchanged (no new assertion claims): ExOS retains the authenticated caller as `requested_by` and resolves its owning `person:` principal exclusively from an owner-managed, trusted ExOS policy binding (`principal -> owning_person`). A person binding scopes subscription slot borrowing only and **never** confers owner authority (`agents.slots.*`, `agents.sign_in.*`, `agents.revoke`, policy mutations). An unbound caller or a caller bound to a different person is refused with `no_free_slot`. Subscription mode is for the owner's own interactive and owner-approved per-task work; unattended, parallel or heavy runs use API keys through the relay. Subscription traffic goes straight from the program to the provider, never through the relay, so provisioning writes no relay base URL or placeholder API key (`ANTHROPIC_API_KEY`, `ANTHROPIC_BASE_URL`, `OPENAI_API_KEY`, `OPENAI_BASE_URL`), attaches no relay model grant, and refuses any non-null relay `budget` with `unsupported_for_subscription`. When governed instance egress (`add-governed-instance-egress`) is enabled, subscription-mode `agents.provision` and `agents.sign_in.start` bind the program's required provider host grants (auth and inference domains qualified in task 1.3) into the approval preview and plan digest so direct login and inference work through `HTTPS_PROXY`. Enabling subscription slot reuse is gated on completing the provider-terms review (task 1.4).

### 7. Agent views and provisioning

- [ExOS #24](https://github.com/upmaru/exos/pull/24) owns the versioned catalogue and Nix view. The common base boots independently of the store and provides a gated runner hook. Resolve the agent even without a `toolchain` input. Bind the base fingerprint or adoption UUID and the resolved `toolchain` (profile name and digest when present, nixpkgs revision, architecture, resolved attributes, closure path, attach method (`view_mount`), required builds and grants) with its `agent` record (catalogue version, program and exact version, executable path and SHA-256, user, home and skill root) to the preview, digest and journal. Keep that record with the bound instance.
- Use unmodified official releases from the read-only view for sign-in, status and tasks. Claude Code follows the same path. Require a matching upstream SHA-256, a qualified loader, preserved authentication methods and review of [Anthropic’s product conditions](https://code.claude.com/docs/en/legal-and-compliance) before enabling it. Never fetch latest or run an installer in the guest.
- Prepare all steps under the caller’s grants, including standalone mount checks, subscription egress host grants when governed egress is active, and task admission. Recheck at dispatch. Refuse a changed resolution before effects. Refuse a name collision or UUID mismatch. Verify that the worktree cannot mask the view, hook, slot or skill root.
- **Order owned here.** Create or adopt a stopped container, attach the resolved view, start the container with the runner held, scrub and attach any subscription slot under a unique `slot_lease_id` (with resolved user UID/GID ownership) and isolate its skill root, write mode-appropriate non-secret configuration (relay URL and placeholder key in relay mode; `CLAUDE_CONFIG_DIR` / `CODEX_HOME`, fresh clean `.claude.json` / `config.toml` and no relay URL or placeholder key in subscription mode), install the approved skills, enable access and attach the model grant (relay mode) or provider egress grants (subscription mode with governed egress, tagged with this execution ID), check sign-in, attach any approved worktree, then start the runner and wait for readiness before dispatching the initial task. Bind a new instance by creation receipt. If a borrowed slot reports signed out or unknown at step 7, ExOS durably parks the execution in `waiting_for_sign_in` with a bounded deadline (default 30 minutes, surviving restarts), emits `agents.sign_in_required` carrying `{slot_id, holder_uuid, slot_lease_id}`, and holds steps 8–9 until `agent_account_linked` is confirmed for that exact lease. Before resuming steps 8–9, ExOS atomically re-verifies the original execution state (`waiting_for_sign_in`), original approval and plan digest, current caller grants, mount authorization, egress policy, bound instance UUID, active view, slot isolation and current `slot_lease_id`, and transitions atomically out of `waiting_for_sign_in` so duplicate completions never dispatch twice and a delayed sign-in after revoke or reassignment never resumes the wrong task. On deadline expiry (`sign_in_timeout`), explicit cancellation/revocation, or failed resume reauthorization (`reauthorization_failed`), ExOS marks the execution terminal with the initial task `not_run`, disables agent access, detaches/scrubs/releases (or quarantines) the slot, and releases **only** the egress grants added by this execution (leaving pre-existing grants on adopted instances intact). Require the mount receipt when requested. On failure after borrowing a slot, report earlier effects (including the held slot so the owner can revoke/release it) and the failed step. Recover by execution ID without replaying dispatched work.
- A future **workspace manifest** (roadmap phase 6) will reference the base identity, the full toolchain resolution including the agent, ordered `{source, name, revision, digest}` skill pins and the worktree mount (source reference, path and access mode). It excludes credentials and slot contents. A mount reference does not snapshot mutable files. Saving and restoring manifests is separate work.
- **Optional skills.** [ExOS #23](https://github.com/upmaru/exos/pull/23) owns resolution, policy, delivery and retention. Advertise the optional `skills` input only with that extension. Bind its ordered `{source, name, revision, digest}` entries to the same preview and plan digest shown by [Macus #87](https://github.com/upmaru/macus/pull/87) and [#93](https://github.com/upmaru/macus/pull/93). Install on the running, UUID-bound container after slot isolation and before enabling access. When the caller omits skills, provisioning needs no skill provider. A requested install that fails leaves earlier receipts visible and the initial task `not_run`.
- `requested_by` records which principal asked. Instance agents are shown with that lineage.

### 8. Baseline policy for instance agents

- Only the owner can grant `instance:` principals anything, including enabling access.
- Provisioned agents don't hold `agents.provision`, so agents cannot spawn agents unless the owner grants it.
- Instance agents may request approvals, but never grant them, and never change policy.
- Reading their own instance needs no approval. Stopping, deleting or restoring their own instance needs the owner's approval.
- Other instances follow the same baseline as external agents.

## Risks

- **Keys on the appliance.** Provider keys now rest in the appliance. Mitigation: sealed in transit through core, encrypted at rest with a systemd credential, readable only by the gateway's user; revocation in Macus deletes them.
- **Container vsock access.** If a container could open guest vsock to the Mac, it might reach Macus's local-model bridge directly. Mitigation: Macus forwards only to owner-registered URLs; containers are denied `AF_VSOCK` by seccomp; qualify in task 1.2.
- **Shared identity.** Several agents in one instance share its principal. Per-process identity would mean trusting the container.
- **The agent can read its slot (and adopted-container exposure).** The program in the holder needs its credential, so any code running inside that container can read the mounted slot file. Adopting an existing container in subscription mode therefore exposes the borrowed slot credential to any pre-existing files, scripts or state in that container. Mitigation: slots are lent only to agents bound to the owning person in ExOS policy, one at a time; the approval preview prominently flags subscription-mode adoption of an existing container; ExOS scrubs all non-credential files (retaining only verified regular credential files, never mixed-purpose `.claude.json`) on release and pre-borrow and quarantines on failure; and API-key agents hold no credential at all.
- **Terms change.** Providers may change what subscriptions allow. Mitigation: subscription mode is optional per program and API-key mode needs no change; the rules above cite the pages they rest on.
- **Status output and OAuth expiry semantics.** Programs may change their status commands or expose only short-lived access-token expiry rather than refresh-token expiry. Mitigation: per-program status adapters with fixture tests (task 1.3); an unreadable status is reported as unknown, never as signed in, and `expiring_soon` triggers only on real non-refreshable session expiry.
- **Proxy compatibility for subscription logins.** Direct OAuth login or streaming inference may fail if a CLI ignores `HTTPS_PROXY` under governed egress. Mitigation: qualify both binaries through the egress proxy in task 1.3 before enabling subscription mode on egress-governed instances.

## Migration

Nothing changes for existing gateways. Hosts without the agent gateway enabled behave as before. Enabling it adds a seed entry, a unit and the `models` context.

## Open Questions

- An entry point for instance VMs.
- Whether OpenRouter-style aggregators need per-model price feeds or owner-entered prices only.
- Whether unattended use of a subscription by an instance agent (`claude -p` or `codex exec` started by ExOS) counts as ordinary individual use. Until the providers say so, ExOS starts subscription programs only interactively or for tasks the owner approves one at a time.
- Registering Macus in OpenAI's "Sign in with ChatGPT" program, the documented route for an app to run `codex app-server` on a user's plan in a self-hosted VM.
- Whether an owner-granted standing rule (for example "Claude may provision pi on local models") belongs in `add-agent-provisioning` or a later policy change.
