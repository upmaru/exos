# Tasks

Start with ExOS core from upmaru/exos#12. Portable checks are unit tests and NixOS VM tests.

## 1. Foundation

- [ ] 1.1 Add `eventful ~> 3.4`, the `principals` table with `system:exos`, and the append-only event table shape with UUIDv7 IDs, generated with `mix eventful.gen.migration` and given the append-only triggers. Verification: tests that event updates and deletes are refused and that principals are created only from verified assertions.
- [ ] 1.2 Run transitions through the journal writer: `Event.multi/3` plus a `:journal_entry` step with the `transition` entry. Verification: tests that a failed journal append rolls back the transition, a failed transition writes no entry, and a record moved after the Multi was built fails as stale with neither written.

## 2. Records

- [ ] 2.1 Govern each record in design decision 4 as its change implements it, with a test of the full transition list and a concurrency test per graph. Verification: listed in each change's own tasks.
