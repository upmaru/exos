# Proposal

## Why

The owner decided on 2026-12-12 that exOS and Macus use post-quantum cryptography by default, wherever they need cryptography. exOS defines the signatures and sealed secrets that gateways and providers exchange, so it can make them post-quantum now, because both ends are ours. Its TLS endpoints and outbound calls should offer post-quantum key exchange too.

The original OTP 27 deployment verified ML-DSA-65 with Teals 0.3.0. The upgrade must preserve that wire format while qualifying native ML-KEM and ML-DSA. Hybrid TLS needs separate verification.

## What Changes

- **A post-quantum runtime.** exOS core, providers and the agent gateway run on OTP 28.4 or later built against OpenSSL 3.5 or later, in development, CI and the Nix image. Each service refuses to start if `:crypto` lacks ML-KEM-768 or ML-DSA-65.
- **Post-quantum formats.**
  - Gateway assertions are signed with ML-DSA-65. Preserve the existing upmaru/exos#12 wire format and the signature of streamed bodies.
  - Provider keys are sealed with the X-Wing KEM (ML-KEM-768 + X25519) in the `exos-seal/1` envelope (`add-agent-gateway`).
  - Neither has a classical fallback.
- **Hybrid key exchange on TLS.**
  - The model relay's outbound TLS to provider APIs offers `X25519MLKEM768` first.
  - The web ingress (`exos-caddy`) serves with a Caddy built on Go 1.24 or later, which offers it by default.
  - Classical-only peers still connect.
- **Named exceptions.** Certificates verified by browsers or outside clients stay classical:
  - ingress leaf certificates issued under the Macus intermediate;
  - Incus's own TLS certificates.

  Each exception is listed with its reason. TLS group selection is independent of certificate type and depends on both endpoints.

## Capabilities

### New Capabilities

- `post-quantum-crypto`: the runtime check, post-quantum formats, hybrid key exchange and named exceptions in exOS.

### Modified Capabilities

None in main specs. The sealed-key format lives in `add-agent-gateway` in this pull request. Assertions retain the contract merged in upmaru/exos#12.

## Impact

- **Dependencies:**
  - `mise.toml` and the Nix image move to OTP 28.4+ with OpenSSL 3.5+;
  - Caddy 2.10+ for `exos-caddy`;
  - keep `teals ~> 0.3.0` and the existing 20,480-byte assertion header value limit across every hop.
- **Macus:** signs and seals in these formats (macus#91, `adopt-post-quantum-crypto`).
