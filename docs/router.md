# Router

`exos-router` is the one way from a gateway to ExOS and its providers. It is a Caddy of its own, apart from the ingress one. It asks ExOS core to [admit](gateway-access.md#verify-and-forward-a-request) each request and forwards nothing that core did not accept. The requirements are in the [router spec](../openspec/changes/add-routed-workload-providers/specs/workload-router/spec.md).

## Enable it

Import `nixosModules.exos`, `nixosModules.providers` and `nixosModules.router`:

```nix
services.exos = {
  enable = true;
  seedFile = "/var/lib/exos-seed/seed.json";
  router = { enable = true; domain = "macus.internal"; };
};
```

`domain` must be the seed's `domain`. If they differ, ExOS refuses the requests. The gateway API is then on `/run/exos-router/router.sock`, for members of the group `exos-router-clients` only. It speaks HTTP/1.1.

NixOS builds the routes into the store from the enabled providers. Only a new generation changes them, because Caddy's admin interface is off. The build fails if two enabled providers have the same `label`, or if the domain is `localhost`.

## Where a request goes

The first match applies.

| Request | Answer |
| --- | --- |
| `GET /ready` for host `localhost` | The router itself, see [below](#readiness) |
| `/provider` and everything under it, on any host | `404 unknown_route`. Core uses these paths on the providers' sockets. |
| Core does not admit it | Core's answer, for example `401 assertion_missing` |
| Host `<label>.<domain>` of an enabled provider | That provider |
| Any other host | ExOS core |

ExOS core knows the labels `docker` and `incus`. It refuses to admit any other host under the domain.

The router removes the identity headers that a caller sends and sets those that core verified: `exos-principal`, `exos-gateway`, `exos-scopes`, `exos-target`, `exos-assertion-id`, `exos-journal-sequence`, for a client with a certificate `exos-client-sha256`, and for a streamed body `exos-gateway-key`. It also removes `x-forwarded-*`. The rest arrives as it was sent, with the assertion. Every request is sent once. A quiet upload, answer or stream may stay open.

Request headers may have 64 KiB in total. A larger request gets a plain `431` from Caddy. A refusal can arrive before the whole body is sent, and the router then closes the connection.

## When something does not answer

| Answer | Meaning | Send again? |
| --- | --- | --- |
| `503 exos_unavailable` | Core did not answer, within 10 seconds at most. Nothing was forwarded. | Yes, with a new assertion |
| `502 outcome_unknown` | Core admitted the request, but the receiver did not answer or was not running. It may have taken effect. | Only after checking |

Both have the shape of core's own errors: `{"error": {"code", "message", "retryable"}}`. Errors in the router's log leave out the request, because its query can hold secrets.

## Readiness

A gateway's host can ask whether ExOS takes requests. It needs no signing key, and the question leaves no journal entry.

```http
GET /ready HTTP/1.1
Host: localhost
```

| State | Status | Body |
| --- | --- | --- |
| Core runs and has a usable seed | `200` | `{"protocol":"exos-router/1"}` |
| Core is stopped, still starting, or silent for 500 ms | `503` | `exos_unavailable`, below |
| Core runs, but its seed is missing or invalid | `503` | The same |
| Core gives any other answer | `503` | The same |
| The router does not run | No HTTP answer | The connection fails |

```json
{"error":{"code":"exos_unavailable","message":"ExOS is not available, so nothing was forwarded","retryable":true}}
```

- **Both answers** have the content type `application/json`. A `503` does not say which of the causes it is.
- **The request must match exactly.** Another method, a query, another spelling of the path or another host makes it an ordinary request, which needs an assertion. Without one it gets `401 assertion_missing`, `503 keys_unavailable` without a usable seed, or `503 exos_unavailable` without core.
- **`200` does not promise that the next request is admitted.** It does not check that the journal can record, that the clock is right, that the domains match or that a provider runs. Those show on the request itself.
- **How it works.** The router sends core an empty `GET /admission`. Core answers `400 forwarded_request_invalid` if it has its keys and `503 keys_unavailable` if not, and records neither. Nothing of the caller's request is passed on.

## Checks

The [VM test](../nix/tests/router.nix) runs the router with core and a test provider. It needs Linux with KVM: `nix build .#checks.x86_64-linux.router`. [Another](../nix/tests/uploads.nix) sends recorded uploads through it, and [a third](../nix/tests/upload-provider.nix) sends them to ExOS and a provider on the [provider kit](provider-protocol.md).
