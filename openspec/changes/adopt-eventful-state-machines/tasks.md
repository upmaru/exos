# Tasks

Start with ExOS core from upmaru/exos#12. Portable checks are unit tests and NixOS VM tests.

## 1. Foundation

- [x] 1.1 Add `eventful ~> 3.4`. The tables for events and principals that came with it are gone again (1.3).
- [x] 1.2 Run transitions through the journal writer: Eventful's checked update, then the journal entry. Verification: tests that a failed journal append rolls back the transition, a failed transition writes no entry, a record in another state or version is refused with nothing written, and a second record that cannot move takes the first one back.
- [x] 1.3 Make the journal the only history and drop `lifecycle_events` and `principals`. Preserve the generated migration version and run `mix migrations.check`. Verification: tests that a transition adds one journal entry and no other row, that the migration keeps the journal, and that it stops if either table holds something the journal does not.

Foundation evidence lives in [the lifecycle tests](../../../test/exos/lifecycle_test.exs), [the migration tests](../../../test/exos/lifecycle/migration_test.exs) and [the NixOS service test](../../../nix/tests/service.nix). The portable graph is a fixture. Each production graph needs its own evidence.

## 2. Records

- [x] 2.1 Govern the records that ExOS has: executions, approvals and policy installations. Verification: a test of each full transition list; tests per graph that a record in another state or version than was read does not move, and that none moves without its entry; tests that an intent moves its approval and its execution or neither; a rebuild and a migration of a journal that ExOS wrote before this change, with a record in every state and the same feed afterwards.
- [ ] 2.2 Govern each further record in design decision 4 as its change implements it, with a test of the full transition list and a concurrency test per graph. Verification: listed in each change's own tasks.

Evidence for 2.1 lives in [the graph tests](../../../test/exos/lifecycle/graphs_test.exs), [the record tests](../../../test/exos/lifecycle/records_test.exs), [the tests with an earlier journal](../../../test/exos/lifecycle/earlier_journal_test.exs) and [the upgrade tests](../../../test/exos/journal/legacy_test.exs).
