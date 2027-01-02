# Incus provider

`exos-incus` creates instances on Incus as ExOS admitted them, and reads instances for agents. It is a Mix project of its own in [`providers/exos-incus`](../providers/exos-incus), built on the [provider kit](provider-protocol.md). [`opsmaru_incus`](https://hex.pm/packages/opsmaru_incus) makes the plans and talks to Incus.

**Status.** It has the operations `incus_instance_create`, `incus_instance_list`, `incus_instance_get` and `incus_instance_state_get`, tested against a scripted Incus. The NixOS test of `exos-incus-access` also runs creates and lists with a real one. It also tells ExOS [what its projects use](#what-the-projects-use), tested against the scripted Incus only. It is packaged for NixOS, and [`exos-incus-access`](incus-access.md) gives it its certificate. No host uses it yet. Core sends it approved creates, tested with this provider in front of the scripted Incus, and reads, tested with a scripted provider only.

## Authority

The provider reaches Incus over HTTPS with a client certificate, and checks the server's certificate against a configured fingerprint. It has no setting for the Unix socket, where Incus gives everyone full access.

Before every plan, every create and every read, it asks Incus and refuses unless all of these hold:

- Incus knows the provider by its certificate, and the certificate is in the trust store as a `client` certificate with `restricted: true`.
- The certificate's `projects` include the project. A create without a project means `default`. A read without one is refused with `project_required`, before Incus is asked.
- The project itself has `restricted=true`.

Before it counts [what the projects use](#what-the-projects-use), it checks only the first of these. That question names no project.

A refusal at this point has changed nothing on Incus. An admitted step that is refused is spent. It needs a new plan after the setup is repaired.

## What it creates

A plan holds the full fingerprint of the image and the contents of the profiles. The create sends exactly that, so an alias or a profile that changes afterwards has no effect. The settings that `opsmaru_incus` calls restricted, such as `security.privileged` or a host path, are sent only if ExOS admitted each of them for this step.

Only images in the host's own store can be used. Image remotes are not supported yet.

### The size of the disk

The plan tells ExOS how much disk the instance may take, as `disk_bytes` beside its CPUs and memory. It is the `size` of the root disk, from a profile or from the create itself. A disk in the create replaces that of the profile whole, also its size.

**Without a stated size the amount is not known, and ExOS refuses the create.** The provider never fills in a default of Incus or of the storage pool. So give the root disk of the profile a size, for example `incus profile device set default root size=10GiB --project agents`. Incus applies a new size in a profile to the instances that already use it, too. Every [grant](deployment-policy.md#grants) for creates needs a limit for `disk_bytes` too. Without one it refuses them all.

- **A virtual machine** has a second volume for its state. Its amount is `size` and `size.state` together, and is not known if one of them is missing. The approver sees `size`, and `size.state` only as a name in `omitted`.
- **Attached volumes, `tmpfs:` mounts and paths on the host are not counted.** The approver sees them under `devices`.
- **It is the size that was asked for.** Snapshots can need more, and not every storage pool keeps a container to its size. For a `dir` pool this depends on its file system.

## What the approver sees

With the plan of a create, the provider returns a `preview`. ExOS core seals it for the [person who approves](execution-intake.md#decide-a-governed-write). It describes the instance as Incus would get it, with the settings of its profiles.

```json
{
  "project": "agents", "name": "build-42", "description": "Nightly build",
  "type": "container", "start": true, "ephemeral": false,
  "image": {"remote": "local", "fingerprint": "…"},
  "profiles": ["default"], "networks": ["agents0"],
  "config": {"limits.cpu": "2", "limits.memory": "1GiB"},
  "devices": {"root": {"type": "disk", "path": "/", "pool": "default", "size": "10GiB"}},
  "restricted": {"config": [], "devices": []},
  "omitted": {"config": ["environment.DB_PASSWORD"], "devices": {}}
}
```

- **Values that may be passwords are named, not shown.** `config` and `devices` have the values that a [read](#what-a-read-returns) returns. `omitted` names every other key.
- **A path on the host is shown**, also when it is the `source` of a device. Any other `source`, such as a storage volume, is only named.
- **The description is shown as the agent wrote it.** Do not put secrets there. `ephemeral` says that Incus deletes the instance when it stops.
- **`restricted`** names each setting that `opsmaru_incus` calls restricted. Some of them, such as `raw.lxc`, are also in `omitted`. The approver could then not see what they approve, so ExOS does not ask for that approval.
- **The digest of the plan covers all of it**, also the values that are not shown.

## What a read returns

A read acts in the one project that its input names. It returns Incus's own record, with these differences:

- **Configuration.** An instance's configuration can hold passwords, and an agent passes what it reads to its model. So `config` and `expanded_config` have only the values of `boot.*`, `image.*`, `limits.*` and `security.*`. `devices` and `expanded_devices` have only `type`, `name`, `path`, `pool`, `size`, `readonly`, `network`, `nictype`, `parent`, `hwaddr`, `ipv4.address`, `ipv6.address`, `listen` and `connect`.
- **`omitted`.** Every instance names what was left out, by the part it belongs to. `fields` holds fields of the instance that the provider does not know, for example from a later Incus.
- **No ETag.** It covers the values that are left out, and only an update needs it.

```json
{"omitted": {"config": ["environment.DB_PASSWORD"], "devices": {"data": ["source"]}}}
```

No setting turns this off. Names, descriptions, addresses and image properties are returned, so do not put secrets there. `incus_instance_state_get` returns the state as Incus reports it.

A list has up to `limit` instances (100 unless the input says otherwise, at most 500), and no more than fit into 256 KiB. `count` is the number that Incus has, and `truncated` says whether some are missing. If a single instance is larger than 256 KiB, the read fails with `result_too_large`.

Incus sends the whole list of a project, whatever the `limit` is. If that is larger than 8 MiB, the read is refused with `native_too_large`. That takes about 1,000 instances with 8 KiB each.

A read that Incus refuses gives `not_found` or `native` with the status. The message of Incus is not passed on, because it can quote a value.

## What the projects use

ExOS core asks with [`POST /provider/usage`](provider-protocol.md#usage) before it has a create approved, and again before it admits it. No agent can ask this.

**The provider counts every instance in every project of its certificate**, whoever made it, running or not. The amounts are the limits after the profiles, as [for a create](#the-size-of-the-disk). An instance without a known limit for its CPUs, memory or disk counts in `unlimited`, and in none of the amounts.

- **Everything but `Stopped` counts as running.** A frozen instance keeps its memory. In the status `Error` Incus could not find out.
- **A project that was closed or opened while the provider counted is not in the answer.** Incus shows an empty list for a closed one, and that must not look like an empty project.
- **If Incus refuses, is late or sends something else, there is no answer.** The same holds for a list of instances above 8 MiB and for more than 64 projects. ExOS then admits no create on a target with a `capacity`.
- **The answer has no names of instances and none of their settings.**

`free` is the memory and the disk that Incus reports for the machine at this moment. Incus counts caches as free memory. `free` is `null`, and ExOS asks a person, if Incus does not say one of them, and in two more cases:

- **There are several storage pools.** The question does not say which one the next instance uses. The provider counts the pools that the projects in the answer may use, and those on which there are instances. Whether the `default` project may use them does not matter.
- **Incus is a cluster.** It reports one machine and not all of them.

The provider only reads. It sends at most seven requests and one more for each project, so 71 for 64 projects:

| Requests | What for |
| --- | --- |
| 5 | `/1.0`, its own trust entry, and the names of its projects before and after the one list of all instances |
| 1 for each project | The storage pools that the project may use. It stops at the second pool, or if Incus refuses one of these lists |
| 2 | `/1.0/resources` and the resources of the one pool, if there is only one |

If the time runs out during the last two rows, `free` is `null` and the sums are still in the answer. By the source of Incus 7.0.1 and 7.5.1 a restricted certificate may read all of them, and gets only its own projects and instances. This was read and not tried with a real Incus yet.

## Outcome of a create

The provider sends the create once and answers as soon as Incus has accepted it. It then follows the operation and stores the end in the receipt. Reading the receipt also waits for the end, up to the request's deadline.

| What happened | Receipt |
| --- | --- |
| Incus could not be reached, or refused with a 4xx status | `not_submitted` |
| Incus accepted the create | `accepted`, with the operation as native reference |
| The operation ended, well or not | `completed`, and `result` says which |
| The answer was lost, or Incus answered with a 5xx status | `indeterminate` |
| Incus no longer knows the operation, and the provider did not see its end | `indeterminate` |

Incus forgets an operation five seconds after its end, and at a restart. The provider therefore waits at Incus for the end, whether or not somebody reads the receipt. After its own restart it goes on with the operations that are still open. An accepted create becomes `indeterminate` only if Incus forgot the operation before the provider saw its end, for example because the provider was down for longer than that or Incus restarted. The provider does not look for an instance of the same name, because that does not prove who created it.

## Settings

The release reads the variables that every provider gets, `EXOS_PROVIDER_SOCKET`, `EXOS_PROVIDER_PEERS`, `EXOS_PROVIDER_TARGET`, `EXOS_PROVIDER_GENERATION`, `EXOS_PROVIDER_BUNDLE`, `STATE_DIRECTORY` and `CREDENTIALS_DIRECTORY`. The last one holds three files, which [`exos-incus-access`](incus-access.md) makes:

| File | Contents |
| --- | --- |
| `incus.json` | `url`, the HTTPS origin of Incus such as `https://127.0.0.1:8443`, and `fingerprint`, the SHA-256 of the certificate that Incus serves there |
| `incus-client.crt`, `incus-client.key` | The certificate and key of the provider |

The provider does not start if a setting is missing or unusable. `ExOS.Incus.Application.package/1` writes the bundle.

## Checks

`mise run check:incus` runs the provider's checks. `mise run check:create` then sends creates through ExOS core and this provider, which runs in a process of its own that the tests kill. `mise run check` includes both. The tests start the whole provider and call it over its socket. Behind it is an HTTPS server with scripted answers that records every request, so the tests can count the creates.
