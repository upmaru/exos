{ pkgs, packageIndex, packageBundle, lua53, lua54 }:

let
  release = pkgs.callPackage ../package.nix {};

  echo = pkgs.runCommand "exos-test-echo" { nativeBuildInputs = [ pkgs.stdenv.cc ]; } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Werror ${../../test/fixtures/process/echo.c} -o $out/bin/echo
  '';

  # Read the high-water mark before the transient scope disappears. This
  # includes the release and its children, including short-lived Git helpers.
  measure = pkgs.writeShellScript "exos-measure-profile" ''
    set -eu
    group=$(cut -d: -f3 /proc/self/cgroup)
    test "$group" = "/system.slice/exos-profile.scope"
    "$@"
    read -r peak < "/sys/fs/cgroup$group/memory.peak"
    printf 'profile peak bytes %s\n' "$peak"
  '';

  probe = pkgs.writeShellScript "service-gateway" ''
    exec ${pkgs.python3}/bin/python3 ${./service_gateway.py} ${pkgs.openssl}/bin/openssl /var/lib/exos-seed/key.pem "$@"
  '';

  # Run the test-only registration after OTP boots. Keep the production
  # ExecStart, service account, restart policy and socket unchanged.
  inspectionArgs = pkgs.writeText "inspection.vm.args" ''
    -eval "'Elixir.Code':eval_file(atom_to_binary('${./inspection.exs}'))."
  '';
in
pkgs.testers.runNixOSTest {
  name = "exos-service";

  nodes.machine = {
    imports = [ ../modules/exos.nix ];
    services.exos.enable = true;
    systemd.services.exos.environment.RELEASE_VM_ARGS = "${inspectionArgs}";
    virtualisation.qemu.options = [
      "-device virtio-serial-pci,id=exchange"
      "-chardev socket,id=standalone,path=$TMPDIR/standalone.sock,server=on,wait=off"
      "-device virtserialport,bus=exchange.0,chardev=standalone,name=exos.standalone"
    ];
    users.users.agent.isNormalUser = true;
    # Provision this VM's disposable signing key outside the shared Nix store.
    systemd.services.exos-test-seed = {
      before = [ "exos.service" ];
      requiredBy = [ "exos.service" ];
      path = [ pkgs.openssl pkgs.jq ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "exos-seed";
        StateDirectoryMode = "0700";
        UMask = "0077";
      };
      script = ''
        set -euo pipefail
        cd /var/lib/exos-seed
        if [[ ! -e key.pem && ! -e seed.json ]]; then
          openssl genpkey -algorithm ML-DSA-65 -out key.pem
          public=$(openssl pkey -in key.pem -pubout -outform DER | tail -c 1952 | base64 -w0 | tr '+/' '-_' | tr -d '=')
          # X-Wing public key: raw ML-KEM-768, then raw X25519.
          for part in ML-KEM-768:1184 X25519:32; do
            openssl genpkey -algorithm "''${part%:*}" | openssl pkey -pubout -outform DER | tail -c "''${part#*:}"
          done > reader.pub
          reader=$(base64 -w0 reader.pub | tr '+/' '-_' | tr -d '=')
          jq -n --arg key "$public" --arg reader "$reader" '{
            version: 1, host_id: "exos-test", domain: "macus.internal",
            reader: {alg: "X-Wing", public_key: $reader},
            gateways: [{id: "macus", keys: [{key_id: "k1", public_key: $key}]}]
          }' > seed.json
        fi
        test -s key.pem
        test -s seed.json
      '';
    };
    services.exos.seedFile = "/var/lib/exos-seed/seed.json";
    environment.systemPackages = [ pkgs.curl pkgs.iproute2 pkgs.jq pkgs.sqlite ];
  };

  testScript = { nodes, ... }:
    let vm = nodes.machine.virtualisation; in ''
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

    # Operations need a reader key to seal what they record. The seed holds only
    # public keys, so releases running beside the service can share a copy.
    machine.succeed("install -m 0444 /var/lib/exos-seed/seed.json /run/test-seed.json")

    with subtest("Inspection and approved writes work without standard shells"):
        machine.succeed(
            "systemd-run --quiet --wait --pipe -p User=exos -p Group=exos "
            "-p StateDirectory=exos-structured -p StateDirectoryMode=0700 "
            "-p 'InaccessiblePaths=/bin /run/current-system/sw/bin' "
            "${pkgs.coreutils}/bin/env RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused "
            "RELEASE_TMP=/var/lib/exos-structured EXOS_STATE_DIRECTORY=/var/lib/exos-structured "
            "EXOS_HTTP_SOCKET=/var/lib/exos-structured/http.sock EXOS_SEED_FILE=/run/test-seed.json "
            "${release}/bin/exos eval 'Code.eval_file(\"${./structured.exs}\")'"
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
            "EXOS_SEED_FILE=/run/test-seed.json "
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
                "EXOS_SEED_FILE=/run/test-seed.json "
                "EXOS_TEST_SYSTEM=x86_64-linux EXOS_TEST_LOCK=${../../flake.lock} "
                f"EXOS_TEST_LUA53=${lua53} EXOS_TEST_PHASE={phase} "
                "${release}/bin/exos eval 'Code.eval_file(\"${./recovery.exs}\")'"
            )
            t.assertEqual(status, expected, output)

    def snapshot(phase: str) -> None:
        # Byte counts only. du counts allocated blocks without following
        # profile symlinks into the read-only Nix store.
        fs = machine.succeed("df -B1 --output=size,used,avail /var/lib/git-test | tail -1")
        size, used, available = map(int, fs.split())
        state = int(machine.succeed("du -s -B1 /var/lib/git-test | cut -f1"))
        memory = int(machine.succeed("awk '/^MemAvailable:/ {print $2}' /proc/meminfo")) * 1024
        t.assertGreater(min(size, used, available, state, memory), 0)
        print(f"qualification {phase} bytes fs={size} used={used} available={available} "
              f"state={state} memory_available={memory}")

    def profile_run(phase: str, channel: str = "") -> str:
        return machine.succeed(
            "systemd-run --scope --quiet --slice=system.slice --unit=exos-profile -p MemoryAccounting=yes "
            "${pkgs.util-linux}/bin/setpriv --reuid=exos --regid=exos --clear-groups "
            "env RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused RELEASE_TMP=/var/lib/git-test "
            "EXOS_STATE_DIRECTORY=/var/lib/git-test EXOS_HTTP_SOCKET=/var/lib/git-test/http.sock "
            "EXOS_SEED_FILE=/run/test-seed.json "
            "EXOS_TEST_SYSTEM=x86_64-linux EXOS_TEST_LOCK=${../../flake.lock} "
            f"EXOS_TEST_BUNDLE=${packageBundle} EXOS_TEST_PHASE={phase} {channel} "
            "EXOS_TEST_ECHO=${echo}/bin/echo "
            "${measure} ${release}/bin/exos eval 'Code.require_file(\"${./preflight.exs}\"); Code.eval_file(\"${./git.exs}\")'"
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
            peak, = re.findall(r"^profile peak bytes ([0-9]+)$", output, re.M)
            t.assertGreater(int(peak), 0)
            phase = "restart" if generation else "install"
            print(f"qualification {phase} peak_bytes={int(peak)}")
            for line in output.splitlines():
                if line.startswith("preflight "):
                    print(line)
            return transcript

    with subtest("External OpenCode uses only standalone MCP search and execute"):
        machine.succeed("install -d -m 0700 -o exos -g exos /var/lib/git-test")
        key = exchange.with_suffix(".pem")
        subprocess.run(["${pkgs.openssl}/bin/openssl", "genpkey", "-algorithm", "ML-DSA-65", "-out", key], check=True)
        system = machine.succeed("readlink -f /run/current-system").strip()
        t.assertRegex(system, r"^/nix/store/[a-z0-9]{32}-nixos-system-[A-Za-z0-9._+-]+$")
        print(f"qualification system={system} kernel={machine.succeed('uname -r').strip()}")
        print("qualification qemu=${vm.qemu.package.version} cores=${toString vm.cores} "
              "ram_mib=${toString vm.memorySize} disk_mib=${toString vm.diskSize} "
              "direct_boot=${builtins.toJSON vm.directBoot.enable}")
        print("qualification bundle=${packageBundle} release=${release}")
        print("qualification otp=${pkgs.beamPackages.erlang.version} openssl=${pkgs.openssl.version}")
        snapshot("before")
        first = agent_run()
        snapshot("cloned")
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
        t.assertEqual(system, machine.succeed("readlink -f /run/current-system").strip())
        snapshot("rebooted")
        agent_run(generation, clone_id)
        snapshot("rolled_back")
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

    with subtest("The provisioned reader key is journaled at startup"):
        journaled = machine.succeed(
            "sqlite3 -readonly /var/lib/exos/exos.db \"SELECT json_extract(metadata, '$.key_id') "
            "FROM journal_entries WHERE kind = 'policy'\""
        ).strip()
        t.assertEqual(journaled, machine.succeed("sha256sum /var/lib/exos-seed/reader.pub").split()[0])

    with subtest("Admits a signed request once and journals it"):
        machine.succeed("(umask 077; ${probe} sign vm-test-assertion-0001 > /run/replay.header)")
        replay = "-H @/run/replay.header"
        t.assertEqual(admission(replay), "204")
        t.assertEqual(admission(replay), "401")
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

    def inspect_service(phase: str) -> str:
        pid = beam_pid()
        machine.wait_until_succeeds(
            f"journalctl -b _SYSTEMD_UNIT=exos.service _PID={pid} -o cat | grep -F 'ExOS test inspection ready'",
            timeout=30,
        )
        receipt = machine.succeed(f"${probe} inspect {socket}").strip()
        t.assertEqual(beam_pid(), pid)
        t.assertEqual(actors(), identities)
        print(f"recovery {phase} signed system.sample v2 succeeded {receipt}")
        return receipt

    baseline = inspect_service("baseline")

    with subtest("The journal keeps the signed request and its response sealed"):
        sealed = machine.succeed(
            "sqlite3 -readonly /var/lib/exos/exos.db \"SELECT e.kind FROM journal_entries e "
            "JOIN journal_contents c ON c.journal_sequence = e.sequence "
            f"WHERE json_extract(e.metadata, '$.execution_id') = '{baseline}' ORDER BY e.sequence\""
        ).split()
        t.assertEqual(sealed, ["request", "capability_outcome"])
        machine.succeed("sqlite3 -readonly /var/lib/exos/exos.db .dump > /tmp/journal.sql")
        machine.succeed("grep -q system.sample /tmp/journal.sql")
        machine.fail("grep -qE 'memory_total_bytes|\"nonce\"' /tmp/journal.sql")

    with subtest("Restarts after its BEAM is killed and keeps the replay window"):
        original = beam_pid()
        restarts = int(machine.succeed("systemctl show exos -p NRestarts --value"))
        machine.succeed("systemctl kill --kill-whom=main --signal=KILL exos")
        machine.wait_until_succeeds(f"test $(systemctl show exos -p NRestarts --value) -gt {restarts}", timeout=30)
        # Count the version line of the release, not the systemd job line for the unit.
        machine.wait_until_succeeds("journalctl -b -u exos | grep -c 'Starting ExOS [0-9]' | grep -x 2", timeout=30)
        t.assertNotEqual(beam_pid(), original)
        t.assertEqual(actors(), identities)
        machine.wait_until_succeeds(f"curl -s --unix-socket {socket} http://localhost/admission")
        t.assertEqual(admission(replay), "401")
        machine.succeed("jq -e '.error.code == \"assertion_replayed\"' /tmp/body")

        restarted = inspect_service("automatic restart")
        t.assertNotEqual(restarted, baseline)

    with subtest("Operator recovers independently while agent access stays restricted"):
        machine.succeed("systemctl stop exos.service")
        machine.succeed("test $(systemctl show exos -p ActiveState --value) = inactive")
        machine.succeed(f"test ! -e {socket}")
        machine.succeed("test -s /etc/shadow && test -s /var/lib/exos-seed/seed.json && test -d /var/lib/exos")
        machine.succeed(
            "${pkgs.util-linux}/bin/setpriv --reuid=agent --regid=users --init-groups "
            "sh -ec 'test $(id -un) = agent; test ! -r /etc/shadow; "
            "test ! -r /var/lib/exos-seed/key.pem; test ! -r /run/replay.header; "
            "test ! -r /var/lib/exos-seed/seed.json; test ! -w /var/lib/exos-seed/seed.json; "
            "test ! -w /var/lib/exos-seed; test ! -w /var/lib/exos'"
        )

        # A runtime-only override fails the real release's private-directory
        # check before SQLite opens. Leave the known-good database untouched.
        dropin = "/run/systemd/system/exos.service.d/90-test-recovery.conf"
        machine.succeed(
            "install -d -m 0755 /run/systemd/system/exos.service.d && "
            "printf '%s\\n' '[Service]' 'Restart=no' "
            f"'Environment=EXOS_DATABASE_PATH=/run/exos-recovery-test.db' > {dropin} && "
            "systemctl daemon-reload"
        )
        machine.succeed("test $(systemctl show exos -p Restart --value) = no")
        journal = "journalctl -b -u exos.service -o cat --cursor-file=/run/exos-test.cursor"
        for attempt in (1, 2):
            # Inspect only new messages, even if Erlang repeats the same error.
            machine.succeed(f"{journal} > /dev/null")
            machine.succeed("systemctl reset-failed exos.service && systemctl start exos.service")
            machine.wait_until_succeeds("systemctl is-failed --quiet exos.service", timeout=30)
            machine.succeed(
                "test $(systemctl show exos -p Result --value) = exit-code && "
                "test $(systemctl show exos -p MainPID --value) = 0 && "
                f"test ! -e {socket} && test ! -e /run/exos-recovery-test.db"
            )
            machine.wait_until_succeeds(
                f"{journal} | grep -q 'ExOS cannot prepare its state:.*unsafe_state_directory'",
                timeout=15,
            )
            print(f"recovery failed start {attempt} unsafe_state_directory, no BEAM or socket")

        # Only the independent NixOS driver can undo the injected fault.
        machine.succeed(
            f"unlink {dropin} && systemctl daemon-reload && systemctl reset-failed exos.service && "
            "test $(systemctl show exos -p Restart --value) = on-failure && "
            "systemctl start exos.service"
        )
        machine.wait_until_succeeds(f"test -S {socket}", timeout=30)
        repaired = inspect_service("operator repair")
        t.assertEqual(len({baseline, restarted, repaired}), 3)
  '';
}
