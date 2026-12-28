# Proposal

## Why

ExOS is the operating system that governs what agents do, so it needs one record of every action taken on its host and every response it gave. [`add-governed-incus-providers`](../add-governed-incus-providers/proposal.md) makes the ExOS database authoritative for governed executions. The gateway API already journals admissions and receipts. It still needs complete execution history and visibility into changes made outside governed dispatch, such as an operator running the `incus` CLI through the gateway or using a Docker client. [`add-governed-instance-access`](../add-governed-instance-access/proposal.md) keeps command output and file contents out of every record. The owner wants to look back at exactly what an agent ran, what it read and what came back, and to see actions that bypassed governance alongside the rest.

## What Changes

- Extend the append-only execution journal in a SQLite database in ExOS's protected state directory, accessed through Ecto on `ecto_sqlite3` as in the Phoenix default stack. Every governed request, plan, policy decision, approval, admission, provider submission, stage change and result becomes an ordered journal entry. The governed execution records and the target activity feed are views over the journal, and the feed sequence is the journal sequence.
- Record complete content: operation inputs, including environment values and stdin, and complete responses, including command output, file contents and error bodies, up to each operation's existing bounds.
- Seal content to a key ExOS does not hold. ExOS encrypts each entry's content to the reader key its gateway provisions, such as a key that Macus keeps on the owner's Mac, so a copy of the appliance disk or a compromised ExOS cannot read past output. Metadata stays readable to ExOS for policy, recovery and the feed.
- Observe Incus changes outside governed execution. Link events from a governed submission to its step. Record other lifecycle events with the requester Incus reports. A routed native call also has its own request and outcome under `add-routed-workload-providers`.
- Journal policy changes, mode changes, provider activation and withdrawal, egress grants and refusals, and the journal's own retention and gaps.
- Make the journal tamper-evident with a hash chain and checkpoints that ExOS signs and the gateway keeps, so gateways can detect changes to previously witnessed history. An unseen suffix can disappear without evidence.
- Add private routes to read journal entries, fetch sealed content and fetch the latest checkpoint, under the existing visibility rules plus a content-read grant. Content never appears in feed events, logs or telemetry.
- Reserve durable sealed output storage before admission and reconcile pending results across a journal outage or restart without repeating provider work.
- Bound the journal with owner-configurable retention that prunes content before metadata and records each pruning in the chain.

## Capabilities

### New Capabilities

- `execution-journal` covers the SQLite journal, entry kinds, complete sealed content, ungoverned Incus changes, the hash chain and checkpoints, read routes and grants, retention and failure behaviour.

### Modified Capabilities

None. This change depends on the `deployment-policy` and `governed-provider-execution` capabilities that `add-governed-incus-providers` introduces and adds its requirements in a separate capability so that change can be archived first. `add-governed-instance-access` and `add-governed-instance-egress` record their operations and refusals through it.

## Impact

- Requires `add-governed-incus-providers`: the private API, gateway assertions, execution records and the target activity feed.
- ExOS extends the existing Ecto journal and execution receipts with sealed content, checkpoints, recovery, the Incus event follower and private read routes. The follower needs a read-only Incus credential for events across the governed projects, separate from the provider's write credential.
- Macus provisions the reader key, keeps the private key in an owner-only file on the Mac, stores checkpoints and shows journal entries to the owner. It opens only the preview of a request that waits for the owner's decision, on its server and never in the app ([decision 6](design.md#6-read-through-the-existing-visibility-rules)). Opsmaru provisions its own reader key for enrolled hosts.
- The appliance needs storage for content. Defaults are sized for a Raspberry Pi SD card and the Macus appliance disk.
