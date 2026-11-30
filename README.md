# ExOS

ExOS is a proposed open-source Linux operating environment that lets an external agent discover and perform permitted system operations through MCP. Its first milestone is a Raspberry Pi on which an agent can install Git and clone a repository using two MCP tools, `search` and `execute`.

This repository currently contains the project design and an open MVP proposal. The operating environment and Pi image are planned deliverables.

- [Project vision](docs/vision.md) describes the operator experience and the project's scope.
- [Architecture](docs/architecture.md) describes ownership of system state, capability domains and trust boundaries.
- [Roadmap](docs/roadmap.md) gives the order of delivery and the evidence for each milestone.
- [Raspberry Pi MVP proposal](openspec/changes/establish-raspberry-pi-mvp/proposal.md) links the proposed contracts to the implementation checklist.

## Working with OpenSpec

From the checkout, use OpenSpec CLI 1.14.0 and the repository's `spec-driven` configuration.

```sh
openspec list
openspec status --change establish-raspberry-pi-mvp
openspec validate --all --strict
```

With mise and the tools installed, the equivalent invocation is `mise exec node@22.17.1 npm:@fission-ai/openspec@1.14.0 -- openspec validate --all --strict`.

The active change contains proposed requirements. Archive it into the main specifications after implementation and qualification.
