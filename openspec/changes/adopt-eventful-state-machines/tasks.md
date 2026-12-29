# Tasks

Start with ExOS core from upmaru/exos#12. Portable checks are unit tests and NixOS VM tests.

## 1. Foundation

- [x] 1.1 Add `eventful ~> 3.4`, without a table for its events or for principals.
- [x] 1.2 Run transitions through the journal writer: Eventful's checked update, then the journal entry. Verification: tests that a failed journal append rolls back the transition, a failed transition writes no entry, a record in another state or version is refused with nothing written, and a second record that cannot move takes the first one back.
- [x] 1.3 Make the journal the only history, and refuse a database of the earlier implementation or of a later version. Verification: tests that a transition adds one journal entry and no other row, that a database with a migration missing between ExOS's own is refused before any change, and that one from a later version is refused too.

Foundation evidence lives in [the lifecycle tests](../../../test/exos/lifecycle_test.exs), [the repository tests](../../../test/exos/repo_test.exs) and [the NixOS service test](../../../nix/tests/service.nix). The portable graph is a fixture. Each production graph needs its own evidence.

## 2. Records

- [x] 2.1 Govern the records that ExOS has: executions, approvals and policy installations. Verification: a test of each full transition list; tests per graph that a record in another state or version than was read does not move, and that none moves without its entry; tests that an intent moves its approval and its execution or neither; a rebuild of a journal with an execution and an approval in every state, with the same rows and feed.
- [ ] 2.2 Govern each further record in design decision 4 as its change implements it, with a test of the full transition list and a concurrency test per graph. Verification: listed in each change's own tasks.

Evidence for 2.1 lives in [the graph tests](../../../test/exos/lifecycle/graphs_test.exs), [the record tests](../../../test/exos/lifecycle/records_test.exs) and [the rebuild test](../../../test/exos/lifecycle/rebuild_test.exs).
