# Tasks

See [runtime checks and certificate exceptions](../../../docs/security.md) for the qualification tests. Core checks the runtime before preparing state. Task 1.2 stays open for providers and the agent gateway.

## 1. Runtime

- [x] 1.1 Move `mise.toml`, CI and the Nix image to OTP 28.4 or later built against OpenSSL 3.5 or later. Verification: a NixOS VM test that `:crypto.supports/1` lists `mlkem768` and `mldsa65`.
- [ ] 1.2 Add the start-up check to core, providers and the agent gateway. Verification: tests with a stubbed capability list for each service.

## 2. Formats

- [x] 2.1 Qualify the existing Teals 0.3.0 ML-DSA-65 signer and verifier across the runtime upgrade. Check the shared assertion and trailer vectors, altered inputs, Ed25519 refusal and header values at 20,480 bytes and one byte over.
- [ ] 2.2 Implement `exos-seal/1` with X-Wing (`add-agent-gateway` task 3.1). Verification: shared vectors with Macus #87/#91, including round trips, wrong provider ID, rotation and refusal before sending to a classical recipient. The [sender and a CryptoKit vector](../add-execution-journal/implementation.md#sealed-content-22) exist for journal content. Opening, provider IDs and the Macus checks remain.

## 3. Key exchange

- [ ] 3.1 Offer `x25519mlkem768` first in the model relay's outbound TLS. Verification: a test against an OpenSSL 3.5 server restricted to the hybrid group, and one restricted to X25519.
- [ ] 3.2 Pin Caddy 2.10+ for `exos-caddy`. Verification: a VM test with an OpenSSL 3.5 client negotiating `X25519MLKEM768`.

## 4. Documentation

- [x] 4.1 List the classical exceptions and their reasons in exOS's security documentation. Verification: review.
