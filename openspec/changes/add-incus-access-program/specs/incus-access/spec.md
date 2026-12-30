# Spec Delta

## ADDED Requirements

### Requirement: One program with administrator's access

Only `exos-incus-access` SHALL have administrator's access to Incus. ExOS core and the providers SHALL have no access to the Unix socket of Incus, to the program's control socket or to its state directory. The control socket SHALL admit only root. The program SHALL NOT need the Macus appliance or NixOS to run.

If the program is off or refuses, ExOS core, other providers, Incus and its workloads SHALL run on.

#### Scenario: Provider tries to widen its access

- **WHEN** the provider asks Incus with its certificate for another project, another name or no restriction
- **THEN** Incus refuses it, and the entry is unchanged

#### Scenario: Core calls the program

- **WHEN** the user of ExOS core or of a provider connects to the control socket
- **THEN** the connection is refused

#### Scenario: Program is off

- **WHEN** the program does not run
- **THEN** ExOS core answers as without a provider for Incus, and every workload runs on

### Requirement: Signed access list

The program SHALL change the projects of the certificate only to those of an access list with a valid ML-DSA-65 signature of the configured authority, made for this host and for the present start of the machine. For that it SHALL make a new random value at each start of the machine, give it in its status, and take only lists that name it. It SHALL verify the exact bytes itself with a public key that only root can change.

It SHALL refuse a list, and change nothing, with a wrong signature, issuer, target or start, a missing or unknown field, a revision or generation below the highest it has seen, or a revision it has seen with another generation, other projects or other revoked fingerprints. The same revision with another start or signing time SHALL NOT be refused for that. The signature SHALL cover a prefix of its own, so that a signed request or policy is never a list.

While the program can read no valid key of the authority, it SHALL accept no list and take all projects from the certificate.

#### Scenario: Genuine list

- **WHEN** root hands over a list for this host with the projects `agents`, signed by the authority
- **THEN** the certificate covers exactly `agents`, and the answer says so

#### Scenario: Changed on the way

- **WHEN** a list was changed after it was signed, or signed by another key
- **THEN** it is refused, and no request that changes something reaches Incus

#### Scenario: List of another host

- **WHEN** a list with a valid signature names another target
- **THEN** it is refused

#### Scenario: Old list

- **WHEN** revision 11 arrives after revision 12
- **THEN** it is refused, also after a restart

#### Scenario: Same list after a restart

- **WHEN** the machine restarts, nothing changed, and the list arrives with the same revision, signed for the new start
- **THEN** it is accepted, and the certificate covers the same projects as before

#### Scenario: List from before a restore

- **WHEN** a disk is restored whose record has revision 12, the present revision is 14, and somebody hands over the genuine list with revision 13
- **THEN** it is refused, because it names another start

#### Scenario: No key of the authority

- **WHEN** the seed cannot be read or has no key of the configured gateway
- **THEN** no list is accepted, the certificate covers no project, and the reason is `no_authority`

#### Scenario: Unknown field

- **WHEN** a list has a field that this version does not know
- **THEN** it is refused

### Requirement: Key and certificate made on the host

The program SHALL make the key and the client certificate on the host, for root only, and only after a valid list has arrived. The private key SHALL reach nobody but the provider, as a credential of its unit. It SHALL NOT be in a log, an answer, an argument, an environment variable or an image.

It SHALL make a pair only if it has none or a list asks for a higher generation. It SHALL NOT change damaged files before that, and SHALL take all projects from the certificate. Every machine SHALL have a key and an entry of its own.

#### Scenario: First list

- **WHEN** a host without a pair gets its first list
- **THEN** there is one pair and one entry in Incus, of the type `client` and restricted, and only then the provider starts

#### Scenario: Interrupted

- **WHEN** the program stops at any point while it makes a pair
- **THEN** after the next start and list there is one complete pair and one entry

#### Scenario: Damaged

- **WHEN** the record or a file of the pair cannot be read or does not fit
- **THEN** no file is changed, the entry has no project, and the reason is `state_damaged`

#### Scenario: Damaged, and the owner asks for a new certificate

- **WHEN** a list with a higher generation arrives after that
- **THEN** there is one new pair and one entry, and nothing of the damaged state is left

#### Scenario: Everything is gone

- **WHEN** the state directory is empty
- **THEN** the next list leads to a new pair, and the log says so

### Requirement: Stored state of a pair

The program SHALL store for each pair whether it is `made`, `accepted` by Incus or `replaced`, and SHALL change that only from none to `made`, from `made` to `accepted`, from either to `replaced` together with a new pair of a higher generation, and from `replaced` to none. It SHALL refuse every other change and leave the file as it is. At most one pair SHALL be `made` or `accepted`.

A stop at any point of a change SHALL leave the whole record from before or after it. Each change SHALL be in the log with the generation and the fingerprint.

#### Scenario: Stopped while it writes

- **WHEN** the program is stopped at any point while it writes the record
- **THEN** the next start reads the old or the new record, and what was left of the write has no effect

#### Scenario: Change that is not allowed

- **WHEN** a pair that is `replaced` would become `accepted` again
- **THEN** it is refused, and the file is unchanged

### Requirement: Nothing after a start without a list

After each start of the machine the program SHALL take all projects from the certificate before the provider can start. They SHALL stay away until a list arrives in that run of the machine. A restart of the program alone MAY use the last list of that run again.

#### Scenario: Restored disk

- **WHEN** a disk is restored whose certificate covers a project that was closed since
- **THEN** ExOS cannot use that project at any time

### Requirement: Only restricted projects

The certificate SHALL cover a project of the list only while it exists and has `restricted=true`. The program SHALL report every other one with the reason, cover the rest, and check again at least once a minute.

#### Scenario: Project without restrictions

- **WHEN** a signed list names a project that is not restricted
- **THEN** the certificate does not cover it, and the status says `unrestricted`

#### Scenario: Project repaired

- **WHEN** the owner then restricts that project
- **THEN** the certificate covers it within a minute, without a new list

### Requirement: Certificates of others

The program SHALL change an entry in Incus only if it has exactly the name or exactly the fingerprint that the program has recorded for itself. The one exception is a fingerprint that a valid list revokes, and only if that entry is a restricted client whose name starts with `exos-incus:`. It SHALL NOT change a setting of Incus, a project or an instance.

#### Scenario: Incus with other users

- **WHEN** the program starts, sets projects, replaces its certificate and is removed on an Incus with certificates of other people
- **THEN** those entries and the settings of Incus are the same as before

#### Scenario: Similar name

- **WHEN** another entry has a name that starts like the program's own
- **THEN** it is not changed

#### Scenario: Revoked certificate of a person

- **WHEN** a valid list revokes a fingerprint whose entry was not made by such a program
- **THEN** the entry stays, and the log says so

### Requirement: Changes by hand

The program SHALL compare its entry with the list at least once a minute. It SHALL put back changed projects, a changed name and a missing restriction, and report that. If its accepted entry is gone, or a valid list revokes its certificate, ExOS SHALL stay without an entry. If its entry has another certificate, it SHALL remove that entry. In both cases it SHALL refuse until a list asks for a higher generation.

#### Scenario: Project added by hand

- **WHEN** an administrator adds a project to the entry
- **THEN** it is off again within a minute, and the status has the time and the kind

#### Scenario: Entry removed

- **WHEN** an administrator or the provider removes the entry
- **THEN** it stays removed, also after a restart, and the reason is `entry_removed`

#### Scenario: List revokes the own certificate

- **WHEN** a valid list revokes the present certificate and asks for no higher generation
- **THEN** the entry is removed, and the reason is `entry_removed`

#### Scenario: Certificate exchanged

- **WHEN** the provider exchanges its certificate in Incus for one whose key somebody else has
- **THEN** that entry is removed within a minute, and the reason is `entry_exchanged`

### Requirement: Replacing and removing the certificate

A list with a higher generation SHALL lead to a new pair. The old entry SHALL be gone from Incus before the new certificate covers a project. A replacement that was interrupted SHALL be finished at the next start, and the same list again SHALL change nothing. The program SHALL NOT replace a certificate for another reason. A command for root SHALL remove the entry and then the files, and SHALL refuse while the program runs.

#### Scenario: Replacement

- **WHEN** a list with a higher generation arrives
- **THEN** the provider runs with the new key, and the old one opens nothing

#### Scenario: Restored old certificate

- **WHEN** a disk with an earlier certificate is restored and the present list arrives
- **THEN** that certificate is replaced and has covered no project

#### Scenario: ExOS leaves the machine

- **WHEN** root runs the command that removes the certificate
- **THEN** neither the entry nor the key is there any more, and every other certificate is

### Requirement: Checked listener

Before the provider can start, the program SHALL connect to the configured address and compare the certificate served there with the one that Incus names on its Unix socket. It SHALL pass address and fingerprint to the provider as a credential of its unit, and a changed fingerprint within a minute. It SHALL NOT set or change the address on which Incus listens.

#### Scenario: Another program on the address

- **WHEN** something else than this Incus answers there
- **THEN** the provider does not start, and the reason is `listener_unavailable`

#### Scenario: Incus listens elsewhere

- **WHEN** Incus is set to another address than the configured one
- **THEN** the setting stays, the provider does not start, and the reason is `listener_conflict`

### Requirement: Status for the host

The program SHALL give root its state, the value of the present start, the reason of a refusal, the fingerprint, generation and end of the certificate, the revision and projects in force, the projects left out with the reason, and the last correction.

#### Scenario: Waiting for a list

- **WHEN** the machine has started and no list has arrived
- **THEN** the state is `waiting`, and no project is in force
