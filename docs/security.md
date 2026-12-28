# Runtime and gateway cryptography

ExOS core requires OTP 28.4 or later and OpenSSL 3.5 or later at both build and run time. Before preparing state, opening the journal or starting a listener, [core](../lib/exos/application.ex) checks the versions and the BEAM's advertised ML-KEM-768 and ML-DSA-65 support. A failure returns `{:crypto_not_post_quantum, reason}`. The reason identifies the missing algorithm or the failing runtime component. Check the BEAM itself when diagnosing a deployment. A system OpenSSL command can use a different library.

Run this check from the checkout without starting the application.

```sh
mise exec -- elixir -r lib/exos/crypto.ex -e ':ok = ExOS.Crypto.check()'
```

## Compatibility checks

- [Runtime tests](../test/exos/crypto_test.exs) exercise the refusal paths, a native ML-KEM-768 round trip and a native ML-DSA-65 signature verified by Teals.
- [Gateway vectors](../test/exos/gateway_vector_test.exs) verify the shared OpenSSL assertion, the end records of a streamed body and fresh Teals signatures with OTP. The gateway keeps Teals 0.3.0, existing keys, empty signature context and separate `exos-assertion/1` and `exos-body/1` domains.
- [Admission](../test/exos/admission_test.exs) rejects Ed25519 with `401 signature_invalid` before journaling or claiming the assertion ID. The [listener test](../test/exos/web/endpoint_test.exs) accepts a valid 20,480-byte assertion value and refuses one additional byte.
- The [NixOS service test](../nix/tests/service.nix) checks both algorithms in the packaged release inside the VM. The [Docker smoke test](../.github/workflows/ci.yml) checks the release in the final image.
- [Seal tests](../test/exos/crypto/seal_test.exs) check the `exos-seal/1` envelope against a vector made by Apple CryptoKit. Core seals journal content to a [provisioned reader key](gateway-access.md#provision-a-journal-reader-key) and has no code that opens it.

## Classical certificate exceptions

| Certificates | Reason |
| --- | --- |
| Ingress leaf certificates | The planned web ingress uses ECDSA P-384 under the Macus intermediate for browser compatibility. |
| Incus server and client certificates | ExOS uses the certificates supported by unmodified Incus and its clients. |

Revisit these exceptions when the respective clients accept ML-DSA certificates. Neither exception allows a classical gateway signature. The planned hybrid TLS exchange permits classical-only peers for interoperability. Provider key sealing, provider and agent gateway startup checks and hybrid TLS negotiation need [separate qualification](../openspec/changes/adopt-post-quantum-crypto/tasks.md).
