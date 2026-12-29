# workload providers

## Purpose

Defines the native Incus and Docker providers, how routed traffic is journaled, the live workload Channels and the ingress certificate authority.

## ADDED Requirements

### Requirement: Native Incus provider

`exos-incus-gateway` SHALL serve native Incus `/1.0` using the `:opsmaru_incus` native gateway and SHALL preserve routes, queries, ETags, errors, operation identity, streaming and upgrade semantics. It SHALL run under its own user with access to `incus.sock` and no TLS client credential. Its trust store, enrollment tokens and trusted certificates SHALL be held in ExOS core's repository and keyed by the TLS client-certificate fingerprint carried in the admitted assertion. An untrusted fingerprint SHALL receive Incus's own untrusted response.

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

ExOS SHALL journal every routed request, outcome and upgraded connection as `routed_request`, `routed_outcome` and `routed_stream` entries. A request changes something if its method is not `GET`, `HEAD` or `OPTIONS`. No routed content SHALL appear in events, the feed, journal metadata, logs or telemetry.

- **Queries.** The `routed_request` of a request that changes something SHALL hold the request target with its query as sealed content, if it has a query. Any other SHALL only say that a query was left out.
- **Bodies.** The provider SHALL seal a request body, and the response body of a request that changes something, if it has at most 64 KiB. It SHALL seal to the reader key and report the body with the outcome. Core SHALL append it in the transaction of the `routed_outcome`, in an entry that names the admission. A larger one SHALL be recorded as SHA-256 digest and size.
- **Answers to reads.** The response body of a request that changes nothing SHALL be recorded only by its size, without content or digest.
- **Digests.** ExOS SHALL NOT store a digest of a body or binary transfer of at most 64 KiB, neither at admission nor later. It SHALL store the size.
- **Streams.** An upgraded connection SHALL have an opening and a closing instead of an outcome. The opening SHALL name the kind, `reports`, `terminal` or `transfer`, and hold the request body as an outcome would. The closing SHALL hold the size of each direction and the reason. The size, digest and content of a WebSocket connection SHALL be those of the payload of its data frames, text and binary. The provider SHALL NOT let a connection be upgraded whose request did not ask for it. An interactive terminal, which is a connection with a TTY, SHALL be stored as sealed content without a digest. Any other connection SHALL be recorded as size and, above 64 KiB, SHA-256 digest of each direction. A connection whose kind the provider does not name SHALL count as a transfer.
- **Terminal parts.** The provider SHALL seal a terminal in numbered parts that hold input and output in their order. A part SHALL end at 64 KiB, one minute after its first byte, or with the connection. The provider SHALL keep at most 1 MiB of each direction, counted separately, with 2 KiB for every part that holds some of it. Core SHALL store each number of a connection once. After the limit the connection SHALL stay open. The closing SHALL say for each direction how many bytes are in no part and why.
- **Plain content.** A provider SHALL NOT write to disk in plain form any body or part that is sealed.
- **No reader key.** Without one, core SHALL refuse a request that changes something with `503 reader_key_unavailable`, before it consumes the assertion. A provider that has no reader key SHALL refuse it before it calls the backend. Whatever the method, it SHALL then also refuse every upgrade on which the client can change something, such as a terminal, SFTP or a block device, and every upgrade that it does not know. When the key is withdrawn, it SHALL close the open connections of this kind. Other requests SHALL be served.
- **Missing bodies.** If a body cannot be sealed or kept, or was sealed to a reader key that is no longer current, ExOS SHALL record the outcome without it and say why.

#### Scenario: Image pull

- **WHEN** the owner pulls a 2 GiB image
- **THEN** the journal records the request, the outcome and the transfer's digest and size
- **AND** stores none of the image bytes.

#### Scenario: Create with a secret

- **WHEN** the owner sends a `POST /containers/create?name=db` of 2 KiB with a password in it
- **THEN** the `routed_request` entry holds the path and the length, with the query in its sealed content
- **AND** a later entry holds the sealed body and names that admission
- **AND** no digest in the journal confirms a guess at the password.

#### Scenario: Polling client

- **WHEN** a client sends `GET /containers/json?all=1` once a second
- **THEN** each `routed_request` says `query_omitted` and has no content
- **AND** each `routed_outcome` holds the size of the answer, without its content or a digest.

#### Scenario: Change without a reader key

- **WHEN** a `POST` for a provider host arrives on a host that has no reader key
- **THEN** core answers `503 reader_key_unavailable` and the provider never sees the request
- **AND** the same assertion is accepted once a reader key is provisioned, if it is still valid.

#### Scenario: Terminal or file transfer without a reader key

- **WHEN** `GET /containers/{id}/attach/ws` or `GET /1.0/instances/{name}/sftp` arrives at a provider that has no reader key
- **THEN** the provider refuses it with `503 reader_key_unavailable`, does not call the backend and upgrades nothing.

#### Scenario: Reader key withdrawn during a session

- **WHEN** the reader key is withdrawn while a terminal is open
- **THEN** the provider closes the terminal, `routed_stream` records why and how many bytes were not sealed any more, and a new terminal is refused.

#### Scenario: Reader key replaced while a body waits

- **WHEN** a provider sealed a body while core was away and the reader key is replaced before core has it
- **THEN** core records the outcome without the body and says `reader_key_changed`.

#### Scenario: Terminal session

- **WHEN** the owner runs an interactive `incus exec` session
- **THEN** the journal records its opening and closing, and its input and output as sealed content.

#### Scenario: Long terminal session

- **WHEN** a terminal has printed 5 MiB and the owner then types a command
- **THEN** the parts hold the beginning of the output, a little less than 1 MiB, and the typed command, and the terminal stays open
- **AND** the closing holds the full size of both directions and how much output was left out.

#### Scenario: Window size

- **WHEN** an interactive `incus exec` sends a new window size as a text message on its second connection
- **THEN** that connection's opening has the kind `terminal`, its size includes the message, and a part holds the message.

#### Scenario: Who ended a connection

- **WHEN** the client ends its input and the backend still sends output before it ends
- **THEN** the closing says `backend_closed`
- **AND** it says `client_closed` if the backend sends nothing after the client ended.

#### Scenario: Input after the backend closed

- **WHEN** the backend writes its last output and closes, and the client sends something before that output was read
- **THEN** the client still gets all of the output, and the closing counts all of it and says `backend_closed`.

#### Scenario: Output that the client did not take

- **WHEN** the client is gone, or reads nothing for 30 seconds after the backend ended, while there is output for it
- **THEN** the connection is closed and the closing says `output_lost`.

#### Scenario: Upgrade that nobody asked for

- **WHEN** a handler upgrades a request without `connection: upgrade`
- **THEN** the provider closes the connection without a `101` and reports an outcome without a status.

#### Scenario: Large paste

- **WHEN** the owner pastes 2 MiB into a terminal and then types a command
- **THEN** the parts hold less than 1 MiB of the paste and not the command, and output is still recorded up to its own limit
- **AND** the closing says how much input was left out.

#### Scenario: Quiet terminal for days

- **WHEN** a terminal stays open for a week and prints a few bytes every minute
- **THEN** the journal has at most 512 parts of its output, and the closing holds the full size.

#### Scenario: Service restarted during a session

- **WHEN** the provider's service is restarted while a terminal is open
- **THEN** the provider seals and stores the open part and a closing with the reason `provider_stopped` before it exits
- **AND** core records both when it connects again, before the `routed_start`.

#### Scenario: Reader key replaced during a session

- **WHEN** the reader key is replaced while a terminal is open
- **THEN** the terminal stays open and the next part is sealed to the new key
- **AND** a part that still waited for core is recorded without content and says `reader_key_changed`.

#### Scenario: Command without a TTY

- **WHEN** the owner runs `docker exec db pg_dump` and it prints 20 MiB
- **THEN** the journal records the size and digest of the output and none of its bytes
- **AND** the request that created the exec holds the command as sealed content.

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
