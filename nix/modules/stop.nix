{ pkgs }:

# How systemd stops a release: ExOS itself, each provider and the Incus access program.
#
# Erlang drops a SIGTERM that arrives before its kernel application runs, and a release first
# loads all of its modules. systemd sends only one, so the release would run on until systemd
# kills it. This repeats the signal until the process has ended. A release that is already
# stopping ignores the later ones.
{
  ExecStop = pkgs.writeShellScript "exos-stop" ''
    # There is none if the process has ended by itself.
    [ -n "''${MAINPID:-}" ] || exit 0
    while true; do
      kill -TERM "$MAINPID" 2>/dev/null
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        [ -e "/proc/$MAINPID" ] || exit 0
        ${pkgs.coreutils}/bin/sleep 0.1
      done
    done
  '';
  # When TimeoutStopSec is over. Otherwise systemd would send one more SIGTERM and wait for
  # the same time again.
  TimeoutStopFailureMode = "kill";
}
