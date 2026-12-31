# Design

**Status: proposed.** Merging this plan accepts the recommendations below. Nothing of it was run.

**A word first:** ExOS core binds a normal to a [`namespace`](../record-journal-namespaces/design.md). For Incus that is a project. The table for the owner says "project", because that is what they see.

## What the owner chooses

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | What is the first normal of an agent in a new project? | **None.** The first create asks | You are asked at least once for each agent and project |
| 2 | What counts towards the total of a project? | **Every instance in it,** also stopped ones and those that you or another agent made | An agent can reach the total because of your own instances. Then you are asked. It is never the other way round, that something is not counted |
| 3 | What can the host safely give? | **The memory limits of all running agent instances together stay below the memory of the machine, with a part kept free.** The same for the size of all their disks. The provisioner sets both numbers | A create above it is refused, even if you would say yes. You have to stop or delete something first, or give the machine more. Many small instances that use little still count with their full limit |
| 4 | Does a stopped instance count for the memory? | **For the host's maximum no, for the project's total yes** | If you start many stopped instances yourself, you can go above the maximum. ExOS does not stop you |
| 5 | Little memory or disk is free right now, for example because of other work on the machine. The create is inside the normal | **You are asked,** and the request says why | A question more on a full machine. ExOS cannot count what runs outside the agents' projects, so this is the only sign of it |
| 6 | A new version of an image arrives | **It is not in the normal.** The next create with it asks once | One question for each agent and project after an update of the images. A normal that followed by itself would allow something that you never saw |
| 7 | When may a normal approve by itself? | **When the test with a real agent has passed,** and then only in projects where you turn it on | Until then you approve every create, and see what would have been automatic |

## The three results

| A create that the policy allows | Result | Who decides |
| --- | --- | --- |
| Inside the normal, and nothing of it always asks | Approved at once | The normal. The journal names it and its revision |
| Above the normal, or there is none, or something always asks | Waits for up to five minutes | The owner: deny, once, or new normal |
| Above what the host can safely give | Refused, `not_submitted` with the reason `capacity_exceeded` | Nobody is asked |

**The policy still comes first.** What it does not list is refused, whatever a normal says. A normal can only save a question. It never opens anything.

## Decisions

### 1. What a normal is

```json
{
  "format": "exos-normal/1",
  "gateway": "macus", "principal": "agent:build", "target": "tgt_7c1f9e",
  "operation": "incus_instance_create", "namespace": "web", "revision": 3,
  "instance": {
    "images": [{"remote": "local", "fingerprint": "…"}],
    "instance_types": ["container"], "profiles": ["default"], "networks": ["incusbr0"],
    "config_keys": ["limits.cpu", "limits.memory"], "device_types": ["disk", "nic"],
    "limits": {"cpu": 2, "memory_bytes": 1073741824, "disk_bytes": 2147483648}
  },
  "namespace_total": {"instances": 4, "cpu": 8, "memory_bytes": 4294967296, "disk_bytes": 8589934592}
}
```

- **One for each agent, namespace, operation and target.** Two agents in one namespace have two normals. The total of each counts the whole namespace, not only what that agent made.
- **The namespace is the key,** as in the policy, the execution and the journal. So another provider can use normals without a new record. The operation's contract says which input it is. What a normal limits, such as images and networks, has the words of the policy, because it is compared with the same plan.
- **`instance` has every part that the policy knows,** also profiles, config keys and device types. Otherwise a create could be approved automatically although it has a part that the owner never saw.
- **`limits` are the most for one instance.** Less is always inside.
- **It cannot list** a restricted setting, a restricted device or a host path. ExOS refuses such a normal. For a path there is no field, and no list takes one. Which settings are restricted, ExOS core knows only from the plan of a request, because the provider classifies them. `PUT /normals` has no plan, so there a normal can come to list one. That permits nothing: a restricted setting always asks, also if the normal lists it (decision 3).
- At most 64 items in each list and 16 KiB in all.

### 2. The record

ExOS cannot compare with an earlier approval. Its preview is sealed for the gateway, and the journal removes old ones. So a normal is a record of its own, in plain text.

| Record | States |
| --- | --- |
| One revision of a normal | `active` → `replaced`; `active` → `withdrawn` |

- **The journal is the source.** Setting a normal is an entry of the kind `normal`. The table is a projection of these entries, as for executions and approvals. It changes only through Eventful in the transaction that writes the entry, and there is no table of events. Replay restores it.
- **When old entries are removed, the snapshot keeps the active revisions.** The last entry that a normal has in the removed part stays whole, as a marker that the digest of the snapshot covers. So a gateway that acknowledges a removal has to compute it too. If that last entry is a withdrawal, it stays as well, because of the number. Before a removal, ExOS checks the entries of all normals and their rows, and removes nothing if they do not fit together. Afterwards nobody could see it.
- **A revision never gets its number twice,** also after a withdrawal: the next normal of the same key counts on. So a revision in an approval always means the same limits. `base_revision` is 0 whenever none is active.
- **A value that the entry has in a field of its own is not in the metadata too.** The entry has the target and the namespace of the normal in its fields `target` and `namespace`. The metadata has the rest of the document. Replay, and everyone else who reads the entry, puts the two back from there and gets the whole document of decision 1.

  | Value of the document | Where the entry has it |
  | --- | --- |
  | `target`, `namespace` | Only in its own fields |
  | `gateway`, `principal` | In the metadata. They name the agent for which the normal holds. The entry's own fields with these names say who set it, which is another value |
  | `format`, `operation`, `revision`, `instance`, `namespace_total` | In the metadata |

  An entry that ends a normal follows the same rule. It has the agent, the operation and the revision, and no limits.
- **Beside the document** the metadata has `event`, which is `set` or `withdrawn`. An entry that sets a normal also has `normal_id`, the ID of its row, and `execution_id` if it came with a decision. ExOS refuses any other key. One entry sets the new revision and replaces the one before.
- **The digest is always that of the whole document,** with `target` and `namespace`, and never of the metadata. It is the SHA-256 of `exos-normal/1`, a zero byte and the document as canonical JSON. So the digest in a preview, in an approval and after a replay is the same. The comparison with a plan uses the values of the whole document too.
- **The entry names who set it,** always a person who may, and the execution if it came with a decision.
- **It has no passwords.** It lists the names of settings and never a value other than the three amounts.
- At most one revision is active for each agent, namespace, operation and target. The database refuses a second, with a unique index over the active ones. The table and this index call the column `namespace`.

### 3. Who can set one

Only an owner whom the active baseline names in `owners`. An agent never can: its gateway does not sign as an owner, and ExOS compares the principal with the baseline. ExOS itself never widens a normal, and no automatic approval changes one.

| Way | When |
| --- | --- |
| With the decision on a waiting request ([decision 6](#6-the-decision)) | "Approve and make this the new normal" |
| `PUT /normals` with the scope `policy.write` | To make it smaller or larger later, or to withdraw it with `"normal": null` |

Both name the revision that the owner saw, in `base_revision`, with 0 for none. If another one is active meanwhile, ExOS answers `409 normal_changed` and changes nothing. `GET /normals` shows the active ones to whoever has `policy.read`. An agent does not get it.

**A normal ends with the access.** When new owner grants no longer let the agent create in the project, ExOS withdraws the normal in the same transaction. If the agent gets the project again, it starts without one. A normal also belongs to one installation of the policy, like an approval.

### 4. The comparison

ExOS compares the plan of the provider with the **active normal only.** It does not look at what was approved before, by a person or automatically. So many small steps can never move the limit.

A create is inside if all of this is true:

1. Each image, type, profile, network, config key and device type of the plan is in the normal's list.
2. CPUs, memory and disk are each stated and at most the limit for one instance.
3. The use of the namespace with this create is at most each number of the total.

**What always asks,** also inside the normal:

- a restricted setting or device, which includes every privileged container, and a path of the host,
- a setting whose value the preview does not show, such as `cloud-init.user-data`: the owner has agreed to a name, and the value can be another one each time,
- an instance in the namespace whose size has no fixed limit, because then nobody knows the total,
- too little free memory or disk at this moment (choice 5).

ExOS puts the following object in `comparison`, alongside the provider's `preview` in the sealed approval request. Both fields belong to the same `plan_sha256`. The comparison stays as the owner saw it, even if the normal changes before the answer.

```json
{
  "normal": {"revision": 3, "digest": "sha256:…"},
  "inside": false,
  "asks_because": ["above_normal"],
  "differs": [
    {"field": "instance.limits.memory_bytes", "normal": 1073741824, "request": 2147483648},
    {"field": "namespace_total.instances", "normal": 4, "request": 5}
  ],
  "use": {"instances": 4, "cpu": 8, "memory_bytes": 4294967296, "disk_bytes": 8589934592},
  "suggested": {"instance": {}, "namespace_total": {}}
}
```

- `normal` is `null` if there is none, and `asks_because` then has `no_normal`. The others are `above_normal`, `restricted`, `hidden_value`, `unlimited_instance`, `low_memory`, `low_disk` and `automatic_off`.
- `use` gives the namespace totals before the create. In `differs`, a request for a total includes the create. Each list comparison gives the two lists, with each image's remote and fingerprint kept together.
- `suggested` is the smallest normal that covers the active one and this request. The example leaves its content out. It is `null` for a restriction, a hidden value, an instance without a limit or a suggestion too large for a normal. The host may show larger totals, and the owner decides.

ExOS needs a resolved plan with all three amounts, the baseline's free-space limits and the report of choice 5 from the same provider registration. Without these it leaves out `comparison`. This gives no permission to admit a create. A report with `free: null` still gives the totals and asks for both `low_memory` and `low_disk`. The provider names hidden values in `preview.omitted`. Neither their values nor host paths enter `comparison`.

### 5. The use of the namespaces

The provider answers what its namespaces use, which for Incus are its projects. ExOS core knows nothing of Incus.

Core asks once with `POST /provider/usage` on the provider's private socket. The body names only `provider`, `target`, `generation`, `operation_id` and `contract_version` as on a plan request. The answer is the object below, up to 256 KiB. Unknown or repeated fields, missing namespaces needed for the check and impossible totals make the answer unusable. An empty namespace has an entry with zero counts.

```json
{
  "namespaces": {"web": {"instances": 4, "running": 3, "cpu": 8, "memory_bytes": 4294967296,
    "memory_running_bytes": 3221225472, "disk_bytes": 8589934592, "unlimited": 0}},
  "free": {"memory_bytes": 1932735283, "disk_bytes": 21474836480}
}
```

- **It counts every instance** in every project of its certificate, whoever made it, with the limits after its profiles.
- **`free` is what the machine reports now.** Incus shows it to a restricted certificate too. If the provider cannot say it, it is `null`, and ExOS asks the owner.
- ExOS asks for it with the plan and **once more before each admission,** also after the owner's yes, because minutes may have passed. An answer expires ten seconds from the start of the request by the monotonic clock of core. A change of registration or replay guard also ends its use.
- **Several requests at once.** At admission, in the journal's transaction, ExOS adds what it has reserved: the size of each admitted create that had not ended when the provider began to count. So two requests at the same moment cannot both take the last place. A create that Incus already shows can be counted twice for some seconds. That leads to a question and never to too much. The reservation is part of the admission's entry, so it is there again after a restart.
- **A request that waits for the owner reserves nothing.** Otherwise an agent could block a project with requests.
- **No answer from the provider:** nothing is approved automatically, and nothing is admitted.

### 6. The decision

`POST /executions/{id}/approvals` keeps its three fields. With `approve`, a fourth one is possible:

```json
{ "step_id": "create", "plan_sha256": "9c1f…", "decision": "approve",
  "normal": { "base_revision": 3, "instance": {}, "namespace_total": {} } }
```

| The owner's choice | Body |
| --- | --- |
| Deny | `deny` |
| Approve once | `approve` without `normal`. The normal stays as it is |
| Approve, and this is the new normal | `approve` with the complete `normal` that the owner saw |

ExOS records the decision and the new normal in one transaction. The agent, namespace, operation and target come from the request and not from the body.

| Case, after those that exist already | Answer |
| --- | --- |
| `normal` with `deny`, or in another form | `400 invalid_decision` |
| The caller may approve but is no owner of the baseline | `403 approval_refused` |
| Another revision is active than `base_revision` | `409 normal_changed`. The request keeps waiting |
| The request has something that always asks because of what it is, or it does not fit inside the new normal | `409 normal_not_possible`. The request keeps waiting |

A repeated decision has to have the same `normal` too. The new normal stays also if the create then fails, because the owner has said what is normal, and not that it worked.

### 7. An approval by a normal

ExOS records in one transaction the request with its sealed preview, the approval, and the admission. So it checks the normal, the use and the policy at the very moment at which the create starts. Nobody can change the normal in between, and there is no time in which the request waits.

- **The entry of the approval has the principal `system:exos`,** `given_by: "normal"`, and the normal's revision and digest. It never names a person. An approval by a person has `given_by: "person"`.
- **It is visible.** The feed, the snapshot and the status of the execution name how it was approved, for the owner. The owner can open the preview as with any other.
- **Everything after it is the same:** one submission, the receipt, the outcome.

**A normal made smaller while a request waits** changes nothing for that request, because a person decides on it. The answer `409 normal_changed` comes only if the decision also sets a normal. Automatic approvals use the new one from the next transaction on.

### 8. The switch, in the policy

`approval` of a grant gets a third value.

| Value | A governed write |
| --- | --- |
| `always` | A person decides each time |
| `normal` | A normal may decide, otherwise a person |
| `restricted` | As `always` for now. Nothing changes for reads |

If several grants or both documents cover a request, the strictest one counts: `always`, then `normal`. An owner grant with `normal` inside a baseline with `always` goes beyond it and is refused.

**`restricted` has no place in this order,** because it asks a person for a write and nobody for a read. So a normal may decide only if every grant that covers the request says `normal`. Neither of the two values fits inside the other in a baseline. `always` fits inside each of them.

**Only a baseline and owner grants can say `normal`.** The other modes name no owner who could set one.

- **The provisioner leaves `always` in its baseline until the test with a real agent has passed** (task 3.2). So nobody can turn it on too early, not even the owner by mistake.
- **After that the owner turns it on for each project,** with an owner grant for the agent there that says `normal`.
- **Until then ExOS compares anyway.** `automatic_off` in the preview means that only the switch was missing. That is how the test sees whether the right requests would have passed.

An older ExOS refuses a baseline with the new value and keeps the one it has, so the format stays `exos-policy/1`.

### 9. What the host can safely give

A baseline gets the optional field `capacity`:

```json
"capacity": [{"target": "tgt_7c1f9e", "memory_bytes": 3221225472, "disk_bytes": 53687091200,
              "keep_free_memory_bytes": 1073741824, "keep_free_disk_bytes": 5368709120}]
```

| Field | Rule |
| --- | --- |
| `memory_bytes` | The memory limits of all **running** instances in the agents' projects, with those that are being made, are at most this. Otherwise the create is refused. The agents' projects are the `namespaces` of the baseline's grants for this target |
| `disk_bytes` | The sizes of the disks of **all** instances there are at most this. Otherwise the create is refused |
| `keep_free_…` | If less than this would be free after the create had used all of its limit, the owner is asked (choice 5) |

- **One instance** is limited by the `limits` of the grant, as today.
- **CPUs have no sum.** Too many of them make a machine slow and do not stop it. One instance gets at most what the grant says, and the project's total counts them.
- **`disk_bytes` becomes a third limit** of a grant, beside `cpu` and `memory_bytes`. A create that does not state a size is refused, because the rule for limits already holds in both directions.
- **An instance without a fixed limit,** which only the owner can make, is not in these sums, because its size is unknown. The preview says so, and the owner is asked.
- **What runs outside the agents' projects is not counted.** The certificate of ExOS does not reach it. That is why `keep_free` looks at the free memory of the whole machine. It is a sign and no guarantee: a program can take more memory a moment later.
- Without `capacity` for each target of the grant a baseline may not have the value `normal`.

The numbers for a host come from the host. Whether the part that is kept free is enough has to be measured on real hardware.

### 10. Relation to policy drafts

[`add-policy-drafts`](../add-policy-drafts/design.md) lets an agent propose owner grants, which say what it may ask for. A normal says when nobody has to be asked. They are separate:

- No operation lets an agent read, propose or change a normal.
- A draft cannot contain one, because it is a document of owner grants.
- A draft that changes `always` to `normal` is marked as widening.
- Neither change needs the other.

## Alternatives considered

- *Compare with what was approved before, or with a measure of similarity.* Rejected: nobody could say beforehand what will pass, and many small steps would move the limit.
- *Let owner grants be the normal.* Rejected: they say what is possible at all. Everything above them is refused, so the owner could never be asked about more.
- *Limits on the Incus project.* Incus can enforce a total itself. Rejected as the normal: "approve once" would first have to raise it, with administrator's access. A host can still set them as a second wall.
- *Reserve at the request.* Rejected in decision 5: waiting requests would block others.
- *Count an instance only with the memory that it uses now.* Rejected: it can take the rest at any time.

## Risks

- **A normal that is too large** lets an agent make many instances without a question. The total bounds it, the host's maximum bounds all projects together, and each approval is in the journal.
- **Trust in the provider.** Its count decides about totals. Whoever has taken over the provider can already do everything in the open projects.
- **Counting takes time** with many projects. ExOS asks for all of them at once, and the answer has a limit of 64 projects.
- **An owner who always chooses "new normal"** gives up the question. The request therefore shows what would be automatic from then on, and not only this one create.
