# gateway assertions

## Purpose

Defines `exos-assertion/1`, the signed statement a gateway attaches to every request it forwards to ExOS, how ExOS verifies it and binds it to the request, and how `GET /admission` admits and journals routed requests.

## ADDED Requirements

### Requirement: Assertion envelope and canonical encoding

A gateway SHALL send each assertion in one `exos-assertion` header of the form `v1.<payload>.<signature>`, where both parts are base64url without padding and the whole value is at most 20,480 bytes. The payload SHALL be a JSON object in canonical form: keys sorted by byte order, no insignificant whitespace, only strings, unsigned integers up to 2^53−1, arrays of strings, `true` and nested objects, and only `"`, `\` and U+0000–U+001F escaped, the last as `\b`, `\t`, `\n`, `\f`, `\r` or lowercase `\u00xx`. ExOS SHALL refuse a value with another prefix, invalid base64url, more than 20,480 bytes, invalid JSON, a payload that does not re-encode to identical bytes, a missing required field, an unknown field or a field outside its grammar, with `401 assertion_malformed`.

#### Scenario: Well-formed assertion

- **WHEN** a gateway sends `exos-assertion: v1.<payload>.<signature>` whose payload is canonical JSON with every required field
- **THEN** ExOS proceeds to verify the signature

#### Scenario: Duplicate key in the payload

- **WHEN** the payload contains the key `principal` twice with different values
- **THEN** ExOS refuses it with `401 assertion_malformed`, because the decoded payload does not re-encode to the received bytes

#### Scenario: Non-canonical number or spacing

- **WHEN** the payload writes `deadline` as `1.7e12` or contains a space after a colon
- **THEN** ExOS refuses it with `401 assertion_malformed`

#### Scenario: Unknown field

- **WHEN** the payload contains a field `role` that version 1 does not define
- **THEN** ExOS refuses it with `401 assertion_malformed` rather than ignoring the field

#### Scenario: Missing header

- **WHEN** a forwarded request carries no `exos-assertion` header
- **THEN** ExOS refuses it with `401 assertion_missing` and returns no host data

### Requirement: Bound fields

The payload SHALL contain `gateway`, `key_id`, `id`, `audience`, `issued_at`, `deadline`, `principal`, `scopes`, `target`, `method`, `host`, `path`, `headers_sha256` and `body`, and MAY contain `tls_client_sha256`, `api_version` and `generation`. Times SHALL be Unix milliseconds. `scopes` SHALL be sorted and unique. `host` SHALL be lowercase. `path` SHALL be the request target in origin form, including its query exactly as sent. `body` SHALL be either `{"length": n, "sha256": hex}` with `n` at most 4,194,304, or `{"streamed": true}`.

#### Scenario: Unsorted scopes

- **WHEN** an assertion lists `scopes` as `["workloads.read", "docker.engine"]`
- **THEN** ExOS refuses it with `401 assertion_malformed`

#### Scenario: Oversized inline body

- **WHEN** an assertion declares an inline body of 8 MiB
- **THEN** ExOS refuses it with `401 assertion_malformed`, because larger bodies must be streamed

### Requirement: ML-DSA-65 signatures with provisioned gateway keys

Each `public_key` in the appliance seed SHALL be the canonical unpadded base64url encoding of the raw 1,952-byte ML-DSA-65 public key (FIPS 204). ExOS SHALL treat the seed as invalid if any key uses a different encoding or decodes to a different length.

ExOS SHALL verify the ML-DSA-65 (FIPS 204, empty context) signature over the bytes `exos-assertion/1`, a zero byte and the received payload, using the public key that the appliance seed provisions for the assertion's `gateway` and `key_id`. A key SHALL be usable only when `issued_at` lies within its optional `not_before` and `not_after`. ExOS SHALL refuse an unknown gateway, an unknown key ID or a key outside its validity with `401 unknown_key`, and a signature that does not verify with `401 signature_invalid`. When the seed is missing, unreadable or invalid, ExOS SHALL still start and SHALL answer every admission with `503 keys_unavailable`.

#### Scenario: Invalid public key during rotation

- **WHEN** a seed contains a valid ML-DSA-65 key and another `public_key` that uses padding or decodes to a 32-byte Ed25519 key
- **THEN** ExOS rejects the whole seed and answers admission with `503 keys_unavailable`

#### Scenario: Classical signature

- **WHEN** an assertion names a provisioned gateway and key ID but carries a 64-byte Ed25519 signature
- **THEN** ExOS refuses it with `401 signature_invalid` and journals nothing

#### Scenario: Forged assertion

- **WHEN** an assertion names the provisioned gateway and key ID but was signed with a different private key
- **THEN** ExOS refuses it with `401 signature_invalid` and journals nothing

#### Scenario: Altered payload

- **WHEN** a valid assertion's payload is changed to name another principal and re-encoded without re-signing
- **THEN** ExOS refuses it with `401 signature_invalid`

#### Scenario: Unknown key

- **WHEN** an assertion names a key ID that the seed does not provision for that gateway
- **THEN** ExOS refuses it with `401 unknown_key`

#### Scenario: Rotation overlap

- **WHEN** the seed provisions the old key with a `not_after` in the future and a new key, and the gateway signs with either
- **THEN** ExOS admits both until the old key's `not_after` passes, and afterwards refuses the old key with `401 unknown_key`

#### Scenario: No seed

- **WHEN** ExOS starts without a readable seed
- **THEN** the service runs and admission answers `503 keys_unavailable` with no host data

### Requirement: Audience and target

ExOS SHALL refuse an assertion whose `audience` is not the host ID in its seed with `401 wrong_audience`, and one whose `target` is not among the seed's targets with `403 wrong_target`.

#### Scenario: Assertion for another host

- **WHEN** Opsmaru signs an assertion for host A and it is presented to host B, which trusts the same gateway key
- **THEN** host B refuses it with `401 wrong_audience`

### Requirement: Freshness and clock skew

ExOS SHALL refuse an assertion whose `deadline` is not after `issued_at` or more than 300,000 ms after it with `401 assertion_lifetime_invalid`. With a skew tolerance of 30,000 ms, it SHALL refuse `issued_at` later than now plus the skew with `401 assertion_not_yet_valid` and a current time later than `deadline` plus the skew with `401 assertion_expired`. While the current time is more than the skew behind the latest journal entry's time, ExOS SHALL admit nothing and answer `503 clock_unreliable`.

#### Scenario: Expired assertion

- **WHEN** an assertion arrives 31 seconds after its deadline
- **THEN** ExOS refuses it with `401 assertion_expired`

#### Scenario: Within the skew

- **WHEN** an assertion arrives 10 seconds after its deadline, or with an `issued_at` 10 seconds in ExOS's future
- **THEN** ExOS accepts its freshness

#### Scenario: Future-dated assertion

- **WHEN** an assertion's `issued_at` is two minutes ahead of ExOS's clock
- **THEN** ExOS refuses it with `401 assertion_not_yet_valid`

#### Scenario: Excessive lifetime

- **WHEN** an assertion's deadline is ten minutes after its `issued_at`
- **THEN** ExOS refuses it with `401 assertion_lifetime_invalid`

#### Scenario: Clock moved backwards

- **WHEN** the host clock is set an hour behind the latest journal entry
- **THEN** admission answers `503 clock_unreliable` and admits nothing until the clock catches up

### Requirement: Persistent replay window

ExOS SHALL accept each `(gateway, id)` at most once. It SHALL record the pair with the assertion's deadline plus the skew in its Ecto repository, in the same transaction as the admission's journal entry, and SHALL prune a pair only after that time has passed. A second use SHALL be refused with `401 assertion_replayed`, including after ExOS restarts.

#### Scenario: Replayed assertion

- **WHEN** an assertion whose ID ExOS has already admitted arrives again within its deadline
- **THEN** ExOS refuses it with `401 assertion_replayed` and journals the refusal

#### Scenario: Replay after restart

- **WHEN** ExOS admits an assertion, restarts, and receives the same assertion again before its deadline
- **THEN** ExOS refuses it with `401 assertion_replayed`

#### Scenario: Concurrent duplicates

- **WHEN** the same assertion is presented on two connections at the same time
- **THEN** exactly one is admitted and the other is refused with `401 assertion_replayed`

### Requirement: Binding to the forwarded request

ExOS SHALL compare the assertion with the request the router forwards: `method` with `X-Forwarded-Method`, `host` with the lowercased `X-Forwarded-Host`, `path` byte for byte with `X-Forwarded-Uri`, and `headers_sha256` with the digest of the covered headers it received. The covered headers SHALL be `content-encoding`, `content-type`, `if-match`, `if-modified-since`, `if-none-match`, `if-range`, `if-unmodified-since`, `range`, `sec-websocket-protocol`, `upgrade`, `x-registry-auth`, `x-registry-config` and every header whose name starts with `x-incus-` or `x-docker-`. The digest SHALL be the lowercase hex SHA-256 of one line `name:value\n` per covered name present, sorted by lowercase name, where `value` joins that name's trimmed values in received order with `,`. A mismatch SHALL be refused with `403 request_mismatch` naming the field. A request without the three forwarded headers SHALL be refused with `400 forwarded_request_invalid`.

#### Scenario: Assertion bound to another request

- **WHEN** an assertion bound to `GET /1.0/instances` accompanies `DELETE /1.0/instances/web`
- **THEN** ExOS refuses it with `403 request_mismatch` for `method` and journals the refusal without request contents

#### Scenario: Changed precondition header

- **WHEN** an assertion was signed with `If-Match: "abc"` and the forwarded request carries `If-Match: "xyz"`
- **THEN** ExOS refuses it with `403 request_mismatch` for `headers`

#### Scenario: Header case and uncovered headers

- **WHEN** the forwarded request spells `Content-Type` in another case and carries extra `user-agent` and `x-forwarded-for` headers
- **THEN** the digest still matches and ExOS admits the request

#### Scenario: Query changed

- **WHEN** an assertion bound to `/containers/json?all=1` accompanies `/containers/json?all=0`
- **THEN** ExOS refuses it with `403 request_mismatch` for `path`

### Requirement: Host and route scopes

ExOS SHALL require scope `incus.native` for host `incus.<domain>` and `docker.engine` for `docker.<domain>`, where `<domain>` comes from the seed, and SHALL refuse a missing scope with `403 scope_missing` naming it. On host `<domain>` it SHALL admit only paths whose first segment names an ExOS context (`activity`, `catalog`, `executions`, `ingress`, `journal`, `policy`, `socket`, `workloads`) and SHALL leave per-operation authorization to that context; any other path, including `/admission` and Incus or Docker paths, SHALL be refused with `404 unknown_route`. On every routed host it SHALL also refuse with `404 unknown_route` a path whose first segment is `provider`, before or after percent-decoding and resolving dot segments, because `/provider/` is how ExOS core calls a provider. Any other host SHALL be refused with `403 host_not_routed`.

#### Scenario: Agent reaches for native Incus

- **WHEN** an agent principal's assertion with scopes `["catalog.read"]` arrives for `incus.macus.internal`
- **THEN** ExOS refuses it with `403 scope_missing` for `incus.native`

#### Scenario: Owner Docker request

- **WHEN** the owner's assertion with scope `docker.engine` arrives for `GET /containers/json` on `docker.macus.internal`
- **THEN** ExOS admits it

#### Scenario: Workload path on the ExOS host

- **WHEN** an assertion for `GET /1.0/instances` on `macus.internal` arrives
- **THEN** ExOS refuses it with `404 unknown_route`, because Phoenix serves no Incus routes

#### Scenario: Provider protocol on a provider host

- **WHEN** the owner's assertion with scope `docker.engine` arrives for `/provider/submissions`, `/%70rovider/submissions` or `/info/../provider/submissions` on `docker.macus.internal`
- **THEN** ExOS refuses each with `404 unknown_route`, even if the router did not

#### Scenario: Macus qualifies each host at cutover

- **WHEN** Macus qualifies the apex in stage 1, Docker in stage 2 or native Incus in stage 3 with a fresh, correctly scoped assertion for that host
- **THEN** the admission sequence identifies that host and replaying the same assertion within its validity window returns `401 assertion_replayed` without a second admission

#### Scenario: Unknown host label

- **WHEN** an assertion for `preview.macus.internal` arrives at admission
- **THEN** ExOS refuses it with `403 host_not_routed`

### Requirement: Admission journals before it answers

`GET /admission` SHALL ignore the forwarded `Accept` header and check the request in a fixed order: keys, forwarded headers, envelope, key and signature, audience, clock, freshness, binding, target, route and scope, streamed body, the reader key that a provider request needs if it changes something, and finally replay. It SHALL claim the assertion ID and append a `routed_request` journal entry with the gateway, key ID, assertion ID, principal, scopes, target, method, host, path, body descriptor and client fingerprint in one transaction (for a provider request, [`workload-providers`](../../../add-routed-workload-providers/specs/workload-providers/spec.md) limits the descriptor and seals some queries), and only then answer `204` with `exos-principal`, `exos-gateway`, `exos-scopes`, `exos-target`, `exos-assertion-id`, `exos-journal-sequence`, when present `exos-client-sha256`, and for a streamed body `exos-gateway-key`. If the transaction fails for any reason other than a replay, ExOS SHALL refuse with `503 journal_unavailable` and SHALL NOT consume the assertion ID. The writer SHALL roll back a pending write if its caller exits or cancels before the commit decision. Once the writer takes permission to commit, the caller SHALL wait for the result even if its timeout passes. Refusals after the signature verifies, other than `clock_unreliable` and `journal_unavailable`, SHALL be journaled as `refusal` entries without request bodies, at most once per `(gateway, assertion ID, code)`. Refusals before it SHALL NOT be journaled. For a request that no ExOS context serves, both kinds of entry SHALL hold the path without its query and say `query_omitted`, because Incus and Docker carry secrets and build arguments there. The query SHALL NOT appear in any other metadata, event or log.

Both kinds of entry SHALL hold the SHA-256 of the complete assertion header value, signature included, so that the entry still binds what it leaves out. ExOS SHALL NOT store the signature or a digest of the payload alone, because either would let a reader of the journal confirm a guess at the query.

#### Scenario: Valid owner request

- **WHEN** the gateway sends an owner's `docker ps` with a fresh assertion bound to `GET /containers/json` on `docker.macus.internal`
- **THEN** ExOS appends a `routed_request` entry and answers `204` with the verified principal and that entry's sequence

#### Scenario: Secret in a query

- **WHEN** ExOS admits or refuses a request for `/1.0/operations/6d1c/websocket?secret=abc` on `incus.macus.internal`
- **THEN** the entry holds the path `/1.0/operations/6d1c/websocket` with `query_omitted`, and `abc` is in no journal entry and no log line

#### Scenario: Guess at an omitted query

- **WHEN** a reader of the journal knows every other claim of such a request and guesses its query
- **THEN** no digest in the entry confirms the guess

#### Scenario: Journal cannot append

- **WHEN** the journal database refuses the admission's write
- **THEN** ExOS answers `503 journal_unavailable` with `retryable: true`, nothing is forwarded, and the same assertion is admitted if presented again before its deadline once the journal recovers

#### Scenario: Abandoned journal write

- **WHEN** the admission's journal write is still queued behind a slow write when its start deadline passes, or has yet to take permission to commit at its decision deadline
- **THEN** ExOS answers `503 journal_unavailable`, and neither the `routed_request` entry nor the replay claim is committed later

#### Scenario: Slow SQLite commit

- **WHEN** the writer takes permission to commit before its deadline and SQLite completes the commit successfully after the caller timeout
- **THEN** admission waits for completion and answers `204` with the committed journal sequence

#### Scenario: Repeated refusals of one assertion are journaled once

- **WHEN** a captured assertion is presented again many times after it expired, or after it was admitted
- **THEN** every attempt is refused, and the journal holds one `assertion_expired` or one `assertion_replayed` refusal for that assertion

#### Scenario: Unauthenticated noise

- **WHEN** a peer on the private socket sends many requests with malformed or forged assertions
- **THEN** each is refused and none appends a journal entry

### Requirement: Body binding and signed end record

A receiver of a request body SHALL enforce the assertion's `body` before committing any effect. For an inline body it SHALL require `content-length` equal to `length`, no chunked framing and a received SHA-256 equal to `sha256`.

For `{"streamed": true}` the gateway SHALL append one end record of exactly 3,365 bytes to the body: `exos-body-end/1` and a zero byte, the length of the preceding bytes as an unsigned 64-bit big-endian integer, their 32-byte SHA-256, and a 3,309-byte ML-DSA-65 signature. The signature SHALL be made with the assertion's key over `exos-body/1`, a zero byte, the assertion `id`, a zero byte, the decimal length, a zero byte and the lowercase hex digest. The receiver SHALL stage the bytes before the record and commit only when the request framing is complete, the last 3,365 bytes are such a record, its length and digest match the staged bytes, and its signature verifies. Otherwise it SHALL discard the bytes and refuse with `body_integrity`. It SHALL NOT commit first and verify afterwards, and SHALL NOT pass the record to a workload API.

A provider SHALL verify the record with the key in `exos-gateway-key`: the raw ML-DSA-65 public key that verified the assertion at admission, in unpadded base64url. Core SHALL send it only when it admits an assertion with a streamed body, and never with a refusal. The router SHALL remove any copy that the sender supplied and pass on core's. The provider SHALL verify the assertion's own signature with that key as well. If the key is missing or malformed, or does not verify the assertion, it SHALL refuse the request with `body_integrity` without staging the body. No code of the provider that handles the request SHALL start before the record verifies. A provider SHALL also refuse a body without a declared length unless the assertion says `{"streamed": true}`.

A provider SHALL check an inline body before any of its code that handles the request starts, whether or not it takes streamed bodies. It SHALL refuse a routed request that has a body and no assertion. It SHALL NOT write an unverified inline body to disk.

A provider SHALL limit the bytes that all streamed uploads together have staged, and check the limit before it writes more. It SHALL refuse the upload that would exceed it with `503 storage_low`, discard its bytes and stay able to record receipts and outcomes. Without a configured limit it SHALL refuse every streamed body.

#### Scenario: Key from core

- **WHEN** core admits a streamed upload whose assertion was signed with the second of two valid keys
- **THEN** the provider receives that key in `exos-gateway-key`, and the same request with an inline body carries no such header

#### Scenario: Key supplied by the sender

- **WHEN** a request arrives at the router with its own `exos-gateway-key`
- **THEN** the provider receives the key from core for a streamed body, and no such header for any other request

#### Scenario: Missing or wrong key

- **WHEN** a streamed upload reaches a provider without `exos-gateway-key`, with a malformed one, or with the key of another gateway
- **THEN** the provider refuses it with `body_integrity`, and the code that handles the request never starts

#### Scenario: Inline body changed

- **WHEN** a `POST /executions` body differs from the one whose digest the assertion binds
- **THEN** the receiver refuses it with `body_integrity` and creates no execution

#### Scenario: Inline body changed on the way to a provider

- **WHEN** a routed request reaches a provider with an inline body that has another digest or length than its assertion, or with a body and no assertion
- **THEN** the provider refuses it with `body_integrity`, and the code that handles the request never starts

#### Scenario: Uploads at the limit

- **WHEN** staged uploads have used the limit of a provider and another upload arrives
- **THEN** the provider refuses that upload with `storage_low`, and a submission at the same time is still recorded with its receipt
- **AND** an upload of the same size is accepted once the others have ended

#### Scenario: Streamed upload

- **WHEN** a gateway streams a 4 MiB + 1 byte image and ends it with a valid end record
- **THEN** the provider commits exactly the 4,194,305 bytes before the record, once

#### Scenario: Missing end record

- **WHEN** a streamed image upload ends without an end record, or with one that is cut short or followed by more bytes
- **THEN** the provider discards the staged bytes and creates no image

#### Scenario: Interrupted upload

- **WHEN** the connection ends before the request framing is complete
- **THEN** the provider discards the staged bytes and creates no image

#### Scenario: End record signed for another assertion

- **WHEN** the end record's signature was computed for a different assertion ID
- **THEN** the provider discards the staged bytes and refuses with `body_integrity`

### Requirement: An uncertain upload is not resent

When a gateway has sent any part of a streamed body and receives no complete response, or a `502` or `504`, it SHALL report the outcome as unknown and SHALL NOT send the upload again. The router and the receiver SHALL NOT resend or replay it either.

#### Scenario: Reply lost after the commit

- **WHEN** a provider commits a verified upload, its connection fails before it answers, and the router answers `502`
- **THEN** the caller learns that the outcome is unknown, and the upload was delivered once and committed once

### Requirement: Streamed bodies are unavailable until qualified

A gateway SHALL NOT send a body above 4,194,304 bytes or of unknown length to ExOS, and ExOS admission and every receiver SHALL refuse `{"streamed": true}` with `403 body_integrity`, until the packaged router and that receiver have passed a check that sends the gateway's own uploads through both and verifies them before commit. The gateway SHALL refuse such an upload before sending any of it.

Admission and every receiver SHALL refuse streamed bodies by default, also after that check. The operator SHALL turn them on by giving a provider its limit for staged uploads. Admission MAY then accept them for every provider host, and a provider without a limit SHALL refuse them itself. The host configuration SHALL refuse a limit for an enabled provider whose package does not declare that it takes uploads.

#### Scenario: Only one provider takes uploads

- **WHEN** one of two enabled providers has a limit, and a streamed upload arrives for the other one
- **THEN** that provider refuses it with `403 body_integrity`, and none of its code that handles the request starts

#### Scenario: Limit for a provider that takes no uploads

- **WHEN** the operator sets the limit for an enabled provider whose package does not declare that it takes uploads
- **THEN** the host configuration is refused with a message that names the provider, and the running host does not change

#### Scenario: Large upload before qualification

- **WHEN** a client starts a 5 MiB image import on a surface that uses ExOS, and streamed bodies have not been qualified
- **THEN** the gateway refuses it, sends nothing to ExOS and does not use another path

#### Scenario: Streamed assertion before qualification

- **WHEN** an otherwise valid assertion with `{"streamed": true}` arrives at admission for any host
- **THEN** ExOS refuses it with `403 body_integrity`, and the router forwards nothing

### Requirement: Client certificate fingerprint

When a gateway terminates TLS with a client certificate, it SHALL put the lowercase hex SHA-256 of the certificate's DER encoding in `tls_client_sha256`. ExOS SHALL journal it with the admission and pass it to the receiver as `exos-client-sha256`. Admission SHALL NOT decide certificate trust.

#### Scenario: Native Incus request with a certificate

- **WHEN** an admitted assertion for `incus.macus.internal` carries `tls_client_sha256`
- **THEN** the admission response carries the same value in `exos-client-sha256` for `exos-incus-gateway` to evaluate

### Requirement: Channel join assertions

A Phoenix Channel join SHALL carry an `exos-assertion/1` value in its join payload with method `JOIN`, the endpoint's host, path `/<topic>` followed by `?after=<cursor>` when resuming, the empty headers digest and a zero-length inline body. ExOS SHALL apply every check in this capability to it and SHALL close the channel at the assertion's deadline unless the gateway renews it with a fresh assertion.

#### Scenario: Join for another topic

- **WHEN** a join for `activity:tgt_a` carries an assertion bound to `/activity:tgt_b`
- **THEN** ExOS refuses the join with `request_mismatch` for `path`

### Requirement: Typed errors without host data

Every admission refusal SHALL be an `application/json` body `{"error": {"code", "message", "retryable"}}`, adding `field` for `request_mismatch` and `scope` for `scope_missing`, with the status fixed per code: 400 for `forwarded_request_invalid`; 401 for `assertion_missing`, `assertion_malformed`, `unknown_key`, `signature_invalid`, `wrong_audience`, `assertion_lifetime_invalid`, `assertion_not_yet_valid`, `assertion_expired` and `assertion_replayed`; 403 for `request_mismatch`, `body_integrity`, `wrong_target`, `host_not_routed` and `scope_missing`; 404 for `unknown_route`; 503 for `keys_unavailable`, `clock_unreliable`, `journal_unavailable` and `reader_key_unavailable`. Only the 503 codes SHALL be retryable. A refusal SHALL NOT contain journal entries, workload data or the seed.

#### Scenario: Refusal shape

- **WHEN** admission refuses an expired assertion
- **THEN** the response is `401` with `www-authenticate: exos-assertion` and `{"error": {"code": "assertion_expired", "message": "...", "retryable": false}}`
