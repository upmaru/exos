# Tasks

Portable checks are Elixir tests and the evaluation of the Nix modules. The NixOS tests boot a VM in CI. The appliance and its hardware test belong to upmaru/macus-appliance and upmaru/macus, and count for neither.

Tests make their own keys in temporary directories.

## 1. Checkpoint key

- [ ] 1.1 Add the function that makes, checks and publishes the key, for `bin/exos eval`. Verification: a test for each row of the table in [design decision 1](design.md#1-the-checkpoint-key) with the exit status; a stop after each operation, followed by a start; two runs at once; one line in the log when a key is made and none when it exists; a public file from an earlier run that is gone after a failure; and a search for the private key, raw and encoded, in the output of each of these.
- [ ] 1.2 Add `checkpointKey.create` and `checkpointKey.publicKeyFile` to the module, with `exos-checkpoint-key.service`. Requires 1.1. Verification: the evaluation refuses the option without a key file and a public file outside a directory of its own below `/run`. The NixOS service test starts with an empty directory, gets a checkpoint that the public file verifies, restarts and gets the same key. With a damaged file ExOS stays off, the file is unchanged and the unit's status is 65. A local user and the user of ExOS cannot open the private file. No crash dump exists after the step was made to crash.
- [ ] 1.3 Describe the option, the exit status and the public file in the gateway guide, and point to it from the notes of `add-execution-journal`.

## 2. State versions and user IDs

- [ ] 2.1 Add `state.json` and its test to core and to `exos-incus`, and the version of the key file. Comes after the open pull requests that change schemas, or takes over what they have changed. Verification: the test fails for an added migration, one edited in place, a changed SDK schema and a changed SDK file version. Each of these is made once on purpose and then undone. A second check in CI compares each `state.json` with the one in the tag of the latest release. In a repository made for the test it passes without a tag and with an added number, and fails for a changed and for a missing line of the release.
- [ ] 2.2 Put the version into `passthru.stateVersion` of each package, and add `services.exos.providers.<id>.uid` and `services.exos.state`. Requires 2.1. `exos-incus` has no Nix package yet, so its package gets the version when it is added. Verification: the evaluation gives the list for no provider, one and two, refuses a number used twice, has null for a package without a version and for a user ID that is not set, and gives the same units as before without the new options. The NixOS provider test checks the numbers of the user, the group and the files.
- [ ] 2.3 Write down when to raise a state version: before launch, after it, and for formats that have no schema.

## 3. State of a later version

- [ ] 3.1 **After the owner's choice in [design decision 4](design.md#4-a-database-from-a-later-version-is-refused):** refuse such a database, and correct the design and task 1.3 of `adopt-eventful-state-machines`. Needed before the first release. Verification: the test that such a database "is not refused" becomes a refusal with the same tables and rows before and after, and the later version starts on it again. The message names the newer version and an older copy of the state, and does not tell anybody to delete the database.

## 4. Later, in changes of their own

These are listed so that they are not forgotten. They are not part of this change.

- Convert the files of the provider SDK from a released version to the next, in one transaction. For the first release that changes such a file while real state exists.
- Keep staged uploads apart from receipts and outcomes, with a limit of their own. Before Docker sends large uploads through ExOS.
