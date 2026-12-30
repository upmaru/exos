# Spec Delta

## ADDED Requirements

### Requirement: Namespace of a journal entry

Every journal entry SHALL have a field for the namespace that it belongs to. A namespace SHALL be one name without levels, of at most 255 characters, and SHALL count only together with the target of the entry. ExOS core SHALL give it no meaning beyond being equal or not. The hash of the entry SHALL cover the field, the database SHALL have an index for it with the target, and it SHALL be `null` for an entry that belongs to none. The field SHALL be present in every document of an entry, also when it is `null`. All entries SHALL stay in one journal with one chain.

Every entry about an operation whose contract declares a namespace SHALL have the one in its checked input, also an entry that ExOS makes after a restart. ExOS SHALL take it from nothing else, neither from the gateway nor from the caller. A refusal SHALL have the namespace that the caller named only if the active policy opens it to a principal. Otherwise the field SHALL be `null`, the entry SHALL say that the namespace is unknown, and the name SHALL stand only in sealed content. Only an operator reader SHALL be able to read a refusal.

ExOS SHALL refuse to write an entry that needs a namespace and has none.

#### Scenario: Create from its request to its end

- **WHEN** a create in the Incus project `web` is requested, approved, admitted and ends after a restart of ExOS
- **THEN** each of its entries has the namespace `web`

#### Scenario: Entry of no namespace

- **WHEN** ExOS records a new reader key
- **THEN** the document of the entry has `namespace` with `null`

#### Scenario: Invented project

- **WHEN** an agent submits a create in a project that no policy names
- **THEN** the refusal has the namespace `null` and is marked as unknown, and the name is in no metadata

#### Scenario: Changed namespace

- **WHEN** somebody changes the namespace of a stored entry
- **THEN** the verification of the chain fails at that entry

### Requirement: Journal read by namespace

A reader SHALL be able to limit the journal, the activity feed and the list of executions to one namespace of one target, or to the entries that belong to none. A reader who sees more than one target SHALL have to name the target. The limit SHALL only take entries away from what the reader may see. An unknown namespace SHALL give an empty answer that does not say that it is unknown. A cursor SHALL keep its meaning with and without the limit. Neither the end of a page nor its size SHALL tell a reader of entries that they may not see. The signed path of a subscription SHALL have the limit, and a renewal SHALL NOT change it.

A filtered answer SHALL say that it is filtered. It SHALL NOT count as a proof that the journal is complete, and verification SHALL read every entry.

#### Scenario: Owner looks at one namespace

- **WHEN** an operator reader asks for the entries of `web`
- **THEN** they get every entry of `web` on that target that is still there, in the order of the journal, and no other

#### Scenario: Same name on two targets

- **WHEN** two targets have a namespace `web`, and a reader who sees both asks for `web` without a target
- **THEN** ExOS refuses the filter, and with a target it answers with the entries of that one only

#### Scenario: Entries of the host that name no target

- **WHEN** an operator reader on the host ID asks the journal for the entries that belong to no namespace of the host
- **THEN** they also get the entries that have no target, and a reader who asks for another target does not

#### Scenario: Agent uses the filter

- **WHEN** an agent asks for the entries of a namespace in which another agent works
- **THEN** it gets only its own entries there, or none

#### Scenario: Filtered page given to a verifier

- **WHEN** a gateway tries to verify the journal with filtered pages
- **THEN** the verification refuses them and moves no checkpoint
