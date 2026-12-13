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

- Anthropic allows "an end user ... signing in to the unmodified Claude Code binary with their own Claude subscription", documents browser login with a pasted code and `claude setup-token` for machines without a browser, and finds no limit on machines. It forbids third-party developers to offer Claude.ai login, to route requests through plan credentials for their users, or to "collect, store, or intermediate Claude.ai credentials or session tokens"; requires the binary to be unmodified; points Agent SDK use to API keys; and says plan limits assume "ordinary, individual usage" (code.claude.com/docs/en/legal-and-compliance, /authentication).
- OpenAI documents ChatGPT sign-in for the Codex CLI, `codex login --device-auth` for remote machines (enabled by the owner in ChatGPT security settings), and treats `~/.codex/auth.json` as a password whose tokens refresh in use. It recommends API keys for automation and warns against sharing one `auth.json` across machines or concurrent jobs (learn.chatgpt.com/docs/auth, /codex/auth/ci-cd-auth).

So:

- **Slots.** The owner creates a slot per program and account (`agents.slots.create`, for example "Codex · slot 1"). A slot is a custom storage volume `agent-auth-slot-<slot-id>` mounted at the program's configuration directory (`~/.codex`, `~/.claude`). It is not part of any instance, so instance snapshots, copies, exports and published images never include it. Deleting the slot deletes the volume and with it the sign-in.
- **Instance skills stay private.** When the configuration volume covers a skill directory, attach the slot first and overlay that directory with storage bound to the instance UUID before any program launch, including sign-in. Do this even for an empty selection. Refuse activation with `invalid_target` if isolation fails. Stop the program before detaching the private directory and then the slot. No skill files, staging data or markers may reach the slot.
- **One holder at a time.** Provisioning in subscription mode borrows a free slot for that program and attaches it to the agent's container. ExOS records the holder and never attaches a slot to a second instance. Revoking the agent or deleting its instance releases the slot. Copying the holder yields a copy without the slot, and restoring a snapshot never reattaches one. With no free slot, provisioning is refused with `no_free_slot`. Parallel subscription agents need one slot each, signed in once.
- **The owner signs in, ExOS stays out of it.** `agents.sign_in.start` opens an interactive session in the holder running the official program's own login (`codex login --device-auth`; Claude Code's `/login` or, at the owner's choice, `claude setup-token`). The owner attaches to it from the Terminal and completes it in their own browser. ExOS passes the session's bytes like any terminal session, marks it sensitive so its content is never journaled or kept, and never parses the link, code or token.
- **Status only.** ExOS learns a slot's state only from the program's own status command (`codex login status`, `claude auth status`). When it reports signed out, at agent start or after an authentication failure, or reports an expiry within seven days, ExOS emits `agents.sign_in_required` with the slot, program, account label, holder and reason. `agent_account_linked` is journaled with the slot and program, never a credential.
- **Ordinary, own use.** A slot belongs to the person principal who created it and is lent only to that person's own agents. Subscription mode is for the owner's own interactive and light scripted work. Unattended, parallel or heavy runs use API keys through the relay, as both providers recommend for automation. Subscription traffic goes straight from the program to the provider, never through the relay.

### 7. Agent views and provisioning

- [ExOS #24](https://github.com/upmaru/exos/pull/24) owns the versioned catalogue and Nix view. The common base boots independently of the store and provides a gated runner hook. Resolve the agent even without a `toolchain` input. Bind the base fingerprint or adoption UUID and the resolved `toolchain` (profile name and digest when present, nixpkgs revision, architecture, resolved attributes, closure path, attach method (`view_mount`), required builds and grants) with its `agent` record (catalogue version, program and exact version, executable path and SHA-256, user, home and skill root) to the preview, digest and journal. Keep that record with the bound instance.
- Use unmodified official releases from the read-only view for sign-in, status and tasks. Claude Code follows the same path. Require a matching upstream SHA-256, a qualified loader, preserved authentication methods and review of [Anthropic’s product conditions](https://code.claude.com/docs/en/legal-and-compliance) before enabling it. Never fetch latest or run an installer in the guest.
- Prepare all steps under the caller’s grants, including standalone mount checks and task admission for relayed pi. Recheck at dispatch. Refuse a changed resolution before effects. Refuse a name collision or UUID mismatch. Verify that the worktree cannot mask the view, hook, slot or skill root.
- **Order owned here.** Create or adopt a stopped container, attach the resolved view, start the container with the runner held, attach any subscription slot and isolate its skill root, install the approved skills, enable access and attach the model grant, check sign-in, attach any approved worktree, then start the runner and wait for readiness before dispatching the initial task. Bind a new instance by creation receipt. A signed-out slot raises `agents.sign_in_required` and gates launch. Require the mount receipt when requested. On failure report earlier effects and the failed step. Recover by execution ID without replaying dispatched work.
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
- **The agent can read its slot.** The program in the holder needs its credential, so an agent in that container can read it. Mitigation: slots are lent only to the owner's own agents, one at a time; API-key agents hold no credential at all.
- **Terms change.** Providers may change what subscriptions allow. Mitigation: subscription mode is optional per program and API-key mode needs no change; the rules above cite the pages they rest on.
- **Status output changes.** Programs may change their status commands. Mitigation: per-program status adapters with fixture tests; an unreadable status is reported as unknown, never as signed in.

## Migration

Nothing changes for existing gateways. Hosts without the agent gateway enabled behave as before. Enabling it adds a seed entry, a unit and the `models` context.

## Open Questions

- An entry point for instance VMs.
- Whether OpenRouter-style aggregators need per-model price feeds or owner-entered prices only.
- Whether unattended use of a subscription by an instance agent (`claude -p` or `codex exec` started by ExOS) counts as ordinary individual use. Until the providers say so, ExOS starts subscription programs only interactively or for tasks the owner approves one at a time.
- Registering Macus in OpenAI's "Sign in with ChatGPT" program, the documented route for an app to run `codex app-server` on a user's plan in a self-hosted VM.
- Whether an owner-granted standing rule (for example "Claude may provision pi on local models") belongs in `add-agent-provisioning` or a later policy change.
