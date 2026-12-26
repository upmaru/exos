# Deployment policy

Deployment policy says which governed operations a caller may run on a host, and on what. It is an allowlist: ExOS refuses anything a policy does not list.

**Status.** The [document format](../lib/exos/policy/document.ex) and its [evaluation](../lib/exos/policy.ex) exist as library code. No governed provider is registered and no request is decided by this policy yet. Core capabilities keep using their [host grants](capability-dispatch.md).

## Modes

Trusted deployment configuration selects one mode. The mode decides who writes policy.

| Mode | Documents | Who writes them | What a caller may do |
| --- | --- | --- | --- |
| `baseline` | `baseline` and `owner_grants` | The provisioner installs the baseline. An owner that the baseline names grants within it. | What the caller's scopes, the baseline and the owner grants all allow |
| `enrolled` | `central` | A central authority | What the caller's scopes and the central policy both allow |
| `standalone` | `standalone` | The local operator | What the caller's scopes and the local policy both allow. No central connection is needed. |

A mode accepts only its own documents and needs all of them. In `baseline` mode a host without owner grants therefore allows nothing. Changing the mode starts a new installation. The documents of the old mode and every approval given under it stop counting, and switching back does not revive them.

## Document format

A policy is one JSON object of at most 256 KiB in the format `exos-policy/1`. The format version is independent of the policy revision. ExOS refuses an unknown format, an unknown or repeated field, a repeated value and a wildcard. The digest is the SHA-256 of the document's canonical JSON, so whitespace and key order do not change it, but the order of a list does.

| Field | Meaning |
| --- | --- |
| `format`, `kind` | `exos-policy/1` and one of the four kinds above |
| `issuer` | Who wrote the document. For owner grants this is the owner's principal. |
| `target` | The ID of the host the document is for |
| `generation` | The enrollment generation. Required in `central`, refused elsewhere. |
| `revision` | A positive integer. A change needs a higher one. |
| `not_before`, `expires_at` | Optional validity window in Unix milliseconds. `expires_at` is exclusive and required in `central`. |
| `owners` | Principals who may write owner grants. Required in `baseline`, refused elsewhere. |
| `grants` | Up to 256 grants, described below |
| `approvers` | Who may decide approvals. Each entry lists `principals`, `targets`, `operations` and `projects`. |
| `operator_readers` | Who may read every caller's activity. Each entry lists `principals` and `targets`. |

### Grants

`id`, `principals`, `targets`, `operations` and `approval` are required. A list that is left out allows nothing.

| Field | Lists |
| --- | --- |
| `principals`, `targets`, `operations` | Exact caller, target and operation IDs |
| `projects`, `profiles`, `networks`, `instance_types` | Exact names |
| `images`, `image_remotes` | Full 64-character image fingerprints, and the names of the remotes they may come from. `local` is the host's own image store. |
| `config_keys` | Exact configuration keys. `raw.*` is refused, so list `raw.lxc`. |
| `device_types`, `host_paths` | Device types, and the exact host paths a device may use. A listed directory does not cover what is below it. |
| `limits` | The highest amount per resource, such as `{"cpu": 4}`. The provider names the resources. |
| `approval` | `restricted` asks for an approval when a request uses a restricted setting. `always` asks for one every time. |

## How a request is decided

ExOS evaluates the provider's resolved plan, including everything its profiles expand to.

1. The caller's verified scopes must include every scope the operation requires.
2. In each document one single grant must cover the whole request. ExOS never combines fields of two grants.
3. Limits must match in both directions. A request is refused if it exceeds a cap, uses a resource the grant does not cap, leaves a capped resource unstated or asks for an unbounded amount. Give operations that consume nothing their own grant without limits.
4. A setting the provider classifies as restricted, or a device with a host path, also needs an approval. An approval never replaces a grant.

If several grants cover the request and one of them has `approval: "always"`, an approval is needed.

An approval counts only for the same caller, target, enrollment generation, operation, plan digest and policy installation, and only until it expires. Its approver must be named for the operation and project in every document of the mode, and cannot be the requester.

A refusal names the document and what was missing, for example the config key `security.nesting`.

## Examples

A baseline that allows containers from one image in two projects:

```json
{
  "format": "exos-policy/1",
  "kind": "baseline",
  "issuer": "macus",
  "target": "exos-vz-1",
  "revision": 4,
  "owners": ["owner"],
  "grants": [{
    "id": "containers",
    "principals": ["agent:claude"],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "projects": ["agents", "builds"],
    "images": ["a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"],
    "image_remotes": ["images"],
    "profiles": ["default"],
    "networks": ["agents0"],
    "instance_types": ["container"],
    "config_keys": ["limits.cpu", "limits.memory", "security.nesting"],
    "device_types": ["disk", "nic"],
    "limits": {"cpu": 8, "memory_bytes": 17179869184},
    "approval": "restricted"
  }],
  "approvers": [{
    "principals": ["owner"],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "projects": ["agents", "builds"]
  }],
  "operator_readers": [{"principals": ["owner"], "targets": ["exos-vz-1"]}]
}
```

Owner grants that narrow it to one project, smaller limits and an approval every time. `security.nesting` is not listed, so it is refused:

```json
{
  "format": "exos-policy/1",
  "kind": "owner_grants",
  "issuer": "owner",
  "target": "exos-vz-1",
  "revision": 12,
  "grants": [{
    "id": "claude-builds",
    "principals": ["agent:claude"],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "projects": ["builds"],
    "images": ["a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"],
    "image_remotes": ["images"],
    "profiles": ["default"],
    "networks": ["agents0"],
    "instance_types": ["container"],
    "config_keys": ["limits.cpu", "limits.memory"],
    "device_types": ["disk", "nic"],
    "limits": {"cpu": 2, "memory_bytes": 4294967296},
    "approval": "always"
  }],
  "approvers": [{
    "principals": ["owner"],
    "targets": ["exos-vz-1"],
    "operations": ["incus_instance_create"],
    "projects": ["builds"]
  }]
}
```

Central policy for one enrollment of one host. This revision grants nothing, which is how an authority withdraws everything:

```json
{
  "format": "exos-policy/1",
  "kind": "central",
  "issuer": "opsmaru",
  "target": "tgt_7c1f9e",
  "generation": 3,
  "revision": 18,
  "expires_at": 1798761600000,
  "grants": []
}
```

Standalone policy for a read that consumes nothing:

```json
{
  "format": "exos-policy/1",
  "kind": "standalone",
  "issuer": "operator",
  "target": "exos-lab",
  "revision": 1,
  "grants": [{
    "id": "read-instances",
    "principals": ["agent:pi"],
    "targets": ["exos-lab"],
    "operations": ["incus_instance_get"],
    "projects": ["agents"],
    "approval": "restricted"
  }]
}
```
