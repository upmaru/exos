# agent gateway

## Purpose

Lets an agent running inside one of the host's own instances discover and run ExOS operations without leaving the host, through a local gateway that identifies it by the channel it arrives on.

## ADDED Requirements

### Requirement: Local-only agent gateway

`exos-agent-gateway` SHALL run as its own provider project, release and systemd unit under its own user. It SHALL listen only on per-instance Unix sockets `/run/exos-agent-gateway/instances/<instance-uuid>.sock`. It SHALL NOT open a TCP listener, SHALL have no hostname and SHALL NOT appear in the router's configuration.

#### Scenario: Not reachable from outside

- **WHEN** a client outside the host connects to any appliance address or router hostname looking for the agent gateway
- **THEN** no listener answers for it
- **AND** the router's generated configuration contains no route to it.

#### Scenario: Separate process

- **WHEN** the agent gateway and ExOS core both run
- **THEN** they run in separate units under separate users
- **AND** neither can read the other's state directory or signing key.

### Requirement: Per-instance channels

Enabling agent access on a container SHALL attach the Incus proxy device `exos-agent` with `type=proxy`, `bind=instance`, `listen=tcp:127.0.0.1:7300` and `connect=unix:/run/exos-agent-gateway/instances/<instance-uuid>.sock`, after the gateway has created that socket. Disabling access SHALL remove the device, remove the socket and close open sessions. Enabling access on an instance VM SHALL be refused with `unsupported_instance_type`.

#### Scenario: Enabled container

- **WHEN** the owner enables agent access on container `default/agents`
- **THEN** a client inside it reaches the agent gateway at `http://127.0.0.1:7300`
- **AND** clients in other containers cannot reach that socket.

#### Scenario: Access disabled mid-session

- **WHEN** access is disabled while an MCP session from the instance is open
- **THEN** the gateway closes the session
- **AND** the device and socket no longer exist.

#### Scenario: VM refused

- **WHEN** agent access is requested for an instance VM
- **THEN** the request fails with `unsupported_instance_type` and nothing is attached.

### Requirement: Identity from the channel

The gateway SHALL derive the caller's principal only from the socket a connection arrived on, as `instance:<project>/<name>` bound to the instance UUID. Before each request it SHALL confirm the UUID still names that instance. It SHALL ignore bearer tokens, cookies and client certificates.

#### Scenario: Claimed identity ignored

- **WHEN** a client in `default/agents` sends a bearer token or a header naming another principal
- **THEN** the request is evaluated as `instance:default/agents` only.

#### Scenario: Renamed or re-created instance

- **WHEN** the instance is renamed, or deleted and re-created with the same name
- **THEN** requests on the old channel are refused with `instance_changed` until access is enabled again.

### Requirement: Limited signing key

The agent gateway SHALL sign assertions to core in the gateway assertion format with its own key from the seed. Core SHALL refuse an assertion signed with that key whose principal does not start with `instance:` (`principal_not_allowed`) or whose scopes exceed the seed's allowance for that gateway (`scope_not_allowed`), and SHALL journal the refusal.

#### Scenario: Owner principal refused

- **WHEN** an assertion signed with the agent gateway key names an owner principal
- **THEN** core refuses it with `principal_not_allowed` and runs nothing.

#### Scenario: Scope beyond allowance

- **WHEN** an assertion signed with the agent gateway key carries `incus.native`
- **THEN** core refuses it with `scope_not_allowed`.

### Requirement: Instance routes

The gateway SHALL serve MCP over Streamable HTTP at `/mcp` with exactly two tools, `search` and `execute`, forwarding them to core's `POST /catalog/search` and `POST /executions` with a signed assertion for the instance principal. It SHALL accept `GET /agent` only as a WebSocket upgrade on the enabled instance channel, binding readiness, task delivery and events to that instance UUID and connection generation. It SHALL serve only the inference routes allowed by `model-relay` under `/llm/<provider-id>/...`. Every other path SHALL return `404 not_found` without contacting core.

#### Scenario: Runner receives one admitted task

- **WHEN** the runner upgrades `/agent` and signals readiness on its enabled instance channel
- **THEN** the gateway delivers the admitted task once on that connection and returns its events under that instance’s identity
- **AND** disabling access closes the connection and the gateway rejects stale events.

#### Scenario: Search through the agent gateway

- **WHEN** an agent inside an enabled instance calls `search`
- **THEN** it receives only operations core shows to `instance:<project>/<name>`.

#### Scenario: Other surfaces refused

- **WHEN** a client inside an enabled instance requests `/runtime`, `/live`, `/1.0` or a Docker API path
- **THEN** it receives `404 not_found`
- **AND** core receives no request.

#### Scenario: Core down

- **WHEN** core is unreachable
- **THEN** `search` and `execute` fail with `exos_unavailable`
- **AND** the gateway runs nothing itself.
