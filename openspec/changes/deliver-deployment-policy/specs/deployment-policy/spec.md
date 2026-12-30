# Spec Delta

## ADDED Requirements

### Requirement: Policy document delivered by the host

In `baseline` and `standalone` mode, a host SHALL be able to give ExOS its document as a read-only file. ExOS SHALL look at the file each time it opens the policy, before it accepts requests after a start, and at least every five seconds while it runs. It SHALL refuse a file that an account other than root owns or can write. It SHALL check the file like every other document of that mode. A document with a revision that is higher than all used ones SHALL become active together with a journal entry that names its revision and digest. ExOS SHALL NOT accept a baseline or a standalone document through a gateway request.

A file that is missing, damaged or refused SHALL NOT stop ExOS and SHALL NOT change the stored policy.

A new document SHALL take effect without a restart and SHALL NOT end a waiting request by itself. ExOS SHALL check a waiting request against the policy in force at its decision and at admission. No operation that an agent can call SHALL change the file or activate a document.

#### Scenario: First baseline

- **WHEN** a host without a policy starts ExOS with a valid baseline for its own host ID
- **THEN** the baseline is active before ExOS accepts the first request, and the journal has one entry for it

#### Scenario: Same document again

- **WHEN** ExOS restarts with the document that is already active
- **THEN** nothing is activated and the journal gets no entry

#### Scenario: Another project while a request waits

- **WHEN** a create waits for approval in `web`, and the host delivers a baseline that also names `api`
- **THEN** `api` is open within five seconds without a restart, and the create in `web` can still be approved

#### Scenario: Project taken away while a request waits

- **WHEN** a create waits in `api`, and the host delivers a baseline without `api`
- **THEN** the create can no longer be admitted and ends as `not_submitted`, and a request in `web` goes on waiting

#### Scenario: Document that comes too early

- **WHEN** the host delivers a document whose `not_before` is still ahead, and does not touch the file again
- **THEN** ExOS refuses it at first, and takes it within five seconds after that time has come

#### Scenario: Restored database

- **WHEN** the database comes from a backup with an older baseline that names a project which the present file does not name
- **THEN** ExOS activates the present file first, and owner grants from the backup allow nothing in that project

#### Scenario: Missing file

- **WHEN** ExOS starts and the host has put no document there
- **THEN** ExOS runs, a stored policy stays in force, and without one governed operations are refused

#### Scenario: Document for another host

- **WHEN** the file names another host than the seed
- **THEN** ExOS refuses it, and it opens nothing

### Requirement: Unchanged document is no refresh

ExOS SHALL NOT lift a stop because of an unreliable clock when it finds the document that is already active, at a start or while it runs. Only a document with a higher revision SHALL lift it.

#### Scenario: Clock turned back

- **WHEN** an owner grant has expired, the clock is turned back and ExOS restarts with the same baseline
- **THEN** the policy stays stopped, and the expired grant allows nothing

### Requirement: Projects opened and closed in the journal

When a policy document becomes active, ExOS SHALL record in the same transaction one entry for each target and project that the new baseline opens or closes, and one for each in which the owner grants allow something to other principals than before. Each SHALL have the project as its namespace. An entry about access SHALL name the principals that were added and removed, at most 32 of each, with the number of the others. The entry for owner grants SHALL have the owner who signed them as principal.

#### Scenario: Project for one agent

- **WHEN** the owner approves the project `api` for `agent:build`, and the host delivers the baseline and then the owner grants
- **THEN** the journal has one entry that `api` was opened and one that `agent:build` got access to it, the second with the owner as principal

### Requirement: Report of the delivered document

ExOS SHALL report for the host whether the delivered document is active, refused or missing, with a reason for a refusal, the SHA-256 of the bytes that it read, the revision and digest of the active document, and the highest revision that was used. The report SHALL be readable only on the host, by root and by ExOS itself. It SHALL NOT name a project, an image or a principal. It SHALL always be from the present run of ExOS.

#### Scenario: Revision was used before

- **WHEN** the host delivers a document whose revision is lower than one that was used
- **THEN** the report says `policy_older` and names the highest revision, so that the host can choose a higher one

#### Scenario: No policy in force

- **WHEN** no document is active and nobody may read the policy through the gateway
- **THEN** the host still learns from the report why

### Requirement: Projects for governed writes in baseline mode

In `baseline` mode ExOS SHALL take the projects in which a governed write is open from the active baseline, and SHALL NOT need or use an entry in the host configuration for it. The policy SHALL still decide on the caller, the project and the exact plan at the submission and at admission, and every governed write SHALL still need a recorded approval. A principal that the baseline allows only through `new_principals` SHALL be able to submit a governed write only through the gateway that the entry names. A principal that the baseline lists by name counts from every gateway of the seed. The other modes SHALL keep the entry.

#### Scenario: Project only in the baseline

- **WHEN** the baseline and the owner grants allow an agent to create in `agents`, and the host configuration has no entry
- **THEN** ExOS records the request, and it waits for approval

#### Scenario: Another gateway

- **WHEN** the seed has the gateways `macus` and `other`, the baseline allows creates only for new principals of `macus`, and `other` submits a create for a principal that the owner grants name
- **THEN** ExOS refuses it without asking the provider

#### Scenario: Project only in the host configuration

- **WHEN** the host configuration names `builds` and the baseline does not
- **THEN** ExOS refuses a create in `builds` without asking the provider
