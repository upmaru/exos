# Spec Delta

## MODIFIED Requirements

### Requirement: Governed writes at the intake

`POST /executions` SHALL accept a governed write, starting with `incus_instance_create`, without its exact input in the host configuration. The instance's name and every other value SHALL be the caller's choice within the contract and the policy. Before ExOS records an execution, and without contacting the provider, it SHALL check that:

- the signed scopes include `executions.submit`, `executions.read`, `executions.mutate` and every scope the contract declares;
- **the project is open for this operation.** In `baseline` mode the active baseline SHALL decide that, and ExOS SHALL NOT need or use an entry in the host configuration. In the other modes the host configuration SHALL have an entry for this gateway, target, operation, contract version and project. The entry names no caller;
- the active policy lists the operation for this caller and target;
- the input names a project and fits the contract, including its size limit.

Otherwise ExOS SHALL refuse the request without creating an execution and SHALL NOT tell the caller which permission is missing. If a scope, the host entry where the mode needs one, or the policy is missing, or the input names a project that one of them does not allow, it SHALL answer `403` with the code `execution_forbidden`. The body SHALL be the same in all these cases, and for an operation or contract version that does not exist. Only a caller who may create in at least one project SHALL get `400 invalid_input` for an input that does not fit the contract.

If only the project is missing from the input, ExOS SHALL answer `project_required` in the form that “One project per read” defines. For a write, `projects` SHALL hold the projects that the policy allows for this caller and operation, and in the modes with a host entry only those that the entry has too. ExOS SHALL NOT choose the project of a write, even if there is only one. If there is none, it SHALL refuse without naming the reason.

Every governed write SHALL need a recorded approval of its exact plan, also where the policy asks for none. Another principal SHALL give it. Only where the active policy lets an approved normal give it, as `add-approved-normals` defines, MAY ExOS record it without asking a person. ExOS SHALL use only the decision it recorded for that execution and plan. The host configuration SHALL NOT name approvals or dispatch IDs for governed writes. ExOS SHALL check the scopes, the policy and, in the modes that need one, the host entry again at admission. Writes of ExOS core SHALL keep the list of exact inputs and the approval entry in the host configuration.

#### Scenario: Agent chooses the name

- **WHEN** a permitted agent submits two creates with names that appear nowhere in the host configuration
- **THEN** ExOS records both, and each waits for an approval of its own plan

#### Scenario: Create without a project

- **WHEN** the mode is `standalone`, the policy allows a caller creates in two projects, the host has an entry for one of them, and the caller submits a create that names none
- **THEN** ExOS answers `400` with the code `project_required`, that one name in `error.projects` and `error.more` as `false`
- **AND** it creates no execution and does not contact the provider

#### Scenario: Project that is not allowed

- **WHEN** a caller who may create in one project submits a create in another project that exists, in one that does not exist, and, without the scope `incus.write`, in its own
- **THEN** each gets `403 execution_forbidden` with the same body, which names no project, scope or rule
- **AND** ExOS creates no execution and does not contact the provider

#### Scenario: Create without a project in baseline mode

- **WHEN** the mode is `baseline`, both documents allow a caller creates in two projects, and the caller submits a create that names none
- **THEN** ExOS answers `project_required` with both names, whatever the host configuration has

#### Scenario: Project only in the policy

- **WHEN** the mode is `standalone` or `enrolled`, and the policy allows a create in a project that no host entry for this gateway and operation has
- **THEN** ExOS refuses it, creates no execution and does not contact the provider

#### Scenario: No host entry in baseline mode

- **WHEN** the mode is `baseline`, and both documents allow a create in a project that no host entry has
- **THEN** ExOS records the request, and it waits for an approval of its plan

#### Scenario: Operation only in the host configuration

- **WHEN** the host has an entry for a create that the active policy does not list for the caller
- **THEN** ExOS refuses it, creates no execution and does not contact the provider

#### Scenario: Plan outside the policy

- **WHEN** a create passes the intake and its plan has an image that the policy does not allow
- **THEN** the execution ends as `not_submitted`, and ExOS asks nobody for an approval

#### Scenario: Host entry withdrawn while waiting

- **WHEN** the mode is `standalone` or `enrolled`, and the host entry is removed after the approval and before admission
- **THEN** the execution ends as `not_submitted`

#### Scenario: Write of ExOS core

- **WHEN** a caller submits a write of ExOS core whose exact input the host configuration does not list
- **THEN** ExOS refuses it as before
