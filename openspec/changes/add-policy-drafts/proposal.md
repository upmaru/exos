# Proposal

## Why

In `baseline` mode the owner changes what agents may do by replacing the owner grants (`PUT /policy/owner-grants`, upmaru/exos#5). Writing that document by hand means knowing every operation, project, image, config key and approval rule. The owner already works with an agent (Claude Code or Codex on the Mac) that can read the operation catalogue and turn "let agents in agents-sandbox create containers, never privileged ones" into grants.

An agent must never change policy itself: a policy it applies could grant it anything the baseline allows. So the agent proposes, ExOS checks the proposal against the baseline and shows exactly what it changes, and only a designated owner applies it.

## What Changes

- **Drafts as operations.** `policy.get` returns the active owner grants and the baseline's limits as the caller may see them. `policy.drafts.propose` submits a complete replacement owner-grant document based on a named revision, with a summary and a short explanation per entry. `policy.drafts.get` reads a draft and the owner's decision; `policy.drafts.withdraw` withdraws it.
- **Checked and compared by ExOS.** A draft is validated with the same rules as `PUT /policy/owner-grants`. ExOS stores it with a diff against its base revision, marks every entry that widens access (a new operation, a wider target, a restricted key, a new approver), and lists entries the baseline refuses. Nothing takes effect.
- **Only the owner applies.** `POST /policy/drafts/{id}/apply` from a designated owner activates the draft's document atomically as the next owner-grant revision, binding the draft's digest and base revision. A draft whose base is no longer active is refused as `draft_stale`. `POST /policy/drafts/{id}/reject` binds the same reviewed draft revision and digest and records the owner’s decision and an optional note the agent can read.
- **Live.** Draft events (`policy.draft_proposed`, `updated`, `applied`, `rejected`, `withdrawn`, `expired`) go to the activity channel, so the owner's console updates as the agent revises its proposal.
- **Grants.** `policy.read` and `policy.propose` are ordinary grants an outside agent can hold. No grant lets an agent apply.

## Capabilities

### New Capabilities

- `policy-drafts`: reading policy, proposing, comparing, applying and rejecting drafts.

### Modified Capabilities

None in main specs. Builds on upmaru/exos#5 (`add-governed-incus-providers`, owner grants through the gateway).

## Impact

- **Prerequisites:** upmaru/exos#5 for owner grants and `GET /policy`; `add-batch-execution` is not needed.
- **Macus:** exposes the operations through `/mcp`, shows drafts on the Policy page and relays the owner's Apply or Reject (macus `add-policy-drafts`).
- **Hosts in `enrolled` or `standalone` mode:** refuse the operations, as they refuse owner grants.
