# ExOS

ExOS is a proposed open-source operating environment for running Mac apps and Linux workloads through MCP. An agent uses two tools, `search` and `execute`, to discover permitted operations and run them in the selected environment. The first milestone boots NixOS on a Raspberry Pi. The next qualifies a native Mac app and a Linux VM side by side on one Apple silicon Mac.

This repository currently contains the project design and an open MVP proposal. The operating environment and Pi image are planned deliverables.

- [Project vision](docs/vision.md) describes the operator experience and the project's scope.
- [Architecture](docs/architecture.md) describes ownership of system state, capability domains and trust boundaries.
- [Roadmap](docs/roadmap.md) gives the order of delivery and the evidence for each milestone.
- [Raspberry Pi MVP proposal](openspec/changes/establish-raspberry-pi-mvp/proposal.md) links the proposed contracts to the implementation checklist.
- [macOS and Linux environments proposal](openspec/changes/support-macos-and-linux-environments/proposal.md) defines target selection, native Mac application launch and Linux workload execution.

## Working with OpenSpec

From the checkout, use OpenSpec CLI 1.14.0 and the repository's `spec-driven` configuration.

```sh
openspec list
openspec status --change establish-raspberry-pi-mvp
openspec validate --all --strict
```

With mise and the tools installed, the equivalent invocation is `mise exec node@22.17.1 npm:@fission-ai/openspec@1.14.0 -- openspec validate --all --strict`.

Each active change contains proposed requirements. Archive each change after its implementation and qualification.
