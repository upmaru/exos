# Tasks

Start after `add-governed-incus-providers` is qualified. Record enforcement qualification and hardware evidence separately from fixture results.

## 1. Enforcement qualification

- [ ] 1.1 Prototype the confined launcher (private mount namespace, policy filesystem, Landlock and seccomp) in a container on the appliance kernel. Run the escape suite from design decision 3: symlink and hard-link redirection, rename races, `/proc/<pid>/root`, file descriptor passing, new mount and user namespaces, `ptrace`, setuid binaries, files created after admission, and a workload process reading the same file. Measure a representative build. Revise decision 3 if any case fails.

## 2. Policy

- [ ] 2.1 Add command grants and file rules to the policy format in baseline and owner grants. Implement pattern matching, `~` expansion and precedence once, shared by the policy editor and the launcher, and test it against the expected-decision table in design decision 2, ties, the default `no_access`, baseline and owner intersection, and argument patterns that only request approval.

## 3. Provider

- [ ] 3.1 Add read-only preparation and prepared-plan submission for `incus_instance_exec` in `opsmaru-incus`, and the exec and file contracts in `providers/exos-incus/`. Verify the canonical plan digest and refusal of a changed plan, including a file write whose expected digest, mode or content changed and a file read whose range changed.
- [ ] 3.2 Attach the launcher read-only for each step, run commands and file operations through it, and refuse the step when confinement fails. Verify that the Incus file API is not used for governed access.
- [ ] 3.3 Report kernel refusals as step events and journal output, file contents, environment values and stdin as sealed content. Verify they stay out of events, feed, journal metadata, logs and telemetry.
- [ ] 3.4 Refuse virtual machines before preparation.

## 4. Execution

- [ ] 4.1 Run commands and file operations through the governed execution resource. Exercise a lost reply after admission with no second run, a conditional write repeat, approval of a matching argument pattern, a rule narrowed between approval and admission, and a command without a grant.

## 5. Macus integration

- [ ] 5.1 In Macus, route the three operations to ExOS, show file rules and command grants in the policy editor, and show refusals in the activity view. Verify an agent cannot read `.env` through `cat`, an interpreter, a test suite or the file operation while the instance's server reads it.

## 6. End-to-end qualification

- [ ] 6.1 With explicit opt-in, on an isolated Macus appliance, run an agent workflow that edits code, runs tests and is refused a protected file. Capture execution IDs, plan digests, policy identity and refusal events.
