# Gateway access

An operator-provisioned standalone gateway, Macus or Opsmaru authenticates the caller and signs each request. ExOS core verifies the gateway, checks the signed principal against host policy and records the decision. Core has no MCP endpoint. A client sending `initialize` to `/mcp` gets `404 unknown_route`.

## Protect the transport

Phoenix serves HTTP on a Unix socket. The [Linux release](linux-bootstrap.md) defaults to `/run/exos/http.sock`. The NixOS service owns the runtime directory (`0750`) and socket (`0660`). Keep the socket and all parent directories under trusted control. On NixOS only the [router](router.md) joins the group `exos`, which can reach the socket. Elsewhere, a separate router account needs explicit access. Never mount the socket into a workload or expose it through a public proxy.

If the gateway is remote, terminate a private, mutually authenticated encrypted connection at the trusted router or bridge. ExOS does not open a TCP listener. Signatures bind requests but leave headers, bodies and responses readable on the transport. Keep assertions, keys and request bodies out of access logs.

## Provision a gateway

1. Generate an ML-DSA-65 key pair on the gateway with Teals 0.3.0. Retain the private key in gateway-owned protected storage. Export only the raw 1,952-byte public key using unpadded base64url (2,603 characters). Never deploy a fixture key.
2. Select a stable host ID, lowercase routing domain and explicit target allowlist. Include the host ID in the targets if the gateway reads or changes the [deployment policy](deployment-policy.md#select-a-mode) or reads checkpoints. Another host ID ends the policy of the host. Install a version 1 JSON seed outside the Nix store and agent workspaces. Only the trusted provisioner should be able to change it. Replace the placeholder below with the exported public key.
3. On NixOS, set `services.exos.seedFile` to the absolute seed path and activate the configuration. The file must exist for systemd to start the unit with `LoadCredential=`. Other releases can set `EXOS_SEED_FILE` to a service-readable file. Development loads `.integration/dev/seed.json`.
4. Configure the [execution grants](execution-intake.md#host-authorization) separately. A trusted signing key alone grants no operation.

```json
{
  "version": 1,
  "host_id": "exos-vz-1",
  "domain": "macus.internal",
  "targets": ["exos-vz-1"],
  "gateways": [
    {"id": "macus", "keys": [
      {"key_id": "k1", "public_key": "<raw-public-key-as-base64url>"}
    ]}
  ]
}
```

## Rotate or revoke a key

Add a fresh key ID such as `k2` under the same gateway. Keep `k1` during the transition. Each key may have inclusive `not_before` and `not_after` bounds in Unix milliseconds, checked against the signed `issued_at`. Avoid reusing IDs.

Replace the seed atomically and load it after each edit. For systemd credentials, run `systemctl restart exos.service` to refresh the unit's copy. A trusted in-process operator using a directly mounted file can call `ExOS.Gateway.Keys.reload/0` instead. A failed reload clears trust and admission returns `503 keys_unavailable`. Restore a validated seed and load it again.

Verify a fresh signed request with each key. Switch the gateway signer to `k2`, let outstanding requests finish, then remove `k1` and load the change. For immediate revocation skip the overlap. Subsequent verification rejects the removed key with `401 unknown_key`, including delivery of a previously admitted request. Removing a key cannot undo an effect already performed.

## Provision a journal reader key

Journal content is sealed to an X-Wing key that ExOS cannot open. Generate the key pair on the gateway and keep the private key there. Add the raw 1,216-byte public key to the seed as unpadded base64url.

```json
"reader": {"alg": "X-Wing", "public_key": "<raw-public-key-as-base64url>"}
```

The key ID is the lowercase hex SHA-256 of the raw public key. **Without a reader key ExOS refuses every operation, dry run and catalog search** with `reader_key_unavailable`, because it could not record them. Admission refuses requests to `incus.<domain>` and `docker.<domain>` that change something, which is any method except `GET`, `HEAD` and `OPTIONS`. Their assertion stays valid until its deadline. Other requests, receipts and status still work. An invalid reader key invalidates the whole seed, so admission also stops with `503 keys_unavailable`.

To rotate, replace the key and load the seed as above. ExOS journals the change. Earlier content stays sealed to its old key, so keep each retired private key for as long as you keep that content. See [what is sealed](capability-dispatch.md#sealed-content).

## Provision the checkpoint key

ExOS signs journal checkpoints with an ML-DSA-65 key of the host. It is not one of the gateway's keys. On NixOS, ExOS can make it on the first start:

```nix
systemd.tmpfiles.rules = [ "d /var/lib/exos-key 0700 root root -" ];
services.exos.checkpointKeyFile = "/var/lib/exos-key/checkpoint.der";
services.exos.checkpointKey.create = true;
```

The deployment makes the directory. It has to belong to root and be closed to everybody else. If the directory should be on a disk of its own, let that mount make it, so that a missing disk is an error and not an empty directory.

`exos-checkpoint-key.service` runs before ExOS. If no file has the name, it makes a key and logs `Made a new key`. It never replaces or changes a file that is there. If it fails, ExOS stays off. Read its result with `systemctl show -P ExecMainStatus exos-checkpoint-key.service`:

| Status | Meaning | What to do |
| --- | --- | --- |
| 0 | The key is ready | |
| 65 | The file is damaged. It cannot be read, is not a regular file of 54 bytes, does not belong to root alone with mode `0400`, or has no valid key | Put back a copy of the file, or correct its owner and mode |
| Anything else | Something else failed, for example the directory is missing | See `journalctl -u exos-checkpoint-key.service` |

**The public key** is in `/run/exos-checkpoint-key/public.key`, or where `services.exos.checkpointKey.publicKeyFile` says. Every local user can read its 1,952 raw bytes. The file is only there after a successful check. A gateway saves this key and verifies checkpoints with it.

If the file is lost and nobody puts back a copy, the next start makes another key. The journal goes on, but a gateway that saved the earlier public key refuses the next checkpoint. Do not make it accept the new key before you know why the file was lost.

## Verify and forward a request

Follow the [assertion contract](../openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) and [shared test vector](../test/fixtures/gateway-assertion-v1.json) for the exact encoding.

1. **Gateway.** Generate a fresh assertion ID. Bind the gateway, key ID, audience (host ID), target, authenticated principal, sorted unique scopes, issue time and deadline. Include the method, lowercase host, exact path and query, [covered header digest](../lib/exos/assertion/headers.ex) and body descriptor. Sign `"exos-assertion/1" <> <<0>> <> canonical_json` using ML-DSA-65 with empty context. Send one `exos-assertion: v1.<payload>.<signature>` header with both parts in unpadded base64url. Allow up to 20,480 bytes for its value.
2. **Router.** `services.exos.router` does this on [NixOS](router.md). Strip client-supplied forwarding and identity headers. Send a bodyless `GET /admission` with the assertion, original covered headers and trusted `X-Forwarded-Method`, `X-Forwarded-Host` and `X-Forwarded-Uri` values. Keep this route private.
3. **Admission.** ExOS checks the signature, audience, clock, freshness, request binding, target, route and required provider scope. It refuses `/provider/` paths on every host, and any streamed body unless a provider [takes uploads](provider-protocol.md#bodies-of-routed-requests). The journal entry of a provider request leaves out the query, which can hold secrets, and the digest of a body of at most 64 KiB. If the request changes something, the entry has the path with its query sealed to the [reader key](#provision-a-journal-reader-key). Defaults allow a maximum lifetime of five minutes and 30 seconds of clock skew. ExOS atomically claims the gateway and assertion ID with the journal event before returning `204`. For a streamed body the answer also has the public key for the provider in `exos-gateway-key`. Forward only on success. Missing assertions, unknown keys, bad signatures, expired assertions and replays return typed `401` errors without identity or journal headers.
4. **Delivery.** Preserve the signed request and replace any supplied `exos-journal-sequence` with the value from the 204 response. Remove any supplied `exos-gateway-key` and set it only if the response has one. The receiving context verifies the assertion again and consumes that delivery once. For [execution intake](execution-intake.md), verify the exact bytes before parsing JSON. A retry needs a fresh assertion and a new admission. Keep the dispatch ID stable to recover a receipt.

## Check the installation

From the service account, an unsigned probe with complete forwarding headers should return `401 assertion_missing` on a provisioned instance. A missing or invalid seed gives `503 keys_unavailable`.

```sh
curl -i --unix-socket /run/exos/http.sock \
  -H 'X-Forwarded-Method: POST' -H 'X-Forwarded-Host: macus.internal' \
  -H 'X-Forwarded-Uri: /executions' http://localhost/admission
```

Run `mix test test/exos/web/endpoint_test.exs` for the [isolated test gateway](../test/exos/web/endpoint_test.exs). It provisions throwaway keys, submits a signed request through both hops on a real Unix socket, checks rotation and refusal responses, and verifies that direct MCP traffic creates no journal entries.
