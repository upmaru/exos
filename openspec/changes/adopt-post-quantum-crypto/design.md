# Design

## Context

exOS uses public-key cryptography in four places:

- Gateway requests and the end records of streamed bodies already use ML-DSA-65 (upmaru/exos#12).
- The agent gateway publishes an X-Wing recipient for provider keys (`add-agent-gateway`).
- **The model relay:** calls provider APIs over TLS as a client.
- **The web ingress:** `exos-caddy` terminates browser TLS for sites under a Macus-issued intermediate.

The journal uses SHA-256 and systemd credentials use AES-256-GCM. Traffic between Macus and the appliance runs over vsock and Unix sockets without TLS. Its integrity comes from the signed assertions.

## Goals

- Every signature and sealed secret that exOS defines is post-quantum, with no classical fallback.
- Every TLS endpoint and outbound TLS call offers post-quantum key exchange.
- Each place that stays classical is named.

## Non-Goals

- ML-DSA certificates for browsers or Incus clients. They can't verify them yet.
- Patching Incus's TLS.
- Refusing classical-only peers on TLS.

## Decisions

### 1. Runtime

- `mise.toml`, CI and the Nix image use OTP 28.4 or later, built against OpenSSL 3.5 or later.
The OTP 28.4+ and OpenSSL 3.5+ requirement is a separate deployment milestone for native crypto and hybrid TLS. At that milestone require `mlkem768` in `:crypto.supports(:kems)` and `mldsa65` in `:crypto.supports(:public_keys)` before opening listeners or changing state. Report `crypto_not_post_quantum` and the missing algorithm on failure. Keep the Teals signing API and existing key material.

### 2. Assertions: ML-DSA-65

[ExOS #12](https://github.com/upmaru/exos/pull/12) and [Macus #86](https://github.com/upmaru/macus/pull/86) already use `Teals.MLDSA65` from `teals ~> 0.3.0` on OTP 27. Preserve the [gateway assertion contract](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) across the runtime upgrade. Sign canonical payload bytes with the `exos-assertion/1` domain, NUL separator and empty ML-DSA context. Send one `exos-assertion: v1.<payload>.<signature>` header with unpadded base64url components and a 20,480-byte value limit. Preserve the separate `exos-body/1` signature over the assertion ID, length and digest for the end record of a streamed body. Verify both against the shared `gateway-assertion-v1.json` fixture.

Reject classical signatures with no downgrade. Keep the current 1,952-byte public keys and 3,309-byte signatures.

### 3. Sealed keys and content: X-Wing in `exos-seal/1`

`add-agent-gateway` defines the envelope: an X-Wing encapsulation, HKDF-SHA-256 bound to the provider ID, and AES-256-GCM. X-Wing combines ML-KEM-768 and X25519, so a seal stays secure if either one holds. It is built from `:crypto`'s ML-KEM-768, X25519 and SHA3-256, which the required runtime provides. X-Wing is [out of scope for Teals](https://github.com/upmaru/teals/issues/45): the `aws-lc-rs` it pins has no SHAKE256 or ML-KEM key generation from a seed, and Teals does not implement cryptography itself. Teals keeps ML-DSA-65.

`add-execution-journal` uses the same envelope for journal content, with the context `journal/<host ID>/<content ID>`. A provider ID has no slash, so the two kinds of context cannot collide. HKDF uses no salt. The [shared vector](../../../test/fixtures/exos-seal-v1.json) pins the construction.

### 4. Hybrid key exchange

- **The model relay:** its outbound TLS lists `x25519mlkem768` first, then X25519, P-256 and P-384. The negotiated group also depends on the provider’s policy.
- **The web ingress:** `exos-caddy` pins Caddy 2.10 or later on Go 1.24 or later, which offers `X25519MLKEM768` by default. The VM test checks it with an OpenSSL 3.5 client.

### 5. Named classical exceptions

- **Ingress leaf certificates:** ECDSA P-384 under the Macus intermediate, because browsers verify them.
- **Incus's own certificates:** server and client, because exOS does not patch Incus.

Each is listed in exOS's security documentation, and revisited when clients accept ML-DSA certificates.

## Risks

- **X-Wing is an IETF draft.** Mitigation: the envelope's version prefix lets a final RFC become `exos-seal/2` without ambiguity, and test vectors pin the current construction.
- **OpenSSL 3.5 in the Nix image.** Mitigation: the VM test fails when the algorithms are missing.
- **Larger assertions.** Mitigation: decided in #12, with a test at the size limit.

## Migration

Preserve gateway keys, assertion and end record formats during the upgrade. Qualify the new X-Wing envelope with Macus #87 and #91 before enabling provider provisioning.
