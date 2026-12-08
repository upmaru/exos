# Deployment policy

## Purpose

Defines how a deployment installs and activates policy for capabilities, including who can grant authority and how hosts handle policy changes and outages.

## ADDED Requirements

### Requirement: Deployment policy authority

ExOS SHALL select its policy authority from trusted deployment configuration. A Macus appliance SHALL enforce the Macus baseline and local operator grants together. An enrolled Opsmaru cloud host SHALL use Opsmaru as its policy authority. Standalone ExOS SHALL accept an operator-supplied policy through protected local configuration.

#### Scenario: Macus owner restricts the baseline

- **WHEN** the Macus baseline permits two projects and the local grant permits only one
- **THEN** the effective grant covers only the one permitted by both policies

#### Scenario: Macus grant exceeds the baseline

- **WHEN** a local grant permits a project excluded by the Macus baseline
- **THEN** ExOS refuses operations in that project without invoking the provider

#### Scenario: Central host policy authority

- **WHEN** an enrolled cloud host receives policy from Opsmaru and an agent submits a different policy as operation input
- **THEN** the host continues to enforce the Opsmaru policy and the agent cannot replace it

#### Scenario: Standalone policy

- **WHEN** a standalone operator configures local policy and a provider
- **THEN** ExOS applies the local policy without a Macus or Opsmaru connection

### Requirement: Verified policy activation

ExOS SHALL validate the issuer, target, revision, applicable enrollment generation, and validity of each policy before activation. Policy activation SHALL be atomic and reject older revisions. Only the trusted administrative path SHALL activate policy.

#### Scenario: Invalid replacement policy

- **WHEN** a host receives a malformed, wrong-target, untrusted, or older policy revision
- **THEN** it rejects the replacement and keeps the previous policy only while it remains valid

#### Scenario: Revocation after discovery

- **WHEN** a new policy revokes an agent's grant after discovery and before execution admission
- **THEN** ExOS checks the new revision and denies execution before any provider effect

### Requirement: Bounded use of disconnected policy

An enrolled cloud host SHALL enforce the authenticated expiry of the last verified Opsmaru policy, including after restart. ExOS SHALL deny governed writes when no valid policy is active.

#### Scenario: Host loses contact with Opsmaru

- **WHEN** a host restarts while disconnected from Opsmaru and its last verified policy remains valid
- **THEN** reachable, otherwise authorized calls can use that policy until expiry

#### Scenario: Policy expires during disconnection

- **WHEN** the last verified policy expires and the host cannot refresh it
- **THEN** a governed write is refused before provider dispatch
