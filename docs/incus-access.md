# Access of ExOS to Incus

`exos-incus-access` makes the certificate with which ExOS works in Incus, and limits it to the projects of a signed access list. It is the only program of ExOS with administrator's access to Incus. Core has none, and the [Incus provider](incus-provider.md) gets only the restricted certificate.

The program is in [`providers/exos-incus-access`](../providers/exos-incus-access). Its [design](../openspec/changes/add-incus-access-program/design.md) gives the reasons for what follows.

**Status.** Tested against a scripted Incus. The NixOS test runs it with a real one, but does not yet cover every case of a real Incus. No host uses it yet.

## Turn it on

A NixOS host with Incus imports `nixosModules.exos`, `nixosModules.providers` and `nixosModules.incus-access`:

```nix
{
  services.exos = {
    enable = true;
    seedFile = "/var/lib/exos-seed/seed.json";
    incusAccess = {
      enable = true;
      url = "https://127.0.0.1:8443";
      authority = "macus";
    };
    providers.exos-incus = {
      enable = true;
      target = "local";
    };
  };
}
```

The host also sets up two things in Incus, because the program changes neither:

- `core.https_address`, for example `127.0.0.1:8443`. Use a loopback address: a copy of the key is then of use only on this machine.
- A project of its own for agents, with `restricted=true`. The list protects the other projects, and [not the instances in an open one](#what-somebody-who-takes-over-a-part-can-still-do).

| Option of `services.exos.incusAccess` | Value |
| --- | --- |
| `enable` | Off by default |
| `url` | The HTTPS origin of Incus for the provider. Required |
| `authority` | The ID of the gateway in `services.exos.seedFile` that signs lists. Required |
| `socket` | The Unix socket of Incus. `/var/lib/incus/unix.socket` by default |
| `stateDirectory` | For the key, the certificate and the record. `/var/lib/exos-incus-access` by default. One outside `/var/lib` has to exist, belong to root and have mode 0700. It cannot be in the Nix store |
| `package` | The release. The one of this repository by default |

Neither the seed nor the state directory can be below `/home`, `/root` or `/run/user`. The unit has no access there, and the build refuses it.

A host that replaces its root keeps the state directory. `services.exos.state` [lists it](state-versions.md#what-a-host-reads). If its disk is missing, do not start the program: it would make a new key.

## What runs

| Unit | Does |
| --- | --- |
| `exos-incus-access.service` | Runs the program as root in a sandbox, after Incus and only if the seed exists |
| `exos-incus.service` | Runs the provider, and only while there is a certificate for it |
| `exos-incus-follow.path` and `.service` | Start the provider when its certificate is ready, restart it with a new one, and stop it when there is none |

The provider gets the address of Incus, the fingerprint of its certificate, and its own certificate and key as credentials of its unit. Its user cannot read the directories they come from. Core, other providers, Incus and all workloads run on while the program or the provider is off.

## The access list

```json
{"format":"exos-incus-access/1","generation":1,"issued_at":1798502400000,"issuer":"macus",
 "projects":["agents"],"revision":12,"revoked":[],"start":"9f2c61d04b7e8a35c1d2e3f405162738",
 "target":"exos-vz-1"}
```

| Field | Meaning |
| --- | --- |
| `format` | `exos-incus-access/1` |
| `issuer`, `target` | The gateway that signed it, and the host ID in the seed |
| `issued_at` | When it was signed, in Unix milliseconds. For the log only |
| `start` | The value in the status. It is new at each start of the machine, so every list ends with one |
| `revision` | Rises with each change of `projects`, `generation` or `revoked` |
| `projects` | All projects that the certificate covers, at most 64, each once. Empty closes all |
| `generation` | A higher number than the present one asks for a new certificate |
| `revoked` | Fingerprints of earlier certificates that must not be in Incus, at most 64, each once |

All fields are required, and an unknown one is refused.

The list is sent as `v1.<payload>.<signature>`. The payload is the [canonical JSON](gateway-access.md) and the signature is ML-DSA-65, both in base64url without padding. The signature covers `exos-incus-access/1`, a zero byte and the bytes of the JSON. [A test vector](../providers/exos-incus-access/test/fixtures/access-list-v1.json) has an example with its key.

## The control socket

`/run/exos-incus-access/control.sock` speaks HTTP/1.1 and answers only root.

- `GET /status` returns the status.
- `PUT /list` takes exactly the bytes of the list, with `Content-Length`, at most 65,536. It returns the status if the list was accepted. That does not say that Incus has it, so read `state`.

To see the status:

```sh
sudo curl --silent --unix-socket /run/exos-incus-access/control.sock http://exos/status
```

| Field | Contents |
| --- | --- |
| `state` | `waiting` for the first list since the start of the machine, `ready`, or `refused` |
| `start` | The value for the next list |
| `reason` | Why it is refused, [see below](#when-it-refuses) |
| `revision`, `generation` | The highest that were accepted |
| `certificate` | `fingerprint`, `generation` and `not_after` |
| `projects` | The projects in force |
| `skipped` | Projects of the list that are left out, each with `project` and `reason` |
| `corrected` | `at` and `kind` of the last change by hand that was put back: `projects`, `name` or `restricted`. A renamed project counts as one of `projects` |

Names of projects and the fingerprint are not for agents.

### A refused list

These change nothing. The answer has the code in `error`.

| Status | Code | What to do |
| --- | --- | --- |
| 422 | `list_malformed` | Correct the form. The list may also be too long |
| 422 | `format_unsupported` | Use the format above |
| 422 | `signature_invalid` | Sign with the key of the gateway that is in the seed and valid now |
| 422 | `wrong_issuer` | Name the gateway of `authority` |
| 422 | `wrong_target` | Name the host ID of the seed |
| 422 | `wrong_start` | Read the status again and sign with its `start` |
| 422 | `old_generation`, `old_revision` | Read the status and go on above its numbers |
| 422 | `revision_conflict` | This revision had other contents. Use a higher one |
| 503 | `no_authority` | Repair the seed. It cannot be read, or has no valid key of the gateway |
| 503 | `verification_unavailable` | Try again. If it stays, look at the log of the program |

### When it refuses

While `state` is `refused`, the provider has no certificate, except as noted.

| Reason | What happened | What to do |
| --- | --- | --- |
| `incus_unavailable` | Incus does not answer. The provider keeps its certificate | Start Incus. The program tries again after five seconds |
| `listener_unavailable` | The address does not answer, or serves another certificate than Incus has. If nobody answers, a running provider keeps its certificate | Look which program listens at `url` |
| `listener_conflict` | Incus is set to listen at another address than `url` | Make `core.https_address` and `url` agree |
| `no_authority` | The seed cannot be read, or has no valid key of the gateway. All projects are closed | Repair the seed |
| `entry_removed` | Somebody removed the certificate from Incus, or a list revoked it. It is not added again | Send a list with a higher generation, if ExOS should work there again |
| `entry_exchanged` | Another certificate had the name of this one, so somebody else had its key. It was removed | Find out who changed it. Then send a list with a higher generation |
| `not_valid` | The certificate is not valid at the time of the machine | Check the clock. If it is right, send a list with a higher generation |
| `state_damaged` | The record or the key cannot be read, does not fit together, or others can use it. Or the program cannot write its files, also below `/run`. All projects are closed | Read the log of the program, and check who wrote there. If others can use the directory, repair its owner and mode. Otherwise send a list with a higher generation |

Every reason that needs no higher generation ends by itself within a minute after the repair.

### A project that is left out

| Reason | What to do |
| --- | --- |
| `missing` | The project does not exist. Create it, or take it off the list. A renamed project needs its new name on the list |
| `unrestricted` | Set `restricted=true` on the project |

The program looks again once a minute.

## What somebody who takes over a part can still do

| Taken over | Can still | Cannot |
| --- | --- | --- |
| **ExOS core** | Have the provider make instances in every project on the list and read all instances there, without an approval and whatever the policy says. Write false entries into the journal | Stop, delete or run commands in an instance, because the provider has no such operation. Reach another project. Change the list |
| **`exos-incus`** | Everything that Incus allows in the projects on the list: make, change, stop and delete instances, run commands in them, read their settings with the passwords in them. Report false results. Copy the key, and use it from wherever the listener can be reached. Exchange its certificate in Incus, or delete it in a version that allows that | Reach another project, or make an instance with more rights than a restricted project allows. Change the list |
| **Whoever holds the signing key** | Open every project that is restricted. The program refuses all others. Remove any restricted client certificate whose name starts with `exos-incus:`, through `revoked`. That includes one that a person gave such a name | Open an unrestricted project, or get administrator's access |
| **The program, or root on the machine** | Everything in Incus, and with a cluster in the whole cluster | |

## Take ExOS off an Incus

A project that is off the list is closed at once. A create that Incus is still working on there runs on, but the provider cannot see its end any more. Its receipt ends as `indeterminate`, so look in Incus whether the instance is there.

An empty list closes all projects and keeps the certificate. To remove the certificate and the files, run this as root:

```sh
systemctl stop exos-incus-access
exos-incus-access remove
```

It refuses while the program runs. If Incus does not answer, the files stay, because only they say which certificate it is. Then turn off both `services.exos.incusAccess` and the provider `services.exos.providers.exos-incus`. Otherwise the program starts again with the machine. The provider alone has neither a package nor a certificate.

## Checks

`mise run check:incus-access` runs the tests of the program. The NixOS test is `nix build .#checks.x86_64-linux.incus-access`.
