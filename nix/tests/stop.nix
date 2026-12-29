{ pkgs }:

# Stops ExOS and a provider at many moments of their start. The first moments lie before the
# release can take a SIGTERM, see ../modules/stop.nix.
let
  package = pkgs.callPackage ./provider/package.nix { };
  ask = "${pkgs.python3}/bin/python3 -I ${./provider/ask.py}";
  # Takes every SIGTERM and does not end.
  hang = pkgs.writeShellScript "exos-hang" ''
    trap 'echo "Asked to stop"' TERM
    while true; do ${pkgs.coreutils}/bin/sleep 0.2; done
  '';
  probe = "${pkgs.python3}/bin/python3 ${./service_gateway.py} ${pkgs.openssl}/bin/openssl /var/lib/exos-seed/key.pem";
in
pkgs.testers.runNixOSTest {
  name = "exos-stop";

  nodes.machine = {
    imports = [ ../modules/exos.nix ../modules/providers.nix ./seed.nix ];
    services.exos = {
      enable = true;
      providers.exos-test = {
        enable = true;
        inherit package;
        bundle = "${package}/share/exos/providers/exos-test";
        target = "local";
      };
    };
    environment.systemPackages = [ pkgs.curl pkgs.sqlite ];
  };

  testScript = ''
    import hashlib
    import json
    import shlex

    sockets = {"exos": "/run/exos/http.sock", "exos-test": "/run/exos-providers/exos-test/http.sock"}
    databases = {"exos": "/var/lib/exos/exos.db", "exos-test": "/var/lib/exos-test/receipts.sqlite3"}

    def show(unit, name):
        return machine.succeed(f"systemctl show -P {name} {unit}").strip()

    def ask(route, *body):
        path = sockets["exos-test"]
        return json.loads(machine.succeed(f"runuser -u exos -- ${ask} {path} /provider/{route} {shlex.join(body)}"))

    def start(unit):
        """Starts a unit, and returns the seconds until it has its socket."""
        return float(machine.succeed(
            f"systemctl reset-failed {unit}; begin=$(date +%s%N); systemctl start {unit}; "
            f"timeout 120 sh -c 'until test -S {sockets[unit]}; do sleep 0.02; done' && "
            "echo $(( ($(date +%s%N) - begin) / 1000000 ))"
        )) / 1000

    def admit(name):
        """Sends a signed request, which ExOS admits and journals. Returns the status."""
        return machine.succeed(
            f"${probe} sign {name} > /run/signed && "
            f"curl -s -o /dev/null -w '%{{http_code}}' --unix-socket {sockets['exos']} -H @/run/signed "
            "-H 'x-forwarded-method: GET' -H 'x-forwarded-host: docker.macus.internal' "
            "-H 'x-forwarded-uri: /containers/json' http://localhost/admission"
        ).strip()

    def journal(last=None):
        """The entries up to `last`, as a digest, with the number of the last entry."""
        def query(sql):
            return machine.succeed(f"sqlite3 -readonly {databases['exos']} {shlex.quote(sql)}")
        last = last or int(query("SELECT max(sequence) FROM journal_entries"))
        entries = query(f"SELECT * FROM journal_entries WHERE sequence <= {last} ORDER BY sequence")
        return last, hashlib.sha256(entries.encode()).hexdigest()

    machine.wait_for_unit("exos.service")
    machine.wait_for_unit("exos-test.service")
    for path in sockets.values():
        machine.wait_until_succeeds(f"test -S {path}", timeout=60)

    # What must outlive every stop: the entries of a request and the receipt of a provider.
    t.assertEqual(admit("stop-test-assertion-0001"), "204")
    operation = {
        "provider": "exos-test", "target": "local", "generation": "1",
        "operation_id": "echo", "contract_version": "1",
    }
    plan = ask("plans", json.dumps(operation | {"input": {"text": "kept"}}))
    submission = operation | {
        "execution_id": "execution", "step_id": "step", "policy": "test", "restricted": [],
        "plan": plan["plan"], "guard": plan["guard"],
    }
    receipt = ask("submissions", json.dumps(submission), plan["digest"])
    t.assertEqual(receipt["receipt"]["result"], {"text": "kept"})
    last, entries = journal()

    for unit in sockets:
        with subtest(f"{unit} can be stopped at every moment of its start"):
            machine.succeed(f"systemctl stop {unit}")
            whole = start(unit)
            machine.succeed(f"systemctl stop {unit}")
            for part in range(16):
                delay = whole * part / 12
                machine.succeed(f"systemctl reset-failed {unit}")
                took = int(machine.succeed(
                    f"systemctl start {unit} && sleep {delay:.3f} && begin=$(date +%s) && "
                    f"systemctl stop {unit} && echo $(( $(date +%s) - begin ))"
                ))
                print(f"{unit} stopped {delay:.2f} s after its start, of {whole:.2f} s, in {took} s")
                t.assertEqual((show(unit, "ActiveState"), show(unit, "Result")), ("inactive", "success"))
                t.assertLess(took, 30)
                machine.succeed(
                    f"test ! -e {databases[unit]} || "
                    f"test \"$(sqlite3 {databases[unit]} 'PRAGMA integrity_check')\" = ok"
                )

        with subtest(f"{unit} restarts while it starts"):
            machine.succeed(f"systemctl reset-failed {unit}")
            machine.succeed(f"systemctl start {unit} && sleep {whole / 4:.3f} && systemctl restart {unit}")
            machine.wait_until_succeeds(f"test -S {sockets[unit]}", timeout=60)
            t.assertEqual(show(unit, "NRestarts"), "0")

    with subtest("The journal and the state of the provider are whole"):
        t.assertEqual(journal(last), (last, entries))
        # ExOS still writes.
        t.assertEqual(admit("stop-test-assertion-0002"), "204")
        t.assertGreater(journal()[0], last)
        step = hashlib.sha256(b'["execution","step"]').hexdigest()
        t.assertEqual(ask(f"receipts/sha256:{step}"), receipt)

    with subtest("A release that hangs is killed when the limit is over, and not after two of them"):
        limit = 20
        for unit in sockets:
            override = f"/run/systemd/system/{unit}.service.d"
            machine.succeed(
                f"mkdir -p {override} && printf '%s\\n' '[Service]' 'TimeoutStopSec={limit}' "
                f"'ExecStart=' 'ExecStart=${hang}' > {override}/hang.conf",
                f"systemctl daemon-reload && systemctl restart {unit}",
            )
            took = int(machine.succeed(
                f"begin=$(date +%s); systemctl stop {unit}; echo $(( $(date +%s) - begin ))"
            ))
            t.assertEqual(show(unit, "Result"), "timeout")
            machine.succeed(f"journalctl -b -u {unit} | grep -F 'Asked to stop'")
            t.assertIn(took, range(limit - 1, 2 * limit - 1))

    with subtest("A release that ended by itself starts again"):
        for unit in sockets:
            machine.succeed(f"rm -r /run/systemd/system/{unit}.service.d && systemctl daemon-reload")
            start(unit)
            machine.succeed(f"systemctl kill -s KILL --kill-whom=main {unit}")
            machine.wait_until_succeeds(f"test $(systemctl show -P NRestarts {unit}) -ge 1", timeout=60)
            machine.wait_until_succeeds(f"systemctl is-active {unit} && test -S {sockets[unit]}", timeout=60)
  '';
}
