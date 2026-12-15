{ pkgs, packageIndex, packageBundle, lua53, lua54 }:

let
  release = pkgs.callPackage ../package.nix {};

  echo = pkgs.runCommand "exos-test-echo" { nativeBuildInputs = [ pkgs.stdenv.cc ]; } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Werror ${../../test/fixtures/process/echo.c} -o $out/bin/echo
  '';

  # A throwaway gateway key generated at build time for this test only, and the seed
  # that trusts its public key.
  gateway = pkgs.runCommand "exos-test-gateway" { nativeBuildInputs = [ pkgs.openssl pkgs.jq ]; } ''
    mkdir $out
    openssl genpkey -algorithm ML-DSA-65 -out $out/key.pem
    public=$(openssl pkey -in $out/key.pem -pubout -outform DER | tail -c 1952 | base64 -w0 | tr '+/' '-_' | tr -d '=')
    jq -n --arg key "$public" '{
      version: 1, host_id: "exos-test", domain: "macus.internal",
      gateways: [{id: "macus", keys: [{key_id: "k1", public_key: $key}]}]
    }' > $out/seed.json
  '';

  # Signs an owner's `docker ps` the way a gateway does: canonical JSON (sorted keys, no
  # whitespace, ASCII only) signed with ML-DSA-65 under the exos-assertion/1 prefix.
  sign = pkgs.writeScript "sign-assertion" ''
    #!${pkgs.python3}/bin/python3
    import base64, hashlib, json, subprocess, sys, tempfile, time
    now = int(time.time() * 1000)
    empty = hashlib.sha256(b"").hexdigest()
    claims = {
        "gateway": "macus", "key_id": "k1", "id": sys.argv[1], "audience": "exos-test",
        "issued_at": now, "deadline": now + 120000, "principal": "owner",
        "scopes": ["docker.engine"], "target": "exos-test", "method": "GET",
        "host": "docker.macus.internal", "path": "/containers/json",
        "headers_sha256": empty, "body": {"length": 0, "sha256": empty},
    }
    payload = json.dumps(claims, sort_keys=True, separators=(",", ":")).encode()
    # Give OpenSSL the entire domain-separated message in one file.
    with tempfile.NamedTemporaryFile() as message:
        message.write(b"exos-assertion/1\x00" + payload)
        message.flush()
        signature = subprocess.run(
            ["${pkgs.openssl}/bin/openssl", "pkeyutl", "-sign", "-rawin",
             "-inkey", "${gateway}/key.pem", "-in", message.name],
            capture_output=True, check=True,
        ).stdout
    encode = lambda data: base64.urlsafe_b64encode(data).rstrip(b"=").decode()
    print("v1." + encode(payload) + "." + encode(signature))
  '';
in
pkgs.testers.runNixOSTest {
  name = "exos-service";

  nodes.machine = {
    imports = [ ../modules/exos.nix ];
    services.exos.enable = true;
    virtualisation.qemu.options = [
      "-device virtio-serial-pci,id=exchange"
      "-chardev socket,id=standalone,path=$TMPDIR/standalone.sock,server=on,wait=off"
      "-device virtserialport,bus=exchange.0,chardev=standalone,name=exos.standalone"
    ];
    users.users.agent.isNormalUser = true;
    systemd.tmpfiles.rules = [
      "d /var/lib/exos-seed 0700 root root -"
      "C /var/lib/exos-seed/seed.json 0600 root root - ${gateway}/seed.json"
    ];
    services.exos.seedFile = "/var/lib/exos-seed/seed.json";
    environment.systemPackages = [ pkgs.curl pkgs.iproute2 pkgs.jq pkgs.sqlite ];
  };

  testScript = ''
    import os
    import re
    import subprocess
    import time

    socket = "/run/exos/http.sock"
    forwarded = "-H 'x-forwarded-method: GET' -H 'x-forwarded-host: docker.macus.internal' -H 'x-forwarded-uri: /containers/json'"

    def admission(headers: str) -> str:
        return machine.succeed(
            f"curl -s -o /tmp/body -w '%{{http_code}}' --unix-socket {socket} {forwarded} {headers} http://localhost/admission"
        )

    machine.wait_for_unit("exos.service")
    machine.wait_until_succeeds("journalctl -b -u exos | grep 'Starting ExOS '")
    machine.succeed("test \"$(stat -c '%U:%G %a' /var/lib/exos)\" = 'exos:exos 700'")

    with subtest("The packaged runtime provides ML-KEM-768 and ML-DSA-65"):
        machine.succeed(
            "RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused RELEASE_TMP=/tmp "
            "${release}/bin/exos eval ':ok = ExOS.Crypto.check(); "
            "true = :mlkem768 in :crypto.supports(:kems); "
            "true = :mldsa65 in :crypto.supports(:public_keys)'"
        )

    with subtest("The packaged planner reads the locked Nix catalog without activation"):
        machine.succeed(
            "RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused RELEASE_TMP=/tmp "
            "EXOS_TEST_SYSTEM=x86_64-linux EXOS_TEST_LOCK=${../../flake.lock} EXOS_TEST_INDEX=${packageIndex} "
            "${release}/bin/exos eval 'Code.eval_file(\"${./package.exs}\")'"
        )

    with subtest("Approved Lua selections are isolated from each other and the host"):
        host = "readlink -f /run/current-system; command -v lua || true"
        before = machine.succeed(host)
        machine.succeed(
            "install -d -m 0700 -o exos -g exos /var/lib/profile-test && "
            "${pkgs.util-linux}/bin/setpriv --reuid=exos --regid=exos --clear-groups "
            "env RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused RELEASE_TMP=/var/lib/profile-test "
            "EXOS_STATE_DIRECTORY=/var/lib/profile-test EXOS_HTTP_SOCKET=/var/lib/profile-test/http.sock "
            "EXOS_TEST_SYSTEM=x86_64-linux EXOS_TEST_LOCK=${../../flake.lock} "
            "EXOS_TEST_LUA53=${lua53} EXOS_TEST_LUA54=${lua54} "
            "${release}/bin/exos eval 'Code.eval_file(\"${./profiles.exs}\")'"
        )
        t.assertEqual(machine.succeed(host), before)

    with subtest("Recover the actual selection after stopping immediately before and after activation"):
        machine.succeed("install -d -m 0700 -o exos -g exos /var/lib/profile-recovery")
        for phase, expected in [("prepared", 86), ("published", 86), ("verify", 0)]:
            status, output = machine.execute(
                "${pkgs.util-linux}/bin/setpriv --reuid=exos --regid=exos --clear-groups "
                "env RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused RELEASE_TMP=/var/lib/profile-recovery "
                "EXOS_STATE_DIRECTORY=/var/lib/profile-recovery EXOS_HTTP_SOCKET=/var/lib/profile-recovery/http.sock "
                "EXOS_TEST_SYSTEM=x86_64-linux EXOS_TEST_LOCK=${../../flake.lock} "
                f"EXOS_TEST_LUA53=${lua53} EXOS_TEST_PHASE={phase} "
                "${release}/bin/exos eval 'Code.eval_file(\"${./recovery.exs}\")'"
            )
            t.assertEqual(status, expected, output)

    def profile_run(phase: str, channel: str = "") -> str:
        return machine.succeed(
            "${pkgs.util-linux}/bin/setpriv --reuid=exos --regid=exos --clear-groups "
            "env RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused RELEASE_TMP=/var/lib/git-test "
            "EXOS_STATE_DIRECTORY=/var/lib/git-test EXOS_HTTP_SOCKET=/var/lib/git-test/http.sock "
            "EXOS_TEST_SYSTEM=x86_64-linux EXOS_TEST_LOCK=${../../flake.lock} "
            f"EXOS_TEST_BUNDLE=${packageBundle} EXOS_TEST_PHASE={phase} {channel} "
            "EXOS_TEST_ECHO=${echo}/bin/echo "
            "${release}/bin/exos eval 'Code.require_file(\"${./preflight.exs}\"); Code.eval_file(\"${./git.exs}\")'"
        )

    exchange = machine.state_dir / "standalone.sock"
    env = dict(os.environ, PATH="${pkgs.lib.makeBinPath [ pkgs.opencode pkgs.openssl pkgs.python3 pkgs.coreutils ]}:" + os.environ["PATH"])

    def agent_run(generation: str = "", clone_id: str = "") -> str:
        t.assertTrue(exchange.is_socket())
        t.assertEqual(machine.state_dir.stat().st_mode & 0o077, 0)
        machine.succeed(
            "port=$(grep -lx exos.standalone /sys/class/virtio-ports/*/name) && "
            "device=/dev/$(basename $(dirname $port)) && test -c $device && "
            "chmod 0600 $device && chown exos $device && ln -sfn $device /var/lib/git-test/port"
        )
        machine.succeed(
            "${pkgs.util-linux}/bin/setpriv --reuid=agent --regid=users --init-groups "
            "sh -ec 'test ! -x /var/lib/git-test'"
        )
        marker = exchange.with_suffix(".sock.connected")
        marker.unlink(missing_ok=True)
        command = ["${pkgs.python3}/bin/python3", "-B", "${./standalone}/client.py", str(exchange)]
        channel = "EXOS_TEST_CHANNEL=OPEN:/var/lib/git-test/port,rdwr EXOS_TEST_SOCAT=${pkgs.socat}/bin/socat"
        if generation:
            command.append(generation)
            channel += f" EXOS_SEED_FILE=/var/lib/git-test/seed.json EXOS_TEST_CLONE_ID={clone_id}"
        with subprocess.Popen(
            command,
            env=env, stdout=subprocess.PIPE, text=True,
        ) as client:
            for attempt in range(600):
                if marker.exists() or client.poll() is not None:
                    break
                time.sleep(0.1)
            t.assertTrue(marker.exists())
            try:
                output = profile_run("restart" if generation else "install", channel)
            finally:
                transcript, _ = client.communicate(timeout=180)
                print(transcript)
            t.assertEqual(client.returncode, 0)
            t.assertIn("agent complete 11 calls" if generation else "agent complete 20 calls", transcript)
            t.assertIn("preflight reboot complete" if generation else "preflight complete", output)
            for line in output.splitlines():
                if line.startswith("preflight "):
                    print(line)
            return transcript

    with subtest("External OpenCode uses only standalone MCP search and execute"):
        machine.succeed("install -d -m 0700 -o exos -g exos /var/lib/git-test")
        key = exchange.with_suffix(".pem")
        subprocess.run(["${pkgs.openssl}/bin/openssl", "genpkey", "-algorithm", "ML-DSA-65", "-out", key], check=True)
        first = agent_run()
        generation, = re.findall(r"^agent Git 2[.]54[.]0 generation ([0-9a-f]{64})$", first, re.M)
        clone_id, = re.findall(r"^agent execute git[.]clone succeeded ([0-9a-f-]{36})$", first, re.M)

    with subtest("Cold boot on the same disk preserves the selection, checkout, denial and audit"):
        boot = "cat /proc/sys/kernel/random/boot_id"
        previous = machine.succeed(boot).strip()
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("exos.service")
        machine.wait_until_succeeds(f"test -S {socket}")
        t.assertNotEqual(previous, machine.succeed(boot).strip())
        machine.succeed("test -s /var/lib/git-test/exos.db && test -s /var/lib/git-test/seed.json")
        # The existing restart phase also checks grant revocation and rollback
        # after the gateway and operator have verified the original state.
        agent_run(generation, clone_id)
        key.unlink()

    with subtest("Serves the gateway API on its Unix socket only"):
        machine.wait_until_succeeds(f"test -S {socket}")
        machine.succeed(f"test \"$(stat -c '%U:%G %a' {socket})\" = 'exos:exos 660'")
        machine.succeed("test \"$(stat -c '%U %a' /var/lib/exos/exos.db)\" = 'exos 600'")
        machine.fail("ss -H -ltnp | grep -q beam")

    with subtest("Refuses requests without an assertion with a typed error"):
        t.assertEqual(admission(""), "401")
        machine.succeed("jq -e '.error.code == \"assertion_missing\"' /tmp/body")
        t.assertEqual(machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --unix-socket {socket} http://localhost/mcp"), "404")

    with subtest("Admits a signed request once and journals it"):
        assertion = machine.succeed("${sign} vm-test-assertion-0001").strip()
        t.assertEqual(admission(f"-H 'exos-assertion: {assertion}'"), "204")
        t.assertEqual(admission(f"-H 'exos-assertion: {assertion}'"), "401")
        machine.succeed("jq -e '.error.code == \"assertion_replayed\"' /tmp/body")

    def actors() -> str:
        return machine.succeed(
            "sqlite3 -readonly /var/lib/exos/exos.db "
            '"SELECT key, kind, id FROM principals ORDER BY key"'
        ).strip()

    with subtest("Admission records the owner alongside the system principal"):
        identities = actors()
        t.assertEqual([row.split("|")[:2] for row in identities.splitlines()],
                      [["owner", "owner"], ["system:exos", "system"]])

    def beam_pid() -> str:
        pid = machine.succeed("systemctl show exos -p MainPID --value").strip()
        machine.succeed(f"test \"$(cat /proc/{pid}/comm)\" = beam.smp")
        machine.succeed(f"test \"$(stat -c %U /proc/{pid})\" = exos")
        return pid

    with subtest("Restarts after its BEAM is killed and keeps the replay window"):
        original = beam_pid()
        machine.succeed("systemctl kill --kill-whom=main --signal=KILL exos")
        machine.wait_until_succeeds("test \"$(systemctl show exos -p NRestarts --value)\" -ge 1")
        # Count the version line of the release, not the systemd job line for the unit.
        machine.wait_until_succeeds("journalctl -b -u exos | grep -c 'Starting ExOS [0-9]' | grep -x 2")
        assert beam_pid() != original
        t.assertEqual(actors(), identities)
        machine.wait_until_succeeds(f"curl -s --unix-socket {socket} http://localhost/admission")
        t.assertEqual(admission(f"-H 'exos-assertion: {assertion}'"), "401")
        machine.succeed("jq -e '.error.code == \"assertion_replayed\"' /tmp/body")

    with subtest("Operator recovers independently while agent access stays restricted"):
        machine.succeed("systemctl stop exos.service")
        machine.succeed("test $(systemctl show exos -p ActiveState --value) = inactive")
        machine.succeed(f"test ! -e {socket}")
        machine.succeed("test -s /etc/shadow && test -s /var/lib/exos-seed/seed.json && test -d /var/lib/exos")
        machine.succeed(
            "${pkgs.util-linux}/bin/setpriv --reuid=agent --regid=users --init-groups "
            "sh -ec 'test $(id -un) = agent; test ! -r /etc/shadow; "
            "test ! -r /var/lib/exos-seed/seed.json; test ! -w /var/lib/exos-seed/seed.json; "
            "test ! -w /var/lib/exos-seed; test ! -w /var/lib/exos'"
        )
        machine.succeed("systemctl start exos.service")
        machine.wait_until_succeeds(f"curl -s --unix-socket {socket} http://localhost/admission")
        t.assertEqual(actors(), identities)
        fresh = machine.succeed("${sign} vm-test-after-recovery").strip()
        t.assertEqual(admission(f"-H 'exos-assertion: {fresh}'"), "204")
  '';
}
