# Proposal

## Why

A host can keep the work of its agents apart, for example with one Incus project for each repository. The owner then wants to read what happened in one of them. **The journal cannot answer that today.** Only the intent of a read names its project, inside the metadata. Requests for creates, approvals, results and refusals name none.

What such a place is called differs. Incus has projects, and another provider can have something else or nothing. So the journal needs a word of its own.

## What Changes

- **A journal entry can have a `namespace`:** one name, in its own field. The hash covers it, and it has an index. ExOS core gives it no meaning. An entry that belongs to none leaves it empty and says so.
- **It counts only together with the target.** The same name on two targets means two namespaces.
- **Each operation declares which field of its input is the namespace,** or that it has none. For the Incus provider it is `project`.
- **A reader can ask for one namespace** in the journal, the activity feed and the list of executions.
- **There is still one journal and one hash chain.** A filtered view cannot prove that the journal is complete. Whoever verifies it reads everything, as today.
- **The name is now readable in the journal** for whoever may read the entry. Until now a request that waits for approval held only a keyed digest of it.

## Not in this change

- A journal for each namespace, or namespaces within namespaces.
- The policy. It keeps its field `projects`.
- The address of a repository. A host shows it beside the name.
- The namespace of requests that go through the router to Incus or Docker. Their entries say that it is not known.

## Capabilities

### Modified Capabilities

- `execution-journal`: the field and the filter.
- `governed-provider-execution`: the declaration in a contract, and how ExOS finds the approvers of a waiting request.

## Impact

- `ExOS.Journal`, its first migration, the projections of executions and approvals, the descriptor of a capability, the readers of the journal and the feed, and the pages for gateways.
- The contracts of `exos-incus` and the check of the provider SDK get one more line.
- **The input of the hash changes.** Whoever verifies the chain outside ExOS has to know the new field. No host has a journal to keep, because ExOS has not launched. So the first migration changes, and there is no conversion.
