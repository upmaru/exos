# Project vision

An operator should be able to hand an agent a workspace on a small Linux machine and say “clone this project here.” The agent discovers how to install Git, sees the required permission and expected effect, obtains approval when required, and receives a revision and destination from the clone operation. The operator can inspect who requested each change. Neither participant needs to infer success from a terminal transcript.

ExOS makes this experience a property of the host. Agents reach it through a gateway, Macus on a Mac or Opsmaru for managed hosts, which authenticates them and serves them MCP. Any MCP-compatible client behind a gateway discovers the same contracts. The host can boot, enforce policy and recover even when the agent or its inference provider is offline. Linux compatibility matters because the software an agent installs should work in its usual environment.

## Milestones for the operator

An operator on a Mac should be able to ask the same agent to open TextEdit on the desktop and run a Linux build in a VM. The agent selects the environment before each action. From a Linux host the operator can run a Linux workload locally or connect to the Mac to launch an app there. The GUI appears in the chosen Mac session.

The first release targets a documented NixOS VM configuration. Success means an external agent, connected through a gateway, performs the supported filesystem, inspection, package and executable operations, the desired software survives reboot, and an operator can regain control when the management service fails. A booted VM must demonstrate the complete workflow. Physical Raspberry Pi qualification can follow when a board is available.

Later releases can manage services, network and storage configuration, sensors and isolated workloads. Shared capability contracts should carry forward to other ARM64 hosts, x86-64, bare metal, VMs and cloud infrastructure as those targets qualify.

## Ecosystem

ExOS owns the local operating environment, its policy enforcement and its record of what happened. Dex supplies the discovery and execution model. Macus and Opsmaru are its gateways: they authenticate people and agents, serve MCP and issue policy. ExOS needs a gateway but no particular one, and a small local gateway can serve a host on its own. Future integrations may let Tama orchestrate agents, Codemy provision coding workspaces, and Memovee retain knowledge. Each integration should use an explicit contract. The base system runs independently of any particular model or agent framework.
