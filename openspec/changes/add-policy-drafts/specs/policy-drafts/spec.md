# policy drafts

## Purpose

Lets an agent propose owner grants that ExOS validates and compares, and that only a designated owner can apply.

## ADDED Requirements

### Requirement: Reading policy

In `baseline` mode ExOS SHALL provide `policy.get` under the `policy.read` grant, returning the active policy identity, the owner grants and what the baseline allows for the operations the caller can discover, and nothing about other principals' credentials or approval contents.

#### Scenario: Agent reads before drafting

- **WHEN** Claude on the Mac with `policy.read` calls `policy.get`
- **THEN** it receives the active owner-grant revision, its entries and the baseline limits for the operations it can discover.

### Requirement: Proposing drafts

ExOS SHALL provide `policy.drafts.propose`, `policy.drafts.get` and `policy.drafts.withdraw` under the `policy.propose` grant, for the caller's own drafts. A draft SHALL carry a complete owner-grant document, its base revision, a summary and optional explanations per entry, at most 256 KiB in all. ExOS SHALL validate it with the owner-grant rules, store entries the baseline excludes with their reasons as a `refused` draft, keep one open draft per proposing principal by replacing it with a new draft revision, and SHALL NOT change the active policy.

#### Scenario: Propose

- **WHEN** an agent proposes a document that adds `incus_instance_create` for containers in `agents-sandbox`
- **THEN** ExOS stores a `proposed` draft, the active owner grants are unchanged, and the activity channel carries `policy.draft_proposed`.

#### Scenario: Outside the baseline

- **WHEN** a draft grants `security.privileged` and the baseline excludes it
- **THEN** the draft is `refused`, names that entry and the reason, and cannot be applied.

#### Scenario: Revised draft

- **WHEN** the same agent proposes again before the owner decides
- **THEN** the open draft is replaced with revision 2 and `policy.draft_updated` is emitted.

### Requirement: Comparison and widening marks

ExOS SHALL compute each draft's added, removed and changed entries against its base revision and SHALL mark every entry that widens access: a new operation, target, project, image or remote, config key or device type, a raised limit, a new approver or operator reader, a removed approval requirement, or an approval that a normal may give where a person had to. A draft SHALL NOT contain an approved normal. The marks SHALL come from the documents alone.

#### Scenario: Widening explained as narrowing

- **WHEN** a draft's explanation calls an entry "tightening" but the entry adds a project
- **THEN** ExOS marks the entry as widening.

### Requirement: Owner applies or rejects

ExOS SHALL apply a draft only through `POST /policy/drafts/{id}/apply` from a designated owner, binding the draft ID, revision and digest, only while the draft is `proposed` and its base revision is the active owner-grant revision, and SHALL activate it exactly as `PUT /policy/owner-grants` does, recording the draft in the new revision. A base that is no longer active SHALL be refused with `draft_stale`. `POST /policy/drafts/{id}/reject` SHALL require the designated owner and a proposed draft and SHALL record the decision and an optional note that `policy.drafts.get` returns to the proposer. Both decisions SHALL atomically match the reviewed draft ID, revision and digest before transition. No grant SHALL let an agent use either route.

#### Scenario: Draft changed during review

- **WHEN** the owner applies or rejects an earlier revision, even with an identical document digest
- **THEN** ExOS returns `draft_changed` and leaves the current draft and active policy unchanged.

#### Scenario: Owner applies

- **WHEN** the owner applies a `proposed` draft whose base is active
- **THEN** ExOS activates it as the next owner-grant revision, later decisions record that revision, and `policy.drafts.get` reports `applied`.

#### Scenario: Agent tries to apply

- **WHEN** an agent credential calls the apply route
- **THEN** ExOS refuses it and the active policy is unchanged.

#### Scenario: Stale base

- **WHEN** the owner applies a draft after another owner-grant revision became active
- **THEN** ExOS refuses with `draft_stale` and the draft becomes `stale`.

### Requirement: Draft retention

Drafts SHALL expire 7 days after their last revision if undecided and SHALL be pruned 30 days after they are decided or expire. The journal SHALL record proposal and decision metadata, and applied documents SHALL remain in the policy history.

#### Scenario: Expiry

- **WHEN** a draft is not decided within 7 days of its last revision
- **THEN** it becomes `expired` and `policy.draft_expired` is emitted.
