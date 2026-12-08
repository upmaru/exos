# Tasks

Start after the ExOS MVP qualifies authenticated discovery and execution, scoped policy, approvals, audit, and recovery. The Macus and Opsmaru integration tasks require corresponding changes in their owning repositories. Record installed and hardware evidence separately from fixture results.

## 1. Deployment policy

- [ ] 1.1 Define a versioned declarative policy for deployment constraints, grants and approvals. Document the three authority modes and test Macus grant intersection, out-of-baseline denial and standalone configuration without a central connection.
- [ ] 1.2 Add verified, atomic policy activation and persistent revision and expiry checks. Exercise wrong issuer, target and enrollment generation, invalid replacement, downgrade, revocation, and expiry during a disconnected restart.

## 2. Governed provider and dispatch (requires 1)

- [ ] 2.1 Bind a verified Tama Dex cassette and target to an installed provider. Document registration and test missing and incompatible providers, digest mismatch, and a standalone service with a non-Incus provider.
- [ ] 2.2 Adapt `opsmaru-incus` for `incus_instance_create` with a scoped backend identity and protected target configuration. Verify the shared request and result schemas, authorized defaults, and exact project, image, profile, network and limits received by a scripted Incus backend.
- [ ] 2.3 Pass the verified principal and target through ExOS discovery, approval, and audit. Verify policy changes between search and execute, mismatched approval, an audit commit failure, and a lost provider reply. Check that denials send zero writes and uncertain outcomes trigger zero automatic retries.

## 3. Macus appliance integration (requires 2)

- [ ] 3.1 Package the optional provider in the Macus appliance. Register the baseline, cassette, and provider through Macus provisioning. Verify bounded initialization and that a restarted appliance still uses the effective local policy.
- [ ] 3.2 Route the existing operation over private authenticated transport from Macus `/mcp` to appliance ExOS. Verify caller and target binding, denial of direct agent writes through alternate MCP, Incus and Docker entry points, and runtime recovery when the guest is down.

## 4. Opsmaru host integration (requires 2 and Opsmaru fleet enrollment)

- [ ] 4.1 Define the ExOS cloud image hand-off and enroll it as a governed host. Verify Opsmaru distributes target-bound policy and a replaced host inherits neither enrollment authority nor active policy.
- [ ] 4.2 Route governed writes from Opsmaru `/mcp` to an enrolled ExOS host. Exercise two targets with the same operation, stale enrollment, unavailable ExOS and explicit target selection. Verify the chosen host records the request and central never falls back to direct Incus for governed writes.

## 5. End-to-end qualification (requires 3 and 4)

- [ ] 5.1 With explicit opt-in, exercise allowed create and denied create against an isolated Macus appliance on Apple Silicon and an isolated Opsmaru-managed ExOS cloud VM. Use a supported workload image other than ExOS. Capture target ID, active policy revision, correlated audit result and native operation reference when available.
- [ ] 5.2 In both environments, verify a withdrawn grant denies new writes, recovery access survives an ExOS outage, and disabling governed mode preserves existing instances and audit records. Record these results separately from strict OpenSpec and fixture checks.
