# Design

**Status: proposed.** Merging this plan accepts the two recommendations below.

## What the owner chooses

| # | Question | Recommendation | What it costs |
| --- | --- | --- | --- |
| 1 | May the project's name stand in the journal in plain text? | **Yes.** Without it nobody can filter, and the name is no secret from the owner | The name often is that of a repository. Whoever gets a copy of ExOS's database can read which ones there are. Until now a waiting request hid it |
| 2 | An agent asks for a project that is not open. What does the refusal say? | **The refusal belongs to no project** and is marked. The name that the agent sent is only in the sealed request | The owner has to open the entry to see the name. Otherwise an agent could write any text into the journal, or make entries for a project that does not exist |

## Decisions

### 1. The field

`journal_entries` gets the column `project`, with an index on `project` and `sequence`. The hash covers it like the other fields.

| Value | Meaning |
| --- | --- |
| A name | The entry belongs to this project |
| `null` | It belongs to no project |

**The field is always in the document,** also as `null`. The other optional fields are left out when they are empty. Here the difference matters: an entry has to say that it belongs to no project, and a reader has to see that nobody forgot it. An entry with the metadata `project_unknown: true` has a project that ExOS does not know, or did not write down for a reason of the table below.

The format stays `exos-journal/1`. Nothing outside the tests has written it yet. The page of `GET /journal` serves the same document, so a verifier needs nothing else.

### 2. Which entry gets which project

| Entries | Project |
| --- | --- |
| A governed write: request, record, intent, approval request, decision, expiry, admission, acceptance, result, correction and every transition | The project of its input. ExOS stores it with the execution, and every later entry takes it from there, also after a restart |
| A read through a provider, with its request | The same |
| A refusal | The project of the input, **if the active policy opens it to anybody.** Otherwise `null` with `project_unknown` |
| `project_opened`, `project_closed`, `project_access` | [That project](../deliver-deployment-policy/design.md#3-what-happens-with-a-file) |
| An approved normal and its end | [Its project](../add-approved-normals/design.md) |
| A change in Incus that ExOS did not make | The project that Incus names |
| A request through the router | `null` with `project_unknown` |
| Everything else: the policy as a whole, searches, operations of ExOS core, reader keys, checkpoints, removal of old entries | `null` |

**A refusal tells the agent nothing new.** Whether its field has a name shows that the project is open to somebody. Only an operator reader can read a refusal, as today, because it belongs to no execution.

One function gives an entry its project. An entry that needs one and has none is refused, and the write fails, so that a new kind cannot be forgotten.

### 3. The filter

`GET /journal`, `GET /activity` and its topic, and `GET /executions` take `project=NAME`. `project=-` asks for the entries of no project. A name never begins with a hyphen.

- **It only takes away.** The rules about who may read what come first and do not change. An unknown project gives an empty page and not an error, so nobody learns which projects exist.
- **A cursor stays a sequence of the whole journal.** A page can be empty and still have `more`, as today with entries that the reader may not see.
- **It is no proof.** Between two entries of one project there are others. So a filtered page has `"filtered": true`, and a verifier refuses it. To verify, a reader takes every entry and checks the chain, and can filter afterwards by itself. The project in the entry is then proven too, because the hash covers it.

### 4. Approvers of a waiting request

Today the entry of a request holds a keyed digest of its project. ExOS computes the digest for each project of an approver and compares. The key is only in memory, so after a restart nobody can be matched.

Now ExOS compares the project of the entry. `resources_sha256` goes away for governed writes and stays for operations of ExOS core. After a restart a waiting write still ends, because its input is gone. But a late decision of its approver now gets `409 approval_closed`, which is true, and not `403 approval_refused`.

## Alternatives considered

- *A journal for each project.* Rejected: each needs its own chain, checkpoints and limits, and nothing shows the order between them.
- *The project in the metadata.* Rejected: the database cannot use an index for it, and each kind of entry would do it in its own way.
- *A keyed digest in the field.* Rejected: a filter would need the key, and the key would have to be kept for as long as the journal.

## Risks

- **Two versions of the hash.** An older verifier calls a new journal broken. The host updates its verifier together with ExOS. A shared fixture shows a mismatch in CI.
- **A closed project keeps its entries.** They leave the journal only by age, as all others. A host should not give the name to another repository.
