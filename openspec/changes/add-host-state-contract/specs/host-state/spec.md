# host-state

## Purpose

What ExOS and its providers keep when the root of a host is replaced, and how a deployment can rely on it.

## ADDED Requirements

### Requirement: Checkpoint key made on the host

If the deployment asks for it, ExOS SHALL make its checkpoint signing key on the host before ExOS core starts, when no file has the configured name. The key SHALL be on disk, read back and tested with a signature before it gets that name. It SHALL make a missing key also when the journal has entries, and SHALL write one line to its log each time it makes one. ExOS SHALL NOT replace, change or remove a file that has the name, and SHALL NOT make the directory. ExOS core SHALL NOT start without a valid key once the deployment asked for one.

#### Scenario: First start

- **WHEN** a host with the option starts and the directory of the key is empty
- **THEN** a key is made that only root can read, and ExOS signs its checkpoints with it.

#### Scenario: Later start

- **WHEN** the host restarts, or a new root uses the same directory
- **THEN** the file is unchanged and the public key is the same.

#### Scenario: Key is missing and the journal has entries

- **WHEN** the directory of the key is there without a key, and the journal has entries that were signed with an earlier one
- **THEN** a new key is made, the log of the step says so, and a gateway that saved the earlier public key sees that checkpoints are signed with another one.

#### Scenario: Stopped while the key is made

- **WHEN** the step is stopped after any of its operations
- **THEN** the configured name has the complete key or does not exist, and the next start ends with one valid key.

#### Scenario: Two runs at once

- **WHEN** the program runs twice at the same time on an empty directory
- **THEN** one key gets the name, and it is not replaced.

#### Scenario: Damaged key

- **WHEN** the file cannot be read, is a symbolic link, has another size, mode or owner, or does not load
- **THEN** the file is unchanged, no other key is made, ExOS stays off and the exit status says that the key is damaged.

#### Scenario: Directory is missing

- **WHEN** the directory of the key does not exist
- **THEN** the step fails, creates nothing, and does not report a damaged key.

### Requirement: Public half of the checkpoint key

After each successful check ExOS SHALL derive the public key from the private one and write its raw bytes to a file that every local user can read. The file SHALL NOT exist while the check runs or after it failed.

#### Scenario: Health check reads the key

- **WHEN** another program of the host needs the public key
- **THEN** it reads 1,952 bytes that verify the checkpoints of ExOS, without access to the private file.

#### Scenario: Key was damaged since the last start

- **WHEN** the check fails
- **THEN** no public key is there.

### Requirement: Private half stays private

The private key SHALL NOT appear in arguments, environment variables, output, logs, errors or crash dumps of the step. The step SHALL run without network and SHALL write only to the directory of the key and its own runtime directory. Neither a provider nor another local user SHALL be able to read the private file.

#### Scenario: Step fails

- **WHEN** any operation of the step fails while the key is in memory
- **THEN** the message names the failed check, and no output or file outside the directory of the key has any part of the private key.

#### Scenario: Another user opens the file

- **WHEN** a provider's user or a user without rights opens the private file by its path
- **THEN** the access is refused.

### Requirement: State versions

ExOS core, the checkpoint key file and each provider package of ExOS SHALL state a whole number for the format of their stored state, and a Nix build SHALL be able to read it without starting them. From the first release on, the number SHALL rise with every change after which the last release could not use the state, and SHALL never fall. An automated check SHALL fail when a table, index, trigger, migration or file version changes and the recorded state version was not updated with it. From the first release on, another check SHALL fail when the record of a version that the latest release has was changed or removed.

#### Scenario: New migration

- **WHEN** a change adds a migration and leaves the record of state versions as it was
- **THEN** the check fails and says how to update it.

#### Scenario: Migration edited in place

- **WHEN** a change edits an existing migration so that a table differs
- **THEN** the check fails.

#### Scenario: Provider kit changes a file

- **WHEN** the provider kit changes the schema or version of one of its files
- **THEN** the check of each provider built on it fails.

#### Scenario: Package without a state version

- **WHEN** a deployment enables a provider whose package has no state version
- **THEN** the deployment builds and runs as before, and the list of state directories says that the version is not known.

#### Scenario: Released format is changed without a new number

- **WHEN** a change after the first release replaces the digest of a released version instead of adding the next number
- **THEN** the check fails and names the version.

### Requirement: Fixed user IDs

A deployment SHALL be able to set the number of each provider's user and group. A build in which two users have the same number SHALL fail. Without the setting nothing changes.

#### Scenario: New root with one more provider

- **WHEN** a new root enables another provider and keeps the numbers of the existing ones
- **THEN** each file on the data disk belongs to the same service as before.

#### Scenario: Number used twice

- **WHEN** two providers get the same number
- **THEN** the build fails.

### Requirement: List of state directories

The NixOS module SHALL offer a list, for reading only, of the state directories of ExOS core, of each enabled provider and of the checkpoint key if ExOS makes it, each with its path, state version and the user ID that the deployment set. A version or user ID that nobody has set SHALL be null, never a guess.

#### Scenario: Provider is enabled

- **WHEN** a deployment enables one more provider
- **THEN** the list has its directory, user ID and state version without any other setting.

### Requirement: State of a later version

ExOS SHALL refuse to start on a database that has a migration which this version does not have, whether it is older or newer than its own. It SHALL do so before it applies a migration or changes a row. For a migration newer than its own, the message SHALL name the ways out, which are the newer version or an older copy of the state, and SHALL NOT advise to delete the database.

#### Scenario: Older version after an upgrade

- **WHEN** a later version has migrated the database and an older one starts on it
- **THEN** the older one does not start, says that a later version has used the database and how to go on without losing it, and changes no table and no row.

#### Scenario: Return to the later version

- **WHEN** the later version starts on that database again
- **THEN** it continues with the same journal.
