# post-quantum crypto

## Purpose

Makes post-quantum cryptography the default in exOS, wherever it uses public-key cryptography, and names each place that stays classical.

## ADDED Requirements

### Requirement: Post-quantum runtime

After the runtime upgrade every ExOS BEAM service SHALL use OTP 28.4+ with OpenSSL 3.5+ whose `:crypto` provides ML-KEM-768 and ML-DSA-65. Each service SHALL refuse to start with `crypto_not_post_quantum`, naming the missing algorithm, when either is unavailable.

#### Scenario: Runtime without ML-KEM

- **WHEN** core starts on a runtime whose `:crypto` lacks `mlkem768`
- **THEN** it refuses to start with `crypto_not_post_quantum` naming `mlkem768`.

### Requirement: Post-quantum formats

Gateway assertions and the end records of streamed bodies SHALL retain the existing ML-DSA-65 signature format and the assertion header value SHALL be limited to 20,480 bytes. Provider keys and execution journal content SHALL be sealed with the X-Wing KEM in the `exos-seal/1` envelope. exOS SHALL refuse a classical-only signature or seal, with no fallback.

#### Scenario: Upgrade with existing signing keys

- **WHEN** a gateway signs inline and streamed requests with its existing Teals 0.3.0 key
- **THEN** ExOS verifies both against the established wire format and rejects altered payloads or end records.

#### Scenario: Ed25519 assertion

- **WHEN** a request carries an assertion signed with Ed25519
- **THEN** exOS refuses it with `401 signature_invalid` without creating a journal entry or consuming a replay claim, as required for unauthenticated signatures by `gateway-assertions`.

### Requirement: Hybrid key exchange

The model relay's outbound TLS and the web ingress SHALL offer `X25519MLKEM768` first, and SHALL still connect with peers that offer only classical groups.

#### Scenario: Ingress with a hybrid client

- **WHEN** an OpenSSL 3.5 client offering only `X25519MLKEM768` connects to a site on the web ingress
- **THEN** the handshake negotiates `X25519MLKEM768`.

### Requirement: Named classical exceptions

Public-key cryptography in exOS SHALL be post-quantum unless it is listed as an exception with its reason. The listed exceptions SHALL be ingress leaf certificates and Incus's own certificates. Symmetric primitives SHALL use 256-bit strength.

#### Scenario: Ingress certificate

- **WHEN** `exos-caddy` serves a site
- **THEN** its certificate is ECDSA P-384, as listed in the exceptions, and the connection still negotiates `X25519MLKEM768` with a hybrid-only client.
