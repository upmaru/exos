# provider protocol

## Purpose

Defines how ExOS providers are built and packaged and how ExOS core talks to them.

## ADDED Requirements

### Requirement: Provider projects and packaging

Each provider SHALL be a separate Mix project with its own `mix.lock` under `providers/` in the ExOS repository, sharing the provider kit, `exos_kit`, as a path dependency. ExOS core SHALL build and run without `:opsmaru_incus` or `:opsmaru_containers` in its dependency tree. Each provider SHALL be packaged as its own Nix output with its own version and SHALL NOT be published to Hex. A provider that serves a native protocol to clients through the router SHALL be named with a `-gateway` suffix (`exos-incus-gateway`, `exos-containers-gateway`), and a provider that ExOS core calls with its own operations SHALL be named without it (`exos-incus`, `exos-caddy`). `exos-incus` and `exos-incus-gateway` SHALL be separate releases run as separate systemd units under separate users.

#### Scenario: Core builds without workload libraries

- **WHEN** ExOS core is built from a clean checkout
- **THEN** its resolved dependencies contain neither `opsmaru_incus` nor `opsmaru_containers`
- **AND** the build succeeds.

#### Scenario: Provider installed on its own

- **WHEN** an operator enables `services.exos.providers.exos-containers-gateway` at a provider version newer than the one released with ExOS core
- **THEN** the new generation runs that provider version beside the unchanged core.

#### Scenario: Credentials never share a process

- **WHEN** both `exos-incus` and `exos-incus-gateway` are enabled
- **THEN** each runs in its own unit under its own user
- **AND** neither process can read the other's credential or state directory.

### Requirement: HTTP provider protocol

ExOS core SHALL talk to each provider using HTTP/1.1 and JSON over the provider's private Unix socket `/run/exos-providers/<id>/http.sock`, under routes beginning `/provider/`. Every request SHALL carry the protocol version `exos-provider/1`, a request ID and an `exos-deadline` header. A provider SHALL refuse an unknown protocol version, a missing or expired deadline, or a request from a peer other than ExOS core with a typed error, and SHALL cancel work whose deadline passes. Operation inputs and results SHALL be validated against the provider's cassette JSON Schemas. Observation SHALL use a WebSocket at `/provider/observe`. A message on it SHALL have at most 256 KiB. If a receipt does not fit, the provider SHALL send only its ID and stage, and core SHALL get the rest with `GET /provider/receipts/{id}`.

#### Scenario: Version negotiation

- **WHEN** core requests `GET /provider/manifest`
- **THEN** the provider returns its supported protocol versions, operations and cassette digest
- **AND** core uses `exos-provider/1` or marks the provider unavailable if no version is shared.

#### Scenario: Unknown protocol version

- **WHEN** a request names `exos-provider/2` to a provider that supports only version 1
- **THEN** the provider returns a typed `unsupported_protocol` error and performs no work.

#### Scenario: Deadline passes

- **WHEN** a submission's deadline passes while the provider is waiting on Incus
- **THEN** the provider cancels what it can, reports the step as indeterminate if it may already have been accepted
- **AND** never retries it.

#### Scenario: Wrong local peer

- **WHEN** a process that is neither ExOS core nor the router connects to a provider socket
- **THEN** the connection is refused by the socket's ownership and the provider records the refusal without contents.

#### Scenario: Large receipt

- **WHEN** a submission completes with a result that makes its receipt message larger than 256 KiB
- **THEN** the provider sends a receipt with only the ID and the stage, and the connection stays open
- **AND** `GET /provider/receipts/{id}` returns the whole receipt.

### Requirement: Plans and receipts over the protocol

`POST /provider/plans` SHALL return an exact plan and its digest. `POST /provider/submissions` SHALL accept only a plan digest that core has admitted and SHALL record a receipt before submitting to Incus. A submission whose outcome is unknown SHALL be reported as indeterminate and SHALL NOT be resubmitted. `GET /provider/receipts/{id}` SHALL report a receipt's state after a restart of either side.

#### Scenario: Provider restarts after submission

- **WHEN** a provider restarts after recording a receipt and submitting to Incus but before reporting the outcome
- **THEN** after the restart the receipt reports the Incus operation's outcome or indeterminate
- **AND** core never submits the plan again.

#### Scenario: Unadmitted plan

- **WHEN** a submission names a plan digest that core did not admit
- **THEN** the provider refuses it and performs no Incus request.

### Requirement: Reads over the protocol

`POST /provider/reads` SHALL run one operation that the provider's contracts mark as read-only and return its result. The request SHALL carry the same envelope as a plan request, with a deadline, and name the provider, target, generation, operation, contract version and input. It SHALL have no plan, guard, receipt or approval. The provider SHALL refuse on this route an operation that is not marked read-only, and SHALL refuse a read-only operation on `POST /provider/plans`.

A read SHALL change nothing on the backend, so core MAY send it again within its deadline. The provider SHALL keep neither the input nor the result. Each read SHALL declare the size of its largest result, at most 256 KiB, and the provider SHALL refuse a larger result with a typed error instead of shortening it unmarked. Reads SHALL have a concurrency limit of their own, so that they cannot keep out submissions.

#### Scenario: Read answered

- **WHEN** core sends a read with a supported contract version and an input that fits its schema
- **THEN** the provider returns a result that fits the operation's result schema and writes no receipt.

#### Scenario: Write sent as a read

- **WHEN** `POST /provider/reads` names `incus_instance_create`
- **THEN** the provider returns a typed error and performs no Incus request.

#### Scenario: Result too large

- **WHEN** a result is larger than the operation declares
- **THEN** the provider returns a typed `result_too_large` error without any of the result.

#### Scenario: Answer lost

- **WHEN** the provider restarts or the connection closes before core has the result
- **THEN** core can send the same read again within its deadline
- **AND** nothing has to be recovered.

### Requirement: Outcome reporting

Providers SHALL report the outcome of every routed request and stream to ExOS core over `/provider/observe`, naming the admission's journal sequence. Core SHALL append each outcome to the journal before it acknowledges it. An outcome without a matching admission SHALL be recorded as a gap.

Core SHALL match an outcome by the sequence of its admission and SHALL accept it only from the provider that serves the admitted host. It SHALL store one outcome for each admission, or one opening, one closing and one part with each number of an upgraded connection. It SHALL acknowledge a repeated one without storing it. The provider's own record IDs SHALL NOT decide this. Core SHALL send the reader's public key, its key ID and the host ID on `/provider/observe` when it connects and after each change. If there is no reader key, core SHALL say so, and the provider SHALL forget any key it had.

The provider kit SHALL report exactly one outcome for each routed request that ends without an upgrade, whether or not the provider's handler ran. An outcome that it cannot store SHALL be counted in a gap instead. If the kit refused the request or its body never ended, the outcome SHALL hold the status that was sent, or none, and no resource, `request` or `response`. If the handler ran and there was an answer, the outcome SHALL have a `response` with at least its length. A provider SHALL refuse a routed request without an admission sequence with `403 admission_required`. While it cannot store outcomes, it SHALL refuse with `503 storage_low` the requests that change something and, whatever the method, the upgrades that it refuses without a reader key. It SHALL serve the others and leave open connections open.

Core SHALL connect to every enabled provider that has a host label, whether or not its operations are active, and connect again when the connection ends. It SHALL send the reader key, or that there is none, before it reads a record. A record that breaks the protocol SHALL become a `routed_gap` with the reason `invalid_record`, without its contents, and SHALL be acknowledged, so that it does not hold back later ones. The provider SHALL keep at most 64 MiB of sealed content for core and leave out what exceeds it with `over_limit`.

Before an ordinary stop, the provider SHALL take no new requests and SHALL store an outcome for each routed request that is open and a closing with the reason `provider_stopped` for each upgraded connection, within 5 seconds. At each start it SHALL report a `start` record with a random ID after every record from before the start. Core SHALL journal it once as `routed_start`. An admission or opening that has no end and is followed by a `routed_start` of its provider SHALL count as ended in an unknown way, unless its outcome or closing still arrives. ExOS SHALL NOT present a request or connection without an end as running.

#### Scenario: Routed request completes

- **WHEN** `exos-containers-gateway` finishes a `POST /containers/create` that was admitted as journal sequence 4211
- **THEN** core appends a `routed_outcome` entry that names sequence 4211, the status and the container ID.

#### Scenario: Acknowledgement lost

- **WHEN** a provider sends an outcome again because the connection closed before the acknowledgement
- **THEN** core acknowledges it and the journal still holds one `routed_outcome` for that admission.

#### Scenario: Provider lost its state

- **WHEN** a provider starts with an empty state directory and numbers its records from 1 again
- **THEN** core still records the outcomes of new admissions.

#### Scenario: Outcome from another provider

- **WHEN** `exos-incus-gateway` reports an outcome for an admission to `docker.<domain>`, or for a sequence that is no `routed_request`
- **THEN** core records a gap that names the provider and the sequence, and no `routed_outcome`.

#### Scenario: Reader key withdrawn

- **WHEN** the owner removes the reader key while a provider is connected
- **THEN** core tells the provider that there is none, and the provider seals nothing more to the old key.

#### Scenario: Provider crashed

- **WHEN** a provider is killed while an admitted `POST` runs and a terminal is open, and then starts again
- **THEN** core journals a `routed_start` after both, and neither has an invented outcome or closing
- **AND** a reader of the journal can tell that both ended in an unknown way.

#### Scenario: Refused body

- **WHEN** the kit refuses the body of an admitted `POST /images/load` with `403 body_integrity`
- **THEN** core appends one `routed_outcome` with status 403 and without `request`, `response` or a resource, and the handler never started.

#### Scenario: Interrupted upload

- **WHEN** the client's connection ends before the body does
- **THEN** core appends one `routed_outcome` without a status, `request` or `response`.

#### Scenario: Backend refuses

- **WHEN** the handler ran and the backend answered 403 without a body
- **THEN** the `routed_outcome` has status 403 and a `response` of length 0.

#### Scenario: Provider without operations

- **WHEN** `exos-containers-gateway` is enabled, which has a host label and no operations
- **THEN** core connects to it, sends the reader key and records its outcomes.

#### Scenario: Broken record

- **WHEN** a provider sends a record with a field that core does not know, followed by a valid one
- **THEN** core records a gap with the reason `invalid_record`, acknowledges it and records the valid one.

#### Scenario: Outcomes cannot be stored

- **WHEN** the provider's disk is full and an admitted `POST` arrives
- **THEN** the provider answers `503 storage_low`, does not call the backend, and still serves a `GET` that does not upgrade
- **AND** it refuses a new SFTP connection, which opens with `GET`, in the same way
- **AND** once a write succeeds, it first stores the gap for the outcomes that it lost.

#### Scenario: Core unreachable when reporting

- **WHEN** a provider cannot reach core to report an outcome
- **THEN** it keeps the outcome in its bounded state directory and reports it when core returns
- **AND** if the bound is exceeded, core records a gap entry when the provider reconnects.
