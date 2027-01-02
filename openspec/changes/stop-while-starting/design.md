# Design

## The gap

Measured with both releases on macOS, with Erlang/OTP 28.5 and one SIGTERM after each start:

| Moment of the signal | ExOS | Test provider |
| --- | --- | --- |
| 20 ms, still the start script | Ends | Ends |
| 60 ms until about 500 ms (ExOS) or 200 ms (provider) | **Runs on** | **Runs on** |
| Later | Ends in order after about 1 second | The same |

The time depends on the machine. In the VMs in CI, a stop could be lost for more than 1 second, and on the slowest one for more than 2.

There, with the units from before this change, a stop 0.2 seconds after the start took 90 seconds and ended in a kill, for ExOS and for the provider.

A running Erlang without the process `erl_signal_server` drops the signal. It does not deliver it when the process is back.

## Decisions

### 1. The unit repeats the signal

`ExecStop` sends SIGTERM once a second until the main process has ended. It covers ExOS and every provider, because both modules use the same file.

A second signal does no harm. Erlang's `init` ignores a stop while it stops, so a release still gets the time it needs. The only effect is another line in its log.

### 2. Not only a ready signal

With `Type=notify`, systemd would count a release as started only when it is ready. That does not help with a stop: systemd also sends a single SIGTERM to a unit that still starts, and does not run `ExecStop` for it. The signal is lost in the same way, and cannot be repeated. A trial with the test provider in a VM confirmed it: of 12 stops between 0 and 2.75 seconds after the start, the five from 0.5 to 1.5 seconds ended in a kill.

So the units keep the type `simple`. systemd then runs `ExecStop` from the first moment.

### 3. Not only a shorter limit

A limit only shortens the wait. The release is still killed, and the unit fails with the result `timeout`.

The host still sets the limit with `TimeoutStopSec`. `TimeoutStopFailureMode=kill` keeps its meaning. Without it, systemd would wait once for `ExecStop` and once more after its own SIGTERM.

### 4. What a stop can lose

Nothing that was committed. ExOS and the provider kit write through SQLite, and a start that is cut off anywhere, also in a migration, continues at the next start. The state is as safe as after a crash.

On macOS, the first start of ExOS was stopped at 24 moments, before, during and after its 14 migrations. Each database passed SQLite's integrity check, and the next start completed it. The NixOS test compares the journal and a receipt before and after 32 early stops.
