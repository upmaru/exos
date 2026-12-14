# Design

## Context

[`add-governed-incus-providers`](../add-governed-incus-providers/design.md) puts ExOS between gateway agents and Incus for one operation, `incus_instance_create`. It closes exec and file access to governed agent credentials until they have a governed provider. The `opsmaru-incus` composite `incus_instance_exec` already runs one noninteractive command with an argument vector, bounded stdin, 64 KiB of captured output per stream and a duration limit. The Pi foundation's [process control](../establish-raspberry-pi-mvp/specs/process-control/spec.md) and [workspace files](../establish-raspberry-pi-mvp/specs/workspace-files/spec.md) capabilities apply the same ideas to ExOS's own host: constrained execution, protected files and symlink-safe path boundaries.

Agents such as Claude Code run outside the appliance and act only through the gateway's MCP endpoint. They need to run builds and tests, read source and write changes inside an instance. The owner needs file rules that hold however a command is written: `cat .env`, `python -c "open('.env')"` and a test suite that reads `.env` must all be refused for agent processes, while the instance's own server process can still read its configuration.

## Goals / Non-Goals

**Goals**

- Let agents run commands and read and write files in governed containers through the existing execution model.
- Enforce file rules in the kernel for exactly the processes an agent starts, including files created later.
- Show each command, file operation and refusal in the activity feed without exposing command output.

**Non-Goals**

- Interactive or terminal sessions, long-running services started by agents, and port publication.
- Governed access inside virtual machines.
- Governing the instance's own workload processes, the Docker CLI or the native operator path.
- Network egress rules, which `add-governed-instance-egress` proposes separately.

## Decisions

### 1. Govern three operations through the existing provider

| Operation | Effect |
| --- | --- |
| `incus_instance_exec` | Run one noninteractive command. Inputs follow the composite: argument vector, environment, working directory, user, group, bounded stdin and a duration limit. |
| `incus_instance_file_read` | Return a bounded byte range of one regular file. |
| `incus_instance_file_write` | Create or replace one regular file with bounded content and a mode, optionally only if its current digest matches. |

Each uses `target_id`, `idempotency_key`, `POST /executions`, the durable step receipt and the governed outcome stages from `add-governed-incus-providers`. The provider contract and cassette live in `providers/exos-incus/` with the create contract. A command is never safe to repeat, so a lost reply after admission leaves the outcome `indeterminate` and ExOS never reruns it. A write with a matching digest condition can be recovered by reading the file's digest.

### 2. Express commands and files in the allowlist

Command grants name targets, projects or instances, the user and group IDs a command may run as, the maximum duration, and whether each command needs approval. A grant can require approval for argument vectors that match a pattern. Argument patterns only decide whether to ask a human. They never decide file access, because command text cannot show what a program will open.

File rules name path patterns inside the instance with one decision:

| Decision | Agent processes may |
| --- | --- |
| `read_write` | Read, create, change and remove |
| `read` or `read_only` | Read and list, not change |
| `no_access` | Neither read nor list contents, nor change |

**Pattern syntax.** A pattern is an absolute path inside the instance made of segments separated by `/`. `*` matches any characters within one segment, and `**` is a whole segment that matches zero or more segments. No other wildcard syntax exists. A leading `~` expands to the home directory of the user the step runs as, read from the instance's account database during preparation and bound in the plan. Patterns match the normalized absolute path, without `.`, `..` or repeated separators, case-sensitively. Enforcement decides on the file actually opened, so a link is judged by its target's path.

**Precedence.** A path no rule covers is `no_access`. When several rules from the same source match, ExOS ranks them deterministically:

1. A file rule beats a tree rule. A tree rule's last segment is `*` or `**`, such as `/srv/app/**`. Any other rule is a file rule, such as `**/.env`, `**/*.pem` or `/srv/app/.env`, because it names the files themselves.
2. Then the rule with more segments that contain no wildcard wins.
3. Then the rule with more segments other than `**` wins.
4. Then the rule with more literal characters wins.
5. A remaining tie goes to the more restrictive decision, where `no_access` is stricter than `read` and `read_only`, which are stricter than `read_write`.

| Matching rules | Path | Decision |
| --- | --- | --- |
| `/srv/app/**` `read_write`, `**/.env` `no_access` | `/srv/app/.env` | `no_access`: file rule beats tree rule |
| `/srv/**` `read`, `/srv/app/**` `read_write` | `/srv/app/lib/app.ex` | `read_write`: more literal segments |
| `**/.env` `no_access`, `/srv/app/.env` `read` | `/srv/app/.env` | `read`: more literal segments |
| `/etc/**` `read_only`, `/etc/hosts` `read_write` | `/etc/hosts` | `read_write`: file rule beats tree rule |
| `/srv/*/lib/**` `read`, `/srv/app/*/**` `read_write` | `/srv/app/lib/app.ex` | `read`: equal on every rank, so the stricter wins |

Baseline and owner grants both carry file rules. ExOS ranks each source separately, and the effective decision for a path is the more restrictive of the two results. A Macus baseline can therefore guarantee that `**/.env` and `~/.ssh/**` stay `no_access` even when the owner grants `read_write` on a project directory or names a specific `.env`. The policy editor and the launcher use the same ranking implementation and the same table of expected decisions as tests.

### 3. Enforce file rules in the kernel per governed process tree

The confinement must hold for the agent's process and everything it starts. It must cover files created after the command was admitted, must not be removable by the confined processes, even as root inside the container, and must leave other processes in the container unaffected.

| Option | Verdict |
| --- | --- |
| **Confined launcher: private mount namespace, policy filesystem, Landlock and seccomp** | Leading candidate. Inherited by every descendant and irreversible. A read-only policy filesystem in the launcher's mount namespace serves the granted roots and refuses opens that a `no_access` or read-only rule forbids, including files created later. Landlock limits the tree to the launcher's view. Seccomp blocks the mount, namespace and `ptrace` calls that could escape it. |
| Landlock alone | Rejected. Landlock adds access to whole hierarchies and cannot refuse one pattern, such as `**/.env`, inside a granted directory. |
| Masking matching files with bind mounts at admission | Rejected as the only control. A file created after admission is not masked. |
| Host-side fanotify permission events | Rejected. Decisions are per process, and scoping them by cgroup or user ID can be escaped by root inside the container. |
| Matching command text | Rejected. Programs open files the command line never names. |

The appliance attaches the launcher to the instance as a read-only disk device from the provider's closure for the duration of the step, so the instance cannot modify it. The provider runs every governed command as `launcher <plan> -- argv`, and serves governed file reads and writes with the launcher's own read and write helpers under the same rules. The Incus file API is not used for governed file access, so one enforcement point covers commands and files. If the launcher cannot establish confinement, it refuses to run the step.

Each kernel refusal is reported to ExOS with the path and the rule that refused it, and ExOS records it as an event on the step. The agent sees an ordinary permission error.

The mechanism must be qualified before implementation (task 1.1). The qualification suite covers symlink and hard-link redirection, rename races, `/proc/<pid>/root` and file descriptor passing, new mount and user namespaces, `ptrace`, setuid binaries, files created after admission, and the instance's workload process reading the same file. If the leading candidate fails a case it cannot fix, this decision changes before any operation ships.

### 4. Bind exact plans

Preparation resolves the instance and confirms that it is a running container, then canonicalizes the argument vector, working directory, environment names and value digests, user, group, stdin digest, duration and the effective file rules. Its digest is the plan digest. An approval binds that digest as for create. Submission refuses a plan whose digest differs from the admitted one.

File operations have exact plans too. A read binds the instance, the user it runs as, the canonical path, the byte offset and length, and the effective rule. A write binds the instance, the user it runs as, the canonical path, the content digest and length, the file mode, the expected current digest or its explicit absence, and the effective rule. A conditional write therefore cannot become unconditional, or change its mode or range, without a new plan digest and a new approval.

### 5. Journal output and never broadcast it

Command output and file contents go to the submitter in the result. The owner decided that ExOS records every response in full, so ExOS also writes output, file contents, environment values and stdin to the execution journal of [`add-execution-journal`](../add-execution-journal/design.md) as content sealed to the gateway's reader key, readable only under its content-read grant. They never appear in events, the activity feed, journal metadata, logs or telemetry. Events carry the argument vector, the working directory, the path, the decision, the exit status, the duration and byte counts. Environment values and stdin never appear in events.

### 6. Containers only

A virtual machine runs its own kernel, so ExOS in the appliance cannot enforce file rules inside it. Governed commands and file operations on a virtual machine are refused before preparation with a clear reason. A virtual machine running ExOS as its own governed target is a later option.

## Risks / Trade-offs

- **The policy filesystem slows file-heavy work such as builds.** Qualify throughput on a representative build, and keep `read_write` project roots on a fast path where no pattern rule applies beneath them.
- **An agent can still exfiltrate what it may read.** File rules limit what it can see. `add-governed-instance-egress` limits where it can send it.
- **Rules depend on paths.** A secret stored under a path the rules permit is readable. The default `no_access` and a Macus baseline that names common secret locations reduce this.
- **The launcher becomes security-critical code.** Keep it small, separately tested and pinned in the provider closure.

## Migration Plan

1. Ship after `add-governed-incus-providers` is qualified, with governed exec and file operations disabled until the enforcement qualification passes.
2. Enable them on an isolated Macus appliance with a baseline that keeps common secret locations `no_access`.
3. On rollback, close exec and file operations again for governed credentials as `add-governed-incus-providers` specifies, and keep receipts and history.
