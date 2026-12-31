# Design

**Status: accepted.** The owner accepted the three recommendations below on 2026-12-30 by merging [upmaru/exos#139](https://github.com/upmaru/exos/pull/139). Task 1.5 checks the result in a VM.

## What the owner chooses

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | Today two lists must both open a project for creates: the policy, and an entry in the host configuration. Is one enough? | **Yes, in `baseline` mode: the baseline.** The same provisioner writes both, so a second list can only disagree with the first | The entry also names two things that a baseline does not always name: **the version of the operation and the gateway.** Without it, a new version of the create is open as soon as an image has it. And a principal that the baseline lists by name may create through every gateway of the seed. With `new_principals` it stays one gateway. Every create still needs a recorded approval |
| 2 | The new document is missing, damaged or refused. What counts? | **The last one that ExOS accepted.** The report says what is wrong | Until the provisioner corrects it, an older baseline can allow more than the new one would. The owner grants still limit every agent |
| 3 | How does another project get into ExOS while agents work? | **ExOS reads the provisioner's file again when it changes,** within five seconds. No restart, and waiting requests stay | A wider baseline can take effect at any time and not only at a start. Only root on the host can write the file. [Compared below](#6-more-projects-while-exos-runs) |

Choice 1 changes a decision of [`add-governed-incus-providers`](../add-governed-incus-providers/design.md): "A write keeps a second check in the host configuration". Its reason was that a mistake in the policy alone should open no other project. In `baseline` mode there are two documents anyway, and owner grants can never open more than the baseline does.

## Decisions

### 1. A file from the provisioner, not a request

```text
provisioner (root) ──► directory ──► ExOS, read-only, at its start and after each change
```

- **Whoever can write the directory is root on the host.** Root can already change the seed, ExOS and its data.
- **ExOS cannot change it.** Its account may read the file and nothing more.
- **It is not a signed request like the owner grants.** Whoever has the gateway's key can sign as the owner, but gets no further than the baseline. If the same key could replace the baseline, it would no longer limit anything.
- **It has no signature.** A signature would be checked with a key that the same root user can replace.

### 2. The directory

`services.exos.policy.directory` names an absolute path outside the Nix store, for example `/var/lib/exos-policy`. It needs `services.exos.policy.mode`.

| Rule | Value |
| --- | --- |
| Owner and mode of the directory | `root:exos`, `0750`. The module creates it if it is missing |
| Owner and mode of the file | `root:exos`, `0640`. ExOS refuses a file that another account than root owns, that somebody else can write, or that is no regular file, with `document_unreadable` |
| Name of the file | `baseline.json` in `baseline` mode, `standalone.json` in `standalone` mode. ExOS ignores every other file |
| Content | The exact bytes of one `exos-policy/1` document, at most 256 KiB |
| Replacing it | Write a temporary file on the same file system, sync it, then rename it |

The module passes the path of the file as `EXOS_POLICY_FILE`. Other releases can set this variable to any file. Without it ExOS looks for no document and writes no report.

**Why no systemd credential:** systemd hands credentials over when a service starts. A new document would need a restart, which ends every waiting request. The document holds no secret, so ExOS can read it where it is.

### 3. What happens with a file

ExOS looks at the file each time it opens the policy: at the start, before the listener opens, and again if the seed names another host or the database was not available before. **While it runs, it checks every five seconds whether the file was replaced,** by its inode, size and times, and reads it only then. The table below holds in every case.

Three cases need more than that:

- **A file that is less than two seconds old** is read again at the next look. Its times are in whole seconds, and the inode of a removed file can be used again, so a second file of the same second could look like the first.
- **A document that came before its `not_before`** is refused, and ExOS reads the file again once that time has come. A document that has expired is not looked at again.
- **A file that could not be read** is read again every 30 seconds until that works, because the disk may have failed only for a moment. This is no refresh either: a document that is already stored is skipped as always.

| The file | What ExOS does | `document.state` |
| --- | --- | --- |
| Is the active document, with the same revision and digest | Nothing | `active` |
| Has a higher revision than any used for this issuer and host | Activates it, with a journal entry in the same transaction | `active` |
| Has the revision and digest of an earlier installation of this host | The same | `active` |
| Has a lower revision, or a used one with other content | Keeps the stored document | `refused` |
| Is damaged, too large, or for another mode, issuer or host | Keeps the stored document | `refused` |
| Is not there | Keeps the stored document | `missing` |

**ExOS reads only the file that it checked.** It compares the device and inode of the open file with those of the check, so a link that takes its place in between is refused. Another process opens and reads the file, and ExOS waits at most five seconds for it. So neither a pipe in its place nor a disk that hangs while the file is opened or read stops the policy. While that process waits, ExOS starts no other one for the same file, which counts as unreadable until then. A file that replaces it is read at once, unless four processes wait already, each for another file. Then every file counts as unreadable until one of them ends. One that waits for a pipe ends only when somebody writes to the pipe or ExOS restarts. The look at the name, size and times of the file is not covered: a disk that hangs there blocks the process that keeps the policy until it answers. Only root can exchange the file, because the directory belongs to root.

If nothing is stored, governed operations stay off. ExOS itself starts and runs on in every case.

**A waiting request stays.** An approval belongs to this installation of the policy and not to one revision. ExOS checks the present policy again at the decision and at admission. So a request that the new document still allows goes on, and one that it does not allow ends as `not_submitted`. If the new document also names no approver for the project, nobody can decide any more: an approver gets the usual refusal, and the request ends as `not_submitted` when its approval expires.

**The journal entries.** The activation has the kind `policy`, the event `baseline` or `standalone`, the principal `system:exos`, the revision and the digest. It has no content. The owner can read the document with `GET /policy`. In the same transaction, ExOS compares the `namespaces` in the grants of the new document with those of the one before, and writes one more entry for each target and project that differs: the event `namespace_opened` or `namespace_closed`, with the target and with the project as the [`namespace`](../record-journal-namespaces/design.md) of the entry. The policy and the journal use this general word, because not every provider has projects. For Incus it is the project. ExOS makes these entries itself, so a provisioner cannot open a project without one.

**Who asked for it** is not in the file. It is in the owner grants that name the agent. They are signed, and their entry has the owner as principal. For each project in which another set of principals may do something, ExOS adds the event `namespace_access` with the names that were added and removed, at most 32 of each and the number of the others.

**An unchanged file is no refresh.** Activating a local document again lifts a stop because of the clock, since only the provisioner can do it. A file that is simply still there proves nothing. If each look lifted the stop, turning the clock back and restarting would revive an owner grant that has expired. So ExOS skips an equal file, also one that was written again with the same content. Only a higher revision lifts the stop, at a start and while ExOS runs.

### 4. The report

ExOS replaces `/run/exos/policy.json` in one step after each time that it read the file or found it gone, and when the active document changes. The file belongs to `exos` with mode `0600`, so only root and ExOS can read it. systemd removes it when ExOS stops, so a report is never from an earlier run.

```json
{
  "format": "exos-policy-report/1",
  "mode": "baseline",
  "target": "mac-1",
  "document": {
    "state": "refused",
    "reason": "policy_older",
    "sha256": "5f0c6f0f4b0c3b7f1f5d3a86c2d6d4b2f3a1f0c9e8d7b6a5948372615f4e3d2c"
  },
  "active": {
    "revision": 1798588800,
    "digest": "sha256:0d9c8b7a69584736251403f2e1d0cfbeadacbbaa99887766554433221100ffee"
  },
  "highest_revision": 1798675200
}
```

| Field | Meaning |
| --- | --- |
| `format` | Always `exos-policy-report/1`. A reader treats another format as no report |
| `mode` | `baseline` or `standalone` |
| `target` | The host that the policy is for, or `null` without a usable seed |
| `document.state` | `active`, `refused` or `missing`. **`active` means that the file is the stored document, not that the policy is in force** |
| `document.reason` | A code from the list below for `refused`, otherwise `null` |
| `document.sha256` | SHA-256 of the exact bytes that ExOS read, in lower-case hex. `null` if there is no file, or if it cannot be read or is too large. It tells the provisioner whether ExOS has read the present file |
| `active` | Revision and digest of the stored baseline or standalone document for this host, or `null`. The digest is that of the canonical JSON, as in `GET /policy` |
| `highest_revision` | The highest revision used for this issuer, kind and host, or `null`. A new document needs a higher one |

**Reasons:** `document_unreadable`, `document_too_large`, `policy_malformed`, `policy_format_unsupported`, `policy_wrong_mode`, `policy_wrong_issuer`, `policy_wrong_target`, `policy_not_valid`, `policy_older`, `policy_revision_conflict`, `policy_host_unknown`, `policy_settings_invalid` and `policy_unavailable`. A reader treats an unknown reason as `refused` without a known cause.

`policy_unavailable` says nothing about the document: ExOS could not read or save at that moment, and tries again within 30 seconds. Once the document is stored, the report says `active`, whatever fails after that.

- All fields are always there. ExOS adds a field only with a new format.
- **It has no names** of projects, images, agents or owners.
- **It is no health check.** A document that was accepted and has expired since then is still `active` in the report, also after a restart, because it is still the stored one. The report also does not say whether the clock stopped the policy, or whether the owner grants are there or have expired. In `baseline` mode, `status` in `GET /policy` says whether the policy counts now. A provisioner knows the `expires_at` of its own document.
- If ExOS cannot write the report, it logs that and runs on.

### 5. One list of projects for creates

In `baseline` mode, `ExOS.Capability.Policy` takes the projects of a governed write from the active baseline: all `namespaces` of the grants that name the operation and the target. It does not read `ExOS.Capability.Governance`, also if it is set. The full decision for the caller, the project and the plan stays with the policy, at the submission and again at admission.

**Once an approval is spent, only the policy at the admission counts.** It refuses a project that was closed in the meantime, and the journal says by which policy. A baseline that closes the project after the admission does not stop the write, like [every other activation](../add-governed-incus-providers/specs/deployment-policy/spec.md). A host entry that is taken away in that moment still does, in the modes that have one.

**The gateway counts only where the policy names one.** An entry of `new_principals` belongs to one gateway. The list `principals` has names without a gateway, so such a name counts from every gateway that the seed trusts. Reads work like that already. A host with more than one gateway leaves `principals` of its create grants empty and uses `new_principals`. Then no other gateway can submit a create.

The requirement “Governed writes at the intake” of `add-governed-incus-providers` asks for the host entry in every mode. This change [modifies it](specs/governed-provider-execution/spec.md), so that one rule holds for the intake and for admission.

`standalone` and `enrolled` keep the entry. In `enrolled` mode another party writes the policy, so the entry is a limit of its own there.

### 6. More projects while ExOS runs

An agent never causes any of this by itself. It can only ask its host for a project. The host asks the owner, and changes the file after a yes. ExOS offers no operation for it.

| | **Recommended: ExOS reads a wider baseline** | The baseline lets the gateway open projects, like `new_principals` for agents |
| --- | --- | --- |
| Who can open a project | Whoever can write as root on the host | Whoever has the signing key of the gateway |
| What a stolen signing key can do | Give agents more within the projects that are open. No other project | Open any project. The key also signs the [list for the Incus certificate](../add-incus-access-program/design.md), so nothing would be left that stops it |
| What the baseline still says | Every project by name | Only that projects exist, not which |
| Work | ExOS looks at one file | A new field, and rules for how it combines with owner grants |
| Restart, waiting requests | None, they stay | None, they stay |

In both cases somebody who has taken over the gateway's own server can ask for what the owner could ask for. The first keeps a second wall when only the key is lost.

**Limits.** A list in a policy has at most 256 items, and the list for the certificate at most 64 projects. A host with one project for each repository reaches 64 first. A host opens the project on the certificate before it writes the baseline, so an admitted create never meets a closed certificate.

## Alternatives considered

- *A signed route for the baseline.* Rejected in decision 1.
- *A restart for each new document.* Rejected in choice 3: it ends every waiting request of every agent.
- *A private socket for root.* Left out: the file is needed at a start anyway, and a second way in would need its own checks.
- *The baseline as a part of the seed.* Rejected: each change of a project would change the identity of the host, and the seed is limited to 64 KiB.
- *Stopping all governed operations when the file is missing.* Rejected in choice 2: a host that has just got a new root would refuse everything until its provisioner answers.

## Risks

- **Five seconds.** A document is not in force at the moment it is written. The provisioner reads the report and does not say that something is allowed before the report has the hash of the new file.
- **Refused owner grants.** ExOS refuses a new owner document with an entry beyond the baseline. A provisioner that shortens the baseline first withdraws the owner grants for what goes away.
- **A restored database can hold old owner grants.** They count only within the present baseline, which ExOS activates before it takes requests. The provisioner compares the owner grants as before.
