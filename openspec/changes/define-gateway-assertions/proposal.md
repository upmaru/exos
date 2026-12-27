# Proposal

## Why

Every request that reaches ExOS comes from a gateway, Macus or Opsmaru, and carries a gateway-signed assertion. Four proposals depend on that assertion and each describes it differently:

- [upmaru/exos#10](https://github.com/upmaru/exos/pull/10) (`establish-nixos-vm-mvp`, gateway interface): principal, scopes, target, method, resource, request digest, deadline and unique ID. Channel joins bind the topic and resume cursor.
- [upmaru/exos#5](https://github.com/upmaru/exos/pull/5) (`add-governed-incus-providers`, forwarding contract): adds the audience, enrollment generation, selected API version and, for submissions, the operation, contract version and dispatch ID.
- [upmaru/exos#11](https://github.com/upmaru/exos/pull/11) (`add-routed-workload-providers`, `GET /admission`): adds the gateway ID, host, path and query, a security-relevant headers digest, the declared body length or `streamed`, the TLS client-certificate fingerprint and the signed `exos-body-sha256` and `exos-body-length` trailer.
- [upmaru/macus#86](https://github.com/upmaru/macus/pull/86) (`route-workloads-through-exos`, "Signed request assertions"): says what Macus signs, and leaves the format, signature algorithm, replay window and key rotation to ExOS.

None of them fixes the encoding, the signature algorithm, which headers the digest covers, the replay window, clock tolerance, key provisioning or the error codes. Macus cannot implement its signer until ExOS does, and two implementations of an informal description would drift.

The owner decided on 2026-12-11 that the first ExOS target is the Macus Virtualization.framework appliance (`nix/hosts/vz.nix` with `nix/modules/vz-guest.nix`). The Raspberry Pi follows. This contract is the first thing the VZ appliance needs: Macus cannot route a single request through ExOS without it.

## What Changes

- Define one versioned assertion, `exos-assertion/1`, as the single source for the four proposals above. They reference it instead of listing fields.
- Encode the payload as canonical JSON (an RFC 8785 subset with integers only), carried as `exos-assertion: v1.<payload>.<signature>` in base64url, and sign it with ML-DSA-65 (FIPS 204) under a domain-separation prefix. ML-DSA is post-quantum, following the owner's rule that exOS uses post-quantum cryptography by default (upmaru/exos#13, `adopt-post-quantum-crypto`).
- Bind the gateway ID, key ID, unique ID, audience, issue time, deadline, principal, scopes, target, method, host, path with query, a digest of a fixed list of security-relevant headers, the body (length and digest inline, or `streamed`), and optionally the TLS client-certificate fingerprint, API version and enrollment generation.
- Provision gateway public keys from the appliance seed, keyed by gateway ID and key ID, and rotate by adding a new key ID with an overlapping validity window.
- Fix freshness: a maximum lifetime of 300 seconds, 30 seconds of clock skew, and a replay window persisted in the ExOS database until each assertion's deadline plus the skew has passed. Refuse admission while the clock is behind the journal.
- Verify admission in `GET /admission` for the router's `forward_auth`: authenticate, bind the assertion to the forwarded request, check the scope the host requires, consume the unique ID and append a `routed_request` journal entry in one transaction before answering. Fail closed when the journal cannot append.
- End a streamed body with a fixed-size record that signs its length and digest under the assertion's unique ID, and require receivers to verify body bindings before committing any effect.
- Use the same envelope for Phoenix Channel joins, with method `JOIN` and the topic and cursor as the path.
- Return typed JSON errors with fixed codes and statuses (400, 401, 403, 404, 503) that disclose no host data.

## Capabilities

### New Capabilities

- `gateway-assertions`: the assertion envelope, encoding, signature, keys and rotation, freshness and replay, request binding, host and route scopes, admission and its journal entry, body and end record binding, channel joins and typed errors.

### Modified Capabilities

None in main specs. When this change is accepted, #10, #5, #11 and macus#86 replace their own field lists with a reference to `gateway-assertions`.

## Impact

- **ExOS core** gains the verifier, the gateway key store loaded from the seed, the replay table and `GET /admission`, together with the journal foundation it writes to. This is the first implementation slice (branch `feature/exos-core-foundation`).
- **Macus** implements the signer for `exos-assertion/1` in its gateway and writes its public key into the appliance seed for the VZ appliance (macus#86).
- **Opsmaru** signs the same assertions for enrolled hosts, with one audience per host.
- **Router** (`add-routed-workload-providers`) configures `forward_auth` to `GET /admission` and copies the admission response headers onto the forwarded request.
- **Providers and context controllers** verify body bindings and end records before committing effects.
