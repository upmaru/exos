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

- One assertion format that Macus's server, Opsmaru and ExOS (all Elixir) implement identically without a shared library.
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

A verifier checks the signature over the received bytes, so it never re-serializes to verify. It also decodes the payload, re-encodes it canonically and requires the same bytes. That refuses duplicate keys, alternative number forms and whitespace, so one assertion has exactly one byte string and its SHA-256 identifies it in the journal.

**Why JSON and not deterministic CBOR.** Swift Foundation and Elixir's Jason handle JSON natively; deterministic CBOR (RFC 8949 §4.2) would need a CBOR library on both sides. The assertion travels in an HTTP header, so CBOR's size advantage is irrelevant once base64 encoded. JSON is readable in `curl -v` and in journal metadata. Excluding floats removes the hard part of RFC 8785: Swift's `JSONEncoder` with `.sortedKeys` and `.withoutEscapingSlashes` and integer fields already produces this form for ASCII strings, and the round-trip check catches any difference.

**Why not JWS or JWT.** A JOSE header invites algorithm negotiation and `alg` confusion, and JWT claim names (`exp` in seconds) don't fit a millisecond deadline or the request binding. This envelope fixes one algorithm per version, so the version prefix is the only negotiation.

**Why ML-DSA-65.** It is the NIST post-quantum signature standard (FIPS 204) at security category 3, and Erlang's `:crypto` provides it from OTP 28.1 when built against OpenSSL 3.5. Every signer and verifier is an Elixir service that runs that runtime (`adopt-post-quantum-crypto`), so no peer needs a classical signature. Ed25519 would be smaller, but it is not post-quantum. A composite Ed25519 + ML-DSA signature would add a second algorithm with no peer that needs it. Signers may use hedged (randomized) signing. Verifiers check fixed signatures, so the test vectors stay stable. `v1` has not shipped, so it switches algorithm without a version bump.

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
- **Replay window.** ExOS stores `(gateway, id)` with `deadline + skew` in the replay table, in the same transaction as the `routed_request` journal entry. The unique key makes a second use fail, and a row is pruned only after its expiry has passed, when the expiry check alone refuses the assertion. The table is in the SQLite database, so a restart does not reopen the window.
- **Clock regression.** If the clock moves backwards, pruned IDs could become fresh again. The journal's latest `recorded_at` is a persisted high-water mark: while `now` is more than the skew behind it, admission answers `503 clock_unreliable` and admits nothing.

### 6. Bodies: inline digest or streamed trailer

- **Inline.** `body` is `{"length": n, "sha256": hex}` with `n` at most 4 MiB (4,194,304). A request without a body uses length 0 and the SHA-256 of the empty string. The receiver requires `content-length` equal to `n`, no chunked framing, and the received bytes' SHA-256 equal to `sha256` before acting.
- **Streamed.** `body` is `{"streamed": true}`. The gateway forwards chunked bytes as they arrive and ends with three trailers:

  ```text
  exos-body-sha256:    lowercase hex SHA-256 of the bytes sent
  exos-body-length:    decimal byte count
  exos-body-signature: base64url(ML-DSA-65(same key as the assertion,
                         "exos-body/1" || 0x00 || id || 0x00 || length || 0x00 || sha256))
  ```

  The receiver stages the bytes, hashes them as they arrive and commits only when all three trailers are present, the signature verifies under the assertion's key and the digest and length match what it received.
- Admission sees no body, because `forward_auth` sends none. It validates the body descriptor, and the provider or context controller that receives the body enforces it. Body verification is outside this first slice because no receiver exists yet.

### 7. Host and route scopes

The seed's `domain` (on Macus, `macus.internal`) defines the hosts:

| Host | Requires |
| --- | --- |
| `incus.<domain>` | scope `incus.native` |
| `docker.<domain>` | scope `docker.engine` |
| `<domain>` | a path whose first segment names an ExOS context: `activity`, `catalog`, `executions`, `ingress`, `journal`, `policy`, `socket`, `workloads` |
| anything else | refused, `host_not_routed` |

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
10. host and route (`403 host_not_routed`, `404 unknown_route`), then scope (`403 scope_missing` with the scope);
11. in one transaction: claim `(gateway, id)` (`401 assertion_replayed`) and append the `routed_request` entry (`503 journal_unavailable` on any failure).

**Fail closed means a refused request never appears as routed.** All journal writes go through one writer process. A caller that stops waiting refuses its request, so the job it abandoned must not commit later. Each job therefore carries two monotonic deadlines derived from the caller's call timeout (5 s): a start deadline (4 s), after which a job still queued, for example behind a slow write, is skipped and answered `journal_unavailable`; and a commit deadline halfway between the two (4.5 s), at which a job that started in time but is still running rolls back instead of committing. The call timeout is strictly longer than both, so any job that commits replies while its caller is still waiting, and the caller acts on the outcome it observes.

From step 5 on, the gateway is authenticated, so a refusal other than `clock_unreliable` (which would append out of order) and `journal_unavailable` is journaled as a `refusal` entry with the code, gateway, key ID, assertion ID, principal, method, host and path, and no body. A refusal is returned even if that append fails. Refusals before step 5 are not journaled, so an unauthenticated peer cannot fill the journal.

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
- **Swift canonical JSON.** `JSONEncoder` escapes `/` unless `.withoutEscapingSlashes` is set. The round-trip check refuses the difference, and a shared test vector in both repositories keeps them aligned (task 1.3).
- **SQLite on the admission path.** Each admitted request costs one write transaction. #11 task 1.2 measures it on the VZ appliance.

## Migration

The VZ appliance gets admission before Macus switches any surface. Macus's first stage (agent operations and live data) is the first signer. Until then nothing calls `/admission`, and the router module does not exist yet.

## Open Questions

- Should a later version add a signed key-rotation route (`PUT /policy/gateway-keys` under an assertion from the current key), so rotation does not wait for a seed change?
- Should the inline body bound be lower than 4 MiB on a Raspberry Pi?
- Should ExOS's own policy, and not only the gateway's scopes, decide which principals may hold `incus.native` and `docker.engine`, for example through #5's baseline owner principals?
