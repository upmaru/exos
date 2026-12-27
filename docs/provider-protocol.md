# Provider protocol

ExOS core talks to a provider, such as the planned `exos-incus`, with HTTP/1.1 and JSON over the provider's private Unix socket. The Mix project in [`providers/sdk`](../providers/sdk) (`exos_provider`) implements the provider's side. Each provider will be a Mix project of its own that uses it.

Core does not call a provider yet, and there is no provider yet except the one for tests. The requirements are in the [provider protocol spec](../openspec/changes/add-routed-workload-providers/specs/provider-protocol/spec.md).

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
| `POST /provider/submissions` | Submit an admitted plan, at most once |
| `GET /provider/receipts/{id}` | What is known about a submitted step |
| `/provider/observe` | WebSocket with receipt changes and routed outcomes |

An error is `{"error": {"kind", "message", ...}}`. **An error means that this request submitted nothing, except `outcome_unknown`.** Work that may have reached the backend is answered with a receipt. An answer that is not from the protocol, such as a closed connection, says nothing about the step. Core must then read the receipt.

## Plans and submissions

A plan request names `provider`, `target`, `generation`, `operation_id`, `contract_version` and `input`. The answer has the `plan`, its `digest`, its `effects` for the policy decision, and the `guard`.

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

A provider implements the `read/3` callback of `ExOS.Provider.Handler`. One without read-only operations does not need it.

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
- **A passed deadline** ends the call and leaves `indeterminate`. A caller that disconnects ends nothing.
- **After a restart** a `claimed` receipt is `indeterminate`. Reading a receipt that has a native reference asks the backend about it and can still resolve it. Nothing is submitted again.
- **A new target, generation or contract version** does not resolve older receipts. They can still be read, and stay as they were. Resolve open ones before changing the binding.
- **The guard is new at every start.** A step can be submitted only under the guard its plan was made with. If the state directory is lost, restored or replaced, an old step is refused as `guard_mismatch` instead of running a second time. A restart also refuses steps that were admitted but not yet submitted. They need a new plan.

Receipts hold the step, the target and generation, the digest, the result and the native reference. They do not hold the plan or the policy. They are never removed yet.

## Outcomes of routed requests

A provider that serves a native protocol reports each outcome with `ExOS.Provider.Outcomes.report/4`: the admission's journal sequence, the HTTP status and the created resource. They stay on disk until core sends `{"type": "acknowledge", "id": ...}` on `/provider/observe`. At most 10,000 are kept. Later ones are counted in a `gap` record with the range of sequences and the count.

An outcome can arrive twice after a reconnect. Core must ignore an `id` that it has journalled.

## Who can connect

The socket's directory and its mode, `0660`, decide which users can connect. The provider also asks the kernel for the peer's user ID and refuses one that is not listed, before it reads a byte. It logs the user ID and nothing else. A connection that the kernel refused never reaches the provider, so only the system's own audit can record it.

A provider's list can name both core and the router. The SDK does not yet stop the router's user from calling `/provider/...`. The router must refuse those paths, as the [router spec](../openspec/changes/add-routed-workload-providers/specs/workload-router/spec.md) requires, and core refuses to admit them.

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
| User, group and unit | `exos-example` | The group's members are the `clients`. This module adds only `exos`. The planned router module will add its own user to providers with a `label`. |
| Socket | `/run/exos-providers/exos-example/http.sock` | The provider and its clients. The directory is `0750`, the socket `0660`. |
| State | `/var/lib/exos-example` | The provider only |
| Credentials | `/run/credentials/exos-example.service/` | The provider only. systemd reads the source, which stays outside the Nix store. |
| Enabled set | `/etc/exos/providers.d/exos-example.json` | Readable by everyone, written only by a new NixOS generation |

Each provider has a group of its own, so it cannot reach the socket of another one. The build fails if something else on the host defines that user or group. The unit does not start if a client is not a user of the host. ExOS restarts when the enabled set changes, because it joins the groups at its start. It does not read the set yet.

The unit runs `<package>/bin/exos_example start` with this environment:

| Variable | Value |
| --- | --- |
| `EXOS_PROVIDER_ID` | The provider's ID |
| `EXOS_PROVIDER_SOCKET` | The path to listen on |
| `EXOS_PROVIDER_PEERS` | The user IDs of the clients, separated by commas |
| `EXOS_PROVIDER_TARGET`, `EXOS_PROVIDER_GENERATION` | The binding |
| `EXOS_PROVIDER_BUNDLE` | The directory of the manifest and the cassette. Not set for a provider without operations. |
| `STATE_DIRECTORY`, `CREDENTIALS_DIRECTORY` | Set by systemd |

The [test provider](../nix/tests/provider/lib/test_provider.ex) shows how to pass these to the SDK.

## Manifest and cassette

A provider keeps its operation contracts in code as one Tama operations profile document, with `x-exos-contract-version` on each operation. `ExOS.Provider.Bundle.build/3` writes the cassette and `manifest.json` when the provider is packaged. At start, `load!/3` stops the provider if the packaged files do not match the contracts in the code.

## Checks

`mise run check` covers the SDK too. `mise run check:sdk` runs only its part. The tests use temporary sockets and scripted backends.

The [VM test](../nix/tests/providers.nix) starts two providers on NixOS and checks from other users that they cannot connect. It needs Linux with KVM: `nix build .#checks.x86_64-linux.providers`.
