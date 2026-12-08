# Governed provider execution

## Purpose

Lets authenticated agents invoke operations through a deployment gateway while ExOS enforces policy on the selected execution host and delegates an exact, admitted plan to a registered provider.

## ADDED Requirements

### Requirement: Optional provider binding

ExOS SHALL publish a provider operation only after verifying its cassette and matching its version and target to a trusted, configured executor. ExOS core SHALL start and serve its local capabilities without an Incus provider.

#### Scenario: Cassette without a matching provider

- **WHEN** a cassette is present but its executor is disabled or supports a different contract version
- **THEN** ExOS does not advertise its operations as executable and rejects direct execution

#### Scenario: Non-Incus standalone deployment

- **WHEN** an operator enables only a non-Incus provider
- **THEN** ExOS can expose and govern that provider without an Incus connection or dependency in the core

### Requirement: Scoped backend authority

The Incus provider SHALL use a restricted backend credential limited to the governed projects. It SHALL NOT use an unrestricted credential or the local administrative socket. Each governed project SHALL be an Incus restricted project. ExOS SHALL NOT register the provider when either condition fails.

#### Scenario: Unrestricted credential configured

- **WHEN** provisioning binds the provider to an unrestricted Incus certificate or the local admin socket
- **THEN** ExOS does not register the provider and reports the binding as unusable

#### Scenario: Unrestricted project

- **WHEN** a policy grant names a project that is not an Incus restricted project
- **THEN** ExOS does not advertise governed operations for that project

#### Scenario: Request outside the credential's projects

- **WHEN** a defect admits a plan for a project outside the provider credential's scope
- **THEN** Incus refuses the request and ExOS records a failed outcome without retrying

### Requirement: Gateway forwarding contract

ExOS SHALL accept a forwarded call only with a gateway-signed assertion naming the principal and scopes, target ID, enrollment generation where applicable, operation, contract version, request digest, dispatch ID, deadline and a unique assertion ID. ExOS SHALL verify the gateway key, audience, expiry and request digest, and SHALL accept each assertion ID once. Agent-provided arguments SHALL NOT determine the backend address, transport or credentials.

#### Scenario: Replayed assertion

- **WHEN** a gateway assertion that ExOS already accepted arrives again with a new transport connection
- **THEN** ExOS refuses it before admission

#### Scenario: Input changed after signing

- **WHEN** the forwarded input does not match the request digest in the assertion
- **THEN** ExOS refuses the call before admission

#### Scenario: Wrong audience or generation

- **WHEN** an assertion names a different target or enrollment generation, or has expired
- **THEN** ExOS refuses the call without invoking any provider

### Requirement: Gateway-only agent access in governed modes

In `baseline` and `enrolled` modes ExOS SHALL accept agent calls only from configured gateways over private transport and SHALL disable its direct agent MCP listener. In `standalone` mode ExOS SHALL serve agents directly through the same dispatcher. Operator recovery access SHALL remain available in every mode.

#### Scenario: Agent connects directly to a governed host

- **WHEN** an agent with a valid gateway token connects to the ExOS MCP endpoint of a host in `enrolled` mode
- **THEN** the connection is refused and no capability data is returned

#### Scenario: Standalone direct access

- **WHEN** an authenticated agent connects to a standalone ExOS
- **THEN** it can search and execute through the same policy and dispatcher

### Requirement: Target selection

The agent SHALL select the execution target with an optional `target_id` field in the operation input. A central gateway SHALL require `target_id` for governed writes. A gateway with one local target SHALL accept an omitted or matching `target_id` and refuse a different one. The gateway SHALL carry the target in the forwarding assertion, and ExOS SHALL remove the field before the provider receives the input. Gateways SHALL route only to the selected target, with no automatic substitution.

#### Scenario: Create on a selected host

- **WHEN** two enrolled hosts offer the same operation and an authorized agent sets `target_id` to one of them
- **THEN** only the selected host can accept the request and the outcome identifies that host

#### Scenario: Missing or substituted target

- **WHEN** a central write omits `target_id`, names an unauthorized target, or reaches a different host or enrollment generation
- **THEN** the write is refused without invoking any provider

#### Scenario: Different target on a local gateway

- **WHEN** an agent calls a gateway with one local target and sets `target_id` to another value
- **THEN** the gateway refuses the call without forwarding it

#### Scenario: Unavailable ExOS endpoint

- **WHEN** the selected ExOS endpoint is down
- **THEN** the governed write reports unavailability and the gateway neither falls back to direct Incus nor routes the call to another host

### Requirement: Discovery reflects the selected target

Gateway discovery SHALL return governed contracts as reported by the target's ExOS for its active contract version. A gateway SHALL NOT advertise an operation as executable on a target that cannot run it.

#### Scenario: Hosts with different provider versions

- **WHEN** two enrolled hosts run provider versions that support different contract versions
- **THEN** discovery for each host shows the contract that host supports, and execution with the other version is refused before admission

### Requirement: Exact native plan

Before deciding a governed create, ExOS SHALL obtain from the provider a read-only, canonical plan that resolves the project, instance name, type, full image fingerprint and remote, ordered profiles with the config and devices they expand to, explicit config and devices, and start flag. ExOS SHALL evaluate policy against the plan, including expanded profile contents. The provider SHALL submit exactly the admitted plan, identified by the full image fingerprint, and SHALL refuse submission when the plan digest differs from the admitted one.

#### Scenario: Alias moved after approval

- **WHEN** an image alias is moved to a different image after the plan was approved
- **THEN** the only fingerprint submitted to Incus is the approved one, or the submission fails without using the alias

#### Scenario: Ambiguous image reference

- **WHEN** the input names a fingerprint prefix matching several images or an alias that cannot be resolved
- **THEN** preparation refuses the request and nothing is submitted

#### Scenario: Privileged setting in a profile

- **WHEN** a requested profile expands to a config key or device the grant does not list
- **THEN** ExOS refuses the plan before submission

#### Scenario: Allowed instance creation

- **WHEN** an agent is permitted to create an instance with the planned image, project, profiles, network, config, devices and limits and supplies any required valid approval
- **THEN** the provider submits that plan to the local Incus API and the result and audit identify the target, policy identity, plan digest, dispatch ID and correlation ID

### Requirement: Plan-bound approvals

An approval SHALL bind the approver, principal, target, enrollment generation where applicable, operation, plan digest and expiry, and SHALL be single-use. The approver SHALL be authorized by the host's active policy and SHALL NOT be the requesting principal. A centrally relayed approval SHALL be a signed assertion that the host verifies against its policy. The approval preview SHALL show the planned values.

#### Scenario: Approval for a different plan

- **WHEN** an approval names a plan digest that differs from the plan being admitted
- **THEN** no Incus mutation occurs and the agent receives an approval requirement

#### Scenario: Unauthorized or self approval

- **WHEN** the approver is not authorized by the active policy or is the requesting principal
- **THEN** the approval is rejected and nothing is submitted

#### Scenario: Relayed approval for another target

- **WHEN** a centrally relayed approval names a different target or enrollment generation
- **THEN** the host rejects it before admission

### Requirement: Durable receipt per governed write

ExOS SHALL key each governed write by gateway, target generation and the gateway's dispatch ID. In one transaction it SHALL claim the dispatch ID, bind it to the principal, target generation, plan digest and policy identity, record the mutation intent and consume any approval before submitting. ExOS SHALL return the stored receipt for an identical redelivery, reject reuse of a dispatch ID with a different plan, and submit each claimed plan at most once. ExOS SHALL reconcile an unfinished receipt from the stored native operation ID or the planned instance name, and SHALL NOT resubmit automatically.

#### Scenario: Concurrent delivery

- **WHEN** two deliveries with the same dispatch ID arrive concurrently
- **THEN** exactly one claims the receipt, Incus receives at most one create submission, and both callers receive the same receipt

#### Scenario: Conflicting reuse

- **WHEN** a dispatch ID already claimed for one plan arrives with a different plan
- **THEN** ExOS rejects the call and submits nothing

#### Scenario: Restart after native acceptance

- **WHEN** the host restarts after Incus accepted the create and before the gateway received a reply
- **THEN** redelivery returns the reconciled receipt and Incus receives no second create submission

#### Scenario: Audit commit failure

- **WHEN** the receipt, intent or approval consumption cannot be committed
- **THEN** no Incus mutation occurs and the agent receives a `not_submitted` outcome

### Requirement: Governed outcome stages

Each governed result and error SHALL carry an optional, additive `governance` object with the stage, target ID, enrollment generation where applicable, policy identity, plan digest when known, dispatch ID and correlation ID, while the shared Incus result fields keep their meaning. The stage SHALL be `not_submitted` when no native request was sent, `accepted` when Incus returned an operation ID not yet observed to finish, `completed` when the outcome was observed, and `indeterminate` when a native request may have been accepted.

#### Scenario: Denial reported through Dex

- **WHEN** ExOS denies a forwarded create before native submission and Dex marks the executor error as dispatched
- **THEN** the error's `governance.stage` is `not_submitted` and identifies the target, policy identity and dispatch ID

#### Scenario: Native acceptance

- **WHEN** Incus accepts the create and the bounded wait ends before the operation finishes
- **THEN** the result reports `accepted` with the native operation ID

#### Scenario: Reply lost after dispatch

- **WHEN** ExOS submitted the create and the provider result can no longer be confirmed
- **THEN** the outcome is `indeterminate` and correlated, and no layer automatically repeats the operation

### Requirement: Closed alternative write paths

While governed mode is active for a target, credentials a gateway issues to agents SHALL reach no mutating Incus operation for that target except through ExOS admission. Mutating operations without a governed provider SHALL be unavailable to those credentials. Operators SHALL keep separate credentials for recovery, and the host runtime SHALL remain able to recover the outer VM when the ExOS appliance is unavailable.

#### Scenario: Ungoverned update after a governed create

- **WHEN** an agent with governed credentials creates an instance and then calls `incus_instance_update` to set `security.privileged`
- **THEN** the update is refused before reaching Incus

#### Scenario: Alternative entry points

- **WHEN** an agent that holds only governed credentials attempts a write through a native MCP operation, the native Incus API, an exec operation or Docker
- **THEN** the write either passes through the same ExOS decision or is denied before reaching Incus

#### Scenario: Guest service failure

- **WHEN** the ExOS service or appliance is down
- **THEN** an authorized operator can still inspect and recover the outer VM through the ordinary runtime path
