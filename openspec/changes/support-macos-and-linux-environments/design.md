# macOS and Linux execution environments

## Context

The Linux foundation supplies the gateway API, structured process execution and durable audit. Its kernel interfaces and service packaging are Linux-specific. Mac application bundles rely on the macOS user space, including frameworks and an appropriate login session. Booting XNU alone would leave that application runtime to be supplied.

## Goals / Non-Goals

After qualification, an agent should be able to choose a Mac desktop or Linux workspace and run an installed application appropriate to it. The first Mac milestone covers launch and observation of an approved GUI app. UI automation, remote display, app installation and general VM provisioning are independent capabilities with their own permissions.

## Decisions

| Execution environment | First qualification | How the workload runs |
| --- | --- | --- |
| Native Linux | NixOS on the reference host | Existing constrained executable handler in the selected workspace |
| Native macOS | Apple silicon Mac with a logged-in test account | Per-user helper resolves and opens an approved installed bundle in that user's graphical session |
| Linux guest on that Mac | Preprovisioned ARM64 Linux VM | Guest-side ExOS enforces Linux policy and invokes the program with structured argv |
| macOS guest | Later qualification on supported Apple hardware | A full macOS guest with a graphical session and the same application provider |

**Target selection.** An operator binds each environment ID to a trusted local provider or provisioned guest identity. Discovery lists allowed IDs and their supported operations. For example, an agent can use `execute` with `{"operation":"application.launch","arguments":{"environment":"mac-desktop","application":"com.apple.TextEdit"}}`. In a second call the agent selects `linux-dev` and the registered Linux executable operation. Host and guest can each have a directory named `workspace`; policy binds each path, approval and result to the selected environment. A client on the Linux host can connect to the Mac's authenticated MCP endpoint. This needs neither a fleet scheduler nor automatic forwarding from a Linux-local endpoint.

**Platform adapters.** Keep OTP discovery, dispatch and audit shared. For macOS, use a service supervised by launchd with a narrow, session-scoped launch helper. Resolve the app against an administrator-approved installation identity and verify it at launch. The bundle identifier is a lookup key. Keep document opening, Apple events and accessibility control outside the initial launch interface. For Linux, reuse the foundation's confined execution path inside the guest or on the native host. [Apple’s application launch API](https://developer.apple.com/documentation/appkit/nsworkspace)

**Guest provisioning.** Begin with an operator-provisioned Linux guest. A Virtualization.framework-based launcher or an existing Macus-managed VM can supply it. Keep the guest contract independent of the launcher. Record the guest image, OS and architecture at qualification. A full macOS VM offers stronger separation from the user's desktop at the cost of its own installation, storage and session lifecycle. [Apple’s virtualization framework](https://developer.apple.com/documentation/virtualization) · [macOS guests on Apple silicon](https://developer.apple.com/documentation/virtualization/running-macos-in-a-virtual-machine-on-apple-silicon)

## Risks / Trade-offs

A native app runs with the desktop user's OS permissions. Its launch grant authorizes that visible side effect and offers no workload sandbox guarantee. Use a dedicated test account for qualification. A stopped guest, logout or disconnect can invalidate a discovery result. Verify identity and availability at dispatch, distinguish failure before dispatch from uncertain completion, and avoid automatic replay of a launch.

## Deployment and recovery

Enable providers per environment after verifying the session or guest identity and scope. Disable the provider to withdraw its targeted capabilities. Retain previous single-host operation schemas and audit history. Reconnect after a service restart using the configured identities and reconcile prior in-flight outcomes before issuing more effects.
