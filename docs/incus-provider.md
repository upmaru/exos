# Incus provider

`exos-incus` creates instances on Incus as ExOS admitted them. It is a Mix project of its own in [`providers/exos-incus`](../providers/exos-incus), built on the SDK of the [provider protocol](provider-protocol.md). [`opsmaru_incus`](https://hex.pm/packages/opsmaru_incus) makes the plans and talks to Incus.

**Status.** It has one operation, `incus_instance_create`, tested against a scripted Incus only. It is not packaged for NixOS, and core does not call it yet.

## Authority

The provider reaches Incus over HTTPS with a client certificate, and checks the server's certificate against a configured fingerprint. It has no setting for the Unix socket, where Incus gives everyone full access.

Before every plan and again before every create, it asks Incus and refuses unless all of these hold:

- Incus knows the provider by its certificate, and the certificate is in the trust store as a `client` certificate with `restricted: true`.
- The certificate's `projects` include the project of the plan. A request without a project means `default`.
- The project itself has `restricted=true`.

A refusal at this point has changed nothing on Incus. An admitted step that is refused is spent. It needs a new plan after the setup is repaired.

## What it creates

A plan holds the full fingerprint of the image and the contents of the profiles. The create sends exactly that, so an alias or a profile that changes afterwards has no effect. The settings that `opsmaru_incus` calls restricted, such as `security.privileged` or a host path, are sent only if ExOS admitted each of them for this step.

Only images in the host's own store can be used. Image remotes are not supported yet.

## Outcome of a create

The provider sends the create once and answers as soon as Incus has accepted it. Reading the receipt then waits for the end, up to the request's deadline.

| What happened | Receipt |
| --- | --- |
| Incus could not be reached, or refused with a 4xx status | `not_submitted` |
| Incus accepted the create | `accepted`, with the operation as native reference |
| The operation ended, well or not | `completed`, and `result` says which |
| The answer was lost, or Incus answered with a 5xx status | `indeterminate` |
| Incus no longer knows the operation | `indeterminate` |

Incus forgets an operation five seconds after its end, and at a restart. Today the provider asks about an operation only while someone reads the receipt. If nobody reads it in those seconds, for example because core is down, a create that worked becomes `indeterminate`. The provider will follow accepted operations itself before core sends it any create ([task 2.12](../openspec/changes/add-governed-incus-providers/tasks.md)). The provider does not look for an instance of the same name, because that does not prove who created it.

## Settings

The release reads the variables that every provider gets, `EXOS_PROVIDER_SOCKET`, `EXOS_PROVIDER_PEERS`, `EXOS_PROVIDER_TARGET`, `EXOS_PROVIDER_GENERATION`, `EXOS_PROVIDER_BUNDLE`, `STATE_DIRECTORY` and `CREDENTIALS_DIRECTORY`, and two of its own:

| Variable | Value |
| --- | --- |
| `EXOS_INCUS_URL` | The HTTPS origin of Incus, such as `https://127.0.0.1:8443` |
| `EXOS_INCUS_FINGERPRINT` | The SHA-256 of the certificate that Incus serves there |

`CREDENTIALS_DIRECTORY` holds `incus-client.crt` and `incus-client.key`. The provider does not start if a setting is missing or unusable. `ExOS.Incus.Application.package/1` writes the bundle.

## Checks

`mise run check:incus` runs the provider's checks, and `mise run check` includes them. The tests start the whole provider and call it over its socket. Behind it is an HTTPS server with scripted answers that records every request, so the tests can count the creates.
