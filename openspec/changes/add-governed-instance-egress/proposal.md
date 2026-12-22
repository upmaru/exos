# Proposal

## Why

Agents that create a governed instance usually go on to do development work in it: clone a repository, install packages and call APIs. [`add-governed-incus-providers`](../add-governed-incus-providers/proposal.md) governs what an agent may create, and [`add-governed-instance-access`](../add-governed-instance-access/proposal.md) governs what it may run and read inside a container, but nothing limits where the instance may connect. An agent that can read source code could send it anywhere, and a compromised dependency could do the same. Owners want an instance to reach only the destinations its agent asked for when it created the instance, and to approve anything more along the way.

## What Changes

- Deny outbound traffic from governed instances by default. ExOS attaches an Incus network ACL to each governed instance's network interface that rejects all egress except to the appliance's egress proxy and to destinations explicitly granted at the network level. The ACL is enforced in the appliance, outside the instance, so root inside the instance cannot remove it. ExOS also turns on Incus address filtering so an instance cannot pose as another.
- Add an egress proxy in the appliance that allows HTTPS and HTTP only to hostnames granted to the connecting instance. It checks the requested host and port, connects only to that destination, and checks the TLS server name without terminating TLS, and it refuses private, link-local and appliance addresses unless they are granted.
- Put governed instances on a governed bridge whose resolver does not resolve external names, so DNS cannot be used to leak data or bypass the proxy. The proxy resolves the names it is allowed to reach.
- Extend the allowlist policy with egress grants: hostname patterns with ports for proxied traffic, and address ranges with protocols and ports for traffic that cannot use a proxy. Each grant is allowed, needs approval or is denied. A Macus baseline can preallow common package registries and source hosts.
- Let the governed create plan carry the instance's initial egress grants, so the approval for a new instance covers where it may connect.
- Add agent operations to request more egress for an instance, list its grants and give up a grant. A request runs through the governed execution resource with its plan, approval and activity events, and an admitted grant takes effect on the running instance without a restart.
- Apply grant expiry and revocation immediately, closing proxied connections and connection-tracking entries that the narrower grants no longer allow.
- Record refused connections as rate-limited activity events with the instance, destination, port and the operation an agent can use to ask for access. Keep URLs, payloads and request contents out of events and logs.

## Capabilities

### New Capabilities

- `governed-instance-egress` covers default-deny egress for governed instances, the egress proxy, governed DNS, egress grants, initial egress in the create plan, requesting and giving up egress, revocation and refusal events.

### Modified Capabilities

None. This change depends on the `deployment-policy` and `governed-provider-execution` capabilities that `add-governed-incus-providers` introduces, and adds its requirements in a separate capability so that change can be archived first. It records grants and refusals through `add-execution-journal`. It is independent of `add-governed-instance-access`, which governs commands and files.

## Impact

- Requires `add-governed-incus-providers` to be qualified: policy modes, the private execution API, receipts, approvals and the target activity feed.
- Requires `add-execution-journal`, which records egress grants and refusals.
- `providers/exos-incus/` gains the egress contracts and manages per-instance ACLs and address filtering. The appliance's NixOS configuration provisions the governed bridge. The egress proxy is a new supervised service in the appliance, chosen by a qualification spike (design decision 3). A small helper with only the network administration capability deletes connection-tracking entries for the provider.
- `opsmaru-incus` needs typed network ACL reads and conditional updates with ETags, and the ACL log stream it already provides.
- Macus shows initial egress in the create approval, egress requests in its approvals, each instance's grants on the network map, and egress grants in its policy editor. Instances that are not governed are unaffected.
