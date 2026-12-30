# Tasks

**1.1 to 1.4 are needed for the first version.** 1.1 comes first. After it, 1.2, 1.3 and 1.4 touch different files and can run at the same time. Task 1.8 of `deliver-deployment-policy` and task 1.2 of `add-approved-normals` need only 1.1.

## 0. Decision

- [ ] 0.1 **Owner decision:** the two choices at the start of the design. Verification: strict validation after the answers are recorded.

## 1. Implementation

- [ ] 1.1 Add the field to the first migration, the entry, the document and the hash. Verification: an entry with a project, one of none and one with `project_unknown` each verify, and a changed project breaks the chain. An entry whose kind needs a project and has none is refused and undoes its write. A fixture with all three, which other verifiers can use. The database refuses to change the field.
- [ ] 1.2 Give each entry its project. Requires 1.1. Verification: a test for each row of design decision 2. A create is followed from its request to its end, once with a restart after admission and once with a receipt that corrects it later, and each entry has the project. Refusals with a project that is open to another agent, one that is not open, one that does not exist, and a name of 254 characters. The name that was not open stands in no metadata and no log. Replay from the start and from a snapshot restores the project of each execution.
- [ ] 1.3 Add the filter. Requires 1.1. Verification: each route with a project, with `-`, with an unknown one and with a value that is not valid. An agent that filters for a project sees only its own entries there. Pages over a long run of other projects, a cursor from an unfiltered page, and entries that were removed. A subscription with a filter gets no event of another project. The verifier refuses a filtered page. The database uses the index.
- [ ] 1.4 Match approvers by the project of the entry. Requires 1.1. Verification: every scenario of the two changed requirements. An approver of one of two projects sees one request.
- [ ] 1.5 Describe the field, the filter and what it does not prove in `docs/execution-intake.md` and `docs/gateway-access.md`. Correct the sentences in `add-governed-incus-providers` that say that no project name is added to the journal.
- [ ] 1.6 For each check in 1.1 to 1.4, break it once and confirm that a test fails.
