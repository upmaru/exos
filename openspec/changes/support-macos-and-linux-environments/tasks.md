# Implementation tasks

## 1. Environment selection (requires the Linux foundation's registry, policy and audit)

- [x] 1.1 Add operator-configured environment descriptors and scoped discovery. With two fixture targets, verify distinct OS, architecture, readiness and permitted operations. Document the ID and target-selection schema. [Environment discovery](../../../docs/environments.md)
- [ ] 1.2 Bind environment identity to dispatch, approvals and audit. Test target substitution, revocation, stale readiness, ambiguous selection and loss of acknowledgement. Verify existing single-host gateway contract tests still pass.

## 2. macOS application provider (requires 1)

- [ ] 2.1 Package the OTP endpoint under launchd and register a helper in a designated user session. Document enrollment and verify service restart, user logout and refusal to use a different user's session on a Mac.
- [ ] 2.2 Resolve approved installed app identities and implement launch and status. On a Mac, verify TextEdit or an equivalent real GUI app opens, a second request reports reuse, and a substituted bundle is rejected. Record the macOS version and test account scope.

## 3. Linux execution provider (requires 1 and the foundation's process control)

- [ ] 3.1 Bind native Linux and an enrolled Linux VM to the constrained process handler. Verify target-specific credentials, bounded output, exit status and workspace effects using the same fixture on both. Document how to enroll a preprovisioned guest.
- [ ] 3.2 Stop or disconnect the guest before and after dispatch. Verify unavailable or indeterminate outcomes as appropriate, no automatic retry, and no writes to the host workspace.

## 4. Hardware acceptance (requires 2 and 3)

- [ ] 4.1 On one Apple silicon Mac, use one external MCP client through one gateway to discover both targets, open an approved GUI app on macOS and run an ARM64 Linux fixture inside the VM. Record the visible app, OS versions, guest-specific output, target IDs and audit correlations.
- [ ] 4.2 From a separate Linux host (a NixOS VM is sufficient), run the Linux fixture locally and request the Mac app remotely. Record the execution location for each. Disconnect the Mac and verify local Linux execution still works and the unavailable Mac request produces no local side effect.
