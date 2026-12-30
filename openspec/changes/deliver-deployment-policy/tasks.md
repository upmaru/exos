# Tasks

Needs [upmaru/exos#138](https://github.com/upmaru/exos/pull/138). The format of the directory and of the report in the [design](design.md) is the contract with the hosts. After the merge it changes only through a new format.

## 0. Decision

- [ ] 0.1 **Owner decision:** the two choices at the start of the design. Verification: strict validation after the answers are recorded.

## 1. Implementation

- [ ] 1.1 Read the document when the policy opens, and activate it with its journal entry. Add `services.exos.policy.directory` and `EXOS_POLICY_FILE`. Verification: store tests for each row of design decision 3, in both modes, each reason, a file of exactly 256 KiB and one byte more, another host in the seed, and a database that is not available at first. The listener opens only after the activation. The production configuration is tested with and without the variable. The module refuses a directory without a mode, in the Nix store, or with a relative path.
- [ ] 1.2 Keep a stop because of the clock when the document has not changed. Requires 1.1. Verification: an owner grant expires, the clock is turned back and ExOS restarts with the same file. The grant stays without effect. A higher revision lifts the stop.
- [ ] 1.3 Write the report. Requires 1.1. Verification: a fixture for each state in `test/fixtures/`, which upmaru/macus can use too, and a test that ExOS writes exactly these fields. A reader never sees a half-written file. A directory that cannot be written stops nothing. A marked project, image and principal in the document appear in neither the report nor the log.
- [ ] 1.4 Take the projects for governed writes from the baseline. Verification: a create in a project of the baseline is recorded without an entry in the host configuration. One in another project is refused before the provider is asked, also if the entry names it. With one of several projects the answer `project_required` names those that both documents allow. `standalone` and `enrolled` behave as before, with every scenario of the changed requirement “Governed writes at the intake”. With two gateways in the seed, a principal of `new_principals` can create only through the one that the entry names, and a principal of `principals` through both.
- [ ] 1.5 Extend the VM test of the service. Requires 1.1 and 1.3. Verification: a start with an empty directory, a first baseline, a restart with the same and with a higher revision, a damaged file, a removed file, and a database from before the last change. The account `exos` can neither write nor list the directory.
- [ ] 1.6 Describe the directory, the report and the reasons with what to do in `docs/deployment-policy.md`, and in `docs/execution-intake.md` the one list, and that a host with several gateways uses `new_principals` for creates. Point from the requirement and the decision in `add-governed-incus-providers` to this change.
- [ ] 1.7 For each check in 1.1 to 1.4, break it once and confirm that a test fails.
