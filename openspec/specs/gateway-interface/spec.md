# gateway-interface Specification

## Purpose

Lets a gateway such as Macus or Opsmaru, which authenticates agents and serves them MCP, discover the operations ExOS offers and run them on an agent's behalf. ExOS core serves no MCP itself. The only MCP the host serves is the local agent gateway's, to the host's own instances.

## Requirements

### Requirement: Gateway-only access

ExOS core SHALL accept requests only from configured gateways over an authenticated private transport. A configured gateway is an operator-provisioned standalone gateway, Macus, Opsmaru, or the local agent gateway `exos-agent-gateway`, which serves only the host's own instances through per-instance channels and SHALL be unreachable from outside the host. Each request SHALL meet the [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) contract. ExOS core SHALL NOT serve MCP or authenticate agents directly. External agents SHALL reach ExOS only through an authenticated external gateway. Standalone qualification SHALL use operator-provisioned gateway keys without an enrollment generation. Operator recovery SHALL stay available through its own route.

#### Scenario: Request through a configured gateway

- **WHEN** a configured gateway forwards an agent's request with a valid assertion
- **THEN** ExOS evaluates it as that principal and returns host-specific data only as policy allows

#### Scenario: Unknown or unsigned caller

- **WHEN** a caller that is not a configured gateway, or a gateway request with an absent, expired, replayed or invalid assertion, reaches ExOS
- **THEN** ExOS rejects it and returns no host-specific data

#### Scenario: Agent connects directly

- **WHEN** an MCP client connects to the ExOS host from outside it, or to ExOS core directly
- **THEN** it finds no MCP endpoint and cannot discover or run operations

#### Scenario: Agent inside an enabled instance

- **WHEN** an MCP client inside an instance with agent access enabled connects to its loopback agent endpoint
- **THEN** it reaches only the local agent gateway
- **AND** the agent gateway signs each request to core as `instance:<project>/<name>`, and core evaluates it under that principal's policy

### Requirement: Catalog and permission-filtered search

ExOS SHALL keep its operation catalog in a Dex index built from verified operation documents. `GET /catalog` SHALL return the supported API versions and the operations visible to the asserted principal. `POST /catalog/search` SHALL return bounded matches with operation IDs, descriptions, usage documentation, input schemas and public execution contracts relevant to the query and visible to the principal. Gateways SHALL use these routes to serve their own MCP `search` tool.

#### Scenario: Construct a call from search

- **WHEN** a gateway searches for installing software on behalf of an agent with a package grant
- **THEN** the result contains package.install and enough schema information to construct a valid request

#### Scenario: Hidden operation

- **WHEN** a gateway searches on behalf of a principal for an operation it cannot discover, including by exact ID
- **THEN** the response omits that descriptor and its documentation

### Requirement: Structured execution

`POST /executions` SHALL accept an operation ID and structured input, validate the input against the operation's schema, resolve it through the registry and return a machine-readable result or error with request correlation. ExOS SHALL enforce policy on every execution, including when the caller names an ID it never searched for or a stale search result.

#### Scenario: Approved standalone submission

- **WHEN** a standalone gateway submits a destructive step with the required scopes and grants
- **THEN** ExOS requires a separate operator's single-use approval for that exact requester, target, operation, contract and input, bound by the host to this dispatch
- **AND** consumption, the mutation intent and the receipt transition commit together before invocation
- **AND** retries recover only the receipt and never repeat the effect

#### Scenario: Agent asserts approval

- **WHEN** a gateway includes approval fields in a submission or lacks a matching host decision for a destructive step
- **THEN** ExOS refuses the request without invoking the handler

#### Scenario: Install Git without a shell

- **WHEN** a gateway submits an independently approved package.install with a name of git for an authorized agent's bound profile
- **THEN** the result identifies the package and active generation without requiring the client to parse command output

#### Scenario: Unavailable or hidden ID

- **WHEN** a gateway submits an absent ID or an ID hidden from that principal
- **THEN** it receives a non-disclosing structured failure with no effects

### Requirement: Streams over Phoenix Channels

ExOS SHALL deliver live events to gateways over Phoenix Channels. Channel joins and renewals SHALL follow `gateway-assertions`. ExOS SHALL check visibility for every event and SHALL close the channel when the assertion expires or the principal's grants no longer allow the topic.

#### Scenario: Grant revoked during a stream

- **WHEN** a principal's read grant is revoked while a gateway holds a channel for it
- **THEN** ExOS closes the channel and delivers no further events

### Requirement: Route namespaces

ExOS routes and channel topics SHALL be namespaced by the name of the context that owns them, such as `catalog`, `executions` or `policy`, and SHALL carry no version prefix. API envelope versions SHALL be negotiated through `GET /catalog`.

#### Scenario: Incompatible gateway

- **WHEN** a gateway requests an API version ExOS does not support
- **THEN** ExOS returns a protocol error before creating any execution
