# Proposal

## Why

A host can have one Incus project for each repository that its agents work in. The owner then wants to read what happened in one of them. **The journal cannot answer that today.** Only the intent of a read names its project, inside the metadata. Requests for creates, approvals, results and refusals name none.

## What Changes

- **Every journal entry has a field for its project.** It is covered by the hash, has an index, and says plainly when an entry belongs to no project.
- **A reader can ask for one project** in the journal, the activity feed and the list of executions.
- **There is still one journal and one hash chain.** A filtered view cannot prove that the journal is complete. Whoever verifies it reads everything, as today.
- **A project's name is now readable in the journal** for whoever may read the entry. Until now a request that waits for approval held only a keyed digest of it.

## Not in this change

- A journal for each project.
- The address of a repository. ExOS knows only the project's name. A host shows the address beside it.
- The project of requests that go through the router to Incus or Docker. Their entries say that the project is not known.

## Capabilities

### Modified Capabilities

- `execution-journal`: the field and the filter.
- `governed-provider-execution`: how ExOS finds the approvers of a waiting request.

## Impact

- `ExOS.Journal`, its first migration, the projections of executions and approvals, the readers of the journal and the feed, and the pages for gateways.
- **The input of the hash changes.** Whoever verifies the chain outside ExOS has to know the new field. No host has a journal to keep, because ExOS has not launched. So the first migration changes, and there is no conversion.
