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

For a program using a ChatGPT or Claude subscription, ExOS SHALL keep its credential on a slot: a custom storage volume `agent-auth-slot-<slot-id>` created by `agents.slots.create` for one program and owned by the person principal who created it, mounted at the program's configuration directory of at most one instance at a time. ExOS SHALL lend a slot only to agents of the principal that owns it, SHALL release it when its holder is revoked or deleted, SHALL NOT attach it to a copy or on snapshot restore, and SHALL refuse provisioning with `no_free_slot` when none is free. `agents.sign_in.start` SHALL open an interactive session in the holder running the official program's own login for the owner to complete. ExOS SHALL mark that session sensitive and SHALL NOT journal, store, parse or forward its content. ExOS SHALL learn a slot's state only from the program's own status command, and SHALL emit `agents.sign_in_required` with the slot, program, account label, holder and reason when it reports signed out or an expiry within seven days. ExOS SHALL NOT relay subscription traffic, read or copy subscription credentials, or copy credentials from outside the slot.

When a slot covers a skill directory, ExOS SHALL isolate it with storage private to the holder’s instance UUID before running the program, even for sign-in or an empty selection. Skill files, markers and staging data SHALL stay off the reusable slot.

#### Scenario: Slot reuse does not transfer skills

- **WHEN** an agent with skills releases its slot and another instance borrows it without requesting skills
- **THEN** the new holder sees none of the previous holder’s skills.

#### Scenario: Isolation fails

- **WHEN** the private skill directory cannot be established
- **THEN** ExOS refuses activation with `invalid_target` before launching the program.

#### Scenario: Sign in once, reuse across containers

- **WHEN** the owner signs in Codex on slot 1 in `codex-1`, then revokes `codex-1` and provisions `codex-2` in subscription mode
- **THEN** `codex-2` borrows slot 1 and Codex is already signed in
- **AND** no `agents.sign_in_required` is emitted.

#### Scenario: One holder at a time

- **WHEN** slot 1 is held by `codex-1` and the only Codex slot, and another Codex agent is provisioned in subscription mode
- **THEN** the plan is refused with `no_free_slot` before any step runs.

#### Scenario: Copy and snapshot do not carry the slot

- **WHEN** the owner copies `codex-1`, publishes an image from it, or restores one of its snapshots after the slot was released
- **THEN** the copy, image or restored instance has no slot attached and contains no file from the slot.

#### Scenario: Sign-in content is not kept

- **WHEN** the owner runs `claude setup-token` in a sign-in session
- **THEN** the journal records the session's start and end only
- **AND** no part of its output is stored, parsed or sent to Macus.

#### Scenario: Signed out later

- **WHEN** the program's status command reports signed out at agent start or after an authentication failure
- **THEN** ExOS emits `agents.sign_in_required` naming the slot and its holder.

#### Scenario: Another person's slot

- **WHEN** an agent provisioned by one person principal requests subscription mode and only another person's slots are free
- **THEN** the plan is refused with `no_free_slot`.
