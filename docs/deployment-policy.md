# Deployment policy

Deployment policy says which governed operations a caller may run on a host, and on what. It is an allowlist: ExOS refuses anything a policy does not list.

**Status.** The [document format](../lib/exos/policy/document.ex), its [evaluation](../lib/exos/policy.ex) and [verified activation](../lib/exos/policy/store.ex) exist as library code, and the [dispatcher](#at-admission) enforces the active policy for [governed capabilities](capability-dispatch.md#governed-operations). It also decides on every [read of a provider](execution-intake.md#reads-of-a-provider), without a host grant. Core capabilities keep using their [host grants](capability-dispatch.md) and never read this policy.

## Modes

Trusted deployment configuration selects one mode. The mode decides who writes policy.

| Mode | Documents | Who writes them | What a caller may do |
| --- | --- | --- | --- |
| `baseline` | `baseline` and `owner_grants` | The provisioner installs the baseline. An owner that the baseline names grants within it. | What the caller's scopes, the baseline and the owner grants all allow |
| `enrolled` | `central` | A central authority | What the caller's scopes and the central policy both allow |
| `standalone` | `standalone` | The local operator | What the caller's scopes and the local policy both allow. No central connection is needed. |

A mode accepts only its own documents and needs all of them. In `baseline` mode a host without owner grants therefore allows nothing. Changing the mode starts a new installation. The documents of the old mode and every approval given under it stop counting, and switching back does not revive them.

## Document format

A policy is one JSON object of at most 256 KiB in the format `exos-policy/1`. The format version is independent of the policy revision. ExOS refuses an unknown format, an unknown or repeated field, a repeated value and a wildcard. The digest is the SHA-256 of the document's canonical JSON, so whitespace and key order do not change it, but the order of a list does.

| Field | Meaning |
| --- | --- |
| `format`, `kind` | `exos-policy/1` and one of the four kinds above |
| `issuer` | Who wrote the document. For owner grants this is the owner's principal. |
| `target` | The ID of the host the document is for |
| `generation` | The enrollment generation. Required in `central`, refused elsewhere. |
| `revision` | A positive integer. A change needs a higher one. |
| `not_before`, `expires_at` | Optional validity window in Unix milliseconds. `expires_at` is exclusive and required in `central`. |
| `owners` | Principals who may write owner grants. Required in `baseline`, refused elsewhere. |
| `grants` | Up to 256 grants, described below |
| `capacity` | What the host can safely give, only in `baseline`. See [below](#what-the-host-can-safely-give). |
| `approvers` | Who may decide approvals. Each entry lists `principals`, `targets`, `operations` and `namespaces`. |
| `operator_readers` | Who may read every caller's activity. Each entry lists `principals` and `targets`. The host ID as a target stands for [the whole journal](#who-the-owner-can-name). |

### Grants

`id`, `principals`, `targets`, `operations` and `approval` are required. A list that is left out allows nothing.

| Field | Lists |
| --- | --- |
| `principals`, `targets`, `operations` | Exact caller, target and operation IDs |
| `new_principals` | Whom the owner may add, only in `baseline`. See [below](#agents-that-the-owner-names-later). |
| `namespaces` | Exact names of the parts of a target where the operation may act. For Incus these are its projects. The contract of the operation [declares the input field](provider-protocol.md#the-namespace) that has the name. |
| `profiles`, `networks`, `instance_types` | Exact names |
| `images`, `image_remotes` | Full 64-character image fingerprints, and the names of the remotes they may come from. `local` is the host's own image store. |
| `config_keys` | Exact configuration keys. `raw.*` is refused, so list `raw.lxc`. |
| `device_types`, `host_paths` | Device types, and the exact host paths a device may use. A listed directory does not cover what is below it. |
| `limits` | The highest amount per resource, such as `{"cpu": 4}`. The provider names the resources. `disk_bytes` is the disk of one instance. [`exos-incus` states it](incus-provider.md#the-size-of-the-disk) for every create. |
| `approval` | Who has to approve. See [below](#who-has-to-approve). |

### Who has to approve

| `approval` | When the deployment policy requires approval | A read |
| --- | --- | --- |
| `always` | Every request needs approval by a person | Refused, because a read has no approval |
| `normal` | Every request needs approval, including writes that fit an approved normal | Refused, as with `always` |
| `restricted` | Only for a restricted setting, a restricted device or a device with a host path | Refused if approval is required |

**Every governed write still needs a recorded approval of its exact plan.** If every covering grant says `restricted` and the plan has none of the settings or devices listed above, the policy allows it without asking for approval. The dispatcher still checks for the recorded decision before sending the write.

**Automatic approval by a normal is off.** ExOS accepts `normal`, and a person still decides on every governed write.

- **For an owner-approved normal to decide a write,** every covering grant in both the baseline and the owner grants must say `normal`. If one of them has another value, a person decides.
- **An owner grant with `normal`** has to fit inside the baseline, and every baseline grant that contains it has to say `normal`. Otherwise ExOS refuses the document and names the grant with the field `approval`.
- **An owner grant with `restricted`** does not fit inside a baseline grant with `normal`, because it would open reads. One with `always` fits inside every value.
- **Only a baseline and owner grants can have `normal`.** The documents of the modes `enrolled` and `standalone` name no owner who could set a normal, so ExOS refuses it there.
- **Give reads a grant of their own** with `restricted`. In a grant with `normal` they are refused.

### What the host can safely give

A baseline with `normal` in a grant has to say for each target of that grant what all instances in the agents' projects together may use:

```text
"capacity": [{"target": "tgt_7c1f9e",
              "memory_bytes": 3221225472, "disk_bytes": 53687091200,
              "keep_free_memory_bytes": 1073741824, "keep_free_disk_bytes": 5368709120}]
```

| Field | Meaning |
| --- | --- |
| `target` | The target. Each has at most one entry |
| `memory_bytes` | The most memory of all running instances together |
| `disk_bytes` | The most disk of all instances together, also stopped ones |
| `keep_free_memory_bytes`, `keep_free_disk_bytes` | How much of the machine should stay free |

All five fields are required, and each amount is a positive integer. A baseline without `normal` can have `capacity` too. Owner grants cannot have it. For provider creates with planned effects, ExOS enforces the hard limits `memory_bytes` and `disk_bytes` before asking and again at admission. When a create would leave less than a `keep_free_*` threshold, the comparison lists `low_memory` or `low_disk` as a reason to ask a person. These thresholds reserve no resources.

**The provider has to say what is there**, with [its usage](provider-protocol.md#usage). Without a usable answer ExOS admits no create on a target with a `capacity`, also after an approval. It then ends with `provider_unavailable`.

For each exceeded limit, the operator’s `capability_denied` entry gives `requested`. It includes `left` only with a valid usage report and known reservations. This is the remaining allowance after usage and reservations, independent of machine free space.

### Agents that the owner names later

A baseline is installed before the owner connects every agent. A baseline grant can therefore say which principals the owner may add to it:

```text
"new_principals": [{"gateway": "macus", "prefix": "agent:"}]
```

**The field alone allows nothing.** The owner names each agent exactly, such as `agent:new`, in the `principals` of an owner grant. That grant has to fit inside this one baseline grant in every other field. An agent that nobody named finds no governed operation and is refused.

- **The gateway counts.** `agent:new` behind another gateway is refused. A name that a grant lists in `principals` counts behind every gateway.
- **A prefix ends in a colon** and has at least one character before it. It cannot match an owner, approver or operator reader of the baseline, or `system:exos`. Otherwise the baseline is malformed.
- **Approvers and operator readers** always come from the baseline's own lists, never from a prefix.
- **Several grants can have the field,** each with its own operations and limits. An owner grant never combines two of them.

The provisioner decides only the most that such an agent can get, not which agents exist. The gateway must sign a name under the prefix only for an agent that the owner connected. An ExOS from before this field refuses such a baseline and keeps the one it has.

## How a request is decided

ExOS evaluates the provider's resolved plan, including everything its profiles expand to.

1. The caller's verified scopes must include every scope the operation requires.
2. In each document one single grant must cover the whole request. ExOS never combines fields of two grants.
3. Limits must match in both directions. A request is refused if it exceeds a cap, uses a resource the grant does not cap, leaves a capped resource unstated or asks for an unbounded amount. Give operations that consume nothing their own grant without limits. `exos-incus` states `cpu`, `memory_bytes` and `disk_bytes` for every create. So each document of the mode needs all three limits, and a create whose disk has [no stated size](incus-provider.md#the-size-of-the-disk) is refused.
4. A setting the provider classifies as restricted, or a device with a host path, also needs an approval. An approval never replaces a grant.

If several grants cover the request and one of them has `approval: "always"` or `"normal"`, an approval is needed.

The caller is the principal that the gateway signed. The gateway itself matters only for [agents named later](#agents-that-the-owner-names-later).

An approval counts only for the same caller, target, enrollment generation, operation, plan digest and policy installation, and only until it expires. Its approver must be named for the operation and namespace in every document of the mode, and cannot be the requester. ExOS checks this again at [admission](#at-admission). If you remove an approver after they approved but before the write is admitted, the write is refused. Removing them later does not stop it.

A refusal names the document and what was missing, for example the config key `security.nesting`.

## At admission

ExOS checks the policy when a caller proposes a plan for approval, when an approver decides, and once more at admission. That final check runs in the journal transaction that records the intent, so it sees every activation that committed before it. A policy that activates later applies to the next call. The admitted call completes under the policy it was admitted under.

While no policy can be used, governed operations disappear from discovery, and governed reads and writes are refused before the provider is contacted. With a policy, a caller finds only the operations that every document of the mode lists for them on that target.

Each decision puts the policy's identity in the metadata of its [journal entry](capability-dispatch.md#durable-audit), under `policy`.

| Mode | Identity |
| --- | --- |
| `baseline` | `baseline_revision`, `owner_grants_revision` and `digest`, which covers both documents |
| `enrolled`, `standalone` | `issuer`, `revision` and `digest` |

The entries are `approval_requested`, `approval_decided`, `capability_intent`, `capability_outcome` and a `capability_denied` that the policy caused. The outcome repeats the identity of its intent. The two approval entries also name the policy installation, because a mode change ends them. A denial adds `policy_reason` and, if one document was at fault, `policy_layer`. Without a usable policy it has only the reason, such as `clock_unreliable`. The caller gets `unavailable`, or `approval_required` if an approval is missing or no longer counts.

A [read of a provider](execution-intake.md#reads-of-a-provider) that the policy refuses before there is an execution gets a `refusal` entry with the same fields. The project that the caller asked for is only in the sealed `request` entry beside it.

Entries of core capabilities have no `policy` field. Readers must accept that.

## Select a mode

Trusted deployment configuration names the mode and the authority. Without it ExOS runs with no deployment policy.

**`baseline` and `standalone`.** The policy belongs to the host. Its `target` is the `host_id` of the [seed](gateway-access.md#provision-a-gateway), so hosts can share one image and still have a policy each. On NixOS:

```nix
services.exos.policy = {
  mode = "baseline";
  issuer = "macus";
};
```

Other releases set `EXOS_POLICY_MODE` and `EXOS_POLICY_ISSUER`. If one is missing or not valid, ExOS starts and refuses every policy with `policy_settings_invalid`.

- **The grants in the policy name the targets that agents use**, which can differ from the host ID. The document itself, and the requests that read or change it, name the host ID. So list that ID in the seed's `targets` too.
- **Without a usable seed no policy is in force** (`policy_host_unknown`). The stored policy stays, and counts again as soon as a seed names the same host. Until then, whoever reads or decides because the policy names them is told to try again, so no event or approval is lost. If the seed changes while a policy is being activated, the change is rolled back.
- **When the seed names another host**, the policy of the old one ends at once, with every approval given under it. The new host has none until its own is activated. Changing the ID back does not revive the old policy. The provisioner has to activate it again.

**`enrolled`.** The enrollment names the target itself. There is no NixOS option for this mode yet.

```elixir
config :exos, ExOS.Policy.Store,
  mode: :enrolled,
  issuer: "opsmaru",
  target: "tgt_7c1f9e",
  generation: 3,
  keys: %{"k1" => authority_public_key}
```

`generation` and `keys`, the authority's raw ML-DSA-65 public keys, belong only to `enrolled` mode. Changing the mode, issuer, target or generation starts a new installation. An enrollment generation that has ended cannot be used again, so return to `enrolled` mode with a higher one.

## Activate a policy

Trusted host code activates policy through `ExOS.Policy.Store`. The only route to it is the one for [owner grants](#change-the-owner-grants). A refused document leaves the active policy in place for as long as that is valid.

| Function | Document | Trust comes from |
| --- | --- | --- |
| `activate(bytes)` | `baseline`, `standalone` | The protected path the document arrives on |
| `activate(bytes, %{key_id: id, signature: raw})` | `central` | An ML-DSA-65 signature over `"exos-policy/1" <> <<0>> <> bytes` |
| `activate_owner_grants(bytes, principal, request)` | `owner_grants` | The verified principal, which the active baseline must name as an owner |

ExOS checks the issuer, target, generation, validity window and revision. A higher revision activates. The same revision with the same digest changes nothing and succeeds. The same revision with another digest, and any older revision, are refused. This memory of used revisions survives a mode change. Owner grants with an entry outside the baseline are refused whole, and the error names the entries.

The new revision and its journal entries commit in one transaction. If an entry fails, the earlier revision stays active. An unchanged document adds no entry.

ExOS compares the document with the preceding revision of the same kind in the **same installation**. A new installation starts with an empty set, even when a host returns. Namespaces that are still present open again. Ending the old installation ends its grants without individual closing entries. If ExOS cannot verify the stored revision for the comparison, it refuses the activation. It never treats an unreadable revision as an empty one.

If a stored baseline, standalone policy or owner grant fails verification, the store returns `policy_untrusted`. The comparison drops cached copies first. New governed admissions stop, and neither a newer revision nor a repeat of the old one can repair the damage. Keep the host out of service and preserve the database and journal for investigation. Recover the complete database from a verified, consistent backup of this installation. Before restoring access, verify the journal chain with `ExOS.Journal.verify_chain/0`, reconcile the latest revisions and digests with the provisioner and owner, and check the effective grants. An older snapshot can restore revoked access or lose receipts. If you cannot establish continuity, keep the host isolated and escalate to the operator responsible for recovery. Never delete a revision, edit a journal entry or switch modes to bypass verification.

A large change can exceed the journal writer’s commit deadline. ExOS checks the deadline and whether the policy store that called the writer is still running between targets, before merging each matching grant in either revision, and between namespaces. If time runs out or the store exits during the comparison, the whole change rolls back. The same applies if the new document expires, or if an owner’s signed request or the baseline designating that owner expires. Check the active revision before relying on a withdrawal. A failed withdrawal leaves the previous grants subject to their original restrictions and expiry.

For a large first activation or a change of host, keep the gateway closed while you stage the policy. A new installation compares against an empty set, even on returning to a host. Start with a small set of targets and namespaces. Add the rest in small batches, each as a complete document with a higher revision than any previously used for that host and issuer. Keep every intermediate policy within the intended permissions. In baseline mode, stage the baseline first, then the owner grants using a fresh signed request for each revision. All owners share one revision sequence for those grants. Verify the active revision, digest and journal entries at every step. Check the effective grants before opening the gateway.

If a withdrawal repeatedly times out, stop affected access at the gateway while you narrow the policy. Split the withdrawal into smaller revisions with increasing revision numbers. For example, remove one target or a few namespaces at a time. Each step must only remove access and must preserve every earlier restriction. Use a fresh signed request for each owner change. After each step verify the active revision, digest, remaining grants and corresponding journal entries before proceeding. If the result is uncertain, read it back first. Restore gateway access only after confirming the entire withdrawal.

For a baseline or standalone document, each target and namespace that appears or disappears in the grants gets one `policy` entry with the event `namespace_opened` or `namespace_closed`. A grant with no operations still names the namespace. For owner grants, a change to the set of principals in a namespace gets one `namespace_access` entry with the signing owner as principal. An owner grant with no operations contributes no principals to that set. Changing only a limit adds no such entry.

Each of these entries names the target and `namespace`. Its metadata links to the document entry by `activation_sequence`. An access entry lists up to 32 names each in `added` and `removed`, sorted by name. The counts `added_more` and `removed_more` give the number omitted from each list. These entries describe changes to the grants. Each request still needs to pass the policy in force.

In baseline mode, a new baseline or new owner grants can also end an approved normal. Both documents must still grant that agent the operation on the same target and namespace. Keeping read access after losing create access does not keep a create normal. A smaller limit alone does not end it. The limits of the active policy still apply to every request.

ExOS checks active normals against the journal and its retained markers. It records each withdrawal as a `normal` entry by `system:exos` in the same transaction as the policy change. A failed check or withdrawal rolls back that change. Ending the policy installation withdraws all its active normals. Restoring access never restores a withdrawn normal.

## Change the owner grants

In `baseline` mode an owner reads and replaces the owner grants over the private gateway API. Both routes take a [signed request](gateway-access.md#verify-and-forward-a-request) with API version `"1"`. Without a configured mode they do not exist.

| Route | Signed scope | Body |
| --- | --- | --- |
| `GET /policy` | `policy.read` | Empty |
| `PUT /policy/owner-grants` | `policy.write` | The complete new `owner_grants` document, as `application/json` |

**The scope is not enough.** Only a principal that the active baseline lists in `owners` can replace the grants. No grant, approval or host setting gives this right to anyone else, so never list a principal that an agent can sign in as. An owner cannot name anything that the baseline does not allow. New principals are possible only [under a prefix](#agents-that-the-owner-names-later).

ExOS activates the exact bytes that were signed. It answers with `result`, `revision` and `digest`. The result is `activated`, or `unchanged` if this document was already active. It means that the revision is stored. A policy that is [stopped](#expiry-and-the-clock) stays stopped.

**After a lost answer or a `503`**, compare `owner_grants.revision` and `digest` in `GET /policy` with what you sent, or send the same document again under a fresh assertion.

### What `GET /policy` returns

| Field | Meaning |
| --- | --- |
| `mode`, `target` | `baseline`, and the host that the policy is for: the host ID of the seed |
| `status` | `active`, or why no policy is in force, such as `policy_incomplete` or `clock_unreliable` |
| `policy` | The [identity](#at-admission) of the policy in force, or `null` |
| `baseline`, `owner_grants` | The newest stored revision of each, or `null`: `issuer`, `revision`, `digest`, `not_before` and `expires_at` |

An owner also gets `activated_at` and the `document` in both, and `not_permitted` in `owner_grants`. That lists the entries that the current baseline no longer allows, with the fields at fault. They have no effect. An owner can read all this while the policy is stopped.

An operator reader needs `journal.read` as well and gets no document contents. Everyone else, including agents that the policy names, gets `policy_forbidden`.

### Refusals

| Status | Code | Meaning |
| --- | --- | --- |
| 400 | `policy_malformed`, `policy_format_unsupported` | Not a valid document of this format |
| 403 | `scope_missing` | The assertion lacks the scope in `scope` |
| 403 | `policy_forbidden` | The caller may not do this. Nothing about the document or the policy is revealed |
| 409 | `policy_wrong_mode` | The host is in `enrolled` or `standalone` mode |
| 409 | `policy_incomplete`, `policy_baseline_not_valid`, `policy_clock_unreliable` | The baseline is missing, expired, or cannot be checked against the clock. The provisioner has to act |
| 409 | `policy_older`, `policy_revision_conflict` | The revision number is used. Read the policy and choose a higher one |
| 422 | `policy_outside_baseline` | `entries` names each entry beyond the baseline, such as `grants/claude-builds`, and its `fields` |
| 422 | `policy_wrong_kind`, `policy_wrong_issuer`, `policy_wrong_target`, `policy_not_valid` | The document is not for this caller, host or time |
| 503 | `policy_unavailable` | Retry. The change may have been made |

An accepted change commits together with a `policy` journal entry. It has the `event` `owner_grants`, the owner, the document's `digest`, the resulting `policy` identity and the sequence of the request, with the document as [sealed content](capability-dispatch.md#sealed-content). Without a reader key the entry has no content, so an owner can still withdraw a grant. A refused change leaves a `refusal` entry with the code.

### Who the owner can name

- **Approvers** can decide requests for the operations and namespaces of their entry. This needs the signed scope `approvals.decide` and no host setting. They [see and open](execution-intake.md#decide-a-governed-write) such a request only while they can decide it. A write for which the active policy names no approver other than the requester is refused without asking anybody.
- **Operator readers** can read every journal entry on the target, with the signed scope `journal.read` and without a host setting. This right ends when the policy no longer names them or stops.
  - Named for the **host ID**, an operator reader can also get checkpoints and read every entry of the journal: those of every target and those that belong to none. A gateway needs this to [verify the chain](execution-intake.md#read-the-journal).
  - Where a target has the host's ID, one name covers both. Give the host an ID of its own to keep them apart, and list that ID in the [seed's `targets`](gateway-access.md) too.
  - Sealed content still needs [host configuration](execution-intake.md#read-the-journal).

## After a restart

Baseline and standalone hosts resume with their stored policy. An enrolled host does not know whether its disk was restored from an old snapshot, so it holds its policy as `policy_unconfirmed` until one of these proves it is current.

- **Continuity evidence.** A deployment can provide a record outside the restorable disk by implementing [`ExOS.Policy.Continuity`](../lib/exos/policy/continuity.ex). If the record names the stored installation, generation, revision and digest, the host resumes offline. ExOS moves the record forward before it activates a newer policy, so a snapshot from before a revocation never matches. If the record cannot be updated, during an activation or a refresh, the host stops using the policy until an online refresh succeeds. **No implementation ships with ExOS yet.**
- **An online refresh.** `challenge()` returns the issuer, target, generation, installation and a single-use nonce. The authority adds its current `revision` and `digest` and an `issued_at` time in Unix milliseconds, and signs `"exos-policy-confirmation/1" <> <<0>> <> canonical_json`. Pass the exact payload and signature to `confirm/2` within five minutes. Delivering a policy again is not a refresh, because a stored copy could be delivered too. If the answer names another revision, the host stops with `policy_superseded`, also across restarts, until it has the named revision and refreshes again. An answer that the host cannot save stops the policy too.

The installation ID changes when a host loses its policy storage. An authority must confirm a generation only for the installation it enrolled, and require a new generation otherwise. With continuity evidence the host detects the loss itself and reports `enrollment_lost`.

## Expiry and the clock

A policy with a validity window is checked on every use. ExOS also stores the highest time it has seen, at start, at activation and every 30 seconds. The policy stops with `clock_unreliable` if:

- the clock falls behind that mark;
- the mark cannot be saved, for example on a full disk;
- the authority's answer to a refresh differs from the host's clock by more than five minutes.

It stays stopped when the clock recovers, when the mark can be saved again and when the host restarts. An enrolled host clears this with an online refresh, which requires its clock to be within five minutes of the authority's. Other modes clear it when the provisioner activates the baseline or standalone document again. A policy without a validity window does not stop.

Two gaps remain:

- A step back smaller than the time since the last mark goes unnoticed, so it can extend a policy by at most 30 seconds.
- While the database refuses writes, the stop itself cannot be saved. ExOS keeps it in memory, tries to save it every 30 seconds, and stops the policy again if it restarts and still cannot write. If ExOS restarts before the stop was saved and the database accepts writes again, the policy resumes when it otherwise could, with the last saved mark. A clock moved back in that time goes unnoticed if it is still at or after that mark.

## Examples

A baseline that allows containers from one image in two Incus projects, for `agent:claude` and for the agents of `macus` that the owner names later:

```json
{
  "format": "exos-policy/1",
  "kind": "baseline",
  "issuer": "macus",
  "target": "exos-vz-1",
  "revision": 4,
  "owners": ["owner"],
  "grants": [{
    "id": "containers",
    "principals": ["agent:claude"],
    "new_principals": [{"gateway": "macus", "prefix": "agent:"}],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "namespaces": ["agents", "builds"],
    "images": ["a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"],
    "image_remotes": ["images"],
    "profiles": ["default"],
    "networks": ["agents0"],
    "instance_types": ["container"],
    "config_keys": ["limits.cpu", "limits.memory", "security.nesting"],
    "device_types": ["disk", "nic"],
    "limits": {"cpu": 8, "memory_bytes": 17179869184, "disk_bytes": 53687091200},
    "approval": "restricted"
  }],
  "approvers": [{
    "principals": ["owner"],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "namespaces": ["agents", "builds"]
  }],
  "operator_readers": [{"principals": ["owner"], "targets": ["exos-vz-1"]}]
}
```

Owner grants that narrow it to one project, smaller limits and an approval every time. `security.nesting` is not listed, so it is refused:

```json
{
  "format": "exos-policy/1",
  "kind": "owner_grants",
  "issuer": "owner",
  "target": "exos-vz-1",
  "revision": 12,
  "grants": [{
    "id": "claude-builds",
    "principals": ["agent:claude"],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "namespaces": ["builds"],
    "images": ["a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"],
    "image_remotes": ["images"],
    "profiles": ["default"],
    "networks": ["agents0"],
    "instance_types": ["container"],
    "config_keys": ["limits.cpu", "limits.memory"],
    "device_types": ["disk", "nic"],
    "limits": {"cpu": 2, "memory_bytes": 4294967296, "disk_bytes": 10737418240},
    "approval": "always"
  }],
  "approvers": [{
    "principals": ["owner"],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "namespaces": ["builds"]
  }]
}
```

Central policy for one enrollment of one host. This revision grants nothing, which is how an authority withdraws everything:

```json
{
  "format": "exos-policy/1",
  "kind": "central",
  "issuer": "opsmaru",
  "target": "tgt_7c1f9e",
  "generation": 3,
  "revision": 18,
  "expires_at": 1798761600000,
  "grants": []
}
```

Standalone policy for a read that consumes nothing:

```json
{
  "format": "exos-policy/1",
  "kind": "standalone",
  "issuer": "operator",
  "target": "exos-lab",
  "revision": 1,
  "grants": [{
    "id": "read-instances",
    "principals": ["agent:pi"],
    "targets": ["exos-lab"],
    "operations": ["incus_instance_get"],
    "namespaces": ["agents"],
    "approval": "restricted"
  }]
}
```
