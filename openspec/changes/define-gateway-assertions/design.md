# Design

## Context

ExOS accepts requests only from gateways (upmaru/exos#10). On the Macus VZ appliance, the first target, the path is:

```text
client ─TLS/Unix─▶ Macus gateway (authenticates, signs exos-assertion/1)
   ─exos.sock─▶ vsock 8446 ─▶ exos-router (/run/exos-router/router.sock)
        forward_auth ─▶ ExOS core GET /admission on /run/exos/http.sock
        then ─▶ incus.<domain> │ docker.<domain> │ ExOS Phoenix
```

Caddy's `forward_auth` sends ExOS a `GET` carrying the original request's headers plus `X-Forwarded-Method`, `X-Forwarded-Host` and `X-Forwarded-Uri`. It sends no body. A 2xx answer lets the router forward the request with the response headers it is configured to copy. Anything else is returned to the client.

## Goals

- One assertion format that Macus's server, Opsmaru and ExOS can implement independently using the same cryptographic primitive.
- Admission that can be verified from what `forward_auth` delivers, with body integrity checked by whoever receives the body.
- Replay protection that survives an ExOS restart.
- Typed refusals that a gateway can map to its own protocol's error shape.

## Non-Goals

- Authenticating people or agents. That is the gateway's job.
- Policy evaluation for ExOS context routes (`/catalog`, `/executions` and so on). Admission routes the request to the context, and the context evaluates policy.
- The trust store for native Incus and Docker client certificates. Admission carries the fingerprint, and `add-routed-workload-providers` decides trust.
- Content sealing and checkpoints (`add-execution-journal`).

## Decisions

### 1. Canonical JSON payload with ML-DSA-65 over the exact bytes

The payload is a JSON object in a strict subset of RFC 8785 (JSON Canonicalization Scheme):

- object keys sorted by byte order (every key is ASCII), no insignificant whitespace;
- values are strings, integers from 0 to 2^53−1 written without sign, fraction or exponent, arrays of strings, the literal `true`, or nested objects of the same kinds;
- no floats and no `null`: an absent optional field is omitted;
- strings are UTF-8, escaping only `"` as `\"`, `\` as `\\`, and U+0000–U+001F as `\b`, `\t`, `\n`, `\f`, `\r` or `\u00xx` with lowercase hex.

The signature covers the exact payload bytes that were sent, prefixed for domain separation:

```text
message   = "exos-assertion/1" || 0x00 || payload
signature = ML-DSA-65(gateway private key, message)      ; 3,309 bytes, FIPS 204, empty context
header    = "exos-assertion: v1." base64url(payload) "." base64url(signature)
```

base64url is RFC 4648 §5 without padding. The whole header value is at most 20,480 bytes:

- the signature alone is 4,412 characters of base64url;
- a payload with an 8,192-byte path still fits.

The router, core (Bandit) and every Cowboy provider accept a header value of that size. That is above Cowboy's default of 4,096 bytes, so each provider raises `max_header_value_length`.

A verifier checks the signature over the received bytes, so it never re-serializes to verify. It also decodes the payload, re-encodes it canonically and requires the same bytes. That refuses duplicate keys, alternative number forms and whitespace, so one payload has exactly one byte string. The journal identifies an assertion by the SHA-256 of the complete header value.

**Canonical JSON.** The Elixir services already use Jason. Restricting numbers to integers simplifies canonical encoding, and the verifier rejects any payload that fails the byte-for-byte round trip.

**Why not JWS or JWT.** A JOSE header invites algorithm negotiation and `alg` confusion, and JWT claim names (`exp` in seconds) don't fit a millisecond deadline or the request binding. This envelope fixes one algorithm per version, so the version prefix is the only negotiation.

**ML-DSA-65.** ExOS uses the standalone `Teals.MLDSA65` API from Teals 0.3.0 for pure FIPS 204 signatures with an empty context. This works on OTP 27 independently of TLS negotiation. The gateway owns its private key and supplies the exact domain-separated bytes. ExOS loads only public keys on the appliance. A missing native verifier fails closed with `503 keys_unavailable`. There is no Ed25519 fallback. Signatures may be randomized, so peers verify the shared signatures and compare canonical payloads.

### 2. Fields

| Field | Type | Meaning | Source proposals |
| --- | --- | --- | --- |
| `gateway` | identifier | Gateway ID from the seed, e.g. `macus` | #11 |
| `key_id` | identifier | Which of the gateway's keys signed | #11, macus#86 rotation |
| `id` | 16–128 chars `[A-Za-z0-9_-]` | Unique assertion ID. Recommended: 128 random bits in base64url | all |
| `audience` | identifier | The ExOS host ID from the seed | #5 |
| `issued_at` | integer, Unix ms | When the gateway signed | — |
| `deadline` | integer, Unix ms | Admission deadline, at most the caller's remaining budget | all |
| `principal` | `[A-Za-z0-9._:@/+-]{1,256}` | Principal the gateway authenticated | all |
| `scopes` | array of `[a-z0-9_-]+(\.[a-z0-9_-]+)*`, sorted, unique, at most 64 | Scopes the gateway grants the principal | all |
| `target` | identifier | Execution target on the host | #10, #5 |
| `method` | uppercase token | HTTP method, or `JOIN` for a channel join | all |
| `host` | lowercase host[:port] | Request host | #11, macus#86 |
| `path` | origin-form, starts with `/`, at most 8192 bytes | Path and query exactly as sent | #11, macus#86 (#10 "resource") |
| `headers_sha256` | 64 lowercase hex | Digest of the covered headers (decision 4) | #11, macus#86 (#10 "request digest") |
| `body` | object | `{"length": n, "sha256": hex}` or `{"streamed": true}` (decision 6) | #11, macus#86, #5 |
| `tls_client_sha256` | 64 lowercase hex, optional | SHA-256 of the client certificate's DER | #11, macus#86 |
| `api_version` | identifier, optional | Execution API version selected from `GET /catalog` | #5 |
| `generation` | integer, optional | Enrollment generation in `enrolled` mode | #5 |

Identifiers match `[A-Za-z0-9._:-]{1,128}`. Unknown fields are refused: a new field needs a new version, so a verifier never silently ignores something a signer meant to bind.

**Reconciliation.** #5's submission bindings (operation, contract version, dispatch ID) are fields of the `POST /executions` body, so the inline body digest binds them without separate assertion fields, and a redelivery with a fresh assertion and the same body keeps the same dispatch ID. #10's "resource" is `path`, and its "request digest" is the headers digest plus the body binding. `generation` is carried and journaled now. Its enforcement belongs to `enrolled` mode in #5.

### 3. Keys from the appliance seed, rotated by key ID

Each `public_key` encodes the raw 1,952-byte ML-DSA-65 public key from [FIPS 204, Table 2](https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.204.pdf#page=26) as 2,603 unpadded base64url characters. Macus and Opsmaru encode the public key directly, without a PEM or DER wrapper.

The seed is a JSON file that the appliance provisioner writes outside the Nix store. On the VZ appliance Macus writes it; on an Opsmaru host the enrollment does. The NixOS module passes it to the service with systemd `LoadCredential=`, so the ExOS account reads it without access to the seed's directory.

```json
{
  "version": 1,
  "host_id": "exos-vz-1",
  "domain": "macus.internal",
  "targets": ["exos-vz-1"],
  "gateways": [
    {
      "id": "macus",
      "keys": [
        { "key_id": "2026-12-a", "public_key": "<unpadded base64url of the old 1952-byte ML-DSA-65 public key>", "not_after": 1798761600000 },
        { "key_id": "2027-06-a", "public_key": "<unpadded base64url of the new 1952-byte ML-DSA-65 public key>", "not_before": 1796083200000 }
      ]
    }
  ]
}
```

- A key is looked up by `(gateway, key_id)` and is valid when `not_before <= issued_at <= not_after` (each optional).
- **Rotation.** The gateway adds a new key ID to the seed while the old key is still valid, switches its signer to the new key, then removes the old key or lets its `not_after` pass. Removing a key ID revokes it as soon as ExOS reloads the seed.
- A missing or unreadable seed, or one that fails validation, leaves the host with no keys. ExOS still starts, so operator recovery works, and admission answers `503 keys_unavailable`.
- The private key never reaches the appliance. On Macus it stays owner-private on the Mac.
- macus#86 asks whether the next key arrives through a route authenticated by the current key or in a new seed at upgrade. This change uses the seed only. A signed rotation route is an open question below.

### 4. The headers digest

The digest covers headers that change what a receiver does with a request but are not hop-by-hop or rewritten by proxies:

- exact names: `content-encoding`, `content-type`, `if-match`, `if-modified-since`, `if-none-match`, `if-range`, `if-unmodified-since`, `range`, `sec-websocket-protocol`, `upgrade`, `x-registry-auth`, `x-registry-config`;
- every header whose name starts with `x-incus-` (file push mode, owner and write mode; image upload properties) or `x-docker-` (BuildKit session headers).

`content-length` and `transfer-encoding` are excluded because proxies rewrite framing; the body binding (decision 6) covers them at the receiver. `exos-*` headers, `authorization`, cookies and `x-forwarded-*` are excluded: the gateway strips client copies of `exos-*` and credentials, and the router sets the forwarded headers.

Canonical form:

1. Lowercase every header name and keep only covered names.
2. For each name, join its values in received order with `,` after trimming spaces and tabs at both ends of each value.
3. Emit one line `name ":" value "\n"` per name, sorted by name in byte order.
4. `headers_sha256` is the lowercase hex SHA-256 of the concatenated lines. With no covered headers it is the SHA-256 of the empty string.

### 5. Freshness, clock skew and the replay window

- **Lifetime.** `deadline - issued_at` must be greater than 0 and at most 300,000 ms. A request is admitted at its start, so a long `docker build` needs only a short assertion. An upgraded stream's lifetime is bounded by revocation, not by the deadline.
- **Skew.** 30,000 ms. ExOS refuses `issued_at > now + skew` as not yet valid and `now > deadline + skew` as expired. The VZ guest takes its clock from the Mac; a Pi without a real-time clock may be far off until NTP syncs, which this refuses rather than trusts.
- **Replay window.** ExOS stores `(gateway, id)` with `deadline + skew` in the replay table, in the same transaction as the `routed_request` journal entry. The unique key makes a second use fail, and a row is pruned only when its expiry is strictly earlier than `now - skew`. This retains the claim through any backward adjustment the high-water check can accept. The table is in the SQLite database, so a restart does not reopen the window.
- **Clock regression.** If the clock moves backwards, pruned IDs could become fresh again. The journal's latest `recorded_at` is a persisted high-water mark: while `now` is more than the skew behind it, admission answers `503 clock_unreliable` and admits nothing.

### 6. Bodies: inline digest or streamed end record

- **Inline.** `body` is `{"length": n, "sha256": hex}` with `n` at most 4 MiB (4,194,304). A request without a body uses length 0 and the SHA-256 of the empty string. The receiver requires `content-length` equal to `n`, no chunked framing, and the received bytes' SHA-256 equal to `sha256` before acting.
- **Streamed.** `body` is `{"streamed": true}`. The gateway forwards chunked bytes as they arrive and ends the body with one end record, always the last 3,365 bytes:

  | Bytes | Content |
  | --- | --- |
  | 16 | `exos-body-end/1` and a zero byte |
  | 8 | length of the body before the record, unsigned big-endian |
  | 32 | SHA-256 of the body before the record |
  | 3,309 | ML-DSA-65 signature with the assertion's key over `"exos-body/1" \|\| 0x00 \|\| id \|\| 0x00 \|\| length \|\| 0x00 \|\| sha256`, with a decimal length and a lowercase hex digest |

  The receiver holds back the last 3,365 bytes while it stages and hashes the rest. It commits only when the request framing is complete, the held bytes are a record, its length and digest match what was staged and the signature verifies. The record never reaches the staged file or the workload API.
- **Old and new forms fail closed.** The signed message is the one the trailers used, so only its place changes. A receiver of this form finds no record in a body signed with trailers and refuses it with `body_integrity`.

**Why not trailers.** The first version of this contract sent the length, digest and signature as HTTP trailers. They do not survive the packaged Caddy 2.11.7 ([results](../add-routed-workload-providers/evidence/task-1.1-signed-uploads.md), upmaru/exos#71). Go's HTTP/1.1 server limits the whole trailer section to a buffer of about 4 KiB, and one signature is 4,412 characters. Caddy also forwards the trailer names without their values. A larger limit would fix only the first.

**Alternatives considered:**

| | Through any HTTP proxy | One request, one admission | Cost |
| --- | --- | --- | --- |
| End record in the body (chosen) | yes, it is body bytes | yes | every streamed receiver must remove it, so the provider kit does |
| Signature split over several trailers | no: the limit covers the whole section and the values are dropped | yes | none of it arrives |
| A second, finalizing request | yes | no: two assertions and two journal entries for one effect | staged bytes need an owner and an expiry between requests. `docker build` and image load answer the upload itself, so the response would have to wait for another request. Either reply can be lost |

A receiver that forgets to remove the record would pass 3,365 extra bytes on. The body reader in the provider kit is therefore the only way a provider gets a streamed body, and it returns nothing before the record verifies.

**The key comes from core with each upload.** A provider needs the gateway's public key to verify the record. Core has just verified the assertion with that key, so it adds the key to the admission answer of a streamed body, and the router passes it on like the principal. The provider trusts it as it trusts the principal: only core and the router can open its socket. It also verifies the assertion with the key, so a key and an assertion that do not belong together are refused. The header has 2,603 characters and is sent only when it is needed.

*Rejected: the seed as a credential of every provider.* Admission would not change. But a provider reads a credential only when it starts, so each provider would have to be restarted to withdraw a key, and until then it would accept a key that core refuses. Revocation now happens in one place. A key withdrawn while an upload is on its way still verifies that upload, which was admitted before.

**The header limits hold it.** The key does not pass the router's 64 KiB limit for requests, because it arrives in core's answer, where Caddy allows 10 MiB. Cowboy limits each value, which is 20,481 bytes in the kit, and the number of headers to 100. It has no limit for their sum.

**Where the kit checks.** Workload libraries read a body through Cowboy or Plug themselves, so the check sits in front of both. A Cowboy stream handler takes the body, and the request process, which runs the library, starts only when the record has verified. The body then has a declared length, and the library reads it from the staged file with its usual calls. The staged file is deleted as soon as it is open, so a crash leaves nothing behind.

**Inline bodies are checked there too**, so that no provider can forget it and none has to be told. They wait in memory, at most 4 MiB for each connection, because a small body can hold a secret and must not be written to the disk in plain form. A routed request with a body and no assertion is refused. The requests of core under `/provider/` have no assertion and are not checked. Only a path without escapes and dots counts as one of them.

**One limit for all staged uploads.** The replay receipts and the stored outcomes are in the same directory. If uploads filled its disk, no submission could be recorded. The provider therefore counts the staged bytes of all uploads and refuses the one that would exceed the limit, while its bytes arrive. The room is free again when an upload is refused or interrupted, when its handler has read it to the end, and at the latest when its request ends. That is before the outcome of the request is stored, which may need the room on a full disk. Only an ordinary stop of the provider stores the outcomes first. The limit has no default. It is the value that turns uploads on, because only the operator knows the disk. It is not a reservation, so the disk must have that much room besides.

*Rejected: a floor of free space, as core has for its journal.* The kit would need a program or native code to measure it, and several uploads could pass the check together. *Rejected: a limit for each client.* One client with several uploads would still need the limit for all. The cost is that one client can take the whole limit and others are refused until it ends.

**An uncertain upload is never sent again.** A lost reply does not say whether the receiver committed, and the gateway may not see that it was lost: when a provider commits and its connection then fails, Caddy answers a complete `502`. The gateway therefore reports a missing response, a `502` or a `504` after any body byte as an unknown outcome and does not resend. Neither the router nor the provider kit retries.

**Unavailable until verified.** Bodies above 4 MiB or of unknown length stay unavailable through ExOS until the packaged router and a verifying provider have passed upmaru/exos#71. Until then admission refuses `{"streamed": true}` for every host with `403 body_integrity`, after the scope check, so no router or provider can receive one. A gateway must not move a surface that needs such uploads to ExOS before then. The router and the kit have [passed](implementation.md#cross-repository-checks) with a test provider. Each real provider needs a check of its own.

**The limit of a provider is the switch.** `services.exos.providers.<id>.uploadMiB` is off by default. One value sets the provider's limit and makes admission accept streamed bodies, so the two cannot disagree. Admission does not look at which provider has a limit. One without a limit refuses the body itself, at the cost of an admission in the journal. The host refuses a limit for an enabled provider whose package does not say that it reads one, because the limit would do nothing except make admission accept such bodies. A disabled provider is not checked, because its limit has no effect on admission.

- Admission sees no body because `forward_auth` sends none. It validates the descriptor. The core receiver checks inline execution bodies before JSON parsing. Providers must verify staged streams before committing any effect.

### 7. Host and route scopes

The seed's `domain` (on Macus, `macus.internal`) defines the hosts:

| Host | Requires |
| --- | --- |
| `incus.<domain>` | scope `incus.native` |
| `docker.<domain>` | scope `docker.engine` |
| `<domain>` | a path whose first segment names an ExOS context: `activity`, `catalog`, `executions`, `ingress`, `journal`, `policy`, `socket`, `workloads` |
| anything else | refused, `host_not_routed` |

`/provider/` is refused with `unknown_route` on all of them. The router and core reach a provider through the same socket, and the provider kit cannot tell them apart, so a missing router rule would otherwise expose the provider protocol to any holder of the host's scope. Core compares the path as sent and as Cowboy resolves it.

ExOS context routes need no host-level scope at admission, because the context evaluates the principal's policy grants per operation. A path on `<domain>` outside the contexts, including `/admission` itself and Incus or Docker paths such as `/1.0`, is refused with `unknown_route`, so Phoenix never serves a workload protocol. The provider table becomes data contributed by the enabled provider modules in the router slice. #11's "every other host goes to ExOS" is narrowed: unknown labels are refused instead of forwarded.

### 8. Admission order, response and journal

`GET /admission` evaluates in this order, so each refusal is predictable:

1. keys loaded (`503 keys_unavailable`);
2. `X-Forwarded-Method`, `X-Forwarded-Host` and `X-Forwarded-Uri` present (`400 forwarded_request_invalid`);
3. header present (`401 assertion_missing`), then parsed, canonical and schema-valid (`401 assertion_malformed`);
4. key known and valid at `issued_at` (`401 unknown_key`), then signature (`401 signature_invalid`);
5. audience (`401 wrong_audience`);
6. clock not behind the journal (`503 clock_unreliable`);
7. lifetime (`401 assertion_lifetime_invalid`), not yet valid (`401 assertion_not_yet_valid`), expired (`401 assertion_expired`);
8. method, host, path and headers against the forwarded request (`403 request_mismatch` with the field);
9. target among the seed's targets (`403 wrong_target`);
10. host and route (`403 host_not_routed`, `404 unknown_route`), then scope (`403 scope_missing` with the scope), then a streamed body (`403 body_integrity`), then, for a provider request that changes something, a reader key (`503 reader_key_unavailable`);
11. in one transaction: claim `(gateway, id)` (`401 assertion_replayed`) and append the `routed_request` entry (`503 journal_unavailable` on any failure).

**A caller timeout must not turn a successful commit into a refusal.** One writer serializes journal writes. It skips jobs still queued after 4 s and rolls back work that misses the 4.5 s commit decision deadline or whose caller has exited before the decision. At 5 s the caller can cancel a pending job. Cancellation and permission to commit compete for the same atomic flag, so only one can succeed. If the writer has claimed permission, the caller waits for SQLite's result even after 5 s. A client disconnect or process crash during commit can still leave the client uncertain about delivery.

From step 5 on, the gateway is authenticated, so a refusal other than `clock_unreliable` (which would append out of order) and `journal_unavailable` is journaled as a `refusal` entry with the code, gateway, key ID, assertion ID, principal, method, host and path, and no body. A refusal is returned even if that append fails. Refusals before step 5 are not journaled, so an unauthenticated peer cannot fill the journal.

**Queries of provider requests are not recorded.** Metadata is readable by an operator without `journal.content.read`, and Incus and Docker put secrets in queries: operation WebSocket and image secrets, and `docker build` arguments. The entry holds the path up to `?` and `query_omitted`. Context requests keep theirs, such as `/journal?after=17`, because ExOS defines those routes and none takes a secret. A request that names no context, for example Incus paths on the apex, counts as a provider request. For a request that changes something, `add-routed-workload-providers` (design section 8, task 2.5) keeps the query as sealed content and leaves out the digest of a short body.

**Refusals are bounded per assertion.** Without a bound, replaying one captured assertion (expired, replayed, bound to another request) would add an entry per attempt. ExOS journals at most one `refusal` per `(gateway, assertion ID, code)`: in the same writer transaction that would append it, it looks for an existing refusal with that gateway and the same `assertion_id` and `code` in its metadata, through a partial expression index on `journal_entries`, and appends nothing if one exists. The first sighting of each failure is journaled, later attempts are only refused, and one signed assertion can add at most one entry per refusal code however often or late it is replayed. The journal stays the only record, so no claim table, pruning or clock reasoning is needed, and the hash chain is unchanged. Distinct assertions can each add entries, but only a gateway holding a seed key can mint them. Retention (#9 task 5.2) must keep the earliest refusal per key, or carry its key forward, to preserve the bound.

On success ExOS answers `204` with headers the router copies onto the forwarded request:

| Header | Value |
| --- | --- |
| `exos-principal` | principal |
| `exos-gateway` | gateway ID |
| `exos-scopes` | scopes separated by single spaces |
| `exos-target` | target |
| `exos-assertion-id` | `id` |
| `exos-journal-sequence` | sequence of the `routed_request` entry |
| `exos-client-sha256` | `tls_client_sha256`, when present |
| `exos-gateway-key` | for a streamed body only: the raw public key that verified the assertion, in unpadded base64url (decision 6) |

Errors are `application/json`:

```json
{ "error": { "code": "request_mismatch", "message": "the assertion is bound to a different path", "retryable": false, "field": "path" } }
```

`field` appears only on `request_mismatch` and `scope` only on `scope_missing`. 401 answers carry `www-authenticate: exos-assertion`. `exos_unavailable` remains the router's code when core cannot be reached.

### 9. Channel joins

A Phoenix Channel join carries an `assertion` in its payload in the same envelope, with method `JOIN`, the endpoint's host, and path `/<topic>`, followed by `?after=<cursor>` when resuming. `headers_sha256` is the empty digest and `body` is `{"length": 0, "sha256": <empty digest>}`. The socket upgrade itself is admitted like any request. ExOS refuses a join whose assertion fails any check above and closes the channel at the assertion's deadline unless the gateway sends a fresh one.

### 10. Primary keys

Owner decision, 2026-12-11. Every exOS table has a UUIDv7 `id` primary key, stored as TEXT. Schemas `use ExOS.Schema`, which sets `@primary_key {:id, ExOS.UUIDv7, autogenerate: true}` and `@foreign_key_type ExOS.UUIDv7`. Table names are Ecto's snake_case plurals and foreign keys are `<assoc>_id`. Natural identifiers (certificate fingerprints, provider IDs, key IDs, policy revision numbers, checkpoint sequences) are unique indexes, not primary keys.

- **Not enumerable.** IDs appear in API paths (`/executions/{id}`) and channel topics (`executions:{id}`). Sequential integers there would let a caller guess other IDs and read the host's volume from them. 74 random bits per millisecond prevent both.
- **Generated before insert.** A controller can name the row, its journal metadata and its channel topic before the transaction commits, without a round trip for the ID.
- **Append-mostly indexes.** The 48-bit millisecond prefix makes new keys sort after older ones, so SQLite's B-tree inserts land at the right edge instead of at random pages. A random v4 UUID would not.
- **`ExOS.UUIDv7`, not `:binary_id`.** Ecto passes `:binary_id` primary keys to the adapter to generate, and ecto_sqlite3 generates version 4 UUIDs. The exOS type reports `:string` (TEXT) to Ecto and generates v7 itself from `:crypto.strong_rand_bytes/1`. It adds no dependency. Casting accepts only version 7 UUIDs with the RFC variant and normalizes them to the canonical lowercase hyphenated form, so a malformed path ID is refused before it reaches a query.

There are two exceptions:

- **`journal_entries`** keeps the integer `sequence`. The single writer assigns it gap-free, the hash chain links entries by it, and journal reads and channel joins resume with an `after=` cursor over it.
- **`assertion_uses`** keeps its composite key `(gateway, assertion_id)`. The key is what makes a replay fail, and rows are pruned once they expire.

## Risks

- **Caddy `forward_auth` details.** Admission depends on Caddy passing the original headers and the three `X-Forwarded-*` values. `add-routed-workload-providers` task 1.1 qualifies this. A gap means the router config must copy the values explicitly.
- **A compromised gateway key** can assert any principal and scope the gateway may grant until it is removed from the seed. The restricted provider credentials remain the backstop.
- **Digests confirm guesses.** `assertion_sha256` covers the complete header value, signature included, so that it does not confirm a guess at an omitted query.
- **Signer interoperability.** The shared [OpenSSL test vector](../../../test/fixtures/gateway-assertion-v1.json) covers the seed, canonical payload, header digest, detached signatures and negative cases. Its synthetic private key is public test data. Never provision it on an appliance.
- **SQLite on the admission path.** Each admitted request costs one write transaction. #11 task 1.2 measures it on the VZ appliance.

## Migration

The VZ appliance gets admission before Macus switches any surface. Qualify a signed request and a refused replay for each host as its route is enabled. Start with the apex in stage 1, add Docker in stage 2 and native Incus in stage 3. Keep the admission sequences for all three. A signature fixture or a request to the apex cannot qualify another host.

## Open Questions

- Should a later version add a signed key-rotation route (`PUT /policy/gateway-keys` under an assertion from the current key), so rotation does not wait for a seed change?
- Should the inline body bound be lower than 4 MiB on a Raspberry Pi?
- Should ExOS's own policy, and not only the gateway's scopes, decide which principals may hold `incus.native` and `docker.engine`, for example through #5's baseline owner principals?
