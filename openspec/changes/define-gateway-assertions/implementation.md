# Gateway assertion implementation plan

This review starts at [ExOS #12](https://github.com/upmaru/exos/pull/12), commit `9ba1ab8`. The first integration target is the Macus VZ appliance. The older Pi and direct MCP assumptions in the repository-wide configuration predate the gateway design.

## Review findings

1. **Replay protection needed a second clock margin.** An admission at the last fresh millisecond could lose its replay claim on a later request. A backward correction within the 30-second tolerance then made that assertion fresh again. The regression test failed on the PR head. The fix keeps a claim until its expiry is strictly earlier than the earliest time the clock check could accept. The writer checks the high-water mark again under the transaction lock. An index supports both clock queries.
2. **A signed upgrade and a signed join are separate operations.** The router has already admitted the upgrade. Read the original assertion and the router's journal sequence, match the exact admitted payload, and consume delivery once. Each join or renewal gets its own replay claim. A topic such as `activity:exos-vz-1` needs its own classifier because the HTTP classifier expects a slash after the context name.
3. **Body verification must precede JSON decoding.** The endpoint used to run the parser before a controller could inspect the signed bytes. The receiver now checks framing, byte count and digest first, then passes the same bytes to the parser. The [execution controller tests](../../../test/exos/web/execution_controller_test.exs) demonstrate both a successful submission and no execution record on failure.
4. **The caller could time out during SQLite commit.** A reader lock on a separate SQLite database reproduced a premature `journal_unavailable` after the insert succeeded. The writer and caller now arbitrate cancellation before commit. Once the writer wins, the caller waits for the outcome. The regression test holds the lock beyond the caller timeout and verifies both the successful reply and the committed row.
5. **Forwarded content negotiation blocked admission.** The upstream client's `Accept` header could trigger a 406 before authentication. Admission now returns an empty 204 or a typed JSON refusal regardless of that header.

## Cross-repository checks

The companion changes for task 1.2 reference the pinned [gateway-assertions contract](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md). Each checkout passed strict OpenSpec validation. The companion commits are published on their respective proposal branches.

| Proposal | Contract commit | Responsibility retained |
| --- | --- | --- |
| [ExOS #10](https://github.com/upmaru/exos/pull/10) | `8f30613` | Gateway-only access and per-event visibility |
| [ExOS #5](https://github.com/upmaru/exos/pull/5) | `73a77d5` | Operation, version and stable dispatch ID in the verified body |
| [ExOS #11](https://github.com/upmaru/exos/pull/11) | `bf1a89b` | Router and provider admission and staging |
| [Macus #86](https://github.com/upmaru/macus/pull/86) | `35ce75e` | Caller authentication, scope mapping, canonical hosts and caller budgets |

For task 1.3, Macus commit `ef8e7a5` implements the signer using Teals 0.3.0. Both suites use the same [synthetic OpenSSL vector](../../../test/fixtures/gateway-assertion-v1.json). They verify canonical bytes, the public key from the seed, covered headers, signatures and rejection of an altered assertion and a body signature bound to a different ID. Keep the public fixture key out of deployment seeds.

Task 1.4 replaces the trailers in that vector with four end records, again signed by OpenSSL: a valid one, one with a wrong length, one with a changed digest and one for another assertion. The records with a wrong value are validly signed, so a receiver that checks only the signature accepts them. [Core's test](../../../test/exos/gateway_vector_test.exs) runs them. Macus sends the record since commit `033b6fa`, whose signer tests pass the same vector. The [upload check](../add-routed-workload-providers/evidence/task-1.1-signed-uploads.md) replays a capture of that commit through the packaged router.

For task 4.4, the [Unix socket integration test](../../../integration/gateway_headers_test.exs) signs a request in Macus, authorizes it in Bandit through Caddy 2.7.5 and checks the forwarded bytes at a Cowboy 2.21.0 listener. Set `MACUS_SERVER` to the absolute path to the trusted companion checkout's `server` directory. The test loads its signer source and compiled Cowboy dependencies.

```sh
(cd "$MACUS_SERVER" && mise exec -- mix deps.get && mise exec -- mix test test/macus/exos/signer_test.exs)
mise exec caddy@2.7.5 -- mix test integration/gateway_headers_test.exs
```

The fixture admits a 20,480-byte assertion in two cases, a request with a query and one with an 8,192-byte path. A changed path, replay or extra byte fails before reaching Cowboy. On the Unix listener, admission returned `400 forwarded_request_invalid` without an explicit `header_up X-Forwarded-Host {http.request.hostport}`. Clear client-supplied forwarding headers and copy verified identity from admission. Configure Cowboy for 20,480-byte header values and enough request-line space for the maximum path.

The [router VM test](../../../nix/tests/router.nix) repeats this with the packaged router, core's release and a provider on the SDK. The largest assertion arrives unchanged, once with a short path and once with an 8,192-byte one. One extra byte is refused, and so is the next valid length: 20,482 bytes with a valid signature. Without core's limit that request would be admitted. The extra byte alone does not show this, because a value of 20,481 bytes is never valid base64url.

For task 5.4, a [VM test](../../../nix/tests/upload-provider.nix) sends the uploads in the [capture of Macus `033b6fa`](../../../nix/tests/uploads/macus-requests.json) through the packaged router and core's release to a provider on the SDK:

- **Valid.** An empty body, 4 MiB, 4 MiB + 1 byte and unknown lengths (300,000 bytes and empty). The handler must get each body once, with the right length and SHA-256.
- **Refused.** An upload with a changed byte by the SDK, and a repeated assertion by core. Neither may reach the handler.
- **Journal.** One outcome for each admitted upload, with its status. For a body over 64 KiB it also has the length and SHA-256, which must not cover the end record.

[CI ran it](https://github.com/upmaru/exos/actions/runs/52330199971/job/161846998898) on x86_64 at commit `aba6045` with **Caddy 2.11.7** from nixpkgs `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9`. All five valid uploads returned 200 and reached the handler once. The changed one got `403 body_integrity`, and the repeated one `401 assertion_replayed`.

**No live Macus takes part.** Its bytes are replayed exactly, and the test stops if a digest differs. The recorded assertions were valid for 15 seconds, so the VM's clock is set to the time of the recording. TLS, vsock and Macus's own relay are not covered. Each recorded assertion works once with a real core, so the other invalid, interrupted and unanswered uploads stay in the [check with a test receiver](../add-routed-workload-providers/evidence/task-1.1-signed-uploads.md) and in the [SDK tests](../../../providers/sdk/test/upload_test.exs).

## Delivery order and exit checks

1. **Core admission and receivers.** Run the rollback, signed upgrade, join, renewal, expiry and inline body tests. No event data or execution authority follows from joining a topic.
2. **Signer and router integration.** [#14](https://github.com/upmaru/exos/pull/14) defines ML-DSA-65. Teals 0.3.0 provides it on OTP 27. Reconcile [#13](https://github.com/upmaru/exos/pull/13)'s proposed runtime checks with the Teals verifier separately from its key encapsulation requirements. Qualify covered upgrade headers and access to the core socket.
3. **Context dispatch.** [Execution intake](../../../docs/execution-intake.md) verifies inline bodies and records authorized one-step submissions (5.1). Add catalog discovery and governed provider dispatch under #5. Add per-event visibility, revocation and cursor replay before connecting live producers. Check current enrollment generation when enrolled mode lands (4.3).
4. **Journal and provider work.** Follow [#9](https://github.com/upmaru/exos/pull/9) for sealing, checkpoints, authorized reads and retention (3.2). Preserve refusal deduplication and replay safety through retention. In the #11 SDK, stage streams and test correct, missing, truncated, modified and cross-assertion end records (5.2, done). [`ExOS.ProviderKit.Upload`](../../../providers/sdk/lib/exos/provider_kit/upload.ex) does this. Core passes it the key with `streamed_bodies` in the configuration of `ExOS.Admission`, and a provider takes uploads with the option `:streamed_bodies`, which is the limit for all of them together (5.5, done). Both are off unless the operator gives a provider a limit (5.4). The same handler checks inline bodies, which is always on (5.6, done).
5. **VZ qualification.** After the signer, router and providers are available, obtain explicit hardware opt-in, use isolated state and the Macus seed, and record one admission sequence per host plus refusal of a replay (6.1).
