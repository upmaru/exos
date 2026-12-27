# Design

## Context

[`add-governed-incus-providers`](../add-governed-incus-providers/design.md) puts ExOS between gateway agents and Incus, starting with `incus_instance_create`, and closes every other mutating path, including network and ACL changes, to governed agent credentials. [`add-governed-instance-access`](../add-governed-instance-access/design.md) governs commands and files inside containers and lists network egress as a separate decision. This change makes that decision.

Instances on a Macus appliance attach to the managed Incus bridge `incusbr0`. Incus network ACLs on a bridge have the following properties, as the Incus documentation describes them:

- They can be attached to one instance's NIC (`security.acls` on the NIC device). An ACL on the NIC also filters traffic between instances on the same bridge.
- Traffic that matches no rule gets the default action, `reject` unless configured. Rule destinations are addresses, CIDRs, ranges or, with nftables, address sets. They are never hostnames.
- The baseline rules for the bridge's own DHCP and DNS service are evaluated before ACL rules, so an ACL cannot block DNS queries to the bridge's dnsmasq.
- Established connections are allowed before ACL rules are evaluated.
- ACL groups and network selectors are not supported on bridges.
- Rules can be logged, and `opsmaru-incus` already streams the ACL log.

ExOS enforces egress with those properties and closes the gaps they leave.

## Goals / Non-Goals

**Goals**

- A governed instance reaches only destinations granted to it, enforced outside the instance.
- Agents state the destinations they need when they create an instance and can ask for more later through the existing execution and approval model.
- Grants take effect and are revoked on the running instance without a restart.
- The owner sees each grant and each refused connection in the activity feed.

**Non-Goals**

- Inspecting or decrypting traffic, or filtering by URL path.
- Ingress, port publication and previews, which stay with Incus proxy devices and the Caddy follow-on.
- Instances that are not governed, the native operator path and the appliance's own traffic.
- Preventing an agent from sending data it may read to a destination it was granted.

## Decisions

### 1. Deny egress at each governed instance's NIC

ExOS creates one ACL per governed instance, named from the instance's identity and owned by ExOS, and attaches it to the instance's NIC. The ACL's egress rules allow:

- TCP to the egress proxy's address and port on the governed bridge, and
- the network grants of decision 2, translated to address, protocol and port rules.

`security.acls.default.egress.action` is `reject`, so everything else is refused with an immediate error rather than a timeout. The ACL sets `security.acls.default.ingress.action` to `allow`, so this change does not alter inbound behaviour. Incus applies the ACL in the appliance's firewall, outside the instance, so root inside the container and nested Docker containers cannot remove it. The same holds for a virtual machine, whose NIC is filtered on the appliance side.

ExOS sets `security.mac_filtering`, `security.ipv4_filtering` and `security.ipv6_filtering` on the NIC and pins its addresses (`ipv4.address` and `ipv6.address`). The instance therefore cannot send traffic from another instance's address, and the proxy can identify the connecting instance by source address. Both address families are covered.

Agent credentials cannot change ACLs, NIC devices or networks, because `add-governed-incus-providers` closes those mutating paths. Only the `exos-incus` provider changes ACLs and NIC devices, as part of an admitted step or a removal under decision 7.

**Provider authority.** `add-governed-incus-providers` limits `exos-incus` to a restricted credential for the governed projects. The Incus documentation does not say whether such a certificate can create and edit network ACLs, or which project's ACLs it reaches when a project shares the default project's networks. Task 1.1 settles this on the appliance. If the restricted credential cannot manage these ACLs, this decision is revised before any operation ships. Giving the provider an unrestricted credential is not a fallback.

**Established connections.** Incus allows established connections before ACL rules, so narrowing an ACL does not end a connection already open. Whenever a network grant is removed, for any reason, the `exos-incus` provider applies the narrower ACL first and then deletes the connection-tracking entries for connections that instance opened and the narrower rules no longer allow. The order matters, because a connection opened between the two steps would otherwise survive. Connections opened to the instance from outside are left alone. A removal is confirmed only after both steps. Providers run without network administration rights, so the appliance adds a small helper with that one capability. Only the provider can reach it, and it can do nothing except delete entries whose original source is a pinned address on the governed bridge. Proxied connections are ended by the proxy (decision 3).

### 2. Express egress as grants

| Grant | Matches | Enforced by |
| --- | --- | --- |
| Host grant | A hostname or a `*.suffix` pattern, with ports (443 by default) | The egress proxy |
| Network grant | Address ranges or CIDRs, with protocol and ports | The instance's ACL |

Policy assigns each destination one decision: `allowed`, `needs_approval` or `denied`. A destination that no policy entry covers is `denied`. When several entries match, the most specific wins, and a tie resolves to the more restrictive decision. In baseline mode the effective decision is the more restrictive of the baseline and owner grants, as for every other grant. A Macus baseline can mark a named set of package registries and source hosts `allowed` so that routine work does not wait for a human, and leave everything else `needs_approval`.

An instance's grants are distinct from policy. They are the destinations actually granted to that instance, from its create plan or a later request, each with an optional expiry. Policy bounds what may be granted. A grant that policy no longer permits stops working when the policy changes, even if it has not expired. Network grants always require approval unless the baseline explicitly marks a range `allowed`, because addresses on shared hosting rarely identify one service.

### 3. Proxy HTTPS and HTTP by hostname without terminating TLS

The appliance runs an egress proxy that listens only on the governed bridge. It identifies the instance by source address and checks every connection against that instance's current host grants:

- Each request has one canonical destination host and port. The proxy checks that destination against the grants and connects to that same destination, so a request cannot be approved for one place and sent to another.
- For `CONNECT host:port`, the destination is the requested authority, and the TLS ClientHello's server name must equal its host. A mismatch or a missing server name is refused.
- For plain HTTP, the destination is the authority of the absolute request target, with port 80 when it names none. The `Host` header must name the same host and port. A relative target, or a missing, repeated or different `Host`, is refused. A host grant covers 443 by default, so plain HTTP needs a grant that names its port.
- Each request on a reused client connection is checked separately.
- The proxy resolves the name itself, connects only to an address it checked, and refuses a resolved address that is private, link-local, loopback, multicast, or belongs to the appliance, the Mac or another instance, unless one of the instance's network grants covers that address, TCP and the destination port. The proxy opens this connection itself, so the instance's ACL cannot enforce the port. The allowlist therefore includes the instance's network grants. This stops a granted name that resolves internally from reaching the gateway, Incus or the host.
- It never terminates or inspects TLS beyond the ClientHello, so it needs no certificate in the instance.

A refused request gets HTTP 403 with a short body naming the destination and the operation to request it. The proxy accepts allowlist updates from ExOS per instance without restarting or dropping other instances' connections. On revocation it closes that instance's connections the new allowlist no longer permits, including those that relied on a removed network grant.

ExOS sets `HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY` through the instance's `environment.*` configuration, so commands an agent runs inherit them, including governed commands from `add-governed-instance-access`. `NO_PROXY` covers loopback, because [`add-agent-gateway`](../add-agent-gateway/design.md) serves MCP and relayed models to a container on `127.0.0.1:7300` through an Incus proxy device. That path does not use the NIC, so it needs no egress grant and this change does not limit it. A program that signs in to a model provider directly, without the relay, needs host grants like any other traffic; for subscription-mode agents (`add-agent-gateway`), `agents.provision` and `agents.sign_in.start` bind the program's qualified provider auth and inference host grants into the approval preview and plan digest, and `add-agent-gateway` task 1.3 qualifies both CLIs honoring `HTTPS_PROXY` during login and inference. Software that ignores those variables is rejected by the ACL, and the refusal is recorded. Transparent interception is a later option, because it needs firewall rules outside the ones Incus manages. A virtual machine does not receive Incus environment configuration, so its proxy settings are the owner's or agent's to configure, while the ACL still applies.

The proxy is chosen by a qualification spike (task 1.3). Squid in peek-and-splice mode and a small purpose-built CONNECT proxy in the provider closure are the candidates. The ExOS Caddy ingress provider is not one, because it serves the other direction. The criteria are: server-name check without TLS termination, live per-instance allowlist updates, address refusal after resolution, one checked destination per plain HTTP request, per-connection decision records without paths or payloads, bounded memory per connection, and package-install throughput comparable to direct access.

### 4. Resolve names through the proxy

Because bridge DHCP and DNS rules run before ACL rules, the ACL cannot stop DNS queries to the bridge's dnsmasq, and dnsmasq forwards any name upstream by default. That would let an instance leak data through DNS queries and would let software resolve names the proxy never sees.

ExOS therefore places governed instances on a governed bridge, separate from `incusbr0`. The appliance's NixOS configuration provisions the bridge, so the restricted `exos-incus` credential never needs to create or change networks. Its dnsmasq resolves only local instance names and forwards nothing upstream. Instances need no external resolution: the proxy resolves names for proxied traffic, and network grants use addresses. A governed create plan places the instance's NIC on the governed bridge. Moving an existing instance onto governance is a separate plan and approval.

### 5. Carry initial egress in the create plan

Governed create accepts an optional `egress` input with host grants, network grants and optional expiries. Preparation canonicalizes them and evaluates each against policy. The plan digest covers them, so the approval for a create that needs one also covers its initial egress. A requested destination that policy denies makes the plan refused before submission. ExOS applies the ACL, NIC settings and proxy allowlist before it starts the instance, so the instance never runs without them.

### 6. Request, list and give up egress

| Operation | Effect |
| --- | --- |
| `incus_instance_egress_request` | Ask for host or network grants for one instance, with a reason and optional expiry. |
| `incus_instance_egress_list` | Read the instance's current grants and recent refusals visible to the caller. |
| `incus_instance_egress_release` | Give up some or all of the caller's grants for one instance. |

The list operation is a registered read under a policy grant. Requests and releases use `target_id`, `idempotency_key`, `POST /executions`, the durable step receipt, approvals and the governed outcome stages. The plan binds the instance, the canonical destinations, expiries, the effective policy decisions and the digests of the resulting ACL rule set and proxy allowlist. The approval preview shows the instance, each destination, the agent's reason and the expiry. A request whose destinations are all `allowed` completes without a human. One `denied` destination refuses the whole request with `not_submitted`, and the refusal lists the denied entries.

Admission updates the proxy allowlist and, for network grants, replaces the ACL rules with a conditional update against the ETag ExOS last read. The step is `completed` only when reads of both the proxy allowlist and the ACL report the admitted state. After a lost reply ExOS reads both. If either still differs, the step stays `indeterminate`, because an active ACL does not show that the proxy accepts the granted hosts. ExOS never resends the ACL update automatically. It may reapply the proxy allowlist under the revision rules below.

**Grant revisions.** Each instance has one grant set with a revision that only increases. ExOS commits a new revision in the same transaction that admits, releases, revokes or expires a grant, or removes one after a policy change. Every write to the proxy or the ACL carries the complete grant set of one committed revision, so a delayed write cannot restore a removed grant:

- **Proxy.** The proxy refuses an allowlist with a lower revision than the one it holds, or the same revision with different contents. The same revision with the same contents changes nothing. The proxy starts with no allowlists and refuses all traffic until ExOS loads the current ones. Each update names the proxy start it was prepared for, so a write delayed across a restart is refused too.
- **ACL.** ExOS stores the revision in a `user.*` key of the ACL, so every write changes its ETag. A removal writes the new revision even when the rules it reads already lack the grant, because an earlier update may still be in flight. That update then fails its ETag check.
- **Removals.** A removal that meets an ETag conflict or a lost reply reads the ACL again and writes the current revision until a read confirms it. The revision can include an earlier admitted grant that is still in force and whose own update was never confirmed. Writing it is a new update for the removal, not a resend of the earlier one.
- **Completion.** A step completes when both reads report its revision, or a later one that still contains its grants. If a later revision removed them before they were confirmed, the step stays `indeterminate` and the removal is recorded.
- **Deletion.** Deleting an instance is its final revision. The proxy remembers it until it restarts, so a delayed write cannot recreate the allowlist for an address that another instance later uses.

### 7. Expire and revoke immediately

ExOS removes a grant when it expires, when its agent releases it, when the owner revokes it, or when a policy change no longer permits it. Removal commits a new grant revision, updates the proxy, the ACL and connection tracking as in decisions 1, 3 and 6, and records an event. Expiry does not depend on ExOS being available: allowlist entries and applied ACL rules carry their expiries, the proxy stops honouring an expired entry itself, closing any connection open under it, and the `exos-incus` provider removes expired rules, deletes the matching connection-tracking entries as in decision 1, and reports the removal when ExOS returns. That removal keeps the stored revision and changes the ACL only by deleting rules, which also changes the ETag. ExOS then commits the matching revision. After a restart the provider removes expired rules and deletes every outbound entry the applied rules do not allow before it accepts other work, so a crash between the two steps leaves nothing open. Deleting a governed instance deletes its ACL and allowlist.

### 8. Record refusals without contents

The proxy reports each refused connection, and ExOS reads logged ACL rejections from the Incus ACL log. Both become `refusal` entries in the journal of [`add-execution-journal`](../add-execution-journal/design.md), and so events on the instance in the target activity feed, with the destination host or address, port, protocol and decision. Repeated refusals of the same destination are aggregated with a count within a time window, so a retry loop cannot flood the feed. Events carry no URLs, paths, headers or payloads, and the proxy keeps none. Grants, requests and releases are journaled and appear in the feed as ordinary executions. The journal does not record the traffic itself.

## Risks / Trade-offs

- **Granted hosts can still receive data.** A grant for `github.com` allows pushing to any repository there. Egress grants limit destinations, not content.
- **Domain fronting.** On a shared CDN, a client can send a granted server name and a different HTTP host inside TLS. Without TLS termination the proxy cannot see it. Prefer narrow hostnames and treat broad CDN suffixes as needing approval.
- **Tools that ignore proxy settings fail.** They are refused and the refusal names the cause. Qualification lists the build tools that need extra configuration, such as the Docker daemon's own proxy settings for image pulls.
- **Address grants drift.** Services move addresses, so network grants break or become too broad over time. Keep them rare, require approval and give them expiries.
- **The proxy becomes security-critical.** Keep it small and pinned in the provider closure, and test its refusal of internal addresses.

## Migration Plan

1. Ship after `add-governed-incus-providers` and `add-execution-journal` are qualified, with egress enforcement disabled until qualification passes.
2. Enable it for newly created governed instances on an isolated Macus appliance, with a baseline that preallows package registries and source hosts.
3. Move existing governed instances onto the governed bridge only through an explicit plan.
4. On rollback, keep ACLs in place and leave instances closed to new egress rather than removing enforcement, and keep grant history.
