# Tasks

The NixOS test boots a VM in CI. The appliance and its hardware test belong to other repositories.

- [x] 1.1 Repeat SIGTERM in the units of ExOS and of each provider, and kill a release that hangs after one stop limit. Verification: 1.2.
- [x] 1.2 Add the NixOS test `stop` with a step in CI. It stops both units at 16 moments of their start, restarts them while they start, compares the journal and a receipt from before, and stops releases that hang. Verification: it passes, and it fails with the units from before this change, for ExOS and for the provider.
- [x] 1.3 Say in the provider guide and in the Docker guide that one SIGTERM can be lost. Verification: read against the measurements in the [design](design.md#the-gap).
