# package-generations Specification

## Purpose

Manages reproducible Nix software selections independently for each authorized user or agent profile.

## Requirements

### Requirement: Pinned discovery and planning

ExOS SHALL discover packages, inspect metadata and plan changes from identified pinned sources. A plan SHALL identify target profile, base generation, intended package versions and changes, and applicable approval. Planning SHALL have no activation effects.

#### Scenario: Inspect and preview Git

- **WHEN** an authorized agent searches for Git, inspects its metadata and plans installation twice against unchanged inputs
- **THEN** both plans identify the same pinned source, package selection and base generation and leave the active profile unchanged.

#### Scenario: Unknown package

- **WHEN** the requested name does not resolve in the pinned source
- **THEN** the client receives a structured resolution failure and the active generation is unchanged.

### Requirement: Profile-scoped generation lifecycle

ExOS SHALL create separately addressable software environments and support listing, installing, removing and updating packages within authorized profiles, selecting retained generations and rolling back. Updates SHALL use explicit pinned inputs. Distinct profiles SHALL support distinct available package versions.

#### Scenario: Two software environments

- **WHEN** the operator provisions two authorized profiles and agents select different available versions of the same package
- **THEN** each profile lists its own pinned version while the host system package selection stays unchanged.

#### Scenario: Update and rollback

- **WHEN** an agent updates to a version in an approved new pin, removes the package with approval and selects the retained pre-update generation
- **THEN** the active profile again lists the pre-update version and pin.

#### Scenario: Host scope denied

- **WHEN** an agent scoped to its own environment requests a change to core OS, host extension or guest packages
- **THEN** the request cannot change any of those scopes.

### Requirement: Atomic and retry-safe activation

Profile activation SHALL expose a complete old or new generation, serialize or detect conflicting writes, reject stale plans, and return an unchanged result for an already-satisfied install. Recovery SHALL reconcile the observed generation before another mutation is admitted.

#### Scenario: Failed realization

- **WHEN** a Nix build or download fails before activation
- **THEN** the prior generation remains active and the failure is traceable.

#### Scenario: Competing changes

- **WHEN** two different changes are planned from the same base and one activates first
- **THEN** the other cannot silently overwrite the new state and must be replanned.

#### Scenario: Retry after activation

- **WHEN** a caller repeats an install after the requested package became active
- **THEN** the operation reports the satisfied selection without creating a duplicate generation.
