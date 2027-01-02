# Provider protocol

ExOS core talks to a provider, such as [`exos-incus`](incus-provider.md), with HTTP/1.1 and JSON over the provider's private Unix socket. The provider kit, the Mix project in [`providers/kit`](../providers/kit) (`exos_kit`), implements the provider's side. Each provider is a Mix project of its own that uses it.

Core checks which providers are there and [activates their operations](#activation-in-core). It runs their [reads](execution-intake.md#reads-of-a-provider), and has their [governed writes](execution-intake.md#what-the-provider-gets) planned, approved and submitted once. The requirements are in the [provider protocol spec](../openspec/changes/add-routed-workload-providers/specs/provider-protocol/spec.md).

## Requests

Every request carries these headers. They are checked first, on every route.

| Header | Value |
| --- | --- |
| `exos-protocol` | `exos-provider/1` |
| `exos-request-id` | 1 to 128 characters from `A-Z a-z 0-9 . _ : -`. The answer repeats it. |
| `exos-deadline` | Unix time in milliseconds, at most 5 minutes ahead |
| `exos-plan-digest` | The admitted plan's digest, on a submission |

| Route | Purpose |
| --- | --- |
| `GET /provider/health` | The provider answers. It does not contact the backend. |
| `GET /provider/manifest` | Versions, operations, cassette digests, the binding and the current guard |
| `POST /provider/plans` | Resolve an input to an exact plan. Changes nothing. |
| `POST /provider/reads` | Run a read-only operation and return its result |
| `POST /provider/usage` | What the namespaces of the target use, and what is free there. Changes nothing. Optional |
| `POST /provider/submissions` | Submit an admitted plan, at most once |
| `GET /provider/receipts/{id}` | What is known about a submitted step |
| `/provider/observe` | WebSocket with receipt changes, routed outcomes and upgraded connections |

An error is `{"error": {"kind", "message", ...}}`. **An error means that this request submitted nothing, except `outcome_unknown`.** Work that may have reached the backend is answered with a receipt. An answer that is not from the protocol, such as a closed connection, says nothing about the step. Core must then read the receipt.

## Plans and submissions

A plan request names `provider`, `target`, `generation`, `operation_id`, `contract_version` and `input`. The answer has the `plan`, its `digest`, its `effects` for the policy decision, the `guard`, and the `preview` for the person who approves.

The `preview` is a JSON object that the provider makes, because only the provider knows which values may be passwords. It must name such a value instead of showing it. A provider that has no preview leaves the field out. ExOS asks nobody to approve such a plan. Core seals the preview for the [approver of a governed write](execution-intake.md#decide-a-governed-write). For a create on Incus, see [what the approver sees](incus-provider.md#what-the-approver-sees).

A submission names the same binding and operation, and `execution_id`, `step_id`, `guard`, `plan`, `policy` and `restricted`, the restricted settings that ExOS admitted. The provider refuses it unless:

- the binding is the one the provider was started with;
- the plan has exactly the digest in `exos-plan-digest`, computed again by the provider;
- the guard is the current one.

The provider trusts that core admitted the digest that it names. It checks that the plan is that plan, not the policy.

## Reads

A read has the same body as a plan request and is answered with `{"result": ...}`. It has no plan, guard, receipt or approval, and the provider keeps neither its input nor its result. It must change nothing on the backend, so core may send it again until its deadline.

The contract marks the operation as read-only and declares its largest result:

```json
"x-exos-effects": "read_only",
"x-tama-bounds": {"max_output_bytes": 262144}
```

- **The mark decides the route.** An operation without it is refused here with `plan_required`. One with it is refused as `read_only_operation` on the routes for plans and submissions.
- **The bound is required**, from 1 byte to 256 KiB (262,144 bytes). It counts the bytes of the result's JSON. A provider with a missing or larger bound, or with another value in `x-exos-effects`, cannot be packaged.
- **A read cannot be destructive.** An operation with both this mark and `x-tama-destructive: true` cannot be packaged either.
- **A larger result is refused** with `result_too_large`, without any of it. A provider that can shorten a result does so itself and says so in the result.
- **The provider's own refusal** is `read_refused` with a `refusal`, like `plan_refused`.
- **Reads have a limit of their own**, 32 at once by default (`:read_concurrency`). More are refused as `busy`. Plans, submissions and receipt lookups share the other limit, so neither kind can keep out the other.
- **A caller that disconnects does not end a read.** It keeps its place until it finishes or its deadline passes.

A provider implements the `read/3` callback of `ExOS.Kit.Handler`. One without read-only operations does not need it.

## Usage

ExOS can keep creates below [what the host can safely give](deployment-policy.md#what-the-host-can-safely-give). For that it asks the provider what is there, with the plan and once more before it admits the create. The question is for core alone. It is no operation, so the manifest does not have it and an agent cannot call it.

The body names `provider`, `target`, `generation`, `operation_id` and `contract_version`, as for a plan, and nothing else. The operation has to be one that needs a plan. The answer is this object, with nothing around it:

```json
{
  "namespaces": {"web": {"instances": 4, "running": 3, "cpu": 8, "memory_bytes": 4294967296,
    "memory_running_bytes": 3221225472, "disk_bytes": 8589934592, "unlimited": 1}},
  "free": {"memory_bytes": 1932735283, "disk_bytes": 21474836480}
}
```

| Field | Meaning |
| --- | --- |
| `namespaces` | Every [namespace](#the-namespace) that the provider can reach on the target. One without instances is there too, with zeros |
| `instances`, `running` | All instances, whoever made them, and how many of them run |
| `unlimited` | How many of the instances have no fixed limit for their CPUs, memory or disk. **They are in `instances` and `running`, and in none of the amounts** |
| `cpu`, `memory_bytes`, `disk_bytes` | The sums of the limits of the others, also of stopped ones |
| `memory_running_bytes` | The part of `memory_bytes` that belongs to running instances |
| `free` | The memory and disk that the machine has left now, or `null` if the provider cannot say it. ExOS then asks a person |

- **All fields are required and no others are allowed.** Each amount is a whole number from 0 to 2^53 - 1. Core uses nothing of an answer with a missing, repeated or unknown field, or with sums that no instances can have.
- **Less than there is must never look like all of it.** A namespace that the provider lost while it counted is left out. If anything else cannot be counted, the provider refuses with `usage_refused` and a `refusal`, like `plan_refused`. ExOS admits no create then.
- **The answer has at most 256 KiB.** The kit refuses a larger one with `result_too_large`.
- **It is old after ten seconds**, counted from the moment at which core began to ask. Core asks once and does not repeat the question.
- **A question counts as a [read](#reads)** for the limit on how much runs at once.

A provider implements the `usage/2` callback of `ExOS.Kit.Handler`. One without it answers `404 not_found`, as one from before this route does, and everything else works as before. Only on a target with a `capacity` in the baseline does ExOS admit no create of such a provider.

## Receipts

The provider writes a receipt to disk before it calls the backend. The receipt ID is `sha256:` and the SHA-256 of the JSON array `["<execution_id>","<step_id>"]`, so core can look it up after losing an answer.

| Stage | Meaning |
| --- | --- |
| `claimed` | The submission is running. It may have reached the backend. |
| `accepted` | The backend gave a native reference. The end is not observed yet. |
| `completed` | The outcome was observed. `result` says whether it succeeded. |
| `not_submitted` | The backend took no effect. The receipt is spent all the same. |
| `indeterminate` | The backend may have taken effect. |

- **A repeat gets the receipt.** The same step with other content is a conflict.
- **A passed deadline** ends the call and leaves `indeterminate`. If it passes while the request is still being checked, the answer is `504 deadline_exceeded` and nothing is claimed. A caller that disconnects ends nothing.
- **The provider follows an `accepted` receipt itself** and stores the end, also if nobody reads the receipt. It asks the backend again until the end is known, and it goes on after its own restart. This only reads from the backend, and does not count against the limit on work.
- **After a restart** a `claimed` receipt is `indeterminate`. Reading a receipt that has a native reference asks the backend about it and can still resolve it. Nothing is submitted again.
- **A new target, generation or contract version** does not resolve older receipts, and the provider does not follow them. They can still be read, and stay as they were. Resolve open ones before changing the binding.
- **The guard is new at every start.** A step can be submitted only under the guard its plan was made with. If the state directory is lost, restored or replaced, an old step is refused as `guard_mismatch` instead of running a second time. A restart also refuses steps that were admitted but not yet submitted. They need a new plan.

Receipts hold the step, the target and generation, the digest, the result and the native reference. They do not hold the plan or the policy. They are never removed yet.

Each change of a receipt is also sent on `/provider/observe`, to whoever is connected then. It is only a hint. A message there has at most 256 KiB, so of a larger receipt only `id` and `stage` are sent. `GET /provider/receipts/{id}` has the whole receipt.

## Outcomes of routed requests

**The kit reports one outcome for every routed request**, so the handler of a native protocol reports nothing. The exception is a [connection that is upgraded](#upgraded-connections), which has an opening and a closing instead.

| How the request ended | Outcome |
| --- | --- |
| The kit refused it | The status that was sent |
| Its body never ended | The status `null` |
| The handler ran | The status, the `response`, the `request` if it had a body, and the resource that it made |
| The handler crashed | The same, with the 500 that was sent. If its answer had begun, the status and the part of the body that were sent |
| The handler cut its answer off, for example because the host cancelled the request | The status and the part of the body that were sent |
| The provider was stopped meanwhile | The same, with the status `null` and no `response` if no answer had begun |
| The handler upgraded a connection whose request had no `connection: upgrade` | The status `null` and no `response`. The connection closes without a `101` |
| The provider was killed | None. A later `routed_start` shows that its end is unknown |

An outcome of a handler that answered always has a `response`, if only `{"length": 0}`. So a 403 from the backend differs from one of the kit.

**Only the handler knows what a request made.** It says so before it answers, with the `:cowboy_req` or the `Plug.Conn` of the request:

```elixir
:ok = ExOS.Kit.Routed.created(conn, container_id)
```

An ID has 1 to 256 letters, digits and `. _ : -`. Another one is logged and left out, and the outcome stays. It does not raise, because the backend may already have accepted the request.

**Outcomes wait on the disk** until core sends `{"type": "acknowledge", "id": ...}` on `/provider/observe`. At most 10,000 records are kept, also counting those of upgraded connections. Later ones are counted in a `gap` record with the range of sequences and the count. One batch has at most 1 MiB, and the next one follows after the acknowledgement.

If an outcome cannot be written, for example because the disk is full, it is counted in memory. Its gap is written before the next record, or within seconds once writing works again. If the provider stops before that, the count is lost. Meanwhile the provider [refuses changes](#requests-that-the-kit-refuses).

**An ordinary stop** ends the requests and upgraded connections that are open and stores their outcomes and closings, which takes less than 5 seconds. What is not stored by then is missing, as after a kill. The connections close without an answer.

### Upgraded connections

The kit stands between the client and the workload library on every upgraded connection, such as a WebSocket, a Docker attach or an Incus SFTP session. It gives the library one end of a local socket pair and copies the bytes, so the library needs no change.

| Record | What it has |
| --- | --- |
| The opening | The `kind`, and the body of the request as an outcome has it |
| A part, only of a terminal | Its number, and what passed, sealed |
| The closing | The `reason`, and for each direction the size. `received` is what came from the client, `sent` what the provider had for it |

None of them names a resource, so `Routed.created/2` has no effect on a request that is upgraded.

**The provider names the kind.** Without a word from it, the connection is a `transfer`.

| Kind | Which connections | How the provider names it | What is recorded |
| --- | --- | --- | --- |
| `reports` | The client can only listen, as on `GET /1.0/events` of Incus | The option `:reports_only`, a function of the request. The kit asks it before the handler runs | The size of each direction, with a SHA-256 above 64 KiB |
| `terminal` | It has a TTY, or belongs to one, such as the second connection of an interactive `incus exec` | `ExOS.Kit.Routed.terminal(conn)`, before the handler upgrades the connection | The size, and the parts |
| `transfer` | Everything else, such as SFTP, a block device or an exec without a TTY | Nothing | As for `reports` |

What someone types at a password prompt is part of a terminal, and therefore in its parts.

**The size of a WebSocket** is the payload of all its data frames. Text messages count too, because Incus sends the size of the window and signals as text. Only pings, pongs, close frames and the headers of the frames are left out. The parts and digests are of the same bytes. The kit removes the client's offer to compress messages.

**The reason** of a closing is one of these:

| Reason | When |
| --- | --- |
| `client_closed` | The client ended first, and there was nothing more for it after that |
| `output_lost` | The client did not take all that the provider had for it. It was gone, or it did not read the last bytes in time |
| `backend_closed` | Any other connection that ended by itself |
| `reader_key_withdrawn` | The reader key was withdrawn. A connection that only reports stays open |
| `provider_stopped` | The provider was stopped |
| `failed` | The library's process crashed |
| Another one | The provider closed it with `ExOS.Kit.Server.close(name, sequence, "certificate_revoked")` |

**`client_closed` and `backend_closed` are a best guess.** A client can end its input and still wait for output. With `echo x | docker run -i`, the client ends its input first, and the container answers and ends later, so the reason is `backend_closed`. If the command prints nothing after its input ended, the reason is `client_closed`, although nobody left. On a WebSocket a close frame counts as the end.

**What a side wrote before it closed still reaches the other side**, also if the other side sends something meanwhile. For this the connection stays open for up to 30 seconds (`:flush_ms`) after one side is gone. If the client has not taken everything by then, or is gone itself, the reason is `output_lost`. `sent` then counts the last bytes that could not be delivered, but not what the kit had not read yet. Nobody can see whether a client that took the bytes also used them.

**A part ends** at 64 KiB, one minute after its first byte (`:part_ms`), or with the connection. Until then its bytes are only in the provider's memory, so a kill loses up to a minute. Opened, it is a list of pieces, each with 1 byte for the direction (0 from the client, 1 to the client), the Unix time in milliseconds as 8 bytes, the length as 4 bytes, both big-endian, and the bytes. Bytes of one direction within a second are one piece.

**At most 1 MiB of each direction** is in parts. The 13 bytes in front of a piece count too, and each part counts 2 KiB for every direction in it. After that the terminal stays open, and the direction is only counted. So a flood of output does not hide what is typed later, but a paste of 1 MiB does.

The closing of a terminal says in `left_out` how many bytes of a direction are in no part:

| Reason | Why |
| --- | --- |
| `over_limit` | The direction had reached its 1 MiB |
| `reader_key_unavailable` | There was no key to seal the part to |
| `not_stored` | The part could not be written, or 10,000 records were waiting |

A part that was stored but has no content says why itself, in `omitted`, as a body does. The closing does not count it. The number of a part that was not stored is missing.

### Sealed bodies

| Body | What the outcome has |
| --- | --- |
| Empty | Only `{"length": 0}`, or no `request` |
| Up to 64 KiB | `content`, sealed to the reader key in the form of [`exos-seal/1`](execution-intake.md) |
| Larger | Its length and SHA-256 |
| The answer to a `GET`, `HEAD` or `OPTIONS` | Only its length |

A body is sealed when the request ends, to the key of that moment. The seal's context is `journal/<host_id>/<content id>`. Before that a plain body of up to 64 KiB is only in the provider's memory, and never in a log.

`omitted` stands in for a body that could not be kept: `reader_key_unavailable` if there was no key when the request ended, and `over_limit` once the sealed content that waits for core would have more than 64 MiB. An acknowledged outcome gives its room back.

**Core sends the reader key** as the first message on `/provider/observe`, and again after each change of the seed:

```json
{"type": "reader_key", "reader": {"host_id": "...", "key_id": "...", "public_key": "<base64url>"}}
```

`"reader": null` says that there is none, and the provider forgets the one it had. The key is only in its memory, so after a start it has none until core connects. A message that has no valid key ends the connection with the status 1008 and changes nothing.

### Requests that the kit refuses

These come before the body is read, and again before the handler starts. The handler does not run. All have the form of core's own errors.

| Refusal | When | Applies to |
| --- | --- | --- |
| `403 admission_required` | The request has no valid `exos-journal-sequence`, so it did not come through the router. It leaves no outcome | Every method |
| `503 reader_key_unavailable`, retryable | The provider has no reader key | Every method but `GET`, `HEAD` and `OPTIONS`, and every upgrade that does not [only report](#upgraded-connections) |
| `503 storage_low`, retryable | The last outcome, or opening, closing or part of an upgraded connection, could not be written, and writing still fails | The same |

A [body](#bodies-of-routed-requests) has refusals of its own.

### Records and starts

Each start of the provider is a `start` record with a random ID and the time, behind everything that is left from before the start. Only the newest one is kept.

An outcome can arrive twice after a reconnect. Core matches it by the sequence of its admission, not by its `id`, because a provider that lost its state directory numbers its records from 1 again. It accepts one outcome for each admission, or one opening, one closing and one part with each number, and only from the provider that serves its host. It acknowledges a repeated one and stores nothing. An outcome that matches no admission is journalled as a gap.

Core connects to `/provider/observe` of every enabled provider that has a `label`, also without operations or while its check fails. After a connection ends it opens the next one a second later. It gives up a connection on which nothing arrives for 60 seconds.

Core journals one record at a time and acknowledges it after the commit. While the journal cannot append, core closes the connection without an acknowledgement, and the provider sends the record again on the next one.

A record that breaks the protocol is acknowledged too, because it would otherwise hold back all later ones. The journal gets a gap with the reason `invalid_record` and the record's `sequence`, if it has one, and nothing else of it. The same gap is stored once, so a second broken record without a `sequence`, or with the same one, leaves no entry of its own. Core can do this only for a message of at most 256 KiB that is a JSON object with a `type` and a whole number from 0 to 2^53 - 1 as `id`. Any other message ends the connection, so a provider must not store such a record.

These are the records and fields that core accepts besides those above.

| Record | Fields |
| --- | --- |
| `outcome` | `request` and `response`: `{"length"}` with one of `content` (1 byte to 64 KiB, `{"id", "key_id", "sealed"}`), `sha256` (above 64 KiB) or `omitted` (`over_limit` or `reader_key_unavailable`). An empty body has only its length |
| `start` | `start`, a random ID of 16 to 64 letters, digits, `_` and `-` for this start of the provider, and `started_at`. It comes after every record from before the start |
| `stream`, `event: "opened"` | `sequence`, `at`, `kind` (`reports`, `terminal` or `transfer`), and `request` as in an outcome |
| `stream`, `event: "content"` | `sequence`, `at`, `number` (1 to 1,024), and `part`: `{"length"}` with `content` or `omitted`, as a body |
| `stream`, `event: "closed"` | `sequence`, `at`, `reason` (lowercase letters and `_`), `received` and `sent`: `{"length"}`, with `sha256` only above 64 KiB, or for a terminal with `left_out`, a number of bytes for each reason |

A record with any other field or value is refused as a whole. For the answer to a `GET`, `HEAD` or `OPTIONS`, core keeps only the length, and the provider needs to send no more than that.

Each start is journalled once as `routed_start`. A request or connection whose admission or opening comes before it and that has no outcome or closing ended in an unknown way, unless its record still arrives. Without a later `routed_start`, its end is only not reported yet. Nothing in the journal says that it is still running.

Core can match a record only while its journal has the admission. [Entries leave](linux-bootstrap.md#journal-storage) past their age limit, a year by default. Core does not keep them for a connection that is still open, because a provider that lost the closing would then stop all removal. A closing that arrives later is journalled as a gap.

## Bodies of routed requests

The assertion of a routed request [binds its body](../openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). `ExOS.Kit.Upload` in the kit checks the body before the routed handler starts, so a handler has nothing to verify.

**A body of at most 4 MiB** must have the length and the SHA-256 in the assertion. It waits in memory and is never written to disk in plain form.

**A larger body, or one of unknown length**, is streamed and ends with a signed record:

- The kit writes the body to the provider's state directory, once it is larger than 64 KiB, and compares its length and SHA-256 with the record. It verifies the record and the assertion with the gateway's public key, which core sends with each such request in `exos-gateway-key`.
- The handler then gets a request with a `content-length` and without the record, and reads it with `:cowboy_req.read_body` or `Plug.Conn.read_body`.

Anything else is refused with `403 body_integrity`, also a body without an assertion. An upload that cannot be stored is refused with `503 storage_low`. Both have the form of core's own errors. The handler does not run.

**Streamed bodies are refused by default**, by core and by the kit. The operator turns them on for one provider:

```nix
services.exos.providers.exos-example.uploadMiB = 20480;
```

This is the most that all uploads together may have in the state directory, so it is also the largest upload. The receipts and outcomes are in the same directory, and the outcomes can have [64 MiB of sealed bodies](#sealed-bodies) and parts of terminals. Choose a value that leaves the disk room for them, because nothing reserves it. A body of at most 64 KiB waits in memory and does not count. An upload counts until its handler has read it to the end, or until its request ends.

The provider reads the limit from `EXOS_PROVIDER_UPLOAD_MIB` and passes it to the kit in bytes, with the option `:streamed_bodies`. Its package says so with `passthru.exosUploads = true`. NixOS refuses `uploadMiB` for an enabled provider with any other package, because core would then admit uploads that the provider refuses. The Incus provider does not take uploads yet.

Core admits streamed bodies as soon as one enabled provider has a limit, and a provider without one refuses them itself. Turn them on only for a provider that has passed a check like [the one for the kit](#checks), with uploads that the gateway wrote.

Core's own requests under `/provider/` have no assertion. Their body needs a `content-length` and is not checked.

## Who can connect

The socket's directory and its mode, `0660`, decide which users can connect. The provider also asks the kernel for the peer's user ID and refuses one that is not listed, before it reads a byte. It logs the user ID and nothing else. A connection that the kernel refused never reaches the provider, so only the system's own audit can record it.

A provider's list can name both core and the router. The kit does not yet stop the router's user from calling `/provider/...`. The [router](router.md) refuses those paths, and core refuses to admit them.

## Install a provider on NixOS

`nixosModules.providers` defines `services.exos.providers.<id>`, which holds what all providers have in common. The module of a real provider sets its package, bundle and label, and the operator enables it:

```nix
services.exos.providers.exos-example = {
  enable = true;
  package = examplePackage;
  bundle = "${examplePackage}/share/exos/providers/exos-example";
  target = "local";
  credentials."backend.key" = "/var/lib/exos-seed/backend.key";
};
```

An ID starts with `exos-`. For the ID `exos-example` the host gets:

| What | Where | Access |
| --- | --- | --- |
| User, group and unit | `exos-example` | The group's members are the `clients`. This module adds `exos`, and the [router's](router.md) adds its own user to providers with a `label`. |
| Socket | `/run/exos-providers/exos-example/http.sock` | The provider and its clients. The directory is `0750`, the socket `0660`. |
| State | `/var/lib/exos-example` | The provider only |
| Credentials | `/run/credentials/exos-example.service/` | The provider only. systemd reads the source, which stays outside the Nix store. |
| Enabled set | `/etc/exos/providers.d/exos-example.json` | Readable by everyone, written only by a new NixOS generation |

Each provider has a group of its own, so it cannot reach the socket of another one. The build fails if something else on the host defines that user or group. The unit does not start if a client is not a user of the host. Core does not check which user listens on a socket. It relies on the owner and mode of the directory, which only a NixOS generation sets. ExOS restarts when the enabled set changes, because it joins the groups at its start.

`uid` sets the number of the user and the group, for a host whose state outlives its root. `passthru.stateVersion` of the package says which format that state has. See [state versions](state-versions.md).

The unit repeats SIGTERM until the provider has ended, because Erlang drops a SIGTERM that arrives while the release still loads. A host that starts a provider without this module has to do the same.

The unit runs `<package>/bin/exos_example start` with this environment:

| Variable | Value |
| --- | --- |
| `EXOS_PROVIDER_ID` | The provider's ID |
| `EXOS_PROVIDER_SOCKET` | The path to listen on |
| `EXOS_PROVIDER_PEERS` | The user IDs of the clients, separated by commas |
| `EXOS_PROVIDER_TARGET`, `EXOS_PROVIDER_GENERATION` | The binding |
| `EXOS_PROVIDER_BUNDLE` | The directory of the manifest and the cassette. Not set for a provider without operations. |
| `EXOS_PROVIDER_UPLOAD_MIB` | [`uploadMiB`](#bodies-of-routed-requests). Not set without a limit. |
| `STATE_DIRECTORY`, `CREDENTIALS_DIRECTORY` | Set by systemd |

The [test provider](../nix/tests/provider/lib/test_provider.ex) shows how to pass these to the kit.

## Activation in core

Core reads the enabled set at its start and every 5 seconds. For each provider it checks that

- the entry has the expected form and is named after the provider;
- `manifest.json` names the same provider and version, and `exos-provider/1`;
- the cassette has the SHA-256, name and digest from the manifest, and exactly its operations and contract versions;
- every contract fits the rules below;
- the running provider answers `GET /provider/manifest` with the same manifest, and with the entry's target and generation.

Then all operations of the provider become active together, for that target only. A failed check withdraws all of them. Core asks again at each round, so a provider that starts late, or comes back, becomes active without a restart of core. A provider that stops is noticed after at most about 8 seconds: one round, and 3 seconds for the answer.

- **A late answer activates nothing.** Core reads the entry again before it activates a provider. An answer for an entry that is gone or changed is dropped.
- **Core does not choose between providers.** Two that offer the same operation for the same target are both unavailable, even if only one of them runs. So are two whose cassettes have the same name and other content.
- **All packages are read first.** Core knows a conflict only when it has read the files of both providers. So after a start no provider becomes active before the files of all enabled providers were read, for at most 30 seconds each. A provider that is enabled while core runs can be in conflict with an active one. That one stays active until the new files were read.
- **One bad provider does not affect the others**, or ExOS itself.
- **Nothing is stored.** After a restart of core no provider is active until it was checked again.

The service log says when a provider becomes active or unavailable, and why.

A contract must fit these rules:

| Part | Rule |
| --- | --- |
| Operation ID | No dot. Names with a dot belong to [ExOS's own capabilities](capability-dispatch.md), so a provider can never replace one. |
| Contract version | 1 to 128 characters from `A-Z a-z 0-9 . _ : -` |
| Scopes | 1 to 64, in lower case, such as `incus.read` |
| Schemas | JSON Schema 2020-12, with nested objects, `enum` and `pattern`. At most 64 KiB, 32 levels and 256 bytes for a pattern. A schema can refer only to itself, so core never loads one from elsewhere. |
| Input | At most 64 KiB |
| Namespace | [Declared](#the-namespace) by every operation, also if it has none |
| Reads | Marked and limited as described under [Reads](#reads) |

Core compiles the schemas once, when it checks the provider's files. A schema that does not compile makes the whole provider unavailable. Core checks the size of an input or a result first, and then whether it fits. A check has 1 second and 64 MiB, because references can form a loop and a pattern can be slow. One that needs more has failed. A failed check says only `invalid_input` or `failed`, not the value or the reason.

An active operation is not a permission. Reads are in the [catalog](catalog.md) and run through the [execution intake](execution-intake.md#reads-of-a-provider) for the callers who may run them. Writes are in neither yet.

[`ExOS.Providers.Reads`](../lib/exos/providers/reads.ex) decides who may run a read. The caller's signed scopes and the [deployment policy](deployment-policy.md) decide, without a host grant. If the input names no namespace, core fills in the only one that the policy allows, or refuses with `project_required` and names up to 32. A read that the policy allows only with an approval is refused and not listed.

### The namespace

A namespace is the part of the target that an operation acts in. For Incus it is a project. Every contract says which field of its input names it:

```json
"x-exos-namespace": "project"
```

- **Core compares that field with the `namespaces` of the [deployment policy](deployment-policy.md#grants)**, for reads and for writes. It takes the value from nowhere else. A name has 1 to 255 letters, digits and `. _ -`, and does not begin with `.` or `-`. Another one is refused as `invalid_input`.
- **The field is a string at the top level of the input**, with exactly `"type": "string"`.
- **`null` says that a read has none.** A grant then allows it whatever its `namespaces` say. Every other operation needs a namespace.
- **An input `project` has to be the declared field.** Core also refuses a call with an input `project` that the contract does not declare. It cannot see such a mistake for a field with another name, so whoever reviews a provider has to look at it.
- **The `effects` of a plan name the namespace under the same field.** A plan for another one than the input names is not used. So the field of a write cannot be called `image`, `instance_type`, `profiles`, `networks`, `config`, `devices` or `limits`, which the `effects` already use.

A contract that breaks a rule, or declares nothing, cannot be packaged, and core does not activate its provider.

Each request of core has a time limit, and its answer a size limit: 1 MiB for the manifest, the contract's own limit for a read, 256 KiB for the [usage](#usage), and 64 KiB for an error. Core never sends a request again by itself.

## Manifest and cassette

A provider keeps its operation contracts in code as one Tama operations profile document, with `x-exos-contract-version` and [`x-exos-namespace`](#the-namespace) on each operation. `ExOS.Kit.Bundle.build/3` writes the cassette and `manifest.json` when the provider is packaged. The cassette is named after the provider unless `:cassette` names it. At start, `load!/3` stops the provider if the packaged files do not match the contracts in the code.

## Checks

`mise run check` covers the kit too. `mise run check:kit` runs only its part. The tests use temporary sockets and scripted backends.

The [VM test](../nix/tests/providers.nix) starts two providers on NixOS and checks from other users that they cannot connect. It also runs [activation](#activation-in-core) with the real core and test provider: a provider that hangs, stops, starts late or runs with another binding, two providers in conflict, disable and upgrade. It needs Linux with KVM: `nix build .#checks.x86_64-linux.providers`.

[Another VM test](../nix/tests/upload-provider.nix) sends uploads that Macus wrote through the router and core to the test provider: `nix build .#checks.x86_64-linux.upload-provider`.
