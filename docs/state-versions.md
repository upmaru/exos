# State versions

A state version says whether a version of ExOS can use state that another one has written. A host that replaces its root and keeps the state on another disk needs to know that before it starts the new root. The number is not the version of the package. It is a whole number that starts at 1 and only rises.

| State | Record | In Nix |
| --- | --- | --- |
| ExOS core, `/var/lib/exos` | [`state.json`](../state.json) | `passthru.stateVersion` of the ExOS package |
| The [checkpoint key](gateway-access.md#provision-the-checkpoint-key) | [`checkpoint-key.state.json`](../checkpoint-key.state.json) | `passthru.checkpointKeyStateVersion` of the ExOS package |
| `exos-incus-access` | [`providers/exos-incus-access/state.json`](../providers/exos-incus-access/state.json) | `passthru.stateVersion` of its package |
| `exos-incus` | [`providers/exos-incus/state.json`](../providers/exos-incus/state.json) | `passthru.stateVersion` of its package |

A record has one line for each version, with the digest of the format. The highest number is the current version.

## When to raise it

A test makes the state from nothing, as a first start does, and compares its digest with the current version. The digest covers the name and version of each database and every table, index and trigger. For core it also covers the numbers of the migrations. For the key it covers the size and the fixed first bytes. For `exos-incus-access`, which has no database, it covers the names and modes of its files, the fields of its record and the states of a certificate. The test prints the new digest when it fails.

| When | What to do |
| --- | --- |
| Before the first release | Replace the digest of version 1. There is no state to protect, and hosts that ran a draft start with empty state. |
| After a release, and the current version is in that release | Leave its line as it is and add the next number. |
| After a release, and the current version was added since then | Replace the digest of the current version. No release has it yet. |

A change in the provider kit changes the record of every provider that is built on it.

**Some formats have no schema**, so the test cannot see a change in them:

- the metadata and the sealed content of journal entries;
- the files of the spool;
- values in a column, such as JSON or the name of a state;
- a migration that only changes rows and is edited in place.

For these, ask one question: could the last release use what this version writes? If not, raise the number: add the next one, with the digest that the test prints or with the same digest as before. The reviewer of the change asks the same question. If you are not sure, raise it. A number that rose without need costs a host a copy of its state at the next upgrade. One that did not rise lets an older ExOS write to state that it does not understand.

## Released versions stay

CI compares each record with the one in the tag of the latest release, `v<version>`, and fails if a line of it was changed or removed. Before the first release there is nothing to compare. To run it yourself, fetch the tags first:

```sh
git fetch origin 'refs/tags/v*:refs/tags/v*'
elixir scripts/released_state.exs
```

`mise run check` runs it too, with the tags that your clone has.

## A new provider

1. Add `state.json` beside its `mix.exs`, and a test that starts the provider on an empty directory, stops it and calls [`ExOS.StateVersion`](../providers/kit/test/support/state_version.ex). [The one of `exos-incus`](../providers/exos-incus/test/state_version_test.exs) is an example.
2. State the version in its Nix package: `passthru.stateVersion = import ../nix/state-version.nix lib (lib.importJSON ./state.json);`, with the paths from that file.

## What a host reads

On NixOS, `services.exos.state` lists the directories to keep. It can only be read:

```nix
{
  exos = { path = "/var/lib/exos"; uid = 449; stateVersion = 1; };
  keys = { path = "/var/lib/exos-key"; uid = 0; stateVersion = 1; };
  exos-incus = { path = "/var/lib/exos-incus"; uid = 450; stateVersion = 1; };
  exos-incus-access = { path = "/var/lib/exos-incus-access"; uid = 0; stateVersion = 1; };
}
```

It has `exos`, each enabled provider, `keys` if `services.exos.checkpointKey.create` is on, and `exos-incus-access` if `services.exos.incusAccess.enable` is on. `uid` is null if the deployment did not set it, and `stateVersion` is null if the package does not state one. A host that needs these values has to refuse a null itself.

Files on a disk carry numbers and not names. NixOS chooses the numbers when a root first starts, so another root can choose differently. A deployment that keeps the state sets them:

```nix
users.users.exos.uid = 449;
users.groups.exos.gid = 449;
services.exos.providers.exos-incus.uid = 450;
```

The number of a provider is also that of its group. The build fails if two users or two groups have the same one. A root that already has the user keeps the earlier number, so set it before the first start. Never use a number again for another name.
