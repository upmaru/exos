# Proposal

## Why

Today the Macus gateway embeds `:opsmaru_incus` and `:opsmaru_containers`. It answers native Incus `/1.0` and the Docker Engine API itself and reaches Incus directly. So the owner's `incus` and `docker` traffic never passes ExOS: no policy check, no journal entry, and a second implementation of each protocol in every gateway.

The owner decided on 2026-12-11 that ExOS is the one place that enforces and records every workload action. Macus and Opsmaru are the authority: they authenticate people and agents, serve MCP and sign each request. ExOS executes. Macus will depend on neither Opsmaru library, and Opsmaru reaches the same providers as Macus.

The owner also decided that ExOS's Phoenix application serves only ExOS's own contexts. It must not be shaped by `/1.0` or Docker paths. Workload protocols are served by providers, and providers register their sockets behind something else.

## What Changes

- **Three providers, built in this repository.** Each is its own Mix project with its own `mix.lock` under `providers/`, packaged as a Nix output, never published to Hex. A `-gateway` suffix marks a provider that serves a native protocol to clients through the router; no suffix marks a provider ExOS calls with its own operations:
  - `exos-incus`: governed Incus operations with a restricted credential, as `add-governed-incus-providers` defines.
  - `exos-incus-gateway`: native Incus `/1.0` for the owner's `incus` CLI, using the `:opsmaru_incus` native gateway with its own credential.
  - `exos-containers-gateway`: the Docker Engine API, using `:opsmaru_containers`, with an Incus credential restricted to the Docker projects.

  A shared provider kit, `exos_kit`, holds the provider protocol, manifests, cassette builds and outcome reporting. ExOS core still builds without either Opsmaru library.
- **An HTTP and JSON provider protocol replaces gRPC.** ExOS core talks to each provider over its private Unix socket using HTTP/1.1 and JSON on Cowboy, with a versioned envelope, a deadline header, plan digests and step receipts. Observation streams use WebSockets. Providers use Cowboy, not Bandit, because Bandit cannot hand over the non-WebSocket upgrades that Incus SFTP and NBD and Docker hijacks need. Operation inputs and results stay typed by each cassette's JSON Schema. `add-governed-incus-providers` is updated to match.
- **A separate router in front of everything.** `exos-router` is a Caddy instance whose configuration NixOS builds into the store from the enabled providers. Its admin API is off. It routes by hostname:
  - `incus.<domain>` to `exos-incus-gateway`,
  - `docker.<domain>` to `exos-containers-gateway`,
  - everything else to ExOS's Phoenix endpoint.

  On Macus the domain is `macus.internal` and the router is reached through the host-only vsock bridge. On Opsmaru hosts it is reached over HTTPS or the Opsmaru connector. The router is separate from the ingress Caddy that serves previews.
- **Admission before any byte reaches a provider.** The router asks ExOS core (`forward_auth`) to verify the gateway's signed assertion and record the request before it forwards. Large bodies are streamed without buffering and bound by a signed SHA-256 in an end record. Providers stage uploads and commit them only after the digest matches.
- **Every routed request is journaled.** Native and Docker requests, their outcomes and their streams are entries in the `add-execution-journal` journal. Large binary transfers are recorded as digest and size.
- **Live workload Channels.** ExOS publishes read-only `workloads:{target}` and `workload:{target}:{project}/{name}` topics. Gateways relay them, which replaces Macus's own Incus observers.
- **One trust root for previews.** The ingress Caddy issues preview certificates from an intermediate CA. Its key is generated in the appliance and the gateway signs it with name constraints that exclude the gateway's control subdomains. ExOS refuses preview leases for the apex and the control names.
- **No path around ExOS.** If ExOS core is down, the router refuses every host with `exos_unavailable`. Workloads keep running, and recovery is an appliance operation. The Macus guest helper keeps a read-only, names-only inventory endpoint so a runtime upgrade can still check that no instance was lost.

## Capabilities

### New Capabilities

- `provider-protocol`: provider projects and packaging, the HTTP provider protocol, plans and receipts over it, and outcome reporting.
- `workload-router`: the Nix-built router, host routing, admission, streamed bodies, upgrades, and outage behaviour.
- `workload-providers`: the native Incus and Docker providers, journaling routed traffic, live workload Channels, and the ingress certificate authority.

### Modified Capabilities

None in main specs. `add-governed-incus-providers` (upmaru/exos#5) is updated in place on its branch: the provider channel becomes HTTP and JSON, native `/1.0` moves from Macus to `exos-incus-gateway`, and its recovery requirement is rewritten so recovery never bypasses ExOS.

## Impact

- **Prerequisites:** `establish-nixos-vm-mvp` as rewritten by upmaru/exos#10 (gateway-only ExOS, context-named routes, Phoenix default stack), `add-governed-incus-providers` (upmaru/exos#5), and `add-execution-journal` (upmaru/exos#9).
- **Macus:** the matching change `route-workloads-through-exos` turns the Macus gateway into relays and removes both Opsmaru libraries, switching over in stages.
- **Opsmaru:** reaches the router over HTTPS or its connector and signs the same assertions.
- **Libraries:** `opsmaru-incus` and `opsmaru-containers` stay pure libraries. The providers host them and supply connections and verified identity on every call, as the libraries already require.
- **Nix:** new `services.exos.router` and `services.exos.providers.<id>` options, plus a NixOS VM test that boots core, router, providers and Incus together.
