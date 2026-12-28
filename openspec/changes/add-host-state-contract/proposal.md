# Proposal

## Why

A host such as the Macus appliance is upgraded by replacing its root disk. What ExOS and its providers must keep then lies on a data disk that stays. Macus has [planned this](https://github.com/upmaru/macus/tree/develop/openspec/changes/keep-exos-state-on-data-disk) (upmaru/macus#172). Three parts of that plan can only be built here:

- Nothing makes the key that signs journal checkpoints. A deployment has to provision it, and no deployment does.
- Nobody outside ExOS can tell whether another version of ExOS can still read the state.
- A provider's user gets its number when a root first starts. The next root can give it another number, and the files on the data disk then belong to somebody else.

## What Changes

- **A step that makes the checkpoint key.** An option of the NixOS module runs it before ExOS starts. It makes a key if there is none and logs that it did. It never replaces a file, also not a damaged one. It writes the public half where other programs can read it.
- **State versions.** ExOS, the key file and each provider package state a whole number that a Nix build can read. A test fails when the stored format changes and nobody looked at the number.
- **Fixed user IDs for providers**, as an option of the module.
- **One place to read all of it.** The module lists each state directory with its user ID and state version, so an appliance does not have to repeat them.
- **ExOS refuses a database that a later version has migrated.** This reverses a decision of `adopt-eventful-state-machines`. It is a choice for the owner, in [design decision 4](design.md#4-a-database-from-a-later-version-is-refused).

A host that sets none of the new options starts and runs as today. The refusal in the last point applies to every host.

## Not in this change

- **Converting the files of a provider from one version to the next.** ExOS has no conversion or upgrade code before it launches. It is work for the first release that changes such a file while real state exists. Until then a provider refuses a file of another version, as today.
- **A separate place and limit for staged uploads.** It is needed before Docker sends large ones through ExOS.
- The datasets, the units that mount them and the record of versions on the data disk. They belong to upmaru/macus and upmaru/macus-appliance.
- Making the client certificate of `exos-incus`. [Design decision 5](design.md#5-who-makes-the-client-certificate-of-exos-incus) proposes who does it.

## Capabilities

### New Capabilities

- `host-state`: the state that outlives a root disk: the checkpoint key, state versions, user IDs and the refusal of later state.

### Modified Capabilities

None in main specs.

## Impact

- `nix/modules/exos.nix` and `nix/modules/providers.nix` get options, and the packages get a state version.
- A new module in core makes and checks the key. `ExOS.Journal.Signer` does not change.
- `ExOS.Repo.migrate/3` refuses one more case.
- Open pull requests change the provider SDK, the journal and the provider module. The version test is added after them, or takes over whatever they have changed.
