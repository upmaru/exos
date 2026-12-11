# model relay

## Purpose

Lets programs inside enabled instances use the owner's model providers without holding their keys, within budgets the owner sets, and lets subscription-only programs sign in without copying the owner's credentials.

## ADDED Requirements

### Requirement: Sealed provider keys

Core SHALL publish the agent gateway's X25519 public key at `GET /models/recipient`. `PUT /models/providers/{id}` SHALL accept a provider key only sealed to that key, with the base URL, API kind, enabled models and prices. Core SHALL store and forward the ciphertext without the means to decrypt it. The gateway SHALL store the decrypted key encrypted with its systemd credential. No route, log, event or journal entry SHALL contain a key; the journal SHALL record its fingerprint.

#### Scenario: Key provisioned

- **WHEN** Macus provisions an Anthropic key sealed to the recipient key
- **THEN** the gateway can call Anthropic with it
- **AND** core's database and journal hold only ciphertext and a fingerprint.

#### Scenario: Unsealed key refused

- **WHEN** a provider key is sent in plaintext or sealed to another key
- **THEN** core refuses it with `invalid_sealed_key` and stores nothing.

#### Scenario: Provider removed

- **WHEN** `DELETE /models/providers/{id}` is accepted
- **THEN** the gateway deletes the key and relay requests for that provider fail with `provider_unavailable`.

### Requirement: Pass-through relay

`/llm/<provider-id>/...` SHALL forward requests in the provider's own API, replacing the placeholder credential with the provider key, and SHALL stream responses back without buffering. The relay SHALL NOT translate between provider APIs.

#### Scenario: Streamed reply

- **WHEN** Claude Code in an enabled instance streams a Messages request through `/llm/anthropic`
- **THEN** events reach the program as the provider sends them
- **AND** the program never receives the provider key.

#### Scenario: Wrong API for provider

- **WHEN** a request in one provider's API is sent to a provider of another API kind
- **THEN** the relay forwards it unchanged and returns the provider's own error.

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

### Requirement: Mac-hosted models

For a provider registered as `local-<id>`, the gateway SHALL forward relay requests over guest-to-host vsock port 8447 to Macus, which forwards only to that provider's owner-configured loopback endpoint. Hosts without Macus SHALL refuse `local-` providers with `provider_unavailable`.

#### Scenario: Ollama on the Mac

- **WHEN** pi in an enabled instance uses provider `local-ollama`
- **THEN** its requests reach the owner's Ollama endpoint on the Mac through Macus.

### Requirement: Subscription sign-in in the instance

For a program using a ChatGPT or Claude subscription, ExOS SHALL keep its credential on the custom storage volume `agent-auth-<instance-uuid>` mounted at the program's configuration directory, so instance snapshots, copies, exports and published images do not include it. `agents.sign_in.start` SHALL run the program's own login in a named terminal session in the instance and emit `agents.sign_in_required` with the instance, program, account kind, verification URL, user code or "finish in terminal", and expiry. The verification URL's host SHALL be on the program's allowlist. ExOS SHALL NOT relay, read out or copy subscription tokens, and SHALL NOT copy credentials from outside the instance.

#### Scenario: Codex with ChatGPT

- **WHEN** `agents.sign_in.start` runs for Codex in subscription mode
- **THEN** the owner receives `agents.sign_in_required` with an OpenAI verification URL and user code
- **AND** after the owner approves on that site, ExOS journals `agent_account_linked` without any token.

#### Scenario: Planted link refused

- **WHEN** the login session prints a verification URL whose host is not on the program's allowlist
- **THEN** ExOS refuses with `sign_in_url_not_allowed` and surfaces nothing to the owner.

#### Scenario: Snapshot excludes the credential

- **WHEN** the owner snapshots or publishes an image from a signed-in agent instance
- **THEN** the snapshot or image contains no file from `agent-auth-<instance-uuid>`.

#### Scenario: Signed out later

- **WHEN** the program's status check reports signed out at agent start or after an authentication failure exit
- **THEN** ExOS emits a new `agents.sign_in_required`.
