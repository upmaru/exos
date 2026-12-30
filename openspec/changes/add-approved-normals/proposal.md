# Proposal

## Why

Today a person approves every create. That is right for something new. It is a burden for the tenth container of the same kind: people begin to approve without reading.

The owner of a host should be able to say once what is normal for one agent in one project, and be asked only about what goes beyond it.

## What Changes

- **An approved normal:** explicit limits for one agent in one namespace, which for Incus is a project. They cover the images, the CPUs, memory and disk of one container, the networks, and a total for the project. Only the owner sets or changes it.
- **Three results for a create.** Inside the normal it is approved automatically, recorded and visible. Above it, the owner is asked and sees exactly what differs. Above what the host can safely give, it is refused.
- **Three answers of the owner:** deny, approve once, or approve and make this the new normal.
- **Some things always ask,** also inside the normal: restricted settings, privileged containers, paths of the host, and settings whose value the owner cannot see.
- **The disk gets a limit** in the policy, like CPUs and memory.
- **Automatic approval is off at first.** The baseline and the owner grants each have to allow it. Until then ExOS compares every create and says what would have happened, and a person still decides.

## Not in this change

- Any rule that learns. A normal is a list of limits, and never a score or an average of what was approved.
- Normals for other operations than the create of an instance.
- Normals in the modes `enrolled` and `standalone`. They have no owner whom the policy names.
- Policy drafts. An agent cannot propose a normal, and this change needs no draft. [More in the design](design.md#10-relation-to-policy-drafts).

## Capabilities

### New Capabilities

- `approved-normals`: the record, the comparison, the decision with a new normal, and the approval that a normal gives.

### Modified Capabilities

- `deployment-policy`: a third value for `approval`, the limit for the disk, and what the host can safely give.

## Impact

- `ExOS.Policy`, the approvals and the admission of governed writes, the journal's projections, one route for the owner, and a new optional field in the decision.
- `opsmaru_incus` reports the size of disks and the amounts of an existing instance. `exos-incus` reports what the projects use. Both are changes of their own.
- It changes a rule of [`add-governed-incus-providers`](../add-governed-incus-providers/design.md): that every create needs an approval by a person.
- It needs [`record-journal-namespaces`](../record-journal-namespaces/proposal.md) and [`deliver-deployment-policy`](../deliver-deployment-policy/proposal.md).
