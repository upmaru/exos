# Spec Delta

## ADDED Requirements

### Requirement: Grants that let a normal approve

A grant SHALL be able to say with `approval: "normal"` that an approved normal may decide on a governed write instead of a person. If several grants or documents cover a request, the strictest value SHALL count, and `always` SHALL be stricter than `normal`. ExOS SHALL refuse an owner grant with `normal` that a baseline grant with `always` covers, and a baseline with `normal` that does not say for each target of the grant what the host can safely give.

A normal SHALL decide only if every grant that covers the request says `normal`. An owner grant with `normal` SHALL NOT fit inside a baseline grant with `restricted`, nor the other way round. ExOS SHALL refuse `normal` in the documents of the modes `enrolled` and `standalone`.

While one document says `always`, ExOS SHALL ask a person for every governed write, and SHALL still compare it with the normal and show the result to the approver.

#### Scenario: Turned on too early

- **WHEN** the baseline has `always`, and the owner sends an owner grant with `normal`
- **THEN** ExOS refuses the document and names the grant

#### Scenario: Turned on in one project

- **WHEN** the baseline has `normal`, and the owner grants of an agent have `normal` for `web` and `always` for `api`
- **THEN** a create inside the normal starts without a question in `web`, and asks in `api`

### Requirement: What the host can safely give

A baseline SHALL be able to name for a target the most memory of all running instances in the agents' projects together, the most disk of all instances there, and how much of both should stay free on the machine. ExOS SHALL refuse a governed create above the first two, also if a person would approve it, and SHALL ask a person if less than the third would stay free. Owner grants SHALL NOT be able to set or change these numbers.

A grant SHALL be able to limit the disk of one instance in the same way as its CPUs and memory.

#### Scenario: Two projects share the machine

- **WHEN** the running instances of `web` and `api` together use up the host's memory limit
- **THEN** a create in either project is refused, although each project is below its own total

#### Scenario: Disk without a size

- **WHEN** a grant limits the disk, and a create states no size for one
- **THEN** ExOS refuses it
