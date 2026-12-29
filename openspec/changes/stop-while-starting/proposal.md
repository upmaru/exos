# Proposal

## Why

ExOS and its providers can ignore a stop that comes right after their start. They run on until systemd kills them, by default after 90 seconds. A host with less time to stop, such as the Macus appliance with 60 seconds, then cannot release its data disk in order.

Erlang causes this. It passes a SIGTERM to the process `erl_signal_server`, which its kernel application starts. A release first loads all of its modules. A SIGTERM before that is dropped, and systemd sends only one.

## What Changes

- The units of ExOS and of each provider repeat SIGTERM until the release has ended.
- If a release hangs, systemd kills it when `TimeoutStopSec` is over. The limit itself does not change.
- A NixOS test stops ExOS and a provider at many moments of their start.

## Capabilities

### Modified Capabilities

- `host-platform`: adds that a stop works at every moment.

## Impact

- `nix/modules/stop.nix` is new. `nix/modules/exos.nix` and `nix/modules/providers.nix` use it. No Elixir code changes.
- Docker also sends one SIGTERM. There is no unit that could repeat it, so the guide says to wait for the socket first. Docker kills the container when its own limit is over.
