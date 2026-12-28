# Tasks

Start after `establish-nixos-vm-mvp` (as rewritten by upmaru/exos#10) qualifies gateway-only access, and after `add-governed-incus-providers` and `add-execution-journal` supply the provider model and the journal. Stages match the Macus change `route-workloads-through-exos`. Portable checks (unit tests and NixOS VM tests) are distinct from hardware acceptance on a Macus appliance or a Raspberry Pi, which is explicit, opt-in and uses isolated state.

## 1. Qualification

- [ ] 1.1 In a NixOS VM test, qualify Caddy as the router: Incus exec, console and operation WebSockets; Docker attach and exec hijacks; chunked request bodies with their end record reaching the upstream; immediate flushing of streamed responses; and `forward_auth` copying response headers. Record any gap and its workaround before task 2.3. The [signed upload check](evidence/task-1.1-signed-uploads.md) covers the request bodies.
- [ ] 1.2 Measure the added latency of `forward_auth` admission for short Docker and Incus calls on Macus appliance hardware. Verification: a recorded median and p99 against direct provider access. Use isolated test listeners for this benchmark. It does not establish either client cutover.
- [x] 1.3 Qualify the provider listener before task 2.1: one Cowboy listener on a temporary Unix socket serving `/provider/...` Plug routes and the libraries' Cowboy dispatch. Verification: a fixture test that relays an Incus SFTP upgrade and a Docker attach hijack as raw bytes in both directions, including bytes coalesced with the handshake and a half-close, while a `/provider/health` request on the same listener succeeds. Evidence: [fixture test](evidence/task-1.3-provider-listener.md), without a real Incus or Docker.

## 2. Foundation

- [x] 2.1 Create the `providers/sdk` project (`exos_provider`): the `exos-provider/1` envelope, deadline handling, manifest, cassette build, receipt and outcome reporting. Verification: unit tests for version refusal, expired deadlines and unadmitted plan digests.
- [x] 2.2 Add `/admission` to ExOS core: assertion verification, replay window, field binding, scope per host, and the `routed_request` journal entry, refusing when the journal cannot append. Verification: tests for every refusal scenario in `workload-router`. Most of it came with `define-gateway-assertions` 4.2. This task adds the refusal of `/provider/` and of streamed bodies, keeps provider queries out of the entry, and tests what core answers in each scenario over HTTP. Refusals by the router itself belong to 2.3, and by a provider to 4.2.
- [x] 2.3 Add `nix/modules/router.nix` (`services.exos.router`): store-built Caddy config from enabled providers, admin off, `/run/exos-router/router.sock`, duplicate-label build failure, `/provider/` refusal, `exos_unavailable` when core is unreachable, and `GET /ready` for `localhost` with a build failure for that domain. Verification: a NixOS VM test that stops core and checks every host answers `503`, and that `/ready` follows core stopping, starting and losing its seed, adds no journal entry, and is the only request that succeeds without an assertion. Evidence: [VM test](../../../nix/tests/router.nix) with core and a test provider, run in CI on x86_64. Task 1.1 is still open, so Docker and Incus upgrades through the router are not qualified yet.
- [x] 2.4 Add the provider Nix module template (`services.exos.providers.<id>`): user, `RuntimeDirectory=`, state directory, `LoadCredential=`, hostname label and `/etc/exos/providers.d/<id>.json`. Verification: a VM test that a foreign process cannot open a provider socket. Evidence: [VM test](../../../nix/tests/providers.nix) with two test providers, run in CI. No real provider uses the module yet.
- [ ] 2.5 Add the routed entries to core, as design section 8 says: `routed_outcome`, `routed_stream` and `routed_gap`, matched by admission; the sealed query of a request that changes something; the refusal without a reader key; and no body digest up to 64 KiB. The `routed_request` metadata came with 2.2. The admission half is done: the sealed query, the refusal and the digest, with [admission tests](../../../test/exos/admission_test.exs) and [router tests](../../../test/exos/web/workload_router_test.exs). The outcomes, streams and gaps are open. Correct what `docs/provider-protocol.md` says about repeated outcomes. Verification: tests of a repeated outcome, a provider whose IDs start again, another provider's admission, an unknown sequence, a repeated gap, both sides of 64 KiB, a reader key replaced during admission, and that neither a query nor a body appears in metadata, events, the feed or logs. The records come from the tests, because core does not call a provider yet.
- [x] 2.6 Add `POST /provider/reads` to `providers/sdk`, with the read-only mark in the contracts and a `read` callback for providers. Verification: tests of every scenario in “Reads over the protocol”, an expired deadline, another binding or contract version, a read on the plan route, and a submission that still runs while reads use their whole limit. A provider's state directory is unchanged after reads. Evidence: [read tests](../../../providers/sdk/test/read_test.exs), [contract tests](../../../providers/sdk/test/bundle_test.exs) and [envelope tests](../../../providers/sdk/test/envelope_test.exs) over a real Unix socket with a scripted test provider. No real provider and no real Incus was used. No provider has a read yet, and core does not call the route.
- [ ] 2.7 Connect core to `/provider/observe` and seal the bodies in the provider SDK, before the first provider serves routed traffic (4.1): the reader key for the provider, sealed bodies with the outcome, only the size of an answer to a read, terminal streams, the refusal of upgrades that can change something without a reader key, the limit for bodies that wait, and acknowledgement after the commit. Settle the open question of the design on terminal streams first. Verification: tests over a real Unix socket with a test provider for a lost acknowledgement, a restart of each side, a reader key replaced while a body waits, no reader key (also for a terminal and for SFTP, which open with `GET`), a reader key withdrawn while a provider is connected and while a terminal is open, a read whose answer leaves only its size, a full store, and no plain body in the provider's state directory.

## 3. Stage 1: agent operations and live data

- [ ] 3.1 Move `exos-incus` from gRPC to the HTTP provider protocol, matching the updated `add-governed-incus-providers`. Verification: its receipt-fence tests pass over HTTP, including a restart after submission.
  - Done: `exos-incus` speaks only the HTTP protocol, and its [receipt-fence tests](../../../providers/exos-incus/test/receipt_fence_test.exs) call it over the socket, including a restart after submission. They use a scripted Incus.
  - Open: the requirements of `add-governed-incus-providers` that its tasks 2.1, 2.11 and 2.12 still list.
- [ ] 3.2 Add the `workloads:{target}` and `workload:{target}:{project}/{name}` Channels with `workloads.read` joins, fed by the Incus event follower. Verification: snapshot, change, refused join and revocation tests.
- [ ] 3.3 With Macus task 2.6 on isolated Apple Silicon, run search, approved create with start and live Channels through the router. Lose the reply and recover the same execution without resubmission. Record the running container, one native create, workload DNS and outage checks 7.2–7.3.

## 4. Stage 2: Docker

- [ ] 4.1 After the SDK checks inline bodies (`define-gateway-assertions` task 5.6), create `providers/exos-containers-gateway` with `:opsmaru_containers`, the restricted Docker-project credential, the path table and port activity events. Verification: engine fixture tests, refused bind sources and unsupported endpoints.
- [ ] 4.2 Stage uploads and commit them only after the end record matches. Verification: tests for a match, a mismatch, a truncated body and a missing end record.
- [ ] 4.3 Run `docker build`, `docker compose up`, `docker run -it`, `docker attach` and an image pull and load through Macus on isolated appliance state. Verification: hardware acceptance record, including journal entries with digests for the binary transfers. Pair with Macus 3.6 and outage check 7.4.

## 5. Stage 3: native Incus

- [ ] 5.1 Add the `exos_incus_gateway` release to `providers/exos-incus`: the native gateway on `incus.sock`, the ExOS trust store, enrollment, and closing upgraded connections on revocation. Verification: native fixture tests for ETags, operations and untrusted fingerprints.
- [ ] 5.2 Import the gateway's existing trusted fingerprints before switching. Verification: an enrolled CLI keeps working across the switch without re-enrollment.
- [ ] 5.3 Run `incus list`, `launch`, `exec`, `console`, `file push` of a large file and `remote add` with a token through Macus on isolated appliance state. Verification: hardware acceptance record. Pair with Macus 4.5, governed provider 3.5 and outage check 7.5.

## 6. Ingress certificate authority

- [ ] 6.1 Generate the intermediate key in the appliance, expose `GET /ingress/ca/csr`, accept `PUT /ingress/ca` only with name constraints that exclude the control subdomains, and refuse preview leases for the apex and the control names. Verification: tests for constrained, unconstrained and overreaching intermediates.
- [ ] 6.2 With the Macus change, trust the Macus root on the Mac and open a preview over HTTPS. Verification: hardware acceptance record showing the chain and a refused certificate for a control name.

## 7. Outage and recovery

- [ ] 7.1 Add the read-only, names-only inventory endpoint to the guest helper's host-only port in `nix/modules/vz-guest.nix`, and the host-only bridge from vsock 8446 to `/run/exos-router/router.sock`. Verification: a VM test that the endpoint returns names only, refuses every other request without contacting Incus, and that 8446 refuses nested-instance peers.
Use explicit opt-in and isolated appliance state for 7.2–7.5. At each stage verify workloads ran throughout, the journal records the gap, new requests succeed after recovery and no interrupted write is replayed.

- [ ] 7.2 Stage 1. Stop ExOS core after governed create. Verify `exos_unavailable` for workload execution, host operations still available, unavailable workload topics and `SERVFAIL` for names dependent on the lost feed. Restart core and verify renewed admission, fresh snapshots and DNS recovery.
- [ ] 7.3 Stage 1. Install a broken ExOS release and roll back to the previous NixOS generation. Verify that no governed request bypassed admission, no workload stopped or changed and admission resumes.
- [ ] 7.4 Stage 2. Repeat 7.2 with Docker enabled. Verify a Docker 503 with `exos_unavailable` through the gateway port, named endpoint and Mac Unix socket with no direct retry.
- [ ] 7.5 Stage 3. Repeat 7.4 with native Incus enabled. Verify `incus list` returns an Incus 503 with `exos_unavailable` by name and on the gateway port. Repeat the broken-release rollback in 7.3 across all three surfaces. Verify no path bypasses admission and all recover.

## 8. Opsmaru

- [ ] 8.1 Qualify Opsmaru reaching the router over HTTPS or its connector with its own signed assertions. Verification: the same router and providers serve a standalone NixOS host with no Macus. A VM qualifies this path. Defer board-specific testing.
