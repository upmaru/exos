# Design

## Context

exOS uses public-key cryptography in four places:

- **Gateway assertions:** each request from a gateway (Macus, Opsmaru, the agent gateway) carries an assertion signed with Ed25519 (upmaru/exos#12).
- **Sealed provider keys:** sealed to the agent gateway (`add-agent-gateway`), formerly X25519.
- **The model relay:** calls provider APIs over TLS as a client.
- **The web ingress:** `exos-caddy` terminates browser TLS for sites under a Macus-issued intermediate.

The journal's hash chain (SHA-256), systemd credentials (AES-256-GCM) and digests are symmetric and already 256-bit. Traffic between Macus and the appliance runs over vsock and Unix sockets without TLS. Its integrity comes from the signed assertions.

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
- Each BEAM service checks `:crypto.supports/1` for `mlkem768` and `mldsa65` at start, and refuses with `crypto_not_post_quantum`, naming the missing algorithm.
- The image's NixOS VM test asserts the same.

### 2. Assertions: ML-DSA-65

- The assertion format keeps its canonical payload and domain separation, and signs with ML-DSA-65 (FIPS 204) instead of Ed25519. This is proposed against upmaru/exos#12, which owns the format.
- A signature is 3,309 bytes, and a public key 1,952 bytes. The assertion no longer fits Cowboy's default 4 KiB header value, so #12 decides whether providers raise that limit or the signature moves.
- ML-DSA-65 is used alone, not alongside Ed25519. Both ends are ours and run the same OTP and OpenSSL, so there is no peer that needs a classical signature.

### 3. Sealed keys: X-Wing in `exos-seal/1`

`add-agent-gateway` defines the envelope: an X-Wing encapsulation, HKDF-SHA-256 bound to the provider ID, and AES-256-GCM. X-Wing combines ML-KEM-768 and X25519, so a seal stays secure if either one holds. It is built from `:crypto`'s ML-KEM-768, X25519 and SHA3-256.

### 4. Hybrid key exchange

- **The model relay:** its outbound TLS lists `x25519mlkem768` first, then X25519, P-256 and P-384. Providers that support it negotiate it, and the others stay classical.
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

None yet: the assertion format and sealed keys have not shipped. The switch happens before either is released.
