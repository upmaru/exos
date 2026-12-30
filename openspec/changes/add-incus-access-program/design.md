# Design

**Status: accepted.** The owner merged the plan unchanged on 2026-12-29 ([upmaru/exos#130](https://github.com/upmaru/exos/pull/130)). The part of Macus is [a change of its own](https://github.com/upmaru/macus/pull/182).

What this says about Incus was read in the source of [7.0.1](https://github.com/lxc/incus/tree/v7.0.1), not run. Task 3.2 checks it against a real Incus.

## What the owner accepted

Settled before this plan: the shared part is a program of ExOS, core and the provider cannot widen their own access, and the private key stays on the machine and in its backups.

Accepted as recommended with the merge:

| # | Question | Decision | What it costs |
| --- | --- | --- | --- |
| 1 | How does the program know that a list of projects is genuine? | **It is signed**, on every host in the same form. The program checks it with a public key that only root can change | Macus has to sign one more kind of document |
| 2 | What may ExOS do in Incus after a restart of the machine? | **Nothing, until a list has arrived again** | A short wait after each restart |
| 3 | Somebody changes the entry in Incus by hand | **The program puts it back.** If somebody removed it, it stays removed until the owner asks for a new certificate | A change by hand does not last |
| 4 | Somebody exchanged the certificate in Incus | **The program removes that entry**, and ExOS stays out until the owner asks for a new one | Agents stop until then |
| 5 | Files on the machine are damaged | **The program changes no file, takes all projects away, and waits for the owner.** If everything is gone, it makes a new certificate | The same |
| 6 | When is the certificate replaced? | **Only when a list asks for it.** It is valid for ten years | Somebody has to act once in ten years |
| 7 | In which language is it written? | **Elixir**, like the provider, with the same libraries for Incus and for signatures | One more small service that always runs |
| 8 | Incus takes no post-quantum client certificate | **ECDSA P-384** for this certificate. The list itself is signed with ML-DSA-65 | One named exception |

## Context

| Fact | Where |
| --- | --- |
| Before each plan, create and read the provider asks Incus whether its certificate is restricted, covers the project, and whether the project is restricted. It has no setting for the Unix socket | [`docs/incus-provider.md`](../../../docs/incus-provider.md) |
| On the Unix socket of Incus everybody is an administrator | Incus `internal/server/auth/driver_tls.go` |
| A restricted certificate without a project can use no project. It still sees the names of certificates, networks and storage pools, but no image and no profile, also none of `default` | the same, and task 3.2 |
| **A restricted client cannot change its projects, its name or its restriction.** It can exchange its own certificate for another one in the same entry, and change the description. Incus also means to let it delete the entry, but 7.0.2 refuses that with 403, because it checks a condition the wrong way round. Nothing here depends on that | Incus `cmd/incusd/certificates.go`, and task 3.2 |
| A changed list of projects holds from the next request on. **That includes the request that waits for an accepted operation**: Incus 7.0.2 refuses it with 403 once its project is off the certificate, and 7.0.1 did not. A request that waits already stays until its own time is over. The create itself runs on, because Incus cannot cancel one | Incus `certificates.go`, `operations.go`, and task 3.2 |
| Incus refuses a list with a project that does not exist, takes a deleted project off, and follows a renamed one | Incus `certificates.go`, `internal/server/db/cluster/schema.go` |
| In a cluster all members share one list of certificates. A change on one is passed on to the others that are up | Incus `certificates.go` |
| ExOS verifies signed policies as ML-DSA-65 over `"exos-policy/1"`, a zero byte and the exact bytes | [`docs/deployment-policy.md`](../../../docs/deployment-policy.md) |
| The seed holds the host ID and the gateways' public keys. Only root can change it | [`docs/gateway-access.md`](../../../docs/gateway-access.md) |

## Goals

- ExOS can do nothing in a project that is not on the signed list, even if core or the provider is taken over.
- The program is small enough to read in one sitting. It knows nothing of agents, policies or instances.
- The same program works on a machine whose Incus was there first and has certificates of other people.

## Decisions

### 1. Who can do what

```text
the host's owner side ──signs──► access list
                                     │  brought by root, for example the guest helper of Macus
                                     ▼
                            exos-incus-access ──Unix socket (administrator)──► Incus
                                     │ certificate, key, address, fingerprint      ▲
                                     ▼                                             │
ExOS core ──private socket──► exos-incus ──HTTPS, restricted certificate──────────┘
```

| Part | Runs as | Access to Incus | Can it change the projects? |
| --- | --- | --- | --- |
| ExOS core | `exos` | None | No. It has no key, no socket and no way to sign a list |
| `exos-incus` | `exos-incus` | The restricted certificate | No. Incus refuses it |
| `exos-incus-access` | root, in a sandbox of systemd | Administrator, over the Unix socket | Yes, but only to what a signed list says |
| Whoever brings the list | root | | No. A changed list has no valid signature |

The program does not run as a user of its own. Members of the administrators' group of Incus can become root through Incus, so that would only look safer. The sandbox leaves it the Unix socket of Incus, its own directories, and the address of the listener.

It has **one private socket**, `/run/exos-incus-access/control.sock`, in a directory for root only. It takes two requests: a list, and a question for the status. It never calls core or a provider, and they never call it.

**Alternatives considered:**

- *A function of the provider or of core.* Rejected: both would need administrator's access.
- *A script for each host.* That was decision 5. Rejected by the owner: three programs with administrator's access instead of one.
- *Run once for each change.* Rejected: somebody has to notice changes by hand, a new certificate of Incus and a repaired project, and a start of the BEAM each minute costs more than one that stays.
- *Another language.* A Go or Python program would start faster. It would need a second implementation of the signature and of the client for Incus, both of which exist here and are tested.

### 2. The access list

```json
{"format":"exos-incus-access/1","generation":1,"issued_at":1798502400000,"issuer":"macus",
 "projects":["agents"],"revision":12,"revoked":[],"start":"9f2c61d04b7e8a35c1d2e3f405162738",
 "target":"exos-vz-1"}
```

It is sent as `v1.<payload>.<signature>`, encoded like a [gateway assertion](../define-gateway-assertions/specs/gateway-assertions/spec.md): canonical JSON and an ML-DSA-65 signature, both in unpadded base64url. The signature covers `"exos-incus-access/1"`, a zero byte and the exact bytes. So no signed request and no policy can pass as a list, and no list as one of them.

| Field | Meaning |
| --- | --- |
| `issuer`, `target` | Who signed it, and for which host. The target is the host ID of the seed |
| `issued_at` | When it was signed, for the log only |
| `start` | The value that the program made at this start of the machine |
| `revision` | Rises with each change of the projects, the generation or `revoked` |
| `projects` | All projects that the certificate covers, at most 64, each once and in any order. Empty means none |
| `generation` | Which certificate the issuer wants. A higher number than the present one asks for a new certificate |
| `revoked` | Fingerprints of earlier certificates that must not be in Incus, at most 64, each once and in any order |

The program refuses a list and changes nothing if the signature, the issuer, the target or the start is wrong, a field is missing or unknown, the revision or the generation is lower than the highest it has seen, or the same revision comes with another generation, other projects or other revoked fingerprints. The highest numbers are kept on disk, with a digest of what belongs to that revision: the SHA-256 of the canonical JSON of `generation`, `projects` and `revoked`, both lists sorted. So the order of the projects does not matter, and `start` and `issued_at` are not in it. An unknown field is refused so that an old program never overlooks a limit that a later format adds.

**A list holds for one start of the machine.** The program makes a random value of 128 bits at each start, keeps it in `/run` and gives it in its status. Whoever signs has to read it first. The numbers alone would not be enough: a restored disk brings an old record back, and an older list with a project that is closed today would count as new again. With `start`, no list from before a restore or a restart is ever valid, whoever still has it. A restart of the program alone keeps the value.

**The source on Macus.** The owner opens projects to agents, and the server of Macus on the Mac keeps them. It signs the list with the key with which it signs requests for ExOS already. The program reads the public key of the gateway `macus` from the seed, on each list, so a changed key needs no restart. The list does not name its key, so while a key is replaced, each key of the gateway counts that is valid at the time of the machine. Core can read the seed too, but there is only a public key in it.

**Why the same form serves a central authority.** An authority such as the one of an enrolled host signs its policies with an ML-DSA-65 key already. It would sign this document with the same key, for the same target. The program then takes the key from its settings instead of the seed, and nothing else changes. It reads `start` over its connection to the host. Such a list also has to end by itself when the host loses that connection. That is format 2, see decision 11.

**Alternatives considered:**

- *Take the projects from the policy.* An enrolled host has a signed policy that names projects. Rejected: on Macus the owner's grants arrive as a signed request to core and not as a signed document, so it would need a second form anyway. The program would have to understand policies. And one mistake in a policy would open both walls.
- *Trust the path*, as for a baseline policy: whoever is root may write the list. Simpler, and on Macus nearly as strong, because only root reaches the socket. Rejected: a central authority could not use it, and there would be two forms.

### 3. What somebody who takes over a part can still do

| Taken over | Can still | Cannot |
| --- | --- | --- |
| **ExOS core** | Have the provider make instances in every project on the list and read all instances there, without an approval and whatever the policy says. Write false entries into the journal | Stop, delete or run commands in an instance, because the provider has no such operation. Reach another project. Change the list |
| **`exos-incus`** | Everything that Incus allows in the projects on the list: make, change, stop and delete instances, run commands in them, read their settings with the passwords in them. Report false results. Copy the key, and use it from wherever the listener can be reached. Exchange its certificate in Incus, or delete it in a version that allows that | Reach another project, or make an instance with more rights than a restricted project allows. Change the list |
| **Whoever holds the signing key** | Open every project that is restricted. The program refuses all others | Open an unrestricted project, or get administrator's access |
| **The program, or root on the machine** | Everything in Incus, and with a cluster in the whole cluster | |

**So the list protects the other projects, and not the instances in an open one.** Agents should get a project of their own.

If the provider exchanges its certificate, the new one has the same limits. The program finds it within a minute and removes it (decision 6).

### 4. Own certificates and those of others

The program is made for an Incus that other people use.

- **Its state** is in one directory for root only: a file `record.json`, and the pair in a directory whose name has its generation and a random ID of 128 bits. The record has for each pair the same two values, the fingerprint and [its state](#the-states-of-a-pair), and the numbers and the digest of the highest list. So a damaged file does not hide which pair it is.
- **The entry in Incus** has the name `exos-incus:<ID>`, the type `client` and `restricted: true`.
- **An entry is its own if it has exactly this name, or exactly the fingerprint in the record.** Where the record cannot be read, the name of the directory says the ID. A name that only looks similar, a description or a type never makes it so. The provider can change the description, and other machines of a cluster have entries with the same beginning.
- **It changes no other entry**, with one exception: a fingerprint in `revoked`, if the entry is a restricted client whose name starts with `exos-incus:`. So a wrong list can never remove the certificate of a person. If a list revokes the program's own certificate and does not ask for a higher generation, the program removes its entry and refuses with `entry_removed`.
- It never changes a setting of Incus, a project or an instance.

### 5. The pair

The program makes an ECDSA P-384 key and a certificate for client use with the libraries of OTP, valid for ten years. Files get a new directory, are read back, tested and synced, and then the record names them. The record is replaced with a rename. So after a stop at any point the record names a complete pair or none, and the next start removes what it does not name.

It makes the first pair **only after a valid list has arrived**. Before that it adds nothing to Incus.

| At a start or with a list it finds | It does |
| --- | --- |
| No directory of a pair | Makes a new ID and pair, and logs it |
| A good pair that Incus has not accepted yet | Adds the entry. An earlier run was interrupted |
| A good pair and its entry | Goes on |
| A list with a higher generation | Replaces the pair (decision 7) |
| A record or a pair that cannot be read, does not fit together, or has another owner or mode | Refuses with `state_damaged`. It changes no file. It takes all projects from its entry |
| A certificate that is not valid at this time | Refuses with `not_valid` |

#### The states of a pair

| Move | From | To | When |
| --- | --- | --- | --- |
| `make` | none | `made` | Its files are complete and flushed |
| `accept` | `made` | `accepted` | Incus has its entry |
| `replace` | `made` or `accepted` | `replaced` | In the same write as the `make` of a pair with a higher generation, and never alone |
| `forget` | `replaced` | none | Its entry and its files are gone |

Every other move is refused, and the file stays as it is. A record that these moves could not have written is damaged. One module owns the moves and the file, and logs each one with the generation and the fingerprint.

The states have to be stored. Incus alone cannot tell an entry that was never added, because a run was interrupted, from one that somebody removed. The program adds the first again and not the second.

**This record does not use Eventful, as an exception for this program only.** The owner accepted it on 30 December 2026. Elsewhere in ExOS a stored state changes [only through Eventful](../adopt-eventful-state-machines/design.md#1-the-rule), with an entry in the journal. Eventful needs a database. That would bring Ecto and a native SQLite library into the one program with administrator's access to Incus. And there is no journal here to write to, because the program never calls core. This is no example for other records.

**Why it makes a new pair if there is none.** The key proves no history. Incus only has to learn the new one. A damaged file is different: something wrote there, and the owner should know. If the disk of the directory is missing, the host must not start the program, as for the [checkpoint key](../../../docs/gateway-access.md#provision-the-checkpoint-key).

**Out of a damaged state** leads a list with a higher generation, and nothing else.

- If the record is whole, that is an ordinary replacement.
- If the record cannot be read, the program removes the entries whose names it knows from the directories, then the record and the pairs, and starts over. The generation has to be higher than every one in the names of the directories. If there are none, it has to be higher than that of the first list that arrived with the damage.
- A state directory that others can use is for root to repair. Nothing in it is changed.

If the disk takes nothing, a list still counts until the next start of the machine, so that it can close a project. If it asks for a higher generation, the old certificate covers nothing, and the reason is `state_damaged`. The same holds if the program cannot write what the provider needs below `/run`. Before it reports this reason, it closes every entry of its own, also that of a replaced pair. If Incus does not take that, the reason is `incus_unavailable`.

If everything is gone, the program no longer knows its old entry. It cannot guess, so the old entry stays until a list names its fingerprint in `revoked`. A host that keeps the fingerprints it has seen, as Macus will, sends that with the next list.

The key is never in a log, an answer, an argument or an environment variable. systemd passes it to the provider with `LoadCredential=`.

### 6. Setting the projects

**At each start of the machine** the program first takes all projects from its entry, and only then the provider may start. The last list is kept in `/run`. So a restart of the program alone uses it again, and a restart of the machine or a restored disk does not.

**With a list**, after the checks of decision 2, the program asks Incus for each project. It leaves out one that does not exist (`missing`) or has no `restricted=true` (`unrestricted`), covers the others, and answers with what is in force. It writes with the ETag that it read, and reads the entry back.

**Once a minute** it compares Incus with the list:

| It finds | It does |
| --- | --- |
| A project left out before is now restricted, or one in force no longer is | Covers it, or takes it off |
| Another list of projects, another name, or `restricted` is off | Puts it back, and reports when and what. Of several it reports the most serious: `restricted`, then `name`, then `projects` |
| Another type than `client` | Puts it back, and reports `restricted`, because Incus restricts only this type |
| A project was deleted | Reports it as `missing`. Incus takes it off itself, so that is no change by hand |
| A project was renamed | Takes the new name off, because nobody opened it, and reports the old one as `missing`. In Incus that looks the same as a name that somebody added, so it is also reported as put back |
| The entry is gone, and Incus had accepted it | Refuses with `entry_removed`. It does not add it again: somebody may have wanted to stop ExOS |
| Its name with another certificate | Removes the entry, because somebody else has that key, and refuses with `entry_exchanged` |
| Incus serves another certificate than before | Passes the new fingerprint on, and the provider restarts |
| Incus does not answer | Reports `incus_unavailable`, and tries again after five seconds |
| The seed cannot be read, or has no key of the gateway | Takes all projects off, and reports `no_authority`. Without a key nobody can close a project with a list |

After a restart of the program alone it does not know what it had set before. So it puts a changed list of projects back without a report.

`state_damaged`, `entry_removed`, `entry_exchanged` and an expired certificate stay until a list with a higher generation arrives. Every other refusal ends by itself when its cause is gone.

### 7. Replacing and removing

A list with a higher generation replaces the certificate, also a damaged, exchanged, removed or expired one:

1. Make the new pair. One write of the record names it as `made` and the old one as `replaced`.
2. Add its entry to Incus without a project, under a new ID, and note it as `accepted`.
3. Remove the old entry. From here on the old key is worthless.
4. Delete the old files, and then forget the old pair.
5. Cover the projects of the list.
6. Check [the listener](#8-the-listener-of-incus) and write the file for the provider, which restarts. The file of the old pair was removed before step 3.

A start of the machine has the same order: the entry is right first, and then the provider may start. So one comparison with Incus does all of it, and an interrupted one is just repeated.

A stop at any point is finished at the next start. The same list again changes nothing, so a lost answer does no harm. A create that is running ends as `indeterminate` only if the provider misses its end while it restarts, as [today](../../../docs/incus-provider.md#outcome-of-a-create), or if the same list also closes its project.

**A create that runs while its project is closed.** Incus finishes it. The provider learns the end only from a request that waited at Incus before the change, and one waits for up to a minute. If the create takes longer, or the provider restarts, Incus refuses each further question. The receipt then ends as `indeterminate` with the operation as its reference, although the instance may be there. That is true and claims nothing false, so the program does not wait for running creates: closing a project has to hold at once.

**A restored backup with an old certificate** has a lower generation than the next list, so it is replaced with that list. Before it, the certificate covers nothing.

**Removing.** An empty list closes everything. `exos-incus-access remove`, run by root when ExOS leaves a machine, removes the entry and then the files. It asks nobody and needs no list, because it only takes away. While the program runs it refuses, because that would make a new certificate for the list that it has. If Incus does not answer, the files stay, because only they say which entry it is.

### 8. The listener of Incus

The host sets it up, because on a machine whose Incus was there first the address belongs to somebody else. The program gets the URL as a setting. Before the provider may start, it

- compares `core.https_address` of Incus with the URL, and reports `listener_conflict` if Incus is set to listen elsewhere,
- connects once and compares the certificate it is shown with the one that Incus names on the Unix socket. If they differ, another program sits there. That, or no answer, is `listener_unavailable`. If nobody answers, a provider that runs already keeps its file, because it checks the certificate itself. In the other cases the file is removed.

A loopback address is the recommendation. Whoever has a copy of the key can then use it only on that machine.

### 9. The module, and what the provider gets

`services.exos.incusAccess` has these options: `enable`, `package`, `url`, `socket` (the Unix socket of Incus), `stateDirectory`, and `authority`, which is now only the ID of a gateway in the seed.

- The program starts after Incus and only if the seed exists.
- When a certificate is ready, it writes `/run/exos-incus-access/provider.json` with the URL and the fingerprint of Incus. `pair` beside it is a link to the directory with `client.crt` and `client.key`. The file is removed before the link changes and is written after it. The unit of `exos-incus` starts when this file appears, restarts when it changes and stops when it goes.
- After each change of that file the program leaves an empty file `changed`. A path unit of systemd sees it, and its service removes it before it looks after the provider. A path unit that watches `provider.json` itself can miss a change that comes while the provider restarts. The program makes the file as `changing` before the change and renames it afterwards. So after a stop in between, its next start or comparison still announces the change.
- Its unit stops like those of ExOS and the providers: it repeats SIGTERM until the program has ended, because a release drops a signal that comes early in its start. The type `simple` that this needs is the default.
- **The provider gets this file and the current pair as credentials of its unit.** systemd reads them as root, so the user of the provider needs no access to either directory. The provider reads address and fingerprint from there, instead of the two variables of today.
- **ExOS core does not depend on it.** If the program or the provider is off, core, other providers, Incus and all workloads run on.

The state directory gets a state version like every other one, once task 2.1 of `add-host-state-contract` exists.

### 10. The control socket and what it reports

HTTP/1.1 on the private socket, for root:

| Request | Answer |
| --- | --- |
| `GET /status` | `200` with the status. It comes from memory, without a question to Incus |
| `PUT /list`, with `Content-Length` and exactly the bytes of the list as body, at most 65,536 | `200` with the status if the list was accepted. That says nothing about Incus, so a caller reads `state` |
| | `422` with `{"error": CODE}` if it was refused: `list_malformed` (also if it is too long), `format_unsupported`, `signature_invalid`, `wrong_issuer`, `wrong_target`, `wrong_start`, `old_generation`, `old_revision`, `revision_conflict` |
| | `503` with `{"error": CODE}` if it could not be checked: `no_authority`, `verification_unavailable` |

A list is answered within 25 seconds. If Incus takes longer, the answer has the state so far, and the program goes on.

| Field of the status | Contents |
| --- | --- |
| `state` | `waiting` (no list since the start of the machine), `ready` or `refused` |
| `start` | The value that a list has to name |
| `reason` | `state_damaged`, `not_valid`, `entry_removed`, `entry_exchanged`, `listener_conflict`, `listener_unavailable`, `incus_unavailable`, `no_authority` (the seed cannot be read, or has no key of the configured gateway) |
| `revision`, `generation` | The highest that were accepted, from the disk. They are there while the program waits too, so that a host which lost its own numbers can go on above them |
| `certificate` | `fingerprint`, `generation`, `not_after` |
| `projects` | Names of the projects in force |
| `skipped` | Projects left out, each with `project` and `reason`: `missing` or `unrestricted` |
| `corrected` | `at` and `kind` (`projects`, `name` or `restricted`) of the last change by hand that was put back |

`state`, `start`, `projects` and `skipped` are always there. Another field without a value is left out and never null. Times are Unix milliseconds.

Without a seed the program does not run, so there is no socket to ask. A host knows that itself, because it brings the seed.

The host decides what of this it shows, and to whom. The names of projects and the fingerprint should not go to agents.

It logs one line for each change: made, added, list applied with its revision, corrected, replaced, removed, refused. It keeps no history of its own. Incus records each change of a certificate as an event, and the host records its lists. The states in the status are worked out from Incus and the record each time and are not stored. Only [the states of a pair](#the-states-of-a-pair) are.

### 11. Later work

Not planned here in detail. Listed so that this design does not stand in its way:

- **Lists from a central authority.** Format 2 adds the enrollment generation and `expires_at`. At the end, or if the clock goes back, the program takes all projects away. The keys come from the settings. Decide then whether such a list may be used again after a restart without a connection. The rules for [disconnected policy](../add-governed-incus-providers/specs/deployment-policy/spec.md) are the model.
- **Linux without NixOS.** The program needs a Unix socket of Incus, a directory and systemd, and nothing of Nix. What is missing is a release archive with unit files, and a way for a local owner to sign lists.
- **Several machines in one Incus cluster.** Each machine has its own ID, key, list and entry, and touches only that entry. To block one, the authority sends **another** machine a list with the fingerprint in `revoked`. Incus tells all members. The blocked machine finds its entry gone and does not add it again. If root on that machine is taken over, this is not enough: a member of a cluster is an administrator of the whole cluster, so it has to leave the cluster too. To decide then: a test with a member that was down, and how to notice a copied state directory, with which two machines would share a key.
- **Notice changes at once** through the events of Incus instead of once a minute.
- **A post-quantum certificate**, when Incus takes one. A higher generation can bring it.

## Risks

- **A new service with administrator's access.** That is the price of keeping it out of core and the provider. It has two requests, both for root only, and one of them needs a signature.
- **Facts read and not run.** If a real Incus behaves differently in task 3.2, the design changes before a host uses it.
- **Up to a minute** in which a change by hand or an exchanged certificate holds. The projects stay limited by their own restrictions in that time.
- **The gateway's key now signs two things.** Whoever has it could ask for creates before, and can now also open restricted projects. On Macus both belong to the same owner and the same program. The owner's approval of creates by agents is checked by core and does not depend on it.
- **systemd and a current pair behind one path.** The provider's credentials need a fixed path while pairs change. Task 2.1 tests that systemd reads the new one after a replacement.

## Order

1. The program (tasks 1), then module and packages (2), then the test with a real Incus (3).
2. upmaru/macus-appliance turns it on, with the listener and the directory.
3. upmaru/macus signs and sends lists. Its own part can be built before that, against the format in decision 2.
