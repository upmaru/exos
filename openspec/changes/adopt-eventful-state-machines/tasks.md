# Tasks

Start with ExOS core from upmaru/exos#12. Portable checks are unit tests and NixOS VM tests.

## 1. Foundation

- [x] 1.1 Add `eventful ~> 3.4`. The tables for events and principals that came with it are gone again (1.3).
- [x] 1.2 Run transitions through the journal writer: Eventful's checked update, then the journal entry. Verification: tests that a failed journal append rolls back the transition, a failed transition writes no entry, a record in another state or version is refused with nothing written, and a second record that cannot move takes the first one back.
- [x] 1.3 Make the journal the only history and drop `lifecycle_events` and `principals`. Preserve the generated migration version and run `mix migrations.check`. Verification: tests that a transition adds one journal entry and no other row, that the migration keeps the journal, and that it stops if either table holds something the journal does not.

Foundation evidence lives in [the lifecycle tests](../../../test/exos/lifecycle_test.exs), [the migration tests](../../../test/exos/lifecycle/migration_test.exs) and [the NixOS service test](../../../nix/tests/service.nix). The portable graph is a fixture. Each production graph needs its own evidence.

## 2. Records

- [ ] 2.1 Govern each record in design decision 4 as its change implements it, with a test of the full transition list and a concurrency test per graph. Verification: listed in each change's own tasks.
