# workspace-files Specification

## Purpose

Lets agents manage files inside granted roots while preserving host boundaries and bounded transfer costs.

## Requirements

### Requirement: Workspace file lifecycle

ExOS SHALL support listing, reading, writing, creating directories, moving, copying, deleting, content search, metadata inspection and permitted mode changes inside authorized workspaces. Operations SHALL report structured outcomes and enforce per-action grants and approval rules.

#### Scenario: Workspace round trip

- **WHEN** a permitted agent creates a directory, writes a file, copies and moves it, searches for known text, updates its mode and lists and inspects it
- **THEN** results identify the expected paths, content match and mode, and a subsequent authorized read returns the original bytes.

#### Scenario: Scoped removal

- **WHEN** an approved agent deletes the copied file
- **THEN** that path disappears and the original remains readable.

#### Scenario: Read-only grant

- **WHEN** an agent with read access requests a write or permission change
- **THEN** the request is denied and the content and mode remain unchanged.

### Requirement: Object-safe path boundaries

Filesystem operations SHALL constrain all source and destination objects to granted roots, protect sensitive host files, and preserve those boundaries during symlink traversal, path substitution and concurrent rename.

#### Scenario: Redirected destination

- **WHEN** a move or write encounters a symlink or switched parent leading outside the workspace
- **THEN** the outside object remains untouched and no outside contents are returned.

#### Scenario: Protected file

- **WHEN** a read or search names a protected credential location through an absolute path or traversal
- **THEN** no credential bytes or matching snippets are disclosed.

### Requirement: Bounded listings, search and file streams

ExOS SHALL enforce byte and entry limits on traversal and results and support bounded chunked transfer of large files. It SHALL identify truncation, end of stream and incomplete writes.

#### Scenario: Large transfer

- **WHEN** an agent writes and reads a file larger than the per-response limit in allowed chunks
- **THEN** each response stays bounded and the completed file matches the original bytes.

#### Scenario: Search budget exhausted

- **WHEN** a search finds more matches than the configured maximum
- **THEN** the response respects the limit and identifies the result as partial.

#### Scenario: Interrupted upload

- **WHEN** the caller disconnects before completing a streamed replacement
- **THEN** the prior complete file remains intact and the incomplete replacement is never reported as successful.
