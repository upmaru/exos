{ pkgs }:

pkgs.testers.runNixOSTest {
  name = "exos-service";

  nodes.machine = {
    imports = [ ../modules/exos.nix ];
    services.exos.enable = true;
  };

  testScript = ''
    machine.wait_for_unit("exos.service")
    machine.wait_until_succeeds("journalctl -b -u exos | grep 'Starting ExOS '")
    machine.succeed("test \"$(stat -c '%U:%G %a' /var/lib/exos)\" = 'exos:exos 700'")

    def beam_pid() -> str:
        pid = machine.succeed("systemctl show exos -p MainPID --value").strip()
        machine.succeed(f"test \"$(cat /proc/{pid}/comm)\" = beam.smp")
        machine.succeed(f"test \"$(stat -c %U /proc/{pid})\" = exos")
        return pid

    original = beam_pid()
    machine.succeed("systemctl kill --kill-whom=main --signal=KILL exos")
    machine.wait_until_succeeds("test \"$(systemctl show exos -p NRestarts --value)\" -ge 1")
    machine.wait_until_succeeds("journalctl -b -u exos | grep -c 'Starting ExOS ' | grep -x 2")
    assert beam_pid() != original
  '';
}
