# Tasks

Start after `add-governed-incus-providers` is qualified. Record enforcement qualification and hardware evidence separately from fixture results.

## 1. Enforcement qualification

- [ ] 1.1 On the appliance kernel and its NixOS firewall, attach a bridge ACL to a container NIC and verify: default `reject` egress, ingress unchanged, intra-bridge filtering, live rule updates on a running instance, MAC and IP filtering against spoofing, both address families, and ACL log streaming through `opsmaru-incus`. Verify that an established connection survives an ACL change and that deleting its connection-tracking entries stops it. Repeat for a virtual machine.
- [ ] 1.2 Create a governed bridge whose dnsmasq forwards nothing upstream. Verify that instances get no external answers and that queries under an attacker-controlled domain never reach its servers.
- [ ] 1.3 Choose the egress proxy (Squid peek-and-splice or a purpose-built CONNECT proxy) against the criteria in design decision 3. Verify server-name mismatch refusal, refusal of internal addresses after resolution, live per-instance updates without dropping other instances' connections, closing connections on revocation, and package-install throughput.

## 2. Policy

- [ ] 2.1 Add host and network egress entries to baseline and owner grants. Test most-specific matching, ties, the default `denied`, baseline and owner intersection, network grants needing approval by default, and grants that stop working when policy narrows.

## 3. Provider and enforcement

- [ ] 3.1 Add typed network ACL reads and conditional updates with ETags to `opsmaru-incus`, with differential evidence against real Incus.
- [ ] 3.2 Manage the governed bridge, per-instance ACLs, NIC filtering, pinned addresses and proxy environment in `providers/exos-incus/`. Verify the instance never starts before they are applied and that its ACL is deleted with it.
- [ ] 3.3 Run the chosen proxy as a supervised appliance service fed by ExOS per-instance allowlists. Verify HTTP 403 bodies and that the proxy keeps no URLs or payloads.

## 4. Execution

- [ ] 4.1 Add the `egress` input to governed create and include it in the plan digest. Exercise approval covering initial egress, a denied destination, and a changed egress section after approval.
- [ ] 4.2 Add `incus_instance_egress_request`, `incus_instance_egress_list` and `incus_instance_egress_release` through the governed execution resource. Exercise an `allowed` request, an approved and a denied request, a lost reply during the ACL update with no resend, and release.
- [ ] 4.3 Apply expiry, owner revocation and policy narrowing. Verify proxied connections close and connection-tracking entries are deleted.
- [ ] 4.4 Report proxy refusals and logged ACL rejections as aggregated feed events without URLs or payloads.

## 5. Macus integration

- [ ] 5.1 In Macus, show initial egress in the create approval, egress requests in approvals, each instance's grants on the network map and egress entries in the policy editor, with a baseline that preallows common package registries and source hosts.

## 6. End-to-end qualification

- [ ] 6.1 With explicit opt-in, on an isolated Macus appliance, have an agent create an instance with initial egress, clone and build a project, be refused an ungranted host, request it, receive approval and continue. Capture execution IDs, plan digests, policy identity, ACL rule set digests and refusal events.
