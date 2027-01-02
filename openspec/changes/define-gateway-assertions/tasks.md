# Tasks

Prerequisites: the gateway-only interface of `establish-nixos-vm-mvp` as rewritten by upmaru/exos#10 (Phoenix default stack, context-named routes). The first target is the Macus VZ appliance; the Raspberry Pi follows. Portable checks are ExUnit tests and NixOS VM tests. Hardware acceptance on a Macus VZ appliance is explicit, opt-in, uses isolated state and is recorded separately.

## 1. Contract

- [x] 1.1 Write `gateway-assertions` and reconcile the field lists of #10, #5, #11 and macus#86. Verification: `openspec validate --all --strict --no-interactive`.
- [x] 1.2 Replace the field lists in #10, #5, #11 and macus#86 with a reference to `gateway-assertions`. Verification: each proposal names this capability and none restates the encoding.
- [x] 1.3 Publish shared test vectors (seed, private test key, canonical payloads, assertions, header digests and trailer signatures, valid and refused) in this repository, and run them in ExOS's suite and in the Macus server's signer tests. Verification: both suites pass the same vectors.

- [x] 1.4 Replace the trailer vectors with end record vectors (valid, and with a wrong length, a changed digest and a signature for another assertion), and move the Macus sender to the end record in the matching Macus change. Verification: both suites pass the same vectors, and `checks.x86_64-linux.uploads` replays a new capture of the Macus sender, not a record built by the test. Evidence: [vector tests](../../../test/exos/gateway_vector_test.exs), the signer tests of Macus `033b6fa` with the same vector, and [the replay in CI](https://github.com/upmaru/exos/actions/runs/52250091425) of a [capture](../add-routed-workload-providers/evidence/task-1.1-signed-uploads.md) of that commit. The receiver there is a test program. The provider kit behind the router belongs to 5.4.

See [implementation evidence](implementation.md#cross-repository-checks) for the four companion commits and signer checks.

## 2. Phoenix core shell (requires 1.1)

- [x] 2.1 Turn the bootstrap into a Phoenix API application on Bandit with Ecto on `ecto_sqlite3`, Jason and Phoenix.PubSub, no HTML, assets or MCP, listening on the Unix socket from runtime configuration (default `/run/exos/http.sock`) and migrating its repository at start. Verification: the application test and an endpoint test over a temporary Unix socket.
- [x] 2.2 Package the release with its locked dependencies for Nix and Docker, and pass the seed through `services.exos.seedFile` and `LoadCredential=`. Verification: `nix build` of the package, the service VM test (socket and database modes, a typed refusal, a signed admission and a replay refused after the BEAM is killed and restarted), the VZ image test reaching the socket, and the Docker startup check.

## 3. Journal foundation (requires 2.1)

- [x] 3.1 Add the append-only `journal_entries` table with sequence, time, kind, target, principal, gateway, canonical metadata, content digest placeholder and the hash chain, with database triggers refusing updates and deletes. Verification: tests for chain linkage, refused update and delete, and canonical metadata.
- [ ] 3.2 Sealed content, checkpoints, read routes and retention as `add-execution-journal` (#9) tasks 2.2, 3.1, 5.1 and 5.2 define. Verification: as stated there.

## 4. Admission (requires 2.1 and 3.1)

- [x] 4.1 Implement the canonical encoder, the envelope parser, the seed loader and the ML-DSA-65 verifier using `Teals.MLDSA65` from Teals 0.3.0. The seed provisions ML-DSA-65 public keys. Verification: unit tests for every `assertion_malformed`, `unknown_key` and `signature_invalid` scenario, rotation overlap and a missing seed. Verify an independent OpenSSL signature and refuse Ed25519.
- [x] 4.2 Implement freshness, the persistent replay table, the clock high-water check, request binding, host and route scopes and `GET /admission` with its `routed_request` and `refusal` entries. Verification: endpoint tests for every refusal scenario in `gateway-assertions`, replay after a writer restart, concurrent duplicates, journal failure without consuming the assertion ID, an abandoned or overrunning write that never commits, and one refusal entry per assertion and code however often it is replayed.
- [ ] 4.3 Enforce `generation` once `enrolled` mode exists (#5). Verification: a stale generation is refused.
- [x] 4.4 Accept assertion headers up to 20,480 bytes in the router, core's Bandit endpoint and the Cowboy provider kit. Verification: a request with a maximum-size assertion is admitted, and one byte over is refused with `assertion_malformed`. Evidence: the [router VM test](../../../nix/tests/router.nix) sends both through the packaged router to core and to a provider on the kit. The [endpoint test](../../../test/exos/web/endpoint_test.exs) and the [kit listener test](../../../providers/kit/test/listener_test.exs) cover each listener alone.

## 5. Receivers and channels (requires 4.2)

- [x] 5.1 Verify inline body digests in ExOS context controllers, starting with `POST /executions`. Verification: a changed body is refused with `body_integrity` and creates nothing.
- [x] 5.2 Verify streamed end records in the provider kit (`add-routed-workload-providers` task 2.1), and make its body reader the only way to a streamed body. Verification: match, mismatch, truncation, a missing or short record, bytes after it, a record signed for another assertion, a missing or wrong key, and a lost reply with one commit, each with a handler that reads through Cowboy and one that reads through Plug. Evidence: [kit tests](../../../providers/kit/test/upload_test.exs), with uploads that the test signs and the shared vector, and [relay tests](../../../providers/kit/test/listener_qualification_test.exs) with the Incus and Docker libraries and scripted backends. Core and every provider refuse streamed bodies by default (5.4).
- [x] 5.3 Verify channel join assertions and close channels at the deadline. Verification: a refused join for another topic and closure after the deadline without renewal.
- [x] 5.4 Allow streamed bodies (upmaru/exos#71). Requires 1.4, 5.2, 5.5, 5.6, the outcome of a refused body (`add-routed-workload-providers` task 2.7) and the router module. Verification: the Macus sender through the packaged router to the kit receiver, for empty, 4 MiB, 4 MiB + 1 byte and unknown-length bodies, with the router revision recorded. Evidence: the [VM test](../../../nix/tests/upload-provider.nix) with the recorded uploads of Macus `033b6fa`, not a live Macus, passed [in CI](https://github.com/upmaru/exos/actions/runs/52330199971/job/161846998898) with Caddy 2.11.7 from nixpkgs `9aa1957a97793db1ac0df0b9f6a9d1da286a24f9`. See the [notes](implementation.md#cross-repository-checks) for what it leaves out. Uploads stay off until the operator gives a provider a limit.
- [x] 5.5 Limit the bytes that a provider stages for all uploads together, because its replay receipts and stored outcomes are in the same directory. Check the limit while bytes arrive and refuse with `503 storage_low`. Verification: one upload and several together over the limit, room again after an upload is refused, interrupted or finished, and a submission whose receipt is written while uploads are at the limit. Evidence: [kit tests](../../../providers/kit/test/upload_test.exs) with a whole provider on an ordinary disk. No disk was filled.
- [x] 5.6 Check inline bodies in the same place as streamed ones, before the routed handler starts, so that no provider can forget it. Required before any provider serves routed traffic (`add-routed-workload-providers` task 4.1), also without uploads. Verification: a match, a changed byte, another length, a chunked body, a body without an assertion, more than 4 MiB, and an upgrade with a body, each with a handler that reads through Cowboy and one that reads through Plug. Evidence: [kit tests](../../../providers/kit/test/upload_test.exs), and a Docker exec in the [relay tests](../../../providers/kit/test/listener_qualification_test.exs) with the Docker library and a scripted backend.

## 6. VZ appliance acceptance (requires 2.2, 4.2 and the Macus signer)

With explicit opt-in, use isolated VZ appliance state and a Macus-written seed. For each host below send a signed request through the router, correlate its admission sequence with the journal and replay the same assertion. Verify `401 assertion_replayed` and no second admission. Keep separate hardware records.

- [ ] 6.1 Stage 1. Qualify the apex host with an authorized catalog request. Record subsequent hosts separately under 6.2 and 6.3.
- [ ] 6.2 Stage 2. Qualify `docker.<domain>` with `docker.engine` and the enabled Docker gateway.
- [ ] 6.3 Stage 3. Qualify `incus.<domain>` with `incus.native` and the enabled native gateway. Verify that all three host records are present.
