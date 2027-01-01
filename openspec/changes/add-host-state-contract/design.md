# Design

**Status: accepted.** The owner accepted it by merging upmaru/exos#116, with the choice in decision 4.

## Context

| Fact | Where |
| --- | --- |
| The signer reads the key from a file, as the 54-byte PKCS#8 form of Teals. It stops if the file is not valid, and never makes a key | `lib/exos/journal/signer.ex` |
| The module hands ExOS that file with `LoadCredential=` | `nix/modules/exos.nix` |
| Core applies its own missing migrations at every start | `lib/exos/repo.ex` |
| The provider SDK gives each of its files a version and refuses any other | `providers/sdk/lib/exos/provider_kit/database.ex` |
| Before launch, a migration or a provider's schema is edited in place | `adopt-eventful-state-machines`, Migration |
| The module defines a provider's user and group and refuses a second definition | `nix/modules/providers.nix` |

The plan of Macus calls the tasks here X1 (key), X2 (versions), X4 (refusal) and X5 (user IDs).

## Goals

- A new root continues with the same key, the same files and the same owners.
- A damaged key is never replaced. A missing one is made new, and that can be seen: in the log of the step and by a gateway that saved the earlier public half.
- An older ExOS never writes to state that a later one has changed.

## Decisions

### 1. The checkpoint key

`services.exos.checkpointKey.create` turns the step on. `services.exos.checkpointKeyFile` names the file, as today. The step is a unit of its own, `exos-checkpoint-key.service`. ExOS requires it and starts after it.

The unit runs a function of the ExOS release with `eval`. Neither the application nor the repository starts. ExOS already has the code that reads this format, so no second program has to know it.

| The step finds | What it does |
| --- | --- |
| No file of that name | Makes a key, as below, and logs that it made one |
| A regular file of 54 bytes, mode 0400, that belongs to the user of the step and loads | Leaves it |
| Anything else, or an error other than "does not exist" | Leaves it and fails as damaged |
| No directory, or one that belongs to another user or that others can read | Fails. It never makes the directory, because then a missing mount would go unnoticed |
| Teals cannot be loaded | Fails, but not as damaged |

**Making a key.** The step writes it to a new file with a random name in the same directory and flushes it. It reads that file back, loads the key, signs a fixed message and verifies the signature. Then it adds the final name as a hard link, logs at once that it made a key, and flushes the directory. A link fails if the name exists, which a rename would not. Last, it removes the first name. A start first removes such files of an earlier start. If one of them is the same file as the key, the earlier start may have stopped before its log line, so this one logs it. So a stop at any point leaves the complete key or none under the final name.

systemd never runs one unit twice at a time. If the program does run twice, only one link can succeed. The other run fails, or finds a valid key.

A missing key is made also when the journal has entries. The step then writes one line to its log that it made a key. It cannot say more, because it does not open the journal. A gateway that saved the earlier public half sees the change at the next checkpoint. That is decision 18 of `route-workloads-through-exos` in upmaru/macus.

**The public half.** After the check, the step derives it from the private key and writes its 1,952 raw bytes to `services.exos.checkpointKey.publicKeyFile`, for everybody to read. That file is in a directory below `/run` that belongs to this unit alone. It is made new at each start and removed first, so an old one never outlives a failed check. The directory has to be `/run/exos-<name>`, because systemd makes and removes it with the unit. The step refuses the directory of the key, where it would remove the key itself.

**How others see the result.** The exit status is 0 if the key is ready, 65 if it is damaged and 1 for anything else. A health check reads the status from systemd. It never has to open the private file.

**Keeping the key private.**

- The step runs as root without network, capabilities or access to write anywhere but the key's directory and its own directory in `/run`. ExOS gets its copy from systemd, as today.
- Core dumps and Erlang crash dumps are off for this unit. Either could contain the key.
- The key is in no argument, environment variable, message or error. A failure says only which check failed, with an error code. The step catches every exception and does not print it, because it can hold the arguments of a call.

**Alternatives considered:**

- *The signer makes the key.* Rejected: it has only a copy from systemd, and ExOS would need write access to the directory of the key.
- *A tool such as OpenSSL.* Rejected: the file must have the seed form that Teals loads, and a second writer of the format can drift from it.
- *A shell script in the appliance.* Rejected for the same reason, and other hosts need the key too.

### 2. State versions

The state version answers one question: can a version of ExOS use state that another one has written? It is not the version of the package. It is a whole number that starts at 1 and only rises.

Core and each provider have a `state.json` beside their `mix.exs`. It has one line for each version, with the digest of the format:

```json
{"1": "9f2c…"}
```

The highest number is the current version. The package reads it into `passthru.stateVersion`, so a Nix build has it without starting anything.

**What the digest covers.** A test makes the databases from nothing, as a first start does, and hashes each table, index and trigger as SQLite reports it. For core it adds the numbers of the migrations, and for a provider the version in each file. The provider's test covers every database in its state directory, also those of the SDK. So a change in the SDK shows up in each provider.

**What happens on a change.** The test fails and names both ways on:

- *Before launch* there is no state to protect. The digest of version 1 is replaced, and the number stays. Hosts that ran a draft start with empty state.
- *From the first release on*, a released line stays as it is, and a change adds the next number.

**A released line cannot be changed unnoticed.** The test above compares the format only with the file in the same checkout, so it would also pass if somebody replaced the digest of a released version. From the first release on, CI therefore compares each `state.json` with the one in the tag of the latest release. It fails if a line of that release is missing or different. Before the first release there is no tag, and nothing to compare.

**What the test cannot see.** Some formats have no schema: the metadata of journal entries, the files of the spool, a migration that only changes rows and is edited in place. The rule for those is in the guide beside `state.json`: raise the number if the last release could not use what this one writes. A reviewer has to apply it.

The key file has a version of its own, because it is kept in another directory. Its record is `checkpoint-key.state.json` beside the `state.json` of core, and the package has it as `passthru.checkpointKeyStateVersion`. It stays 1 as long as the form is the one in decision 1. A test compares its size and its fixed first bytes.

**Alternatives considered:**

- *The number of the newest migration.* Rejected: it says nothing about a migration that is edited in place, and providers have none.
- *Only the digest.* Rejected: a digest cannot say which of two states is newer. The upgrade needs to know that.
- *Working out the number from the versions in the provider's files.* Rejected: it would change silently, and nobody would decide on it.

### 3. User IDs and the list of state

`services.exos.providers.<id>.uid` sets the number of the provider's user and group. Without it NixOS chooses, as today. The user of core can already be set with `users.users.exos.uid`. NixOS refuses a number that two users have.

The module does not choose numbers itself, because only the deployment knows which ones earlier images used.

`services.exos.state` can only be read. It has one entry for each directory: that of ExOS as `exos`, that of each enabled provider under its ID, and that of the key as `keys` if the step is on. An entry has the path, the user ID and the state version. The user ID is null if the deployment did not set it, and the state version is null if the provider's package does not state one. Such a deployment builds and runs as today. An appliance that needs these values refuses a null in its own build. The Macus appliance writes its `/etc/macus-exos-state` from this list. A new provider is then in it without anybody adding it.

### 4. A database from a later version is refused

**Before this change** ExOS started on a database that had a migration newer than its own. Task 1.3 of `adopt-eventful-state-machines` had decided that.

**Decided by the owner: refuse it.** ExOS stops before it applies a migration or writes a row. Its message says that a later version has used the database, and names the two ways out: start the newer version again, or put back an older copy of the state. The message for a database of an earlier implementation ends with "Delete it, and ExOS makes a new one". This one must not say that, because the state is real.

| | Refuse | Start anyway, as before |
| --- | --- | --- |
| Going back to an older ExOS after a migration | ExOS stays off until the newer version or an older copy of the state is back. Agents cannot work in that time. Workloads run on | ExOS starts at once |
| The migration only added something | ExOS stays off although it could have worked | It works |
| The migration changed the meaning of something | Nothing happens to the state | ExOS reads and writes it in the old way. The journal can then hold entries that the newer version refuses, and nobody notices at the time |

On a Macus appliance the record on the data disk already stops most of these cases. This check also covers a state version that nobody raised, and every host without such a record.

**Is it needed before launch? Yes.** The older version is the one that refuses. A check that comes with the second release cannot protect a host that goes back to the first. So the first release that real state depends on must have it. Until then there is no real state, and no draft image has to wait for it. It is a refusal and no upgrade code: nothing is converted.

### 5. Who makes the client certificate of `exos-incus`

**Replaced by [`add-incus-access-program`](../add-incus-access-program/design.md).** There a program of ExOS makes the certificate on every host, and both open questions below are answered. The rest of this section is kept as history.

**Proposal: the deployment does, in one step inside the guest, as root.** `add-governed-incus-providers` already says that the deployment provisions this pair, and nothing says how. The other candidates cannot do it:

| Who | Why not |
| --- | --- |
| ExOS core or the provider | Both must not have the administrator's access to Incus, which is needed to add the certificate |
| The gateway on the Mac | The private key would have to travel to the guest, and the seed holds only public values |
| The image build | Every appliance would have the same private key |

On the Macus appliance this is a unit of the image that runs a guest script of Macus, as for storage. It runs after Incus and before the provider, and does three things:

1. If there is no pair, it makes one in the directory of the checkpoint key, for root only.
2. If Incus does not know the certificate, it adds it as a client with `restricted: true` and the projects of the deployment. It never replaces a pair that exists.
3. It passes the fingerprint of Incus's own certificate to the provider. Incus makes that certificate at its first start, so the image cannot contain the fingerprint.

The provider then checks its own rights before every request, as it does today, so a mistake in step 2 leads to a refusal.

**Still open, for upmaru/macus and upmaru/macus-appliance:**

- Which projects the certificate gets, and what changes them when the policy gets another project.
- Incus in the appliance does not listen on HTTPS today, and the provider accepts nothing else. A listener on the loopback address is enough.

Neither needs anything from this change.

## Risks

- **A forgotten state version.** The test finds changed schemas, not changed meanings. Decision 4 is the second guard for core. Providers refuse files of another version already.
- **A damaged key keeps ExOS off.** Accepted in the plan of Macus. No command replaces the key.
- **The step needs the whole release for a small task.** It adds about one start of the BEAM to the first start of ExOS. A second program would be faster, and would have to be kept in step with Teals.

## Order

1. The key step, the user IDs and the versions, in any order. The version test comes after the open pull requests that change schemas, or takes over what they have changed.
2. The refusal, before the first release.
3. A new image in upmaru/macus-appliance uses the options.
