# Spec Delta

## ADDED Requirements

### Requirement: Project of a journal entry

Every journal entry SHALL have a field for the project that it belongs to. The hash of the entry SHALL cover it, the database SHALL have an index for it, and it SHALL be `null` for an entry of no project. The field SHALL be present in every document of an entry, also when it is `null`. All entries SHALL stay in one journal with one chain.

Every entry of a governed write or of a read through a provider SHALL have the project of its input, also an entry that ExOS makes after a restart. A refusal SHALL have the project that the caller named only if the active policy opens that project to a principal. Otherwise the field SHALL be `null`, the entry SHALL say that the project is unknown, and the name SHALL stand only in sealed content. Only an operator reader SHALL be able to read a refusal.

ExOS SHALL refuse to write an entry that needs a project and has none.

#### Scenario: Create from its request to its end

- **WHEN** a create in `web` is requested, approved, admitted and ends after a restart of ExOS
- **THEN** each of its entries has the project `web`

#### Scenario: Entry of no project

- **WHEN** ExOS records a new reader key
- **THEN** the document of the entry has `project` with `null`

#### Scenario: Invented project

- **WHEN** an agent submits a create in a project that no policy names
- **THEN** the refusal has the project `null` and is marked as unknown, and the name is in no metadata

#### Scenario: Changed project

- **WHEN** somebody changes the project of a stored entry
- **THEN** the verification of the chain fails at that entry

### Requirement: Journal read by project

A reader SHALL be able to limit the journal, the activity feed and the list of executions to one project, or to the entries of no project. The limit SHALL only take entries away from what the reader may see. An unknown project SHALL give an empty answer that does not say that it is unknown. A cursor SHALL keep its meaning with and without the limit.

A filtered answer SHALL say that it is filtered. It SHALL NOT count as a proof that the journal is complete, and verification SHALL read every entry.

#### Scenario: Owner looks at one project

- **WHEN** an operator reader asks for the entries of `web`
- **THEN** they get every entry of `web` that is still there, in the order of the journal, and none of another project

#### Scenario: Agent uses the filter

- **WHEN** an agent asks for the entries of a project in which another agent works
- **THEN** it gets only its own entries there, or none

#### Scenario: Filtered page given to a verifier

- **WHEN** a gateway tries to verify the journal with filtered pages
- **THEN** the verification refuses them and moves no checkpoint
