# Tasks

Start after the ExOS MVP qualifies authenticated discovery and execution, scoped policy, approvals, audit and recovery, and after `record-system-operations` supplies persistent storage and operation history. The Macus, Opsmaru, `opsmaru-incus` and Tama Dex tasks require changes in their owning repositories. Record installed and hardware evidence separately from fixture results. Qualify tasks 2.2 to 2.4 together against a scripted Incus backend that records each native request and counts submissions.

## 1. Deployment policy

- [ ] 1.1 Define a versioned allowlist policy format for principals, targets, operations, projects, image identities and remotes, profiles, networks, instance types, config keys, device types, limits and approvals. Document the `baseline`, `enrolled` and `standalone` modes. Test owner-grant intersection, out-of-baseline denial, an unlisted config key, a restricted setting without approval, a mode change and standalone configuration without a central connection.
- [ ] 1.2 Add verified, atomic activation with persistent revision, digest, expiry and time high-water mark. Exercise wrong issuer, target and enrollment generation, malformed and older policy, an idempotent same-revision reinstall, a same-revision digest conflict, revocation after discovery, expiry during a disconnected restart, a clock moved backwards, and loss or rollback of protected storage.
- [ ] 1.3 Record the effective policy identity with each decision, including both revisions and the effective digest in `baseline` mode. Test an owner withdrawing a grant between approval and admission while the baseline revision stays fixed, a policy activating after the final check, and withdrawal of governed discovery when no valid policy is active.

## 2. Governed provider and dispatch (requires 1)

- [ ] 2.1 Bind a verified Tama Dex cassette and target to an installed provider with a restricted Incus credential and restricted projects. Document registration and test missing and incompatible providers, digest mismatch, an unrestricted certificate or admin socket, an unrestricted project, and a standalone service with a non-Incus provider.
- [ ] 2.2 Add a read-only preparation step and plan submission for `incus_instance_create` in `opsmaru-incus`. Verify the canonical plan, full fingerprint submission, expanded profile contents, refusal of ambiguous fingerprints and unresolved aliases, and that moving an alias after approval submits only the approved fingerprint.
- [ ] 2.3 Implement the gateway forwarding contract, gateway-only agent access in governed modes and `target_id` selection. Test replayed assertions, input changed after signing, wrong audience, generation or expiry, a direct agent connection to a governed host, a different target on a local gateway, and per-target discovery with different contract versions.
- [ ] 2.4 Pass the principal, target, plan digest and policy identity through approval, receipt and audit. Verify plan-bound, single-use approvals from an authorized approver, refusal of self-approval, policy changes between search and execute, an audit commit failure, concurrent delivery and conflicting reuse of a dispatch ID, a restart after native acceptance, and a lost provider reply. Count zero submissions for denials and at most one for each dispatch ID, with no automatic retries.
- [ ] 2.5 Add the additive `target_id` and `governance` fields to the shared schemas behind a negotiated contract version. Verify each outcome stage, that Dex-wrapped denials report `not_submitted`, and that ungoverned callers see the unchanged schema. Raise the not-dispatched executor error with the tama-dex maintainers.

## 3. Macus appliance integration (requires 2)

- [ ] 3.1 Package the optional provider in the Macus appliance. Register the baseline, cassette and provider through Macus provisioning. Verify bounded initialization and that a restarted appliance still uses the effective local policy identity.
- [ ] 3.2 Forward governed calls over vsock from Macus `/mcp` with a signed assertion, and forward `search` to the appliance. Verify caller and target binding, refusal of every other mutating Incus path for governed credentials, including composite update, native operations, exec, Incus and Docker, and runtime recovery when the guest is down.

## 4. Opsmaru host integration (requires 2 and Opsmaru fleet enrollment)

- [ ] 4.1 Define the ExOS cloud image hand-off and enroll it as a governed host. Verify Opsmaru distributes target-bound policy, relays signed approvals and persists dispatch IDs before forwarding, and that a replaced host inherits neither enrollment authority nor active policy.
- [ ] 4.2 Route governed writes from Opsmaru `/mcp` to an enrolled ExOS host by `target_id`. Exercise two targets with the same operation, a stale enrollment, unavailable ExOS, redelivery of the same dispatch ID and explicit target selection. Verify the chosen host records the request and Opsmaru never falls back to direct Incus for governed writes.

## 5. End-to-end qualification (requires 3 and 4)

- [ ] 5.1 With explicit opt-in, exercise allowed and denied create against an isolated Macus appliance on Apple Silicon and an isolated Opsmaru-managed ExOS cloud VM. Use a supported workload image other than ExOS. Capture the target ID, effective policy identity, plan digest, dispatch ID, governance stage, correlated audit result and native operation reference when available.
- [ ] 5.2 In both environments, verify a withdrawn grant denies new writes, an ungoverned update is refused after a governed create, recovery access survives an ExOS outage, and disabling governed mode preserves existing instances, receipts and audit records. Record these results separately from strict OpenSpec and fixture checks.
