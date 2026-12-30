# Design

**Status: proposed.** Merging this plan accepts the two recommendations below. What it says about systemd comes from its manual and was not run. Task 1.5 checks it.

## What the owner chooses

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | Today two lists must both open a project for creates: the policy, and an entry in the host configuration. Is one enough? | **Yes, in `baseline` mode: the baseline.** The same provisioner writes both, so a second list can only disagree with the first | The entry also names two things that a baseline does not always name: **the version of the operation and the gateway.** Without it, a new version of the create is open as soon as an image has it. And a principal that the baseline lists by name may create through every gateway of the seed. With `new_principals` it stays one gateway. Every create still needs an approval |
| 2 | The new document is missing, damaged or refused at a start. What counts? | **The last one that ExOS accepted.** The report says what is wrong | Until the provisioner corrects it, an older baseline can allow more than the new one would. The owner grants still limit every agent |

Choice 1 changes a decision of [`add-governed-incus-providers`](../add-governed-incus-providers/design.md): "A write keeps a second check in the host configuration". Its reason was that a mistake in the policy alone should open no other project. In `baseline` mode there are two documents anyway, and owner grants can never open more than the baseline does.

## Decisions

### 1. A file from the provisioner, not a request

```text
provisioner (root) ──► directory ──► systemd credential ──► ExOS, read-only
```

- **Whoever can write the directory is root on the host.** Root can already change the seed, ExOS and its data.
- **ExOS cannot change it.** It gets a read-only copy at each start.
- **It is not a signed request like the owner grants.** Whoever has the gateway's key can sign as the owner, but gets no further than the baseline. If the same key could replace the baseline, it would no longer limit anything.
- **It has no signature.** A signature would be checked with a key that the same root user can replace.

### 2. The directory

`services.exos.policy.directory` names an absolute path outside the Nix store, for example `/var/lib/exos-policy`. It needs `services.exos.policy.mode`.

| Rule | Value |
| --- | --- |
| Owner and mode | `root`, `0700`. The module creates it if it is missing |
| Name of the file | `baseline.json` in `baseline` mode, `standalone.json` in `standalone` mode. ExOS ignores every other file |
| Content | The exact bytes of one `exos-policy/1` document, at most 256 KiB |
| Replacing it | Write a temporary file **in another directory** of the same file system, sync it, then rename it. systemd passes on every file in the directory, also a half-written one |

The unit gets `LoadCredential=policy:<directory>`. systemd names each credential after the ID and the file, so ExOS finds `policy_baseline.json` in `$CREDENTIALS_DIRECTORY`. The module passes that path as `EXOS_POLICY_FILE`. Other releases can set this variable to any file. Without it ExOS looks for no document and writes no report.

**Why a directory:** with `LoadCredential=` for a single file, the service does not start while the file is missing. A missing policy must not stop ExOS. If the VM test shows that an empty directory stops it too, the module puts an empty file `README` there, which ExOS ignores.

### 3. What happens at a start

ExOS looks at the file each time it opens the policy: at the start, before the listener opens, and again if the seed names another host or the database was not available before.

| The file | What ExOS does | `document.state` |
| --- | --- | --- |
| Is the active document, with the same revision and digest | Nothing | `active` |
| Has a higher revision than any used for this issuer and host | Activates it, with a journal entry in the same transaction | `active` |
| Has the revision and digest of an earlier installation of this host | The same | `active` |
| Has a lower revision, or a used one with other content | Keeps the stored document | `refused` |
| Is damaged, too large, or for another mode, issuer or host | Keeps the stored document | `refused` |
| Is not there | Keeps the stored document | `missing` |

If nothing is stored, governed operations stay off. ExOS itself starts in every case.

**The journal entry** has the kind `policy`, the event `baseline` or `standalone`, the principal `system:exos`, the revision and the digest. It has no content. The owner can read the document with `GET /policy`.

**An unchanged file is no refresh.** Activating a local document again lifts a stop because of the clock, since only the provisioner can do it. A file that is simply still there proves nothing. If each start lifted the stop, turning the clock back and restarting would revive an owner grant that has expired. So ExOS skips an equal file, and only a higher revision lifts the stop.

### 4. The report

After each look at the file ExOS replaces `/run/exos/policy.json` in one step. The file belongs to `exos` with mode `0600`, so only root and ExOS can read it. systemd removes it when ExOS stops, so a report is never from an earlier run.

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
| `document.state` | `active`, `refused` or `missing` |
| `document.reason` | A code from the list below for `refused`, otherwise `null` |
| `document.sha256` | SHA-256 of the exact bytes that ExOS read, in lower-case hex. `null` if there is no file, or if it cannot be read or is too large. It tells the provisioner whether ExOS has read the present file |
| `active` | Revision and digest of the stored baseline or standalone document for this host, or `null`. The digest is that of the canonical JSON, as in `GET /policy` |
| `highest_revision` | The highest revision used for this issuer, kind and host, or `null`. A new document needs a higher one |

**Reasons:** `document_unreadable`, `document_too_large`, `policy_malformed`, `policy_format_unsupported`, `policy_wrong_mode`, `policy_wrong_issuer`, `policy_wrong_target`, `policy_not_valid`, `policy_older`, `policy_revision_conflict`, `policy_host_unknown`, `policy_settings_invalid` and `policy_unavailable`. A reader treats an unknown reason as `refused` without a known cause.

- All fields are always there. ExOS adds a field only with a new format.
- **It has no names** of projects, images, agents or owners.
- **It is no health check.** It does not say whether the owner grants are there or have expired. `GET /policy` does, once a baseline is active.
- If ExOS cannot write the report, it logs that and runs on.

### 5. One list of projects for creates

In `baseline` mode, `ExOS.Capability.Policy` takes the projects of a governed write from the active baseline: all projects of the grants that name the operation and the target. It does not read `ExOS.Capability.Governance`, also if it is set. The full decision for the caller, the project and the plan stays with the policy, at the submission and again at admission.

**The gateway counts only where the policy names one.** An entry of `new_principals` belongs to one gateway. The list `principals` has names without a gateway, so such a name counts from every gateway that the seed trusts. Reads work like that already. A host with more than one gateway leaves `principals` of its create grants empty and uses `new_principals`. Then no other gateway can submit a create.

The requirement “Governed writes at the intake” of `add-governed-incus-providers` asks for the host entry in every mode. This change [modifies it](specs/governed-provider-execution/spec.md), so that one rule holds for the intake and for admission.

`standalone` and `enrolled` keep the entry. In `enrolled` mode another party writes the policy, so the entry is a limit of its own there.

## Alternatives considered

- *A signed route for the baseline.* Rejected in decision 1.
- *The baseline as a part of the seed.* Rejected: each change of a project would change the identity of the host, and the seed is limited to 64 KiB.
- *Reading the file again while ExOS runs.* Left out: systemd passes credentials on when the service starts. Agents lose a project at once through the owner grants, which need no restart.
- *Stopping all governed operations when the file is missing.* Rejected in choice 2: a host that has just got a new root would refuse everything until its provisioner answers.

## Risks

- **A narrower baseline waits for the next start.** Until then only the owner grants keep a closed project closed. A host that needs it at once restarts ExOS, which ends the requests that wait for approval.
- **A restored database can hold old owner grants.** They count only within the present baseline, which ExOS activates before it takes requests. The provisioner compares the owner grants as before.
