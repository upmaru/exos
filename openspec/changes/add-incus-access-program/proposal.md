# Proposal

## Why

The provider `exos-incus` signs in to Incus with a restricted client certificate. Nothing makes that certificate today, and nothing tells Incus which projects it covers. [Decision 5 of `add-host-state-contract`](../add-host-state-contract/design.md#5-who-makes-the-client-certificate-of-exos-incus) proposed that each deployment does both with a script of its own, and left open who changes the projects later.

Macus needs this now. Omacus and Opsmaru, two other hosts of ExOS, will need the same. If each writes its own program with administrator's access to Incus, there are three places in which a mistake opens too much. So this part belongs here.

## What Changes

- **A small program of its own, `exos-incus-access`.** It is the only part of ExOS with administrator's access to Incus. It makes the key and the certificate, adds the certificate to Incus as a restricted client, sets its projects, and replaces or removes it.
- **A signed access list** says which projects the certificate covers. The program checks the signature itself. ExOS core and the provider cannot make such a list, and cannot reach the program.
- **A NixOS module** runs the program and hands key, address and fingerprint to the provider.
- **`exos-incus` gets a package for NixOS.** Its guide names this as missing.

## What it replaces

In decision 5 of `add-host-state-contract`:

| It said | Now |
| --- | --- |
| The deployment makes the pair, on Macus with a guest script of Macus | A program of ExOS makes it, the same one on every host |
| It gets "the projects of the deployment", and who changes them is open | The signed access list, and only this program |
| An existing pair is never replaced | Never without being asked. A list with a higher generation asks for it |
| The listener of Incus is open | The host sets it up. The program only checks it |

The rest stays: root makes the pair on the host, the certificate is restricted, neither core nor the provider gets administrator's access, and the provider learns the fingerprint of Incus at the start.

## Not in this change

- **What only a later host needs**: lists from a central authority that end by themselves, a package for Linux without NixOS, and several machines in one Incus cluster. The design leaves room for them and lists them as [later work](design.md#11-later-work).
- Where a host gets the list of projects from, and what it shows its owner. For Macus that is a change in upmaru/macus.
- The listener of Incus and the place of the state directory. They belong to the host.
- Making a project or restricting it.
- Access for the later `exos-incus-gateway`. It needs other rights.

## Capabilities

### New Capabilities

- `incus-access`: the certificate with which ExOS signs in to Incus, the projects it covers, and the list that decides about them.

### Modified Capabilities

None.

## Impact

- A new Mix project `providers/exos-incus-access` beside `providers/exos-incus`, with a check of its own in `mise run check`.
- A module `services.exos.incusAccess`, and packages for the program and for `exos-incus`.
- `exos-incus` reads the address and the fingerprint of Incus from a file. Its rules do not change.
- ExOS core does not change.
