# Provider protocol

ExOS core talks to a provider, such as [`exos-incus`](incus-provider.md), with HTTP/1.1 and JSON over the provider's private Unix socket. The Mix project in [`providers/sdk`](../providers/sdk) (`exos_provider`) implements the provider's side. Each provider is a Mix project of its own that uses it.

Core does not call a provider yet. The requirements are in the [provider protocol spec](../openspec/changes/add-routed-workload-providers/specs/provider-protocol/spec.md).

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

A provider's list can name both core and the router. The SDK does not yet stop the router's user from calling `/provider/...`. The router must refuse those paths, as the [router spec](../openspec/changes/add-routed-workload-providers/specs/workload-router/spec.md) requires.

## Manifest and cassette

A provider keeps its operation contracts in code as one Tama operations profile document, with `x-exos-contract-version` on each operation. `ExOS.Provider.Bundle.build/3` writes the cassette and `manifest.json` when the provider is packaged. The cassette is named after the provider unless `:cassette` names it. At start, `load!/3` stops the provider if the packaged files do not match the contracts in the code.

## Checks

`mise run check` covers the SDK too. `mise run check:sdk` runs only its part. The tests use temporary sockets and scripted backends.
