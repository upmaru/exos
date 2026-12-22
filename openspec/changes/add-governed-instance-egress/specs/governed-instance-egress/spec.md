# Governed instance egress

## Purpose

Defines how ExOS limits where governed Incus instances may connect, how agents state and request the destinations they need, and how grants, revocations and refusals are enforced and reported.

## ADDED Requirements

### Requirement: Default-deny egress for governed instances

ExOS SHALL attach an ExOS-owned Incus network ACL to the NIC of every governed instance before the instance starts. The ACL SHALL reject all egress except TCP to the appliance's egress proxy and the instance's network grants, and SHALL leave ingress unchanged. ExOS SHALL enable MAC, IPv4 and IPv6 filtering on the NIC and pin its addresses. Agent credentials SHALL NOT be able to change the ACL, the NIC or the network.

#### Scenario: Connection to an ungranted address

- **WHEN** a process in a governed instance opens a TCP connection to an address that no network grant covers
- **THEN** the connection is rejected in the appliance's firewall and does not reach the destination

#### Scenario: Root inside the instance

- **WHEN** root inside a governed container flushes its own firewall rules and retries an ungranted connection
- **THEN** the connection is still rejected, because the ACL is enforced outside the instance

#### Scenario: Traffic to another instance

- **WHEN** a governed instance connects to another instance on the same bridge without a network grant for it
- **THEN** the connection is rejected

#### Scenario: Address spoofing

- **WHEN** a governed instance sends traffic with another instance's source address
- **THEN** Incus address filtering drops it and the proxy never attributes it to the other instance

#### Scenario: Agent tries to remove the ACL

- **WHEN** an agent credential attempts to change the instance's NIC, the ACL or the network
- **THEN** the request is refused, because those mutating paths are closed to governed agent credentials

### Requirement: Egress grants

Policy SHALL express egress as host grants (a hostname or `*.suffix` pattern with ports) and network grants (address ranges with protocol and ports), each with the decision `allowed`, `needs_approval` or `denied`. A destination no policy entry covers SHALL be `denied`. The most specific entry SHALL decide, a tie SHALL resolve to the more restrictive decision, and in baseline mode the effective decision SHALL be the more restrictive of the baseline and owner grants. A network grant SHALL need approval unless the baseline explicitly marks its range `allowed`. An instance's grants SHALL stop working as soon as policy no longer permits them.

#### Scenario: Preallowed registry

- **WHEN** the baseline marks `registry.npmjs.org` `allowed` and an agent requests it for an instance
- **THEN** the request completes without approval and the instance can reach it

#### Scenario: Destination outside policy

- **WHEN** an agent requests `paste.example.net` and no policy entry covers it
- **THEN** the request is refused with `not_submitted`, the refusal names `paste.example.net` as denied, and no grant changes

#### Scenario: Policy narrows after a grant

- **WHEN** an instance holds a grant for `api.example.com` and the owner changes policy to deny it
- **THEN** the instance can no longer reach `api.example.com` and the feed records the removal

### Requirement: Hostname enforcement at the egress proxy

The egress proxy SHALL listen only on the governed bridge and identify the connecting instance by source address. For every request it SHALL derive one canonical destination host and port, use that destination for both the grant check and the outgoing connection, and allow the request only when the host and port match one of that instance's host grants. For `CONNECT` the destination SHALL be the requested authority and the TLS server name SHALL equal its host. For plain HTTP the destination SHALL be the authority of the absolute request target, with port 80 when it names none, and the proxy SHALL refuse a request whose target is not absolute or whose `Host` header is missing, repeated or names a different host or port. The proxy SHALL check each request on a reused client connection separately. It SHALL connect only to an address it resolved and checked for that request. It SHALL refuse a resolved address that is private, link-local, loopback, multicast or belongs to the appliance, the Mac or another instance unless one of the instance's network grants covers that address, TCP and the destination port. It SHALL NOT terminate TLS. A refused request SHALL receive HTTP 403 naming the destination and the operation that requests access.

#### Scenario: Granted host

- **WHEN** an instance with a host grant for `github.com` on 443 runs `git clone https://github.com/upmaru/exos`
- **THEN** the proxy tunnels the connection and the clone succeeds

#### Scenario: Server name mismatch

- **WHEN** a client sends `CONNECT github.com:443` and then a TLS ClientHello whose server name is `evil.example`
- **THEN** the proxy closes the tunnel and records a refusal

#### Scenario: HTTP target and Host header disagree

- **WHEN** an instance granted `packages.example.com` on 80 sends `GET http://evil.example/` with `Host: packages.example.com`, or the reverse
- **THEN** the proxy refuses the request, opens no outgoing connection and records a refusal

#### Scenario: HTTP to an ungranted port

- **WHEN** an instance granted `packages.example.com` on 80 requests `http://packages.example.com:8080/`
- **THEN** it receives HTTP 403 that names `packages.example.com:8080` and no connection to that port is opened

#### Scenario: Second request on a reused connection

- **WHEN** a client sends a granted plain HTTP request and then a request for an ungranted host on the same connection
- **THEN** the proxy refuses the second request

#### Scenario: Granted name resolves internally

- **WHEN** a granted hostname resolves to the appliance's address or the gateway's address
- **THEN** the proxy refuses the connection

#### Scenario: Internal address granted on another port

- **WHEN** a host granted on 443 resolves to a private address that a network grant covers only on TCP 8443
- **THEN** the proxy refuses the connection to 443

#### Scenario: Ungranted host

- **WHEN** an instance requests `CONNECT example.org:443` without a grant
- **THEN** it receives HTTP 403 that names `example.org:443` and `incus_instance_egress_request`

### Requirement: Governed name resolution

ExOS SHALL place governed instances on a governed bridge whose resolver answers only local instance names and forwards no query upstream. Moving an existing instance onto the governed bridge SHALL require its own plan and approval.

#### Scenario: External name lookup

- **WHEN** a process in a governed instance resolves `example.org` through the bridge resolver
- **THEN** it receives no external answer and the query does not leave the appliance

#### Scenario: DNS used to leak data

- **WHEN** a process queries names that encode data under a domain the attacker controls
- **THEN** no query reaches that domain's servers

### Requirement: Initial egress in governed create

Governed create SHALL accept optional host and network grants with optional expiries. Preparation SHALL evaluate each against policy and include them in the plan digest, so an approval of the create covers them. A plan with a denied destination SHALL be refused before submission. ExOS SHALL apply the ACL, NIC settings and proxy allowlist before the instance starts.

#### Scenario: Create with egress

- **WHEN** an agent creates an instance with host grants for `hex.pm` and `github.com` and the owner approves the plan
- **THEN** the instance starts with exactly those destinations reachable

#### Scenario: Denied destination in a create plan

- **WHEN** a create plan includes a destination that policy denies
- **THEN** the create is refused with `not_submitted` and no instance is created

#### Scenario: Grant changed after approval

- **WHEN** the egress section of a create plan differs from the one the owner approved
- **THEN** submission is refused because the plan digest does not match

### Requirement: Requesting and giving up egress

ExOS SHALL provide `incus_instance_egress_request` and `incus_instance_egress_release` to gateway agents through the governed execution resource, with the same target selection, idempotency key, durable receipt, approvals and outcome stages as governed create. It SHALL provide `incus_instance_egress_list` as a registered read that needs a policy grant and changes nothing. The plan SHALL bind the instance, canonical destinations, expiries, effective decisions and the digests of the resulting ACL rule set and proxy allowlist. An admitted grant SHALL take effect on the running instance without a restart. ExOS SHALL update the ACL with a conditional request and SHALL NOT resend it after a lost reply. ExOS SHALL record `completed` only when reads of both the ACL and the proxy allowlist report the admitted revision, or a later one that still contains the step's grants, and the step SHALL stay `indeterminate` until then.

#### Scenario: Agent asks for a new host

- **WHEN** an agent requests `api.stripe.com` for an instance, policy marks it `needs_approval`, and the owner approves
- **THEN** the instance can reach `api.stripe.com` without restarting and the feed shows the request, the approval and the grant

#### Scenario: Owner denies a request

- **WHEN** the owner denies an egress request
- **THEN** the step closes without changing the proxy or the ACL

#### Scenario: Lost reply during an ACL update

- **WHEN** the reply to an admitted ACL update is lost
- **THEN** ExOS reads the ACL and the proxy allowlist, records `completed` only if both report the admitted state, and otherwise keeps the step `indeterminate` without resending the ACL update

#### Scenario: ACL applied while the proxy holds the old allowlist

- **WHEN** a request with host and network grants loses its reply, and a read finds the admitted ACL rule set but the previous proxy allowlist
- **THEN** the step stays `indeterminate` until ExOS has reapplied the allowlist and a read confirms it

#### Scenario: Agent gives up a grant

- **WHEN** an agent releases its grant for `api.stripe.com`
- **THEN** the instance can no longer reach it

### Requirement: Ordered grant updates

ExOS SHALL keep one grant set per instance with a revision that increases in the same transaction as every grant and removal. Each proxy or ACL write by ExOS SHALL carry the complete grant set of one committed revision. The proxy SHALL refuse a lower revision, the same revision with different contents, and an update prepared for an earlier proxy start, and SHALL refuse all traffic for an instance until ExOS has loaded its current allowlist. ExOS SHALL store the revision in the ACL so that every write, including a removal that changes no rule, invalidates earlier conditional updates. ExOS MAY reapply the current allowlist. ExOS SHALL repeat a removal from a fresh read after a conflict or lost reply until a read confirms it. Deleting an instance SHALL be its final revision, after which the proxy SHALL refuse any allowlist for it.

#### Scenario: Delayed allowlist update after a revocation

- **WHEN** an allowlist update for revision 7 is delayed, the owner revokes one of its grants as revision 8, and the update for revision 7 then reaches the proxy
- **THEN** the proxy refuses revision 7 and the revoked destination stays unreachable

#### Scenario: Delayed ACL update after a revocation

- **WHEN** the reply to an ACL update for a network grant is lost, the owner revokes that grant before the update takes effect, and the update then reaches Incus
- **THEN** Incus rejects it because the revocation changed the ETag

#### Scenario: Delayed allowlist update after deletion

- **WHEN** an allowlist update for a deleted instance arrives after another instance has taken its address
- **THEN** the proxy refuses the update and the new instance gains no destinations

#### Scenario: Proxy restarts

- **WHEN** the proxy restarts and an update prepared for its previous start arrives before ExOS loads the current allowlists
- **THEN** the proxy refuses the update and all traffic until the current allowlists are loaded

### Requirement: Expiry and revocation

ExOS SHALL remove a grant when it expires, is released, is revoked by the owner or is no longer permitted by policy. Removal SHALL update the proxy and the ACL, SHALL end proxied connections and delete connection-tracking entries that the narrower grants no longer allow, including proxied connections that relied on a removed network grant, and SHALL record an event. The narrower ACL SHALL be in force before those entries are deleted, and a removal SHALL be confirmed only after both. The proxy and the Incus provider SHALL enforce the expiries of applied grants while ExOS is unavailable, including ending connections open under them. After a restart the provider SHALL remove expired rules and delete outbound connection-tracking entries that the applied rules do not allow before accepting other work. The component that deletes connection-tracking entries SHALL be reachable only by the provider and limited to entries originating from governed instances. Deleting a governed instance SHALL delete its ACL and allowlist.

#### Scenario: Open connection when a grant expires

- **WHEN** a host grant expires while the instance has a tunnel open to that host
- **THEN** the proxy closes the tunnel and a new connection is refused

#### Scenario: Grant expires while ExOS is unavailable

- **WHEN** a host grant and a network grant expire while ExOS is stopped and the instance has a connection open under each
- **THEN** the proxy closes its connection and refuses the host, the provider removes the expired ACL rules and deletes the matching connection-tracking entries so the other connection stops passing traffic, and ExOS records both removals after it returns

#### Scenario: Provider stops between the two steps

- **WHEN** the provider stops after narrowing the ACL and before deleting connection-tracking entries
- **THEN** it deletes the entries after it restarts and before it accepts other work

#### Scenario: Revoked network grant with an established connection

- **WHEN** the owner revokes a network grant while a connection under it is established
- **THEN** the provider narrows the ACL, deletes the matching connection-tracking entries and the connection stops passing traffic

### Requirement: Refusals reported without contents

ExOS SHALL record refused proxy connections and logged ACL rejections as `refusal` entries in the execution journal, visible as events on the instance in the target activity feed, with destination, port, protocol and decision. Repeated refusals of one destination SHALL be aggregated with a count within a time window. Journal entries, events and logs for refused connections SHALL NOT contain URLs, paths, headers or payloads.

#### Scenario: Refused connection

- **WHEN** a build tool repeatedly fails to reach `objects.example-cdn.net:443`
- **THEN** the owner sees one aggregated refusal event for that destination with a count, and no URL

#### Scenario: Tool ignores the proxy

- **WHEN** software ignores `HTTPS_PROXY` and connects directly to an ungranted address
- **THEN** the ACL rejects it and the logged rejection appears as an event

### Requirement: Virtual machines

ExOS SHALL apply the ACL, address filtering and governed bridge to governed virtual machines as to containers. ExOS SHALL NOT claim to configure proxy settings inside a virtual machine.

#### Scenario: Virtual machine without proxy settings

- **WHEN** software in a governed virtual machine without proxy settings connects to an ungranted address
- **THEN** the ACL rejects the connection
