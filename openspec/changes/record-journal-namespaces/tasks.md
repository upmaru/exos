# Tasks

**1.1 to 1.5 are needed for the first version.** 1.1 comes first, and 1.2 can run beside it. After both, 1.3, 1.4 and 1.5 touch different files and can run at the same time. Task 1.8 of `deliver-deployment-policy` and task 1.2 of `add-approved-normals` need only 1.1.

## 0. Decision

- [ ] 0.1 **Owner decision:** the two choices at the start of the design. Verification: strict validation after the answers are recorded.

## 1. Implementation

- [ ] 1.1 Add the field to the first migration, the entry, the document and the hash. Verification: an entry with a namespace, one of none and one with `namespace_unknown` each verify, and a changed one breaks the chain. An entry whose kind needs a namespace and has none is refused and undoes its write, and so is one with a namespace and no target, and a name outside the pattern. A fixture with all three, which other verifiers can use. The database refuses to change the field.
- [ ] 1.2 Declare it in the contracts: the descriptor of core, the check of provider contracts, the packager of the SDK, and the operations of `exos-incus`. Verification: each rule of design decision 2 broken once is refused, by the packager and by core. A contract with the property `project` and another declaration, and one without a declaration. Every operation of ExOS core declares none. A scripted provider with a field of another name shows that core needs no word of Incus.
- [ ] 1.3 Give each entry its namespace. Requires 1.1 and 1.2. Verification: a test for each row of design decision 3. A create is followed from its request to its end, once with a restart after admission and once with a receipt that corrects it later, and each entry has the namespace. A read where ExOS chose the project. Refusals with a project that is open to another agent, one that is not open, one that does not exist, and a name of 254 characters. The name that was not open stands in no metadata and no log. A header or a gateway cannot change the field. Replay from the start and from a snapshot restores the namespace of each execution.
- [ ] 1.4 Add the filter. Requires 1.1. Verification: each route with a namespace, with `-`, with an unknown one and with a value that is not valid. The same name on two targets, for a reader of one target and for one of the host ID with and without `target`. An agent that filters sees only its own entries there. Pages over a long run of other namespaces, a cursor from an unfiltered page, and entries that were removed. A subscription with a filter gets no event of another namespace. The verifier refuses a filtered page. The database uses the index.
- [ ] 1.5 Match approvers by the namespace of the entry. Requires 1.1. Verification: every scenario of the two changed requirements. An approver of one of two projects sees one request. An approver of `web` on one target does not see a request for `web` on another.
- [ ] 1.6 Describe the field, its declaration, the filter and what it does not prove in `docs/execution-intake.md`, `docs/gateway-access.md`, `docs/capability-dispatch.md` and `docs/provider-protocol.md`. Correct the sentences in `add-governed-incus-providers` that say that no project name is added to the journal.
- [ ] 1.7 For each check in 1.1 to 1.5, break it once and confirm that a test fails.
