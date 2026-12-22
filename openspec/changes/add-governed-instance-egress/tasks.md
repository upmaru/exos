# Tasks

Start after `add-governed-incus-providers` and `add-execution-journal` are qualified. Record enforcement qualification and hardware evidence separately from fixture results.

## 1. Enforcement qualification

- [ ] 1.1 On the appliance kernel and its NixOS firewall, attach a bridge ACL to a container NIC and verify: default `reject` egress, ingress unchanged, intra-bridge filtering, live rule updates on a running instance, MAC and IP filtering against spoofing, both address families, and ACL log streaming through `opsmaru-incus`. Verify that an established connection survives an ACL change and that deleting its connection-tracking entries stops it. Repeat for a virtual machine. Verify that changing only a `user.*` key of an ACL changes its ETag and that an update with the earlier ETag is then refused. Perform the ACL and NIC changes with the provider's restricted, project-scoped credential, and revise design decision 1 if it cannot make them.
- [ ] 1.2 Provision a governed bridge from the appliance's NixOS configuration whose dnsmasq forwards nothing upstream. Verify that instances get no external answers and that queries under an attacker-controlled domain never reach its servers.
- [ ] 1.3 Choose the egress proxy (Squid peek-and-splice or a purpose-built CONNECT proxy) against the criteria in design decision 3. Verify server-name mismatch refusal, plain HTTP with a mismatched, missing or repeated `Host`, an ungranted port, a relative target, an ungranted second request on a reused connection, refusal of internal addresses after resolution, including an address granted only on another port, refusal of stale revisions and of updates from before a proxy restart, live per-instance updates without dropping other instances' connections, closing connections on revocation, and package-install throughput.

## 2. Policy

- [ ] 2.1 Add host and network egress entries to baseline and owner grants. Test most-specific matching, ties, the default `denied`, baseline and owner intersection, network grants needing approval by default, and grants that stop working when policy narrows.

## 3. Provider and enforcement

- [ ] 3.1 Add typed network ACL reads and conditional updates with ETags and `user.*` keys to `opsmaru-incus`, with differential evidence against real Incus.
- [ ] 3.2 Attach instances to the governed bridge and manage per-instance ACLs, NIC filtering, pinned addresses and proxy environment in `providers/exos-incus/`. Verify the instance never starts before they are applied, that its ACL is deleted with it, and that a container still reaches the agent gateway on loopback with the proxy environment set.
- [ ] 3.3 Add the connection-tracking helper as its own unit with only the network administration capability. Verify that only the provider reaches it, and that it refuses addresses outside the governed bridge and leaves inbound connections alone.
- [ ] 3.4 Run the chosen proxy as a supervised appliance service fed by ExOS per-instance allowlists. Verify HTTP 403 bodies and that the proxy keeps no URLs or payloads.

## 4. Execution

- [ ] 4.1 Add the `egress` input to governed create and include it in the plan digest. Exercise approval covering initial egress, a denied destination, and a changed egress section after approval.
- [ ] 4.2 Add `incus_instance_egress_request` and `incus_instance_egress_release` through the governed execution resource, and `incus_instance_egress_list` as a registered read. Exercise an `allowed` request, an approved and a denied request, a lost reply during the ACL update with no resend, and release. For a request with host and network grants, verify the step stays `indeterminate` while only the ACL or only the proxy reports the admitted state. Verify that listing needs a read grant and changes nothing.
- [ ] 4.3 Apply expiry, owner revocation and policy narrowing through ordered grant revisions. Delay an allowlist update and an ACL update past a revocation and verify neither restores access. Delay an allowlist update past an instance's deletion and the reuse of its address. Lose a removal's reply and verify it completes from a fresh read. Let host and network grants expire while ExOS is stopped with a connection open under each, and verify both connections stop. Stop the provider between narrowing the ACL and deleting connection-tracking entries, and verify it finishes after restart. Verify proxied connections close and connection-tracking entries are deleted.
- [ ] 4.4 Report proxy refusals and logged ACL rejections as aggregated `refusal` journal entries and feed events without URLs or payloads.

## 5. Macus integration

- [ ] 5.1 In Macus, show initial egress in the create approval, egress requests in approvals, each instance's grants on the network map and egress entries in the policy editor, with a baseline that preallows common package registries and source hosts.

## 6. End-to-end qualification

- [ ] 6.1 With explicit opt-in, on an isolated Macus appliance, have an agent create an instance with initial egress, clone and build a project, be refused an ungranted host, request it, receive approval and continue. Capture execution IDs, plan digests, policy identity, ACL rule set digests and refusal events.
