# Design

## Context

ExOS core verifies gateway-signed assertions, evaluates policy per operation and journals every action (upmaru/exos#10, #12, #9). Gateways authenticate callers and serve MCP. Providers under `providers/` are separate Mix projects on Cowboy, reached over private Unix sockets with the `exos-provider/1` protocol (upmaru/exos#11).

This change adds a third kind of gateway for agents inside the host's own instances, a model relay so their programs can reach models without holding keys, and the operations that provision them.

```
agent in container ── http://127.0.0.1:7300 ──┐  (Incus proxy device, bind=instance)
                                              ▼
            /run/exos-agent-gateway/instances/<uuid>.sock
                          exos-agent-gateway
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
- Relaying subscription OAuth tokens.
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

### 4. Only `/mcp` and `/llm`

- `/mcp`: Streamable HTTP with exactly `search` and `execute`. The gateway forwards to `POST /catalog/search` and `POST /executions` and may use tama-dex's tool definitions as data. It holds no index of its own.
- `/llm/<provider-id>/...`: the model relay.
- Every other path returns `404 not_found` without contacting core.

### 5. Model relay: pass-through with sealed keys

- **Pass-through.** Each provider is reached in its own API: Anthropic Messages, OpenAI Responses and Chat Completions, OpenRouter, or an OpenAI-compatible endpoint. The relay never rewrites one API into another. Provisioning offers only program and model pairs that speak the provider's API.
- **Sealed keys.** Core publishes the gateway's X25519 public key at `GET /models/recipient`. Macus seals each provider key to it and sends `PUT /models/providers/{id}` with the ciphertext, base URL, enabled models and prices. Core stores and forwards the ciphertext but cannot read it. The gateway decrypts, then stores the key in its state directory encrypted with a systemd credential. The journal records a key fingerprint, never the key.
- **Admission and usage.** Before forwarding, the gateway calls `POST /models/admissions` with the principal, provider, model and the request's output token limit. Core checks the principal's model grant and budget and returns a reservation or `budget_exhausted`, `model_not_granted` or `provider_unavailable`. After the response, or after the stream's final usage event, the gateway reports `POST /models/usage` with tokens and cost. A budget may be exceeded by at most the request in flight.
- **Privacy.** Prompts, replies and tool payloads are never stored, logged or journaled. The journal gets model, token counts, cost, duration and outcome.
- **What the program sees.** A base URL such as `http://127.0.0.1:7300/llm/anthropic`, a model name and a fixed placeholder token. The relay replaces the placeholder with the real key.
- **Mac-hosted models.** For providers registered as `local-<id>`, the gateway forwards over guest-to-host vsock port 8447 to Macus, which forwards only to the owner-configured loopback endpoint. This is Macus-only.

### 6. Subscription accounts stay in the instance

ChatGPT and Claude subscriptions issue no API key. Their OAuth credentials belong to a person, and refresh tokens rotate: a copy of the Mac's `~/.codex/auth.json` or Claude credentials would break the original and spread a personal credential. So:

- **Storage.** A per-instance custom storage volume `agent-auth-<instance-uuid>` is mounted at the program's configuration directory (`~/.codex`, `~/.claude`). Instance snapshots, copies, exports and published images do not include custom volumes. Unlinking or revoking deletes the volume.
- **Sign-in.** `agents.sign_in.start` runs the program's own login in a named terminal session in the instance: `codex login --device-auth` for Codex, Claude Code's login for Claude Code. ExOS reads the verification URL and user code from that session and emits `agents.sign_in_required` with the instance, program, account kind, URL, code (or "finish in terminal" when the program asks for a pasted code) and expiry.
- **Allowlisted hosts.** The URL's host must be on the program's allowlist (OpenAI's auth hosts for Codex; Anthropic and claude.ai hosts for Claude Code). Any other URL is refused with `sign_in_url_not_allowed` and not surfaced, so an agent cannot plant a phishing link.
- **Linked state.** On success ExOS runs the program's own status check and journals `agent_account_linked` with program and account kind, never a token. When the status check reports signed out, at agent start or after the program exits with an authentication failure, ExOS emits a new `agents.sign_in_required`.

### 7. Agent images and provisioning

- `exos-agent/pi`, `exos-agent/codex` and `exos-agent/claude-code` are Nix-built images with the program installed and only non-secret configuration: MCP URL `http://127.0.0.1:7300/mcp`, model base URL and model name, written at provisioning.
- `agents.provision` is one plan: create the instance (or adopt an existing container), create the auth volume for subscription mode, enable access, attach the model grant, then start sign-in for subscription mode. A refused or failed step leaves earlier steps in place and reports them, like any plan.
- `requested_by` records which principal asked. Instance agents are shown with that lineage.

### 8. Baseline policy for instance agents

- Only the owner can grant `instance:` principals anything, including enabling access.
- Provisioned agents don't hold `agents.provision`, so agents cannot spawn agents unless the owner grants it.
- Instance agents may request approvals, but never grant them, and never change policy.
- Reading their own instance needs no approval. Stopping, deleting or restoring their own instance needs the owner's approval.
- Other instances follow the same baseline as external agents.

## Risks

- **Keys on the appliance.** Provider keys now rest in the appliance. Mitigation: sealed in transit through core, encrypted at rest with a systemd credential, readable only by the gateway's user; revocation in Macus deletes them.
- **Container vsock access.** If a container could open guest vsock to the Mac, it might reach Macus's local-model bridge directly. Mitigation: Macus forwards only to owner-configured loopback endpoints; containers are denied `AF_VSOCK` by seccomp; qualify in task 1.2.
- **Shared identity.** Several agents in one instance share its principal. Per-process identity would mean trusting the container.
- **Login output parsing.** Programs may change their login output. Mitigation: per-program adapters with fixture tests, and the "finish in terminal" fallback.

## Migration

Nothing changes for existing gateways. Hosts without the agent gateway enabled behave as before. Enabling it adds a seed entry, a unit and the `models` context.

## Open Questions

- An entry point for instance VMs.
- Whether OpenRouter-style aggregators need per-model price feeds or owner-entered prices only.
- Whether an owner-granted standing rule (for example "Claude may provision pi on local models") belongs in `add-agent-provisioning` or a later policy change.
