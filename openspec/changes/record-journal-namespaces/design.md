# Design

**Status: accepted.** The owner accepted the two recommendations below on 2026-12-30 by merging this plan.

## What the owner chooses

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | May the name stand in the journal in plain text? | **Yes.** Without it nobody can filter, and the name is no secret from the owner | The name often is that of a repository. Whoever gets a copy of ExOS's database can read which ones there are. Until now a waiting request hid it |
| 2 | An agent asks for a project that is not open. What does the refusal say? | **The refusal belongs to no namespace** and is marked. The name that the agent sent is only in the sealed request | The owner has to open the entry to see the name. Otherwise an agent could write any text into the journal, or make entries for a project that does not exist |

## Decisions

### 1. The field

`journal_entries` gets the column `namespace`, with an index on `target`, `namespace` and `sequence`. The hash covers it like the other fields.

| Value | Meaning |
| --- | --- |
| A name | The entry belongs to this namespace of its target |
| `null` | It belongs to none |

- **Core gives the name no meaning.** It stores it, compares it for equality and filters by it. What stands behind it, only the provider and the host know.
- **It is unique only within its target.** Two targets can both have a `web`. So every comparison uses both, and an entry without a target cannot have a namespace.
- **An entry has one namespace or none, never several.** The same holds for a row of every table below. If something affects several, each gets an entry of its own, as with a policy that opens two.
- **It is flat:** one name and no path. The pattern is `[A-Za-z0-9_][A-Za-z0-9._-]{0,254}`, the one that the policy has for names. So every project that a policy can list fits. Incus allows 64 characters, and other systems can need more. A provider whose names have a `/` or a `:` cannot use them as a namespace.
- **The field is always in the document,** also as `null`. The other optional fields are left out when they are empty. Here the difference matters: an entry has to say that it belongs to none, and a reader has to see that nobody forgot it. An entry with the metadata `namespace_unknown: true` has one that ExOS does not know, or did not write down for a reason of the table in decision 3.

**Every table of ExOS that stores this value calls the column `namespace`.** No table has a column `project` or `projects`.

| Table | Column |
| --- | --- |
| `journal_entries` | `namespace`, with the index above |
| `executions` | `namespace`. It comes from the entry of the request, and replay restores it |
| `capability_approvals` | None. The entry of its request has it |
| The normals of [`add-approved-normals`](../add-approved-normals/design.md#2-the-record) | `namespace`, also in the unique index |

**The journal has the value in one place.** A document in the metadata leaves out what the entry has in its own field, and whoever reads it takes it from there. ExOS refuses an entry with the key `namespace` in its metadata. Today `ExOS.Capability.Audit` writes the project of a read into the metadata of its intent as `project`. That goes away with the column. Nothing in ExOS reads it: only two tests do.

The format stays `exos-journal/1`. Nothing outside the tests has written it yet. The page of `GET /journal` serves the same document, so a verifier needs nothing else.

### 2. Who says which field it is

The contract of an operation does, once and before any call.

| Contract | Declaration |
| --- | --- |
| A capability of ExOS core | `namespace_field` in its descriptor: a name, or `nil` |
| An operation of a provider | `"x-exos-namespace": "project"` beside `x-exos-effects`, or `null` |

**Rules for both:** the declaration is required. The field is a property of type string at the top level of the input. It is also in `resource_fields`. A contract that breaks a rule is not registered, and the packager of the provider kit refuses it.

**Why not `resource_fields` itself:** it has another meaning. It names **every** input that selects something protected, and the approvals of core bind all of them. `git.clone` has three: `profile`, `workspace` and `source`. Nothing says which one of them would be the namespace. A list with one item, as the Incus operations have, would work only by chance.

- **ExOS takes the value from the input after its check against the contract.** If a read names no project and ExOS fills in the only one, it takes that. It never takes it from a header, from the gateway, or from a text beside the input. A value that does not fit the pattern is refused as `invalid_input`.
- **The same field decides and is recorded.** The policy compares its `namespaces` with the value of the declared field, and the journal records that value. So both always mean the same place. For Incus it is the input `project`.
- **A contract with the input `project` has to declare it.** Without a namespace, a grant allows a read whatever its `namespaces` say. A provider that forgets the declaration must not escape the limit that way. ExOS cannot see this for a field with another name, so whoever reviews a provider has to look at it.
- **A governed write has to have a namespace,** as it has to have a project today.
- **The `effects` of a provider's plan name the namespace under the declared field,** for Incus `project`. ExOS does not use a plan whose namespace is not the one in the input. A write cannot declare a field whose name the `effects` already use for something else, such as `profiles`.
- **The operations of ExOS core declare none for now.** A workspace could become one later. That would need no change of the journal.

### 3. Which entry gets which namespace

| Entries | Namespace |
| --- | --- |
| A governed write: request, record, intent, approval request, decision, expiry, admission, acceptance, result, correction and every transition | That of its input. ExOS stores it with the execution, and every later entry takes it from there, also after a restart |
| Another operation with a namespace, for example a read through a provider, with its request | The same |
| A refusal | That of the input, **if the active policy opens it to anybody.** Otherwise `null` with `namespace_unknown` |
| `namespace_opened`, `namespace_closed`, `namespace_access` | [The one that the policy opened, closed or gave](../deliver-deployment-policy/design.md#3-what-happens-with-a-file) |
| An approved normal and its end | [Its namespace](../add-approved-normals/design.md) |
| A change on the backend that ExOS did not make | The one that the provider names. For Incus that is the project of the event |
| A request through the router | `null` with `namespace_unknown` |
| Everything else: the policy as a whole, searches, operations without a namespace, reader keys, checkpoints, removal of old entries | `null` |

One function gives an entry its namespace. An entry that needs one and has none is refused, and the write fails, so that a new kind cannot be forgotten. `ExOS.Journal.Namespace` has the list of these kinds. An entry that moves an execution or an approval has to have the namespace of its first entry. Otherwise the record does not move and the write is undone, and replay refuses it too.

**A refusal tells the agent nothing new.** Whether its field has a name shows that the project is open to somebody. Only an operator reader can read a refusal, as today, because it belongs to no execution.

### 4. The filter

`GET /journal`, `GET /activity` and its topic, and `GET /executions` take `namespace=NAME`. `namespace=-` asks for the entries of none. A name never begins with a hyphen.

- **The target always counts too.** It is the signed target of the request. A reader for the host ID, who sees the entries of every target, also names it with `target=`. Without it their filter is refused as `invalid_request`, because one name could mix two targets. The feed and the list of executions only ever have the signed target, so there it can be left out. Whoever names another target than the ones they get is refused too.
- **An entry without a target belongs to the host.** So `namespace=-` on the host ID also gives those entries in `GET /journal`, to an operator, who sees them there without a filter. On another target it does not.
- **It only takes away.** The rules about who may read what come first and do not change. An unknown namespace gives an empty page and not an error, so nobody learns which ones exist.
- **A cursor stays a sequence of the whole journal.** A page can be empty and still have `more`, as today with entries that the reader may not see. For an operator a page has up to 64 entries of the namespace, however many others are between them. For everybody else it covers 64 entries of the journal, as without a filter. Otherwise its end would tell an agent how much others do in a namespace.
- **The list of executions keeps the filter** in its continuation, so a request with `next` does not name it again.
- **A subscription** has `namespace` in the payload of its join and in the signed path, after the cursor: `/activity:TARGET?after=17&namespace=web`. A renewal cannot change it. The stream of one execution takes no filter.
- **It is no proof.** Between two entries of one namespace there are others. So a filtered page has `"filtered": true`, and a verifier refuses it. To verify, a reader takes every entry and checks the chain, and can filter afterwards by itself. The namespace in the entry is then proven too, because the hash covers it.

### 5. Approvers of a waiting request

Today the entry of a request holds a keyed digest of its project. ExOS computes the digest for each project of an approver and compares. The key is only in memory, so after a restart nobody can be matched.

Now ExOS compares the namespace of the entry with the approver's `namespaces` for its target. `resources_sha256` goes away for governed writes and stays for operations of ExOS core. After a restart a waiting write still ends, because its input is gone. But a late decision of its approver now gets `409 approval_closed`, which is true, and not `403 approval_refused`.

### 6. The policy uses the same word

**The owner decided this before the launch of ExOS.** In the policy document, the lists `projects` in `grants` and `approvers` become `namespaces`, in the baseline and in the owner grants. The pattern, the limits and the meaning of an empty list stay. ExOS refuses a document with `projects` like any unknown field. There is no alias and no conversion.

It happens in two steps, because the declaration of decision 2 does not exist yet:

1. **The field gets its new name,** in a code change of its own (task 0.2). ExOS still takes the value from the input `project`.
2. **ExOS takes the value from the declared field** (task 1.2). Only then can the policy limit a provider with another word.

What keeps its name:

- `projects` in the signed list for the Incus access program. It names projects of Incus, and its format does not change.
- The input `project` of the Incus operations.
- Images, networks, profiles and the other lists of a grant.
- The answer `project_required` with its list `projects`. It answers an agent that left out the input `project`.
- The word "project" in everything that an owner sees.

## Alternatives considered

- *Call the field `project`.* Rejected: that is a word of Incus, and what counts as a project differs between hosts and providers.
- *A journal for each namespace.* Rejected: each needs its own chain, checkpoints and limits, and nothing shows the order between them.
- *A path with levels, such as `team/web`.* Rejected: each provider would read the levels in its own way, and core would have to know what lies within what.
- *Let the gateway name it with the request.* Rejected: the gateway or an agent could then file an entry under another name.
- *The name in the metadata.* Rejected: the database cannot use an index for it, and each kind of entry would do it in its own way.
- *A keyed digest in the field.* Rejected: a filter would need the key, and the key would have to be kept for as long as the journal.

## Risks

- **Two versions of the hash.** An older verifier calls a new journal broken. The host updates its verifier together with ExOS. A shared fixture shows a mismatch in CI.
- **A closed namespace keeps its entries.** They leave the journal only by age, as all others. A host should not give the name to something else.
- **A host that still writes `projects`** gets its document refused, and the last accepted one counts. ExOS and its hosts change together.
- **`project_required` is a word of Incus.** Another provider needs a general answer for a missing namespace. That can be added with the first one that needs it.
