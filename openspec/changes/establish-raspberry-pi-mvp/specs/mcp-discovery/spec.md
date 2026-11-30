# mcp discovery

## Purpose

Lets an external MCP-compatible agent find relevant operations and invoke them without loading a host-wide tool catalog.

## ADDED Requirements

### Requirement: Authenticated two-tool endpoint

ExOS SHALL serve MCP over Streamable HTTP with exactly two advertised tools, `search` and `execute`. Remote access SHALL authenticate the caller over a protected channel before returning host-specific data or accepting tool calls.

#### Scenario: Client initialization

- **WHEN** an authorized external coding agent initializes an MCP session and lists tools
- **THEN** it sees search and execute and can use them without a local model or a vendor-specific plugin.

#### Scenario: Invalid credentials

- **WHEN** a remote client supplies absent, invalid or revoked credentials
- **THEN** it cannot search or execute and receives no host-specific capability data.

### Requirement: Permission-filtered discovery

Search SHALL return bounded matches with operation IDs, descriptions, usage documentation, input schemas and public execution contracts relevant to the query and visible to the principal.

#### Scenario: Construct a call from discovery

- **WHEN** an agent with a package grant searches for installing software
- **THEN** the result contains package.install and enough schema information to construct a valid request.

#### Scenario: Hidden operation

- **WHEN** a principal searches for an operation it cannot discover, including by exact ID
- **THEN** the response omits that descriptor and its documentation.

### Requirement: Structured execution

Execute SHALL accept an operation identifier and structured arguments, resolve them through the registry, and return a machine-readable result or error with request correlation. Direct invocation SHALL enforce policy even when the caller guesses an ID.

#### Scenario: Install Git without a shell

- **WHEN** an authorized agent executes package.install with a name of git in its bound profile
- **THEN** the result identifies the package and active generation without requiring the client to parse command output.

#### Scenario: Unavailable or hidden ID

- **WHEN** a client calls an absent ID or an ID hidden from that principal
- **THEN** the client receives a non-disclosing structured failure with no effects.
