# instance mounts

## Purpose

Lets agents and the owner share folders from host shares with instances, for building, testing and delegated work.

## ADDED Requirements

### Requirement: Mount share folders

`instance.mounts.add` SHALL attach a folder, given relative to the host's shares root, to an instance at an absolute path as an Incus disk device with ownership shifting. ExOS SHALL refuse a source outside every share, one reached through a symbolic link that leaves its share, and an absolute or non-normalized source, with `mount_source_not_allowed`. A source in a read-only share SHALL be mounted read-only. A writable mount SHALL need the owner's approval by default. Hosts without shares SHALL refuse with `no_shares`. `instance.mounts.remove` SHALL detach a mount.

#### Scenario: Mount a worktree

- **WHEN** an agent with the grant mounts `src/app-pi-1` writable at `/work` in `pi-1` and the owner approves
- **THEN** files under `/work` in `pi-1` are the files of that folder on the Mac, changes appear on both sides, and ownership matches the Mac user.

#### Scenario: Outside a share

- **WHEN** the source resolves outside every share, or through a symbolic link that leaves one
- **THEN** ExOS refuses with `mount_source_not_allowed` and the instance is unchanged.

#### Scenario: Read-only share

- **WHEN** a writable mount is requested from a read-only share
- **THEN** ExOS refuses with `mount_source_not_allowed`.

#### Scenario: No shares

- **WHEN** a mount is requested on a host without shares
- **THEN** ExOS refuses with `no_shares`.

### Requirement: External orchestration on a plain container

ExOS SHALL allow an authorized external principal to create or select a plain container, mount a worktree, and use governed command and file operations under that principal's grants. These operations SHALL work with the local agent gateway disabled, no registered model provider and no instance runner. Mount approval SHALL confer no command or file grant.

#### Scenario: Drive a build from the Mac

- **WHEN** an external principal mounts a worktree in a plain container and runs a permitted build that fails
- **THEN** it can inspect the result, correct the source using permitted file access, rerun the build and read its successful result under the same principal.

#### Scenario: Mount permission alone

- **WHEN** a principal with an approved mount but no command grant requests a governed command
- **THEN** ExOS refuses the command and records the decision.
