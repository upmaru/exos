# workload router

## Purpose

Defines `exos-router`, the appliance-internal router that admits every gateway request and sends it to ExOS core or a provider.

## ADDED Requirements

### Requirement: Router built from enabled providers

NixOS SHALL build `exos-router`'s Caddy configuration into the store from the enabled providers. Each provider module SHALL declare one hostname label and its socket. A duplicate label SHALL fail the build. The router SHALL run with no admin listener and no persisted configuration, so a running system cannot change its routes. The router SHALL be a separate service from the ingress Caddy and SHALL share no configuration, state or admin socket with it.

#### Scenario: Enabling a provider adds its host

- **WHEN** an operator enables `exos-containers-gateway` and switches to the new generation
- **THEN** the router serves `docker.<domain>` from that provider's socket
- **AND** disabling the provider removes the route in the following generation.

#### Scenario: Duplicate hostname label

- **WHEN** two enabled provider modules declare the label `incus`
- **THEN** the NixOS build fails, naming both providers.

#### Scenario: Runtime route change attempted

- **WHEN** any process tries to change the router's routes while it runs
- **THEN** no admin endpoint exists to accept the change and the routes stay as built.

#### Scenario: Broken preview route

- **WHEN** the ingress Caddy fails to load a preview route
- **THEN** the router keeps serving `incus.<domain>`, `docker.<domain>` and ExOS core.

### Requirement: Host routing

The router SHALL listen on `/run/exos-router/router.sock` and route by the request's host: each provider label under the configured domain to that provider's socket, and every other host to ExOS core's Phoenix endpoint. ExOS core's Phoenix application SHALL serve only ExOS contexts and SHALL NOT serve Incus or Docker routes. The router SHALL forward only the provider's routed protocol to a provider and SHALL refuse requests for `/provider/` paths on any host.

#### Scenario: Native Incus request

- **WHEN** an admitted request for `GET /1.0/instances` arrives with host `incus.macus.internal`
- **THEN** the router forwards it to `exos-incus-gateway` unchanged.

#### Scenario: Provider protocol from outside

- **WHEN** a request for `/provider/submissions` arrives on any host
- **THEN** the router refuses it with `404` and nothing reaches a provider.

#### Scenario: ExOS context

- **WHEN** an admitted request for `POST /executions` arrives with host `macus.internal`
- **THEN** the router forwards it to ExOS core.

### Requirement: Admission before forwarding

The router SHALL forward no request until ExOS core's `GET /admission` accepts it under [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). Core SHALL enforce the host scope and append a `routed_request` journal entry before accepting. Core SHALL refuse if the journal cannot append.

#### Scenario: Valid owner request

- **WHEN** the gateway sends an owner's `docker ps` with a fresh assertion bound to `GET /containers/json` on `docker.macus.internal`
- **THEN** core journals the request and accepts it
- **AND** the router forwards it with the verified principal and journal sequence.

#### Scenario: Missing or forged assertion

- **WHEN** a request arrives without an assertion, or with one signed by an unknown key
- **THEN** the router returns `401` with a typed error and nothing reaches a provider.

#### Scenario: Replayed assertion

- **WHEN** an assertion whose unique ID core has already accepted arrives again
- **THEN** core refuses it as a replay.

#### Scenario: Assertion bound to another request

- **WHEN** an assertion bound to `GET /1.0/instances` accompanies `DELETE /1.0/instances/web`
- **THEN** core refuses it and records the refusal without request contents.

#### Scenario: Agent reaches for native Incus

- **WHEN** an agent principal's assertion arrives for `incus.macus.internal`
- **THEN** core refuses it for lacking `incus.native`.

#### Scenario: Journal full

- **WHEN** the journal cannot append the admission entry
- **THEN** core refuses the request and the router returns `503` with `journal_unavailable`.

### Requirement: Streamed bodies and integrity

The router SHALL forward chunked request bodies and trailers without buffering and SHALL flush responses immediately. A provider SHALL stage an uploaded body, hash it as it arrives and commit it only after verifying the signed trailers against the received bytes and original assertion under `gateway-assertions`. A mismatch, a truncated body or a missing trailer SHALL discard the staged bytes with no effect.

#### Scenario: Large build context

- **WHEN** an owner runs `docker build` with a 5 GiB context
- **THEN** the body reaches `exos-containers-gateway` as it is sent without being held in the router
- **AND** the build starts only after the trailer digest matches.

#### Scenario: Truncated upload

- **WHEN** the connection drops partway through an image import
- **THEN** the provider discards the staged bytes, no image is created and the outcome records the failure.

#### Scenario: Digest mismatch

- **WHEN** the received bytes do not match the signed trailer digest
- **THEN** the provider discards them and returns a typed `body_integrity` error.

### Requirement: Upgraded connections

The router SHALL pass WebSocket and hijacked upgrades through unchanged, including Incus exec, console and operation WebSockets and Docker attach and exec. Core SHALL record the opening and closing of each upgraded connection. When the principal's access is revoked or its native fingerprint is untrusted, its open upgraded connections SHALL be closed.

#### Scenario: Interactive exec

- **WHEN** an owner runs `incus exec web -- bash`
- **THEN** the exec and control WebSockets pass through the router to `exos-incus-gateway` and stay open for the session.

#### Scenario: Fingerprint revoked mid-session

- **WHEN** the owner revokes the client certificate of an open `docker attach` or `incus console` session
- **THEN** that connection closes and the journal records why.

### Requirement: No bypass and outage

Every router path SHALL require admission before reaching a provider or Incus. If core is unreachable, the router SHALL return `503` with `exos_unavailable` on every host. Workloads SHALL keep running. Recovery SHALL use appliance operations without fallback. Macus SHALL test the apex in stage 1, add Docker in stage 2 and add native Incus in stage 3. At final cutover every workload path SHALL require admission.

#### Scenario: Core stops during stage 1

- **WHEN** core stops after an approved create has started a container
- **THEN** the apex refuses workload requests, the container keeps running and Macus can recover through its host runtime
- **AND** after restart new admissions succeed, the journal records the gap and subscriptions resume without replaying the create

#### Scenario: Core stops during stage 2

- **WHEN** core stops after Docker has switched to the router
- **THEN** Docker and apex requests fail with `503 exos_unavailable` at the router and neither reaches a provider

#### Scenario: Core crashed

- **WHEN** stage 3 routes native Incus, ExOS core is stopped and an owner runs `incus list`
- **THEN** the client receives `exos_unavailable`
- **AND** running instances and containers keep running.

#### Scenario: Runtime upgrade while core is down

- **WHEN** the owner upgrades the Macus runtime while ExOS core is down
- **THEN** the upgrade reads instance names from the guest helper's read-only inventory endpoint before and after
- **AND** that endpoint refuses every other request without contacting Incus.

#### Scenario: Recovery after a bad release

- **WHEN** an ExOS release fails to start and the operator rolls the appliance back to the previous NixOS generation
- **THEN** ExOS core starts, the router admits requests again and no workload was stopped or changed.
