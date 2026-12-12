# Proposal

## Why

The owner decided on 2026-12-12 that exOS and Macus use post-quantum cryptography by default, wherever they need cryptography. exOS defines the signatures and sealed secrets that gateways and providers exchange, so it can make them post-quantum now, because both ends are ours. Its TLS endpoints and outbound calls should offer post-quantum key exchange too.

OTP 28.1 adds ML-KEM and ML-DSA to `:crypto` when built against OpenSSL 3.5. OTP 28.3 adds the hybrid groups to `ssl`. exOS pins OTP 27.3 today, which has neither.

## What Changes

- **A post-quantum runtime.** exOS core, providers and the agent gateway run on OTP 28.4 or later built against OpenSSL 3.5 or later, in development, CI and the Nix image. Each service refuses to start if `:crypto` lacks ML-KEM-768 or ML-DSA-65.
- **Post-quantum formats.**
  - Gateway assertions are signed with ML-DSA-65. This is proposed against upmaru/exos#12, which defines the format.
  - Provider keys are sealed with the X-Wing KEM (ML-KEM-768 + X25519) in the `exos-seal/1` envelope (`add-agent-gateway`).
  - Neither has a classical fallback.
- **Hybrid key exchange on TLS.**
  - The model relay's outbound TLS to provider APIs offers `X25519MLKEM768` first.
  - The web ingress (`exos-caddy`) serves with a Caddy built on Go 1.24 or later, which offers it by default.
  - Classical-only peers still connect.
- **Named exceptions.** Certificates verified by browsers or outside clients stay classical:
  - ingress leaf certificates issued under the Macus intermediate;
  - Incus's own TLS certificates.

  Each exception is listed with its reason. The connections they authenticate still use the hybrid key exchange.

## Capabilities

### New Capabilities

- `post-quantum-crypto`: the runtime check, post-quantum formats, hybrid key exchange and named exceptions in exOS.

### Modified Capabilities

None in main specs. The sealed-key format lives in `add-agent-gateway` in this pull request. The assertion signature change is proposed against upmaru/exos#12.

## Impact

- **Dependencies:**
  - `mise.toml` and the Nix image move to OTP 28.4+ with OpenSSL 3.5+;
  - Caddy 2.10+ for `exos-caddy`;
  - Cowboy providers raise their header-value limit for ML-DSA assertions, or exOS carries the signature elsewhere (upmaru/exos#12 decides).
- **Macus:** signs and seals in these formats (macus#91, `adopt-post-quantum-crypto`).
