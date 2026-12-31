# Tasks

Three kinds of evidence are kept apart: tests with fixtures (1), a real Incus in CI (3.1), and the test with a real agent (3.2). None counts for another.

| Needed for | Tasks |
| --- | --- |
| **The first version** | 0.1, 1.1 to 1.7, 2.1, 2.2, 3.1, 3.2 |
| Turning automatic approval on | 3.2 has passed, and then 3.3 |

**At the same time:** 1.1, 1.2, 2.1 and 2.2 touch different files and need nothing of each other. 1.3 needs 1.1 and 1.2. 1.4, 1.5 and 1.6 follow in this order, because they change the same modules.

## 0. Decision

- [ ] 0.1 **Owner decision:** the seven choices at the start of the design. Verification: strict validation after the answers are recorded.

## 1. ExOS core

- [x] 1.1 Add `normal`, `capacity` and the limit `disk_bytes` to the policy document. Verification: each pair of values in both documents gives the strictest one. An owner grant with `normal` inside `always` is refused, and so is a baseline with `normal` and without `capacity`, `capacity` in owner grants, and a create without a stated disk. Reads behave as before. A policy from before this change has the same effect.
- [x] 1.2 Add the record of a normal with its entry and its projection. Requires task 1.1 of [`record-journal-namespaces`](../record-journal-namespaces/tasks.md). Verification: each transition of design decision 2 and each that is not allowed, a second active revision that the database refuses, the same namespace on two targets with a normal each, replay from the start and from a snapshot after old entries were removed, and a normal with a restricted setting, a host path, too many items or too many bytes. No table of events exists. The table has the column `namespace`, the test over all tables from that task still finds no `project` or `projects`, and the metadata of the entry has neither of them. It has no `target` and no `namespace` either, and it names the agent while the entry's own fields name the owner. Replay gives back the whole document of design decision 1 with the same digest, for the same limits in two namespaces and on two targets, whose digests differ. [Tests](../../../test/exos/normals_test.exs), [the graph](../../../test/exos/lifecycle/graphs_test.exs) and [the columns](../../../test/exos/journal/namespace_test.exs). The record refuses every setting that its caller names as restricted. Task 1.5 has to give it those of the plan.
- [ ] 1.3 Compare a plan with the normal and put the result into the preview. Requires 1.1 and 1.2. Verification: a table of cases with one more and one less for each field, each reason of `asks_because`, and several at once. A test that changes a random part of a plan inside the normal finds none that is above it and passes. A hundred approvals once, each slightly larger than the one before, leave the normal and the result the same. A restricted setting and a restricted device ask although the normal lists them. `plan_sha256` changes with the comparison. [Comparison cases](../../../test/exos/normals/comparison_test.exs) and [sealed preview and approvals](../../../test/exos/normals/preview_test.exs) use a scripted provider and an explicit usage report. The live path still needs 1.4 to obtain that report and 2.1 and 2.2 to supply the amounts.
- [ ] 1.4 Ask the provider for the use, reserve at admission, and refuse above the capacity. Requires 1.3 and the form of 2.2, which a scripted provider can give. Verification: twenty requests at once for one free place, of which one is admitted without a person. The same for the last memory of the host over two projects. A restart between admission and the end of a create keeps the reservation. An owner's yes after the memory was used up ends as `capacity_exceeded`. An answer that is too old, one that is missing, an instance without a limit, and little free memory.
- [ ] 1.5 Take the decision with a normal, and add `GET /normals` and `PUT /normals`. Requires 1.2 and 1.3. Verification: each row of the tables in design decisions 3 and 6, a repeated decision with the same and with another normal, two owners at once, an agent and an approver who is no owner on each route, and a stop between the decision and the normal, after which there are both or none. A decision with a normal that lists a restricted setting of its plan is refused. `PUT /normals` cannot know that, and a create with this setting still asks. Access that ends withdraws the normal, and access that comes back starts without one.
- [ ] 1.6 Approve by a normal. Requires 1.4 and 1.5. Verification: with `always` in one of the documents nothing is approved without a person, and the preview says `automatic_off`. With `normal` in both, a create inside is admitted once, and its approval names the normal and no person, in the journal, the feed, the snapshot and the status. Each thing that always asks does so inside the normal too. A normal that is made smaller at the same moment is used either before or after the admission and never in part.
- [ ] 1.7 Describe the three results, the record, the routes, the reasons and the capacity in `docs/deployment-policy.md`, `docs/capability-dispatch.md` and `docs/execution-intake.md`. For each check in 1.1 to 1.6, break it once and confirm that a test fails.

## 2. The provider

- [ ] 2.1 In `upmaru/opsmaru-incus`: report `disk_bytes` in the effects of a plan, and the same amounts for an existing instance. Verification: a change there with tests for each unit, no size, several disks, a disk from another pool and a volume that exists already. A link to its release here.
- [ ] 2.2 `exos-incus` answers with the use of its projects on `POST /provider/usage`, and the protocol describes it. Requires 2.1 for the amounts. Verification: a scripted Incus with instances of the owner, stopped ones, some without a limit, limits from a profile, a project without instances, 64 projects, and one that was closed in between. Core refuses an answer in another form.

## 3. Together

- [ ] 3.1 The NixOS test with a real Incus. Requires 1.6 and 2.2. Verification: a restricted certificate can read the free memory and the free disk. The use fits what Incus shows. An instance is in it from the moment at which Incus accepts the create. If one of these is different, correct the design first.
- [ ] 3.2 The test with a real agent on a host, with automatic approval off. It belongs to each host, for Macus to `upmaru/macus`. Verification: a link to its record. For each create it compares what ExOS would have done with what the owner did. No create that the owner denied would have passed. The part that is kept free was enough while the agents' instances used all of their memory.
- [ ] 3.3 Only after 3.2: a host may put `normal` into its baseline. Verification: a link to that change.
