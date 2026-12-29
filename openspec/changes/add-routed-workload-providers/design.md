# Design

## Context

ExOS is reached only through a gateway, Macus on a Mac or Opsmaru on a cloud host (upmaru/exos#10). `add-governed-incus-providers` (upmaru/exos#5) adds governed Incus operations through the `exos-incus` provider, but left native `/1.0` and Docker inside the Macus gateway. This change moves both into ExOS providers behind a router, so every workload protocol passes ExOS admission and the journal (`add-execution-journal`, upmaru/exos#9).

```text
gateway (Macus or Opsmaru): TLS, identity, MCP, signed assertions
   │  Macus: exos.sock → daemon relay → vsock 8446 (host CID only)
   │  Opsmaru: HTTPS or its connector
   ▼
exos-router (Caddy, store-built config, admin off)
   │  forward_auth ──▶ ExOS core /admission: verify assertion, journal the request
   ├─ incus.<domain>  ──▶ /run/exos-providers/exos-incus-gateway/http.sock
   ├─ docker.<domain> ──▶ /run/exos-providers/exos-containers-gateway/http.sock
   └─ any other host  ──▶ ExOS Phoenix: /catalog, /executions, /activity, /policy, /journal, Channels
ExOS core ──HTTP+JSON──▶ /run/exos-providers/<id>/http.sock (plans, submissions, observation)
```

## Goals

- Every workload request from any gateway is admitted and journaled by ExOS.
- ExOS core's Phoenix application knows no workload protocol paths.
- Providers register through Nix. Nothing at runtime can add, change or remove a route.
- Native Incus and Docker wire behaviour is preserved, including upgrades and streaming.
- No path reaches a workload while bypassing ExOS.

## Non-Goals

- Changing `opsmaru_incus` or `opsmaru_containers` beyond what hosting them needs.
- Third-party or non-Elixir providers. The protocol allows them, but none are planned.
- Governing the owner's native requests with agent policy. Native access is the owner's, recorded but not narrowed.
- Public exposure of previews and installing trust on clients. Both remain separate owner decisions.

## Decisions

### 1. Providers live in this repository as separate Mix projects

```text
exos/
  mix.exs                  ExOS core: Phoenix, Ecto, no Opsmaru dependencies
  providers/
    sdk/                   exos_provider: protocol, manifest, cassette build, outcome reporting
    exos-incus/            one project, two releases: exos_incus and exos_incus_gateway
    exos-containers-gateway/  release exos_containers_gateway
    exos-caddy/            ingress adapter (add-governed-incus-providers follow-on)
  nix/modules/             exos.nix, router.nix, ingress.nix, providers/<id>.nix
  nix/tests/               core + router + providers + Incus in one VM
```

- **Naming.** A `-gateway` suffix means the provider serves a native protocol to clients through the router: `exos-incus-gateway` (Incus `/1.0`) and `exos-containers-gateway` (Docker Engine API). No suffix means a provider that ExOS core calls with its own operations: `exos-incus` (governed Incus) and `exos-caddy` (preview routes on the ingress Caddy). Units, users, sockets, state directories, Nix options and releases all use the provider's name.
- **Why not the Opsmaru repositories:** those are pure libraries with no listeners, credentials or state. A provider is a service with all three.
- **Why not separate repositories:** each provider implements ExOS's side of the protocol, manifest, journal reporting and Nix options. A protocol change and its provider updates land in one PR, and one NixOS VM test boots everything together.
- **Why not an umbrella:** an umbrella shares one `mix.lock`, which would put the Opsmaru libraries in core's lock. ExOS core must build without them.
- `exos-incus` and `exos-incus-gateway` share one project because they share `opsmaru_incus` and its version. They are two releases run as two systemd units under two users, so the restricted and native credentials never share a process.
- Each provider keeps its own version, Nix output and tag (for example `exos-incus-v0.3.0`) and can be installed apart from the ExOS release. None are published to Hex.

### 2. HTTP and JSON replace gRPC for the provider protocol

ExOS core and every provider are Elixir, and the routed providers already serve HTTP. Operation inputs and results are typed by the cassettes' JSON Schemas (`tama-operations/1`), which gRPC could carry only as opaque structs.

- **Transport:** HTTP/1.1 on Cowboy (`plug_cowboy`) over `/run/exos-providers/<id>/http.sock`. The same socket serves the routed protocol (Incus or Docker) under the provider's hostname and the provider protocol under `/provider/...`. The router forwards only the routed hostname. Core reaches `/provider/...` directly on the socket, which only core's group can open.
- **Why Cowboy, not Bandit:** the routed protocols need HTTP/1.1 upgrades that are not WebSockets: Incus SFTP and NBD, and Docker attach and exec hijacks. Bandit hands a connection over only for `:websocket` on HTTP/1.1, and for nothing on HTTP/2, so it cannot serve them. The shared libraries already relay these as Cowboy handlers (`Opsmaru.Incus.Gateway.CowboyHandler` and `:opsmaru_containers`' raw streams), and Macus moved from Bandit to Cowboy for the same reason (`add-elixir-server`, decision 1). Providers pin the Cowboy and Plug.Cowboy versions Macus pins and keep `invalid_response_headers: :error_terminate`. The provider protocol runs as Plug routes behind the library's dispatch on the same listener. ExOS core's own socket serves only REST and Channels, which Bandit supports, so this choice does not bind core.
- **Envelope:** every provider-protocol request carries `protocol` (`exos-provider/1`), a request ID, the plan digest when one exists, and `deadline` in the `exos-deadline` header. A provider refuses an unknown protocol version, an expired deadline or a missing plan digest with a typed error, and cancels its work when the deadline passes.
- **Routes:** `GET /provider/manifest`, `POST /provider/plans`, `POST /provider/submissions`, `GET /provider/receipts/{id}`, and a WebSocket at `/provider/observe` for receipts and outcomes. Health is `GET /provider/health`.
- **Reads:** `POST /provider/reads` runs one read-only operation and returns its result. A plan and a receipt exist to make a write happen at most once and exactly as approved, and a read needs neither. The contract marks the operation with `x-exos-effects: "read_only"`. An operation without the mark needs a plan. `x-tama-destructive` cannot tell the two apart, because a create is not destructive. The largest result is the contract's `x-tama-bounds.max_output_bytes`. The route takes a `POST` because the input is JSON. It is an addition to `exos-provider/1`: core calls no provider yet, so no deployed peer lacks it.
- **Debuggable:** `curl --unix-socket` works on every route.
- gRPC would be worth reconsidering only if non-Elixir providers became common or a provider needed heavy two-way streaming.

### 3. A separate, Nix-built router

The router is Caddy because it already handles HTTP/1.1, HTTP/2, WebSocket and hijacked upgrades, streaming with immediate flushing, and `forward_auth`.

- **Config built into the store.** `services.exos.router` generates the Caddy JSON from enabled providers. Each provider module declares one hostname label and its socket. A duplicate label fails the NixOS build. Enabling `exos-containers-gateway` adds `docker.<domain>` in the next generation. Disabling it removes the route.
- **Admin off.** No admin listener, `persist` off. A running system cannot change routes. A change needs a new generation.
- **Separate from the ingress Caddy.** The ingress instance holds owner and agent preview routes and its adapter writes them at runtime. The router carries only control traffic and never changes at runtime. A broken preview route cannot affect access to Incus, Docker or ExOS.
- **Listener.** A Unix socket `/run/exos-router/router.sock` (group `exos-router-clients`). On Macus the host-only bridge connects vsock 8446 to it. Vsock 8445 stays the guest loopback relay for published ports, and 8444 stays health. On Opsmaru hosts the Opsmaru transport terminates TLS and connects to the same socket.
- **Default host.** Any host that is not a provider label goes to ExOS Phoenix on `/run/exos/http.sock`. Phoenix serves only ExOS contexts.

### 4. Admission through `forward_auth`

Before forwarding a request, the router sends its method, host, URI and headers to `GET /admission` on ExOS core.

- **Admission** follows [`gateway-assertions`](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) for request verification, replay protection, scope checks and typed refusals. Agent principals hold neither native Incus nor Docker authority.
- **Core records** a `routed_request` journal entry before answering 2xx. If the journal cannot append, core refuses (fail closed, as `add-execution-journal` requires).
- **On success** core returns the verified principal and journal sequence in response headers, which the router copies onto the forwarded request. The provider trusts those headers only on its private socket, which only the router and core can open.
- **On failure** the router returns the core's typed error and the provider never sees the request.
- **Native Incus identity.** For `incus.<domain>` the assertion also carries the TLS client-certificate fingerprint the gateway saw. `exos-incus-gateway` decides trust and enrollment from that fingerprint (decision 6).

**Readiness.** Macus's daemon needs to know whether ExOS answers, holds no signing key and must not add a journal entry each time it asks (its change `route-workloads-through-exos`, decision 13). The router answers `GET /ready` for host `localhost` itself. That keeps every rule here:

- Nothing is forwarded and no provider is reached, so admission still guards every path to a workload.
- `gateway-interface` lets core accept requests only from gateways. A health route in core would break that. The router instead sends `/admission` an empty request, and the refusal core already gives is the answer: `400 forwarded_request_invalid` means that it runs and has its keys, and `503 keys_unavailable` that it can admit nothing. Neither is journaled.
- The caller learns that a router and core run, and nothing about the host. Only `exos-router-clients` and the host-only bridge reach the socket.
- `localhost` can never be a provider label. A build with the domain `localhost` fails.

It does not check that the journal can append. A full disk therefore shows as ready here, and as `journal_unavailable` on each request.

### 5. Streamed bodies and the end record

- The gateway streams request bodies without buffering, hashes them in flight and ends them with the signed end record defined by `gateway-assertions`.
- The router forwards chunked bodies unchanged and flushes immediately (`flush_interval -1`).
- Providers stage uploads (build contexts, image tarballs, `file push`, image imports) in their state directory, hash them as they arrive and commit only after the end record matches the received bytes. A mismatch, a truncated body or a missing record discards the staged bytes and the request fails with no effect. The provider SDK does this before the workload library starts, with the gateway's public key from core's admission answer (`gateway-assertions`, decision 6).
- Responses stream back without buffering. Docker progress streams and Incus operation output pass through as they are produced.

### 6. `exos-incus-gateway`: native `/1.0`

- Uses the `:opsmaru_incus` native gateway, preserving routes, queries, ETags, errors, operation identity and WebSocket upgrades.
- Runs as `exos-incus-gateway` with access to `incus.sock` through the `incus-admin` group. It holds no TLS client credential. Its state directory is `/var/lib/exos-incus-gateway/`.
- **Trust moves to ExOS.** The trust store, enrollment tokens and certificate list live in core's Ecto repository. `POST /1.0/certificates` with a valid token adds the fingerprint from the assertion. A request whose fingerprint is not trusted gets Incus's own untrusted response.
- Native requests are journaled (decision 8) and not narrowed by agent policy. An owner revoking a fingerprint closes its open upgraded connections.

### 7. `exos-containers-gateway`: the Docker Engine API

- Uses `:opsmaru_containers` with `:opsmaru_incus` and an Incus client certificate restricted to the Docker projects, delivered through `LoadCredential=`.
- Preserves the engine's routes, version negotiation, errors and hijack semantics.
- **Who is calling.** Requests from the Mac's Unix socket arrive with the owner principal asserted by the gateway. Requests to `docker.<domain>` over TLS carry the client-certificate fingerprint, which `exos-containers-gateway` checks against the same ExOS trust store as native Incus before invoking the Engine. Admission authenticates the assertion and forwards the verified fingerprint.
- **Bind mounts.** The gateway provisions a path table (Mac path to guest path for shared folders). The provider maps bind mount sources through it and refuses any source outside it.
- **Published ports.** The provider reports port changes as activity events. Macus forwards them on the Mac. ExOS forwards nothing to the host.

### 8. Journaling routed traffic

A request that changes something is one with any method except `GET`, `HEAD` and `OPTIONS`. Core decides by the method alone, because it does not know the Incus or Docker routes.

| Kind | Recorded | Content |
| --- | --- | --- |
| `routed_request` | Admission: principal, gateway, host, method, path without its query, declared length | The request target with its query, if there is one and the request changes something |
| `request` | With the outcome, or with the opening of an upgraded connection, if there is a request body to keep | Request body |
| `routed_outcome` | Provider-reported status, end time, Incus operation ID or container ID, size of the response | Response body, if the request changes something |
| `routed_stream` | Opening and closing of an upgraded connection, byte counts, reason of the closing, and the parts of a terminal | One part of a terminal. Any other connection only by size, with a digest above 64 KiB |
| `journal` with the event `routed_gap` | Outcomes that core cannot match or that the provider could not keep: provider, range of sequences, count, reason | None |
| `journal` with the event `routed_start` | A provider started: its name and a random ID for that start | None |

Sealed content follows `add-execution-journal`: sealed to the gateway-held reader key and never placed in events, the feed, logs or telemetry.

**Bodies.**

- **The provider seals them.** `forward_auth` sends no body, so core never sees one, and `routed_request` is written before the body arrives. Core gives the provider the reader's public key, its key ID and the host ID on `/provider/observe`, when it connects and after each change. When the key is withdrawn, core says that there is none, and the provider forgets the key it had. The provider seals each body that is kept as `add-execution-journal` does, with a new content ID, and reports it with the outcome. Its disk then holds no readable body while core is away.
- **They arrive later.** Core appends the `request` entry and the `routed_outcome` in one transaction. Both name the sequence of the admission. An entry never changes, so the body cannot be added to `routed_request`.
- **Only the size of an answer to a read.** The response to a request that changes nothing is recorded by its size, without content or digest. History shows the read and not its answer, as for [agents](../add-governed-incus-providers/design.md#9-read-instances-without-a-plan-or-receipt).
- **At most 64 KiB each.** Request and response count separately, in plain bytes. That is the limit for refused requests too. A larger one is recorded as SHA-256 and size in the outcome.
- **No digest up to that size.** A digest of a short body would confirm a guess at a password in it. `routed_request` then has only the length, and the outcome has no digest. The digest of the assertion confirms nothing either, because it covers the signature (`define-gateway-assertions`). The seal authenticates the body to the reader.

**Queries** are sealed only for requests that change something. For others the entry says `query_omitted`, as today.

**Without a reader key** core refuses a request that changes something with `503 reader_key_unavailable` and does not consume its assertion. A provider that has not received the key refuses it too, before it calls the backend. Other requests are served.

The method does not say everything. An upgraded connection can open with `GET` and still change something: a terminal, such as Docker's `GET /containers/{id}/attach/ws`, or a file transfer, such as Incus's `GET /1.0/instances/{name}/sftp`. Core cannot tell, but the provider knows its routes. Without a reader key it refuses every upgrade on which the client can change something, before it calls the backend. A stream that only reports, such as `GET /1.0/events`, is served. An upgrade that the provider does not know counts as one that can change something. When the key is withdrawn, the provider closes the open connections of this kind.

**A body that cannot be kept** never costs the outcome. The outcome is recorded without it and says why: `reader_key_unavailable`, `over_limit` when the provider already keeps too much for core, or `reader_key_changed` when the key was replaced while the body waited. Core stores nothing that is sealed to a key that is no longer current, and the provider has no plain body left to seal again.

**Matching outcomes.** Core matches an outcome by the sequence of its admission, not by the provider's own `id`.

- It accepts one outcome for each `routed_request`, and only from the provider that serves its host. For an upgraded connection it accepts one opening, one closing and one part with each number instead.
- It acknowledges a repeated one and stores nothing. The `id` cannot decide this: a provider that lost its state directory starts again at 1, and core would drop new outcomes.
- An outcome that names no such admission becomes a `routed_gap`. So does a gap that the provider reports. The same gap reported again is stored once.
- An admission without an outcome stays without one. ExOS does not invent it. [Who reports](#who-reports) says how history shows it.

**Choices for the owner.** Merging accepts them.

| Choice | Instead of | Cost |
| --- | --- | --- |
| The provider seals bodies, and they arrive in a later entry | Core seals them at admission, which the router makes impossible | If the provider loses its state directory first, the bodies and outcomes it still kept are lost. The admission stays |
| 64 KiB for each body | 1 MiB, this plan's starting value | Larger bodies, such as a long build log or a large list, cannot be read later. With 1 MiB, about 750 bodies fill the default budget of 1 GiB and push out older content |
| No digest for a body up to 64 KiB | A digest for every body | Without the reader's private key nobody can check such a body. For a larger one, someone who knows all the rest can still confirm a guess at a short secret in it |
| Queries sealed only for requests that change something | Every query sealed | The query of a read is lost. A sealed query takes about 1.6 KB, so a client that asks once a second would add about 137 MB a day |
| Only the size of an answer to a read | Its body, sealed | Nobody can look up later what `incus list` or `docker inspect` answered. Sealed, a client that asks once a second and gets 10 KB would add about 1.3 GB a day, more than the default budget of 1 GiB |
| No change without a reader key, and no terminal or file transfer | Record them without the content | A host without a reader key has read-only `incus` and `docker`, and withdrawing the key ends open terminals and transfers |
| Outcomes matched by admission | By the provider's `id` | A second, different outcome for the same admission is not stored |

- *Rejected: core reads the bodies from the router.* The router would have to copy every upload to core, which must not know the workload protocols.
- *Rejected: a keyed digest for short bodies.* The key would have to stay on the host, next to the digest, to be of any use.

#### Who reports

**The SDK reports, not the handler.** A Cowboy stream handler of the SDK stands in front of the workload library and sees every routed request, its verified body, the answer and the end. It keeps one outcome for each request that has an admission, or counts it in a gap if it cannot store it. So a refused body, an interrupted upload and a crashed handler cannot be forgotten, and no request is reported twice. The provider adds only what the SDK cannot know: the ID of the created resource, and what kind of connection an upgrade opens.

- **A request that the SDK refuses**, or whose body never ends, has an outcome with the status that was sent, or none, and without a resource, `request` and `response`. This holds for `body_integrity` and `reader_key_unavailable`, and for `storage_low` if the outcome can be stored by then. Otherwise the gap counts it, and its status is lost.
- **If the handler ran and there was an answer**, the outcome always has a `response`, if only `{"length": 0}`. History can therefore tell a refusal by the SDK from one by the backend.
- **A routed request without an admission sequence** is refused with `403 admission_required`. The router always sends the sequence, so only a request that went around it lacks one.
- **On an ordinary stop**, such as an update or a restart of the service, the SDK takes no new requests, ends what is open and stores it before the provider exits: an outcome with the status that was sent, or none, and for each connection the open part and a closing with the reason `provider_stopped`. It has 5 seconds for this. What is not stored by then is missing, as after a crash.
- **After a crash or a kill**, the requests and connections that were open have no outcome and no closing. A request whose head Cowboy cannot parse, or that never reached the provider, has none either. ExOS does not invent one.

**History must not show these as still running.** Each time a provider starts, the SDK stores a `start` record with a random ID behind everything that is left from before. Core journals it once as `routed_start`. If an admission or an opening has no end and a later `routed_start` of its provider follows it, its end is unknown. Without such an entry the end is only not reported yet. History never says that a request or connection is running. An outcome that arrives later still counts, because a request can be admitted just before the start and reach the provider after it.

**If outcomes cannot be written**, the provider refuses requests that change something with `503 storage_low` until a write succeeds again. Before each one it first writes the gap for the outcomes that it lost. It also refuses the upgrades that need a reader key, such as a terminal or SFTP, whatever their method. Other requests are served. Connections that are already open go on, because the owner may need such a terminal to make room. What cannot be stored of them is lost, and the closing or the gap counts it. Core is stricter: while its journal cannot append, it admits no routed request at all, not even a read.

#### How core receives

- **Core connects to every enabled provider that has a host label**, also to one without operations or with a failed activation check, because the router serves it all the same. It connects again a second after a connection ends, and gives up a connection that is silent for 60 seconds. The provider pings every 20.
- **The reader key goes first**, before core reads any record, and again after each change. Without a usable seed core says that there is none. The provider keeps the key only in memory. It keeps the last one while core is away, because requests that core admitted earlier can still end then. It learns that a key was withdrawn meanwhile when core connects again.
- **One record at a time.** Core acknowledges a record after its commit. If the journal cannot append, core closes the connection and does not acknowledge, so the provider sends the record again.
- **A record that breaks the protocol** would otherwise be sent forever and hold back all later ones. Core records a `routed_gap` with the reason `invalid_record` and the sequence, if the record has one, logs the provider's name, and acknowledges it. Nothing else of the record is stored or logged.
- **Limits.** A record has at most 256 KiB, which holds two sealed bodies of 64 KiB. The provider sends at most 1 MiB, or one record, before it waits for an acknowledgement.
- **The provider keeps at most 64 MiB of sealed content for core**, and 10,000 outcomes as before. Beyond that it leaves the content out with `over_limit`. While core is away nothing new is admitted, so only what was already running can fill this.

**No plain body on disk.** Bodies of up to 64 KiB wait in memory until they are sealed. A streamed upload is written to its unnamed file only once it is larger than that.

#### Upgraded connections

**The SDK stands between the client and the workload library.** Cowboy hands an upgraded connection over with one command, which passes the SDK's stream handler. The SDK gives the library one end of a local socket pair and copies the bytes between the other end and the client. It then sees both directions of every kind of upgrade, and the libraries stay as they are. A trial with the [listener tests](../../../providers/sdk/test/listener_qualification_test.exs) relayed an Incus SFTP upgrade, a Docker attach and an Incus terminal over a WebSocket in both directions, the first two with a half-close.

- **An upgraded connection has an opening and a closing instead of an outcome.** The opening holds the request body as an outcome would, because Docker starts an exec with a `POST` and a body. An upgrade that the backend refuses has an ordinary outcome.
- **An upgrade is a request with `connection: upgrade`.** The SDK ends a connection that a handler upgrades without it, and reports an outcome with the status `null`. So no upgrade gets past the checks below.
- **The provider names the kind** of each upgrade, and the opening holds it as `kind`: `reports`, `terminal` or `transfer`. Whether a request only reports is decided from the request, before the backend is called. Whether it is a terminal may need the backend, so the handler says that before it upgrades. Without a word from it, the connection is a transfer.
  - *reports only*, such as `GET /1.0/events`. It is served without a reader key.
  - *terminal*, a connection with a TTY: an interactive exec, an attach to a container with a TTY, an instance's console, and the second connection that Incus opens for the size and the signals of such a terminal.
  - *transfer*, everything else, such as SFTP, a block device, a BuildKit session, or an exec without a TTY. An upgrade that the provider does not know is a transfer.
- **A transfer and a stream that only reports** are recorded by their size in each direction, with a SHA-256 above 64 KiB.
- **The size of a WebSocket connection** is the payload of its data frames, text as well as binary, because Incus sends a window's size and signals as text. Pings, pongs, close frames and the frames' headers are in no size, digest or part. The SDK removes the client's offer to compress the payload.
- **The closing says why**:
  - `client_closed` if the client ended first and the provider had nothing more for it after that, otherwise `backend_closed`. On a WebSocket a close frame counts as the end. This is a best guess: with `echo x | docker run -i`, the client ends its input first and the backend ends the connection later. A command that prints nothing after its input ended counts as ended by the client.
  - `output_lost` if the client did not take all that the provider had for it, because it was gone or did not read the last bytes within 30 seconds. So a closing that says `client_closed` or `backend_closed` hides no loss that the SDK knows of.
  - `reader_key_withdrawn`, `provider_stopped`, or `failed`.
  - A reason that the provider gives when it closes a connection itself, for example because a certificate was revoked.

**What a side wrote before it closed is still passed on.** A write to a side that is gone fails, while its last bytes can still wait to be read. The SDK reads them and gives them to the other side, for at most 30 seconds. Erlang's `:gen_tcp` closes a socket after a failed write and drops what waits in it, so the relay uses `:socket` for its own ends.

**A terminal is recorded in parts.** Each part is one `routed_stream` entry with the event `content`, its number and its sealed content. Core tells a repeated part from a new one by the admission and the number. A part ends at 64 KiB, or one minute after its first byte, or with the connection. Until then its bytes are only in the provider's memory. A quiet terminal adds nothing.

- **A part holds both directions in their order**, so that it can be replayed. It is a list of pieces, each with one byte for the direction (0 from the client, 1 to the client), the Unix time in milliseconds as 8 bytes, the length as 4 bytes, both big-endian, and the bytes. Bytes of one direction that follow each other within a second are one piece.
- **At most 1 MiB for each direction of a connection.** The 13 bytes in front of each piece count too, and each part counts 2 KiB for every direction in it, which covers its seal. Then the connection stays open and that direction is only counted.
- **Each direction has its own limit**, so a flood of output cannot hide what is typed later. A flood of input can: after a paste of 1 MiB, nothing that is typed later is recorded.
- **The closing has the size of both directions**, and for each how many bytes are in no part and why: `over_limit`, `reader_key_unavailable`, or `not_stored` if the part could not be written. A terminal has no digest.
- **Parts count to the 10,000 records** that wait for core. One that no longer fits is `not_stored`, and its number stays unused.
- **A part that cannot be kept** is recorded without its content, like a body, with `over_limit` or `reader_key_changed`. After the reader key was replaced, the next part is sealed to the new one. When it is withdrawn, the connection closes, and what was not sealed yet is lost and counted.

So a connection adds at most 1,024 parts and about 2.8 MB of sealed content, however long it stays open. A direction with a little in every minute reaches its limit after 512 parts, which is about eight and a half hours.

**Choices for the owner.** Merging accepts them.

| Choice | Instead of | Cost |
| --- | --- | --- |
| Only connections with a TTY are recorded with their content | Every exec and attach | What `docker exec db pg_dump` prints, or what is piped into `docker exec -i web sh`, is only a size and a digest. The command itself is in the sealed body of its request. With every exec, a database dump would be in the journal up to the limit |
| 1 MiB for each direction, seals included, then only the size | No limit, or closing the terminal | Output after the first 1 MiB cannot be read later. A program that keeps redrawing the screen with 5 KB a second uses that up in under four minutes, and a clock that changes every minute in about eight and a half hours. The same holds for input: a paste or a piped script of 1 MiB hides everything that is typed after it. Without a limit, one such terminal would fill the default budget of 1 GiB in about two days |
| The opening names the kind | Only sizes and parts | One more field that core has to know. Without it, a terminal without any part looks like a transfer |
| The size of a WebSocket is its payload | All bytes on the wire | Size, digest and parts mean the same bytes. How much the frames' headers and control frames add is recorded nowhere |
| `client_closed` and `backend_closed` are a best guess | Only that the connection ended | A command that prints nothing after its input ended counts as ended by the client |
| Parts of up to one minute, kept in memory | A part every few seconds | If the provider crashes or is killed, up to the last minute is lost. An ordinary stop loses nothing that can be stored in 5 seconds. A part every 5 seconds would add up to 17,280 entries a day for each terminal |
| Changes, new terminals and new file transfers are refused while outcomes cannot be written | Serve them without an outcome | On a full disk, `docker` and `incus` are read-only until there is room. A terminal that is already open goes on, partly without a record |

What is typed at a password prompt is part of a terminal and is therefore in the journal, sealed. That follows from recording the input, which this plan already said. Nothing opens this content yet: Macus [opens only waiting previews](../add-execution-journal/design.md#6-read-through-the-existing-visibility-rules).

- *Rejected: a hook in the workload libraries.* Both would need a new release, each with its own interface, and a new library could forget it. They report only byte counts today.
- *Rejected: keep the last 1 MiB instead of the first.* The parts are already in the journal, whose entries never change.
- *Rejected: an entry for each keystroke or line.* The seal alone takes about 1.6 KB each time.

### 9. Live workload Channels

- `workloads:{target}` publishes instance and container summaries and changes. `workload:{target}:{project}/{name}` publishes one instance's state, devices and metrics.
- Snapshots come from Incus state. Changes come from the Incus event follower that `add-execution-journal` already runs.
- Joins carry a signed assertion with a `workloads.read` scope and close on expiry or revocation. The topics are read-only.

### 10. The ingress certificate authority

- The ingress Caddy generates its intermediate key in the appliance and exposes a certificate signing request through `GET /ingress/ca/csr`.
- The gateway signs it with its root and X.509 name constraints. For Macus they permit `macus.internal` and exclude `incus.macus.internal` and `docker.macus.internal`. The signed intermediate comes back through `PUT /ingress/ca`.
- The apex `macus.internal` cannot be excluded: under RFC 5280 excluding a name excludes every name beneath it. The apex is protected another way. ExOS refuses preview leases for the apex and for the control names, and the gateway's SNI split never passes those names to the ingress, so a certificate for them from the intermediate is never presented to a client.
- ExOS refuses an intermediate without name constraints, or one whose constraints fail to exclude a control subdomain.
- The key never leaves the appliance, and the appliance can never issue a certificate the Mac would accept for a control subdomain.

### 11. When ExOS core is down

- `forward_auth` failing to reach core counts as a refusal. The router answers every host with `503` and a typed `exos_unavailable` body. Docker and Incus clients show it as an error.
- A failure after admission is different: the receiver may have acted. The router answers `502` with `outcome_unknown` instead, and never sends a request twice.
- No route forwards without admission. A switched surface never falls back. Stage 3 retires the remaining direct Incus relay.
- Workloads keep running because Incus is independent of ExOS. Recovery is an appliance operation: a restart, a NixOS generation rollback, or the gateway's own root upgrade and rollback.
- **Upgrade inventory.** Macus's runtime upgrade compares Incus names before and after replacing the root, today through the 8443 Incus relay that this change retires. The Macus guest helper (`nix/modules/vz-guest.nix`) gains a read-only endpoint on its host-only port that returns project, instance, volume, network and profile names only and accepts no other request. It reads no workload contents and changes nothing, so the check still works when ExOS is the broken part.

## Risks

- **Caddy behaviour** with Docker hijack, streamed bodies and long-lived Incus WebSockets must be qualified on the appliance before relying on it (task 1.1).
- **Admission latency** adds one local round trip per request. Measure it (task 1.2). Most Docker and Incus calls are short, so it matters for chatty clients.
- **ExOS on the critical path** for the owner's daily `docker` and `incus` use. Stages switch over one at a time, and gateways keep their current path until each stage passes hardware acceptance.
- **Trust migration** from Macus's store to ExOS must not lock the owner out. Import existing fingerprints before switching `/1.0`.

## Migration

Stages match the Macus change `route-workloads-through-exos`:

1. Agent operations and live workload Channels through ExOS.
2. Docker through `exos-containers-gateway`.
3. Native `/1.0` through `exos-incus-gateway`, then removal of the gateway's direct Incus path.

Enable each stage by its NixOS option on isolated state and qualify it before removing the previous implementation for that surface. A failed candidate leaves the previously accepted configuration intact. Rollback is an explicit deployment operation. It cannot redirect a request or give agents access to the owner's unswitched routes.

Repeat the previous outage checks at each stage. Stage 1 exercises the apex, workload feeds and governed create with start. Stage 2 adds the Docker host. Stage 3 adds the native Incus host and qualifies the complete appliance against a broken release. Keep the named native CLI read and its routed journal evidence in stage 3. An observed owner lifecycle event alone cannot prove admission.

## Open Questions

- Whether `exos-router` uses systemd socket activation, so its socket exists before Caddy is ready.
- Opsmaru's transport to the router: terminating TLS on the host or tunnelling over its connector.
