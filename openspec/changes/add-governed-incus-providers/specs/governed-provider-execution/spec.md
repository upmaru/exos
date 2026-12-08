# Governed provider execution

## Purpose

Lets authenticated agents invoke operations through a deployment gateway while ExOS enforces policy on the selected execution host and delegates to a registered provider.

## ADDED Requirements

### Requirement: Optional provider binding

ExOS SHALL publish a provider operation only after verifying its cassette and matching its version and target to a trusted, configured executor. ExOS core SHALL start and serve its local capabilities without an Incus provider.

#### Scenario: Cassette without a matching provider

- **WHEN** a cassette is present but its executor is disabled or supports a different contract version
- **THEN** ExOS does not advertise its operations as executable and rejects direct execution

#### Scenario: Non-Incus standalone deployment

- **WHEN** an operator enables only a non-Incus provider
- **THEN** ExOS can expose and govern that provider without an Incus connection or dependency in the core

### Requirement: Authenticated and target-bound routing

Macus SHALL route governed workload calls to its configured ExOS appliance. Opsmaru SHALL route governed writes to an explicit, authorized, enrolled ExOS host ID. ExOS SHALL verify the gateway, verified caller context, contract, and target binding before dispatch.

#### Scenario: Create on a selected host

- **WHEN** two enrolled hosts offer the same operation and an authorized agent chooses one host
- **THEN** only the selected host can accept the request and the outcome identifies that host

#### Scenario: Missing or substituted target

- **WHEN** a central write omits the target, names an unauthorized target, or reaches a different host or enrollment generation
- **THEN** the write is refused without invoking any provider

#### Scenario: Unavailable ExOS endpoint

- **WHEN** the configured ExOS endpoint is down
- **THEN** the governed write reports unavailability and the gateway neither falls back to direct Incus nor routes the call to another host

### Requirement: Authorize the effective Incus request

ExOS SHALL check caller authority, active policy, normalized resources, and required approval before calling the Incus provider. It SHALL commit the audit decision and write intent before dispatch. The provider SHALL execute only the admitted inputs against the trusted target with its scoped backend authority.

#### Scenario: Allowed instance creation

- **WHEN** an agent is permitted to create an instance with the selected image, project, profile, network and limits and supplies any required valid approval
- **THEN** the provider calls the local Incus API with those inputs and the result and audit identify the target, policy revision and correlation ID

#### Scenario: Denied resource or approval

- **WHEN** the effective project, image, profile, network or limits fall outside the grant, an approval no longer matches, or the audit intent cannot be committed
- **THEN** no Incus mutation occurs and the agent receives a non-dispatched outcome

#### Scenario: Reply lost after dispatch

- **WHEN** ExOS dispatched the create and the provider result can no longer be confirmed
- **THEN** the outcome is correlated and indeterminate, and no layer automatically repeats the operation

### Requirement: Independent operator access

Governed agent credentials SHALL authorize only policy-enforced writes. Macus SHALL retain its host-owned runtime and operator recovery path when the ExOS appliance is unavailable.

#### Scenario: Alternative create route

- **WHEN** an agent that holds only governed credentials attempts the same write through a native MCP operation, native Incus or Docker
- **THEN** the write either passes through the same ExOS decision or is denied before reaching Incus

#### Scenario: Guest service failure

- **WHEN** the ExOS service or appliance is down
- **THEN** an authorized Macus operator can still inspect and recover the outer VM through the ordinary runtime path
