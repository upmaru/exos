# Proposal

## Why

In `baseline` mode ExOS needs two documents. The owner sends the owner grants with a signed request. **Nothing brings the baseline.** ExOS can only take one through an internal function that no packaged host calls. The baseline also says who the owner is, so without it the owner cannot send owner grants either, and no agent can read or create anything.

A create needs one more thing that no packaged host can set: an entry in the host configuration with the projects in which it is open.

## What Changes

- **The host's provisioner puts the document into a directory** that ExOS can only read. ExOS activates it when it starts, before it takes requests. This works for `baseline` and `standalone`.
- **A new document takes effect while ExOS runs,** within five seconds. Another project can be opened without a restart, and waiting requests stay.
- **The journal says which project was opened or closed,** and which agents got it or lost it.
- **ExOS writes a small report** of what became of the document, so that the provisioner can correct it without a policy in force.
- **A document that has not changed is no refresh.** Restarting does not lift a stop because of the clock.
- **In `baseline` mode the baseline is the only list of projects for creates.** The entry in the host configuration is no longer read there.

## Not in this change

- What a baseline contains and where its content comes from. That belongs to each host. For Macus it is the change `deliver-exos-baseline` in upmaru/macus.
- `enrolled` mode. Its documents come from an authority and are signed.
- How an agent asks for a project and how the owner decides. That belongs to the host, because only the host can make the project.
- When a create needs no person. That is the change [`add-approved-normals`](../add-approved-normals/proposal.md).

## Capabilities

### Modified Capabilities

- `deployment-policy`: delivery of a document by the host, the report, and the projects for governed writes in `baseline` mode.
- `governed-provider-execution`: the requirement “Governed writes at the intake” asks for an entry in the host configuration only in the other modes. `add-governed-incus-providers` adds that requirement, so it is archived first.

## Impact

- `ExOS.Policy.Store`, `ExOS.Capability.Policy`, `config/runtime.exs` and the NixOS module. No new table and no new route.
- The entries for projects use the field `namespace` of [`record-journal-namespaces`](../record-journal-namespaces/proposal.md).
- It needs the options for the policy mode, [upmaru/exos#138](https://github.com/upmaru/exos/pull/138).
- It replaces one decision of `add-governed-incus-providers` for `baseline` mode, see [choice 1](design.md#what-the-owner-chooses).
