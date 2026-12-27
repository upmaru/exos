# workload providers

## Purpose

Defines the native Incus and Docker providers, how routed traffic is journaled, the live workload Channels and the ingress certificate authority.

## ADDED Requirements

### Requirement: Native Incus provider

`exos-incus-gateway` SHALL serve native Incus `/1.0` using the `:opsmaru_incus` native gateway and SHALL preserve routes, queries, ETags, errors, operation identity, streaming and upgrade semantics, subject to slot custody reservations when `add-agent-gateway` subscription sign-in slots are enabled: `exos-incus-gateway` SHALL refuse every direct operation on any `agent-auth-slot-*` custom storage volume by default (including `/files`, `/sftp`, `/nbd`, direct or profile-derived attachment, rename, copy, snapshot, backup, export and delete) with `slot_volume_reserved`; SHALL begin refusing all native HTTP `/1.0/instances/{name}/files` requests and all new `/1.0/instances/{name}/sftp` upgrades on a container with `slot_attached` **before** closing pre-existing instance SFTP sessions and attaching a slot, and SHALL continue refusing them while the slot is held (eliminating symlink bypasses on `/files` and pre-attach SFTP races); SHALL refuse instance `copy` and `snapshot create` on a slot holder with `slot_attached`; and SHALL strip any `agent-auth-slot-*` disk device and UUID-private skill overlay on copy or snapshot restore. Owner-initiated native `/1.0/instances/{name}/exec` remains permitted and its ordinary terminal stream stays sealed under `Routed traffic journaled` (an accepted risk documented in `add-agent-gateway`; only sensitive sign-in PTY sessions on `GET /agents/sign-in/{session_id}/pty` are exempt from sealing). It SHALL run under its own user with access to `incus.sock` and no TLS client credential. Its trust store, enrollment tokens and trusted certificates SHALL be held in ExOS core's repository and keyed by the TLS client-certificate fingerprint carried in the admitted assertion. An untrusted fingerprint SHALL receive Incus's own untrusted response.

#### Scenario: Slot volume, holder `/files`, and instance SFTP refused on native `/1.0`

- **WHEN** an owner native `/1.0` client requests `/files`, `/sftp`, `/nbd`, backup, export or profile attachment on `agent-auth-slot-*`, requests `/1.0/instances/codex-1/files` (including via a symlinked parent path) while slot 1 is attaching or held, or opens `/1.0/instances/codex-1/sftp` while slot 1 is attaching or held (or had an SFTP session open prior to attach)
- **THEN** `exos-incus-gateway` begins refusing new `/files` and `/sftp` requests first, closes pre-existing SFTP sessions before slot attach, and refuses with `slot_volume_reserved` or `slot_attached` so no credential bytes are read or sealed via those routes.

#### Scenario: Owner enrolls the Incus CLI

- **WHEN** the owner runs `incus remote add macus https://incus.macus.internal` with a valid enrollment token
- **THEN** the fingerprint from the assertion is added to the ExOS trust store
- **AND** later requests from that certificate are trusted.

#### Scenario: Untrusted certificate

- **WHEN** a request arrives whose fingerprint is not trusted
- **THEN** the provider returns Incus's untrusted response and performs no workload request.

#### Scenario: Existing trust imported

- **WHEN** stage 3 switches native `/1.0` from the gateway to ExOS
- **THEN** fingerprints trusted by the gateway before the switch are imported and keep working without re-enrollment.

#### Scenario: Native semantics preserved

- **WHEN** the owner updates an instance with an `If-Match` ETag that no longer matches
- **THEN** the client receives Incus's own precondition failure.

### Requirement: Docker provider

`exos-containers-gateway` SHALL serve the Docker Engine API using `:opsmaru_containers` and SHALL preserve its routes, version negotiation, errors, status codes and hijack semantics. It SHALL use an Incus client certificate restricted to the Docker projects. For TLS requests, `exos-containers-gateway` SHALL check the verified client fingerprint against the ExOS trust store and refuse missing or untrusted fingerprints before invoking the Engine or upgrading a connection. It SHALL map bind mount sources through the path table the gateway provisions and SHALL refuse any source outside it. It SHALL report published port changes as activity events and SHALL forward no ports to the host itself.

#### Scenario: Compose project starts

- **WHEN** the owner runs `docker compose up` for a project with a bind mount of a shared folder and a published port
- **THEN** the containers start in the Docker project with the mapped guest path
- **AND** an activity event announces the published port.

#### Scenario: Bind mount outside shared folders

- **WHEN** a container create names a bind source that is not in the path table
- **THEN** the provider returns the engine's error shape and creates nothing.

#### Scenario: Untrusted Docker TLS client

- **WHEN** a request to `docker.macus.internal` over TLS carries a fingerprint that is not trusted
- **THEN** admission passes the verified fingerprint to `exos-containers-gateway`, which refuses the request without an Engine call or upgrade.

#### Scenario: Restricted credential

- **WHEN** a Docker request would touch an Incus project outside the Docker projects
- **THEN** Incus refuses it under the restricted certificate and the engine error is returned.

#### Scenario: Unsupported endpoint

- **WHEN** a client calls an engine endpoint the provider does not implement
- **THEN** it receives the engine's own error shape, never invented data.

### Requirement: Routed traffic journaled

ExOS SHALL journal every routed request, outcome and upgraded connection as `routed_request`, `routed_outcome` and `routed_stream` entries. Request and response bodies up to the content limit and ordinary interactive terminal streams SHALL be stored as sealed content. Larger bodies and binary transfers SHALL be recorded as SHA-256 digest and size. Sensitive sign-in PTY streams (`GET /agents/sign-in/{session_id}/pty`, `add-agent-gateway`) SHALL be exempt from stream sealing: ExOS SHALL record metadata only (open, close, owner principal, slot ID, holder UUID, exit status and byte counts) and SHALL NOT seal, store, parse, log or broadcast any PTY frame bytes. No routed content SHALL appear in events, the feed, journal metadata, logs or telemetry.

#### Scenario: Sensitive sign-in PTY records metadata only while ordinary terminal seals

- **WHEN** the owner completes a sensitive sign-in session over `GET /agents/sign-in/{session_id}/pty` and separately runs an ordinary interactive `incus exec` session
- **THEN** the `incus exec` stream is stored as sealed content
- **AND** the sign-in PTY stream records open, close, exit status and byte counts only, with zero PTY bytes in sealed content, logs or events.

#### Scenario: Image pull

- **WHEN** the owner pulls a 2 GiB image
- **THEN** the journal records the request, the outcome and the transfer's digest and size
- **AND** stores none of the image bytes.

#### Scenario: Terminal session

- **WHEN** the owner runs an interactive `incus exec` session
- **THEN** the journal records its opening and closing, and its input and output as sealed content.

#### Scenario: Feed shows no content

- **WHEN** a gateway reads the activity feed after a `docker run` with environment values
- **THEN** the feed shows the request and outcome without the environment values.

### Requirement: Live workload channels

ExOS SHALL publish read-only Phoenix Channels topics `workloads:{target}` and `workload:{target}:{project}/{name}` carrying a snapshot on join followed by changes. Joins SHALL require a signed assertion with the `workloads.read` scope and SHALL be closed on expiry or revocation. Changes SHALL come from the Incus event follower.

#### Scenario: Gateway relays instance changes

- **WHEN** a gateway joins `workloads:local` and an instance stops
- **THEN** the gateway receives a snapshot on join and then the stop as a change.

#### Scenario: Join without scope

- **WHEN** a join's assertion lacks `workloads.read`
- **THEN** the join is refused.

#### Scenario: Grant revoked

- **WHEN** the grant behind an open join is revoked
- **THEN** the channel closes.

### Requirement: Ingress certificate authority

The ingress Caddy SHALL issue preview certificates only from an intermediate CA whose key is generated and kept in the appliance. ExOS SHALL expose the intermediate's signing request and SHALL accept a signed intermediate only if it carries X.509 name constraints that permit the gateway's preview domain and exclude every control subdomain (for Macus, `incus.macus.internal` and `docker.macus.internal`). ExOS SHALL refuse an intermediate without name constraints or one that fails to exclude a control subdomain. ExOS SHALL refuse a preview lease for the domain apex or any control name.

#### Scenario: Gateway signs the intermediate

- **WHEN** Macus signs the appliance's request with name constraints permitting `macus.internal` and excluding `incus.macus.internal` and `docker.macus.internal`
- **THEN** ExOS installs the intermediate and preview certificates chain to the Macus root.

#### Scenario: Unconstrained intermediate

- **WHEN** a signed intermediate without name constraints is offered
- **THEN** ExOS refuses it and keeps the current one.

#### Scenario: Preview names the apex

- **WHEN** a preview lease asks for `macus.internal`
- **THEN** ExOS refuses the lease.

#### Scenario: Preview names a control host

- **WHEN** a preview lease asks for `incus.macus.internal`
- **THEN** ExOS refuses the lease and the ingress Caddy issues no certificate for it.
