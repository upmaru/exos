# Tasks

Portable checks are Elixir tests against a scripted Incus and the evaluation of the Nix modules. The NixOS test in CI has a real Incus. The appliance and its hardware test belong to upmaru/macus-appliance and upmaru/macus, and count for neither.

Tests make their own keys in temporary directories.

## 0. Decision

- [x] 0.1 **Owner decision:** the eight choices at the start of the design. Verification: strict validation after the answers are recorded. The owner accepted all eight as recommended on 2026-12-29 by merging [upmaru/exos#130](https://github.com/upmaru/exos/pull/130) unchanged.

## 1. The program

- [x] 1.1 Add `providers/exos-incus-access` with the format of the list and its checks. Verification: a test vector that upmaru/macus can use too, and a refusal without any request to Incus for each case in “Signed access list”: signature, issuer, target, start, missing and unknown field, lower and repeated numbers, a signed assertion and a signed policy instead of a list, and a list that is too long. The same revision signed for a new start of the machine is accepted. Evidence: [the vector](../../../providers/exos-incus-access/test/fixtures/access-list-v1.json), signed by OpenSSL, [its test](../../../providers/exos-incus-access/test/vector_test.exs) and [one for each case](../../../providers/exos-incus-access/test/access_list_test.exs). The check has no way to reach Incus. Each condition in it was broken once, and a test failed each time.
- [x] 1.2 Record and pair. Requires 1.1. Verification: a test for each row of the table in design decision 5; a stop after each operation, followed by a start; and a search for the private key in the log, the answers and every file but its own. Evidence: [the rows, the stops and the search](../../../providers/exos-incus-access/test/state_test.exs), [every move and every refused one](../../../providers/exos-incus-access/test/record_test.exs), and [the calls that flush](../../../providers/exos-incus-access/test/files_test.exs). Each guard was broken once, and a test failed each time. This covers the files. What the rows say about the entry in Incus belongs to 1.3 and 1.4.
- [x] 1.3 The entry and its projects. Requires 1.2. Verification: against a scripted Incus that records every request, each row of the table in design decision 6. Entries of others stay byte for byte the same in all of them, among them one with a similar name, one with a copied description, and one of another machine. A start of the machine empties the list before the file for the provider exists. An ETag that no longer fits is read again. Evidence: [the rows and the start](../../../providers/exos-incus-access/test/entry_test.exs). Every step of every test compares [the entries of others](../../../providers/exos-incus-access/test/support/machine.ex) with those at its start.
- [x] 1.4 Replace, `revoked` and `remove`. Requires 1.3. Verification: a stop after each step of design decision 7, the same list twice, each refusal as the start of a replacement, and a `revoked` fingerprint that belongs to a person, to an unrestricted client, to the program itself and to nobody. Evidence: [the stops after each operation on the disk and each request, the refusals and the removal](../../../providers/exos-incus-access/test/replace_test.exs). After each stop the program goes on once by itself and once after a start of the machine.
- [x] 1.5 The control socket, the listener check and the status. Requires 1.3. Verification: a test for each state and reason, a caller who is not root, a seed without the gateway, another program on the address, and a changed certificate of Incus. Evidence: [the socket, the listener and the settings](../../../providers/exos-incus-access/test/control_test.exs), and the search for the private key in the log, the answers, the requests and every other file in [the test of 1.4](../../../providers/exos-incus-access/test/replace_test.exs).

## 2. NixOS

- [x] 2.1 Package `exos-incus` with its bundle, and let it read address and fingerprint from a file. Package the program and add `services.exos.incusAccess`. Requires 1.5. Verification: the evaluation refuses a missing seed, a gateway without an ID and a state directory in the Nix store. The NixOS test shows the order of the units, a provider that does not start before the file exists and reads it only as a credential, and one that gets the new key after a replacement. The users `exos` and `exos-incus` can open neither the control socket, the state directory nor the socket of Incus. Evidence: [the NixOS test](../../../nix/tests/incus-access.nix), with a real Incus in CI.
- [x] 2.2 Describe the format, the options, each reason with what to do, and the table of design decision 3 in a guide of its own. Correct the status in `docs/incus-provider.md`. Evidence: [the guide](../../../docs/incus-access.md).

## 3. Together

- [x] 3.1 Show what becomes of a create whose project is taken off the certificate: one that Incus has accepted ends as `indeterminate` with its operation, and one before that as `not_submitted`. Verification: a provider test against the scripted Incus. Evidence: [the test](../../../providers/exos-incus/test/closed_project_test.exs), against [a scripted Incus](../../../providers/exos-incus/test/support/scripted_incus.ex) that names the source of its answers. It covers a provider that starts again after the project was taken off, and a create that Incus itself refuses because the project went away after the provider's own check. Each guard was broken once, and a test failed each time. At first this task said that an accepted create is followed to its end. That was read in Incus 7.0.1, and 3.2 found that 7.0.2 refuses it.
- [x] 3.2 A NixOS test with a real Incus. Requires 2.1. Verification:
  - a restricted certificate without a project reads and changes nothing in any project, and a project taken off is refused at the next request;
  - with the provider's own certificate, changing its projects, its name or its restriction is refused, an exchanged certificate is removed, and a deleted entry is not added again;
  - deleted and renamed projects behave as in the design;
  - 3.1 again, with a real create;
  - an unrelated certificate and `core.https_address` are the same at the end.

  If one of these is different, correct the design first.

  Evidence: [the NixOS test](../../../nix/tests/incus-access.nix) with Incus 7.0.2 in CI, [green on `6aea40f`](https://github.com/upmaru/exos/actions/runs/52746243378). It also opens another project while a create runs, and that interrupts nothing. Three things were different, and the design says so now: Incus refuses to wait for an operation whose project is closed, it shows a certificate without a project no image or profile of `default`, and it refuses to let the certificate delete its own entry.
- [x] 3.3 For each check in 1.1, 1.3 and 1.4, break it once and confirm that a test fails. Evidence: 55 changes to the code of 1.3 to 1.5, one at a time, and each made a test fail. Those of 1.1 and 1.2 are noted there.

## 4. Later, in changes of their own

These are listed so that they are not forgotten. They are not part of this change. [Design decision 11](design.md#11-later-work) says what is known about each.

- Lists of a central authority with an end, and keys from the settings.
- A release for Linux without NixOS, and signing by a local owner.
- Several machines in one cluster, blocking one of them, and a copied state directory.
