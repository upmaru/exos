# Proposal

## Why

Today an agent reaches ExOS only from outside: Codex, Claude Code or pi run on the owner's Mac, call Macus `/mcp`, and Macus signs each request for ExOS. The owner also wants agents that live **inside** an instance, provisioned on request, working next to the code they change.

Routing those agents through Macus would send every call from a container out of the appliance to the Mac and back, and would need the appliance to vouch for the instance to Macus. Model calls would make the same round trip. A local gateway avoids both: the appliance already knows which instance a connection comes from because it attached the channel.

The coding programs also need model access. API keys must never enter an instance, where snapshots, copies and published images would carry them. ChatGPT and Claude subscriptions give no API key at all, so they need their own path.

## What Changes

- **`exos-agent-gateway`, a local gateway for the host's own instances.** A separate provider project and systemd unit with its own user and key. It listens only on per-instance Unix sockets, has no TCP listener and no hostname, and is not in the router's configuration. Each enabled container reaches it at `http://127.0.0.1:7300` through an Incus proxy device. The socket a request arrives on is the caller's identity: `instance:<project>/<name>`, bound to the instance UUID.
- **It is a gateway, not a second core.** It serves MCP `search` and `execute` by forwarding to core's `POST /catalog/search` and `POST /executions`, signing assertions like Macus. Core accepts its assertions only for `instance:` principals and within the scopes the seed allows it. Policy, approvals and the journal are unchanged.
- **Runner channel.** The runner opens `/agent` as a WebSocket on the enabled instance channel for readiness, task delivery and events.
- **A model relay on the same socket.** `/llm/<provider-id>/...` forwards only allowed inference requests in each provider’s own API and adds the real key after admission. Macus seals provider keys to the agent gateway's public key, so core never sees them. Core admits each model request against the agent's model grant and budget and records usage, never prompts or replies. Model servers the owner runs, on the Mac or elsewhere on their network (a Mac Studio, a DGX Spark), are reached through Macus over a guest-to-host vsock port, with a per-server concurrency limit.
- **Subscription sign-in slots.** Codex on a ChatGPT plan and Claude Code on a Claude plan sign in with the official program's own interactive login, completed by the owner over an ExOS-owned sensitive PTY WebSocket from either a CLI or a desktop client. The credential lives on a slot: a custom storage volume that outlives containers and is lent to one agent container at a time, so the owner signs in once per slot rather than once per container. ExOS isolates instance skills privately, scrubs non-credential files on release and before borrow without reading credential bytes, and refuses snapshot/copy while a slot is held (and strips slot devices on copy/restore). ExOS and gateways never read, store, copy or forward the credential, the sign-in link or its code, and subscription traffic never passes the relay. This follows the providers' published terms (see design decision 6).
- **Agent provisioning.** `agents.provision` creates or adopts a stopped container, attaches [ExOS #24](https://github.com/upmaru/exos/pull/24)’s pinned read-only Nix view with the agent and any requested tools, boots with the runner held, attaches and isolates any subscription slot, installs any approved skills, enables agent access, attaches a model grant (relay mode) or checks sign-in (subscription mode), attaches an optional worktree mount, and starts the runner as one approved plan. External agents can independently operate plain containers through governed Incus operations while the instance gateway is disabled. Instance agents start with a narrow baseline: they cannot provision other agents, grant approvals or change policy.
- **Optional instance skills.** [ExOS #23](https://github.com/upmaru/exos/pull/23) extends this plan with an approved selection of skills installed before agent access. Base pi delegation works without a skill provider. Subscription slots carry sign-in state across holders and exclude instance skills.

## Capabilities

### New Capabilities

- `agent-gateway`: the local agent gateway, its per-instance channels, identity, signing limits and MCP surface.
- `model-relay`: model providers, sealed keys, model grants, budgets, usage, local Mac models and subscription sign-in slots.
- `agent-provisioning`: agent views, the `agents.*` operations, the instance-agent baseline policy and revocation.

### Modified Capabilities

None in main specs. upmaru/exos#10 narrows its gateway-only requirement to ExOS core and names the local agent gateway as a configured gateway.

## Impact

- **Prerequisites:** upmaru/exos#10 (gateway-only core, as narrowed), upmaru/exos#11 (provider projects, provider protocol, router), upmaru/exos#12 (gateway assertions and seed), upmaru/exos#5 (governed Incus providers and policy) and upmaru/exos#9 (execution journal). Agent provisioning requires the catalogue, base and attachment primitives from upmaru/exos#24.
- **Macus:** `add-model-providers` registers providers, seals keys and bridges Mac-hosted models; `add-agent-provisioning` surfaces `agents.*` to external agents and shows sign-in requests to the owner.
- **Opsmaru:** provisions keys and grants the same way. Its hosts get local model calls without a round trip to central.
- **Nix:** `services.exos.agentGateway`, the common agent base and runner hook, and a NixOS VM test with an enabled container.
- **Security:** provider keys now rest on the appliance, encrypted and readable only by the agent gateway's user.
