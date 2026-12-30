{ pkgs, packageIndex, packageBundle, lua53, lua54 }:

let
  inherit (pkgs) lib;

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

  # Crashes the key step while it has the key in memory.
  crash = kind: pkgs.writeShellScript "exos-crash-key-step" ''
    exec ${release}/bin/exos eval '
      ExOS.Journal.KeyFile.run(
        System.fetch_env!("EXOS_CHECKPOINT_KEY_FILE"),
        System.fetch_env!("EXOS_CHECKPOINT_PUBLIC_KEY_FILE"),
        fn step -> if step == "load the key", do: :erlang.halt(${kind}) end
      )'
  '';

  configured = settings: (import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = null;
    modules = [
      ../modules/exos.nix
      { nixpkgs.pkgs = pkgs; services.exos = { enable = true; } // settings; }
      # Other services with runtime directories, and one that says it has none.
      { systemd.services.other.serviceConfig.RuntimeDirectory = "one exos-taken/deep"; }
      { systemd.services.listed.serviceConfig.RuntimeDirectory = [ "two" "exos-listed" ]; }
      { systemd.services.none.serviceConfig.RuntimeDirectory = null; }
    ];
  }).config;
  # The messages of the module's own assertions that fail for these settings.
  refusals = settings: map (a: a.message)
    (lib.filter (a: !a.assertion && lib.hasPrefix "services.exos." a.message) (configured settings).assertions);
  made = publicKeyFile: {
    checkpointKeyFile = "/var/lib/exos-key/checkpoint.der";
    checkpointKey = { create = true; inherit publicKeyFile; };
  };
  noKeyFile = "services.exos.checkpointKey.create needs an absolute services.exos.checkpointKeyFile outside the Nix store.";
  notItsOwn = "services.exos.checkpointKey.publicKeyFile must be a file in a directory /run/exos-<name> that nothing else uses.";

  halfPolicy = "services.exos.policy needs both mode and issuer, or neither.";
  noPolicyMode = "services.exos.policy.directory needs services.exos.policy.mode.";
  notDelivered = "services.exos.policy.directory must be an absolute path outside the Nix store.";
  delivered = directory: { policy = { mode = "baseline"; issuer = "macus"; inherit directory; }; };
  policyOf = settings: lib.filterAttrs (name: _: lib.hasPrefix "EXOS_POLICY_" name)
    (configured settings).systemd.services.exos.environment;

  # Run the test-only registration after OTP boots. Keep the production
  # ExecStart, service account, restart policy and socket unchanged.
  inspectionArgs = pkgs.writeText "inspection.vm.args" ''
    -eval "'Elixir.Code':eval_file(atom_to_binary('${./inspection.exs}'))."
  '';
in
assert refusals { } == [ ];
assert refusals (made "/run/exos-checkpoint-key/public.key") == [ ];
assert refusals (made "/run/exos-public/checkpoint") == [ ];
assert refusals { checkpointKey.create = true; } == [ noKeyFile ];
assert refusals { checkpointKey.create = true; checkpointKeyFile = "${release}/checkpoint.der"; } == [ noKeyFile ];
assert refusals (made "/var/lib/exos-key/public.key") == [ notItsOwn ];
assert refusals (made "/run/public.key") == [ notItsOwn ];
assert refusals (made "/run/exos/public.key") == [ notItsOwn ];
assert refusals (made "/run/exos-public/../systemd/public.key") == [ notItsOwn ];
assert refusals (made "/run/exos-taken/public.key") == [ notItsOwn ];
assert refusals (made "/run/exos-listed/public.key") == [ notItsOwn ];
# The release needs a directory of its own beside the public key.
assert refusals (made (configured (made "/run/exos-public/checkpoint")).systemd.services.exos-checkpoint-key.environment.RELEASE_TMP) == [ notItsOwn ];
assert refusals (made "/run/exos-key/public.key" // { checkpointKeyFile = "/run/exos-key/checkpoint.der"; }) == [ notItsOwn ];
assert refusals { policy.mode = "baseline"; } == [ halfPolicy ];
assert refusals { policy.issuer = "macus"; } == [ halfPolicy ];
assert refusals { policy = { mode = "baseline"; issuer = "macus"; }; } == [ ];
assert policyOf { } == { };
assert policyOf { policy = { mode = "standalone"; issuer = "macus"; }; }
  == { EXOS_POLICY_MODE = "standalone"; EXOS_POLICY_ISSUER = "macus"; };
assert refusals (delivered "/var/lib/exos-policy") == [ ];
assert refusals { policy.directory = "/var/lib/exos-policy"; } == [ noPolicyMode ];
assert refusals (delivered "var/lib/exos-policy") == [ notDelivered ];
assert refusals (delivered "${release}/policy") == [ notDelivered ];
assert refusals (delivered builtins.storeDir) == [ notDelivered ];
assert (policyOf (delivered "/var/lib/exos-policy")).EXOS_POLICY_FILE == "/var/lib/exos-policy/baseline.json";
assert (policyOf { policy = { mode = "standalone"; issuer = "macus"; directory = "/srv/policy"; }; }).EXOS_POLICY_FILE
  == "/srv/policy/standalone.json";
assert lib.getAttrs [ "user" "group" "mode" ]
  (configured (delivered "/var/lib/exos-policy")).systemd.tmpfiles.settings."10-exos-policy"."/var/lib/exos-policy".d
  == { user = "root"; group = "exos"; mode = "0750"; };
# An enrollment needs more than these options can say.
assert !(builtins.tryEval (policyOf { policy = { mode = "enrolled"; issuer = "opsmaru"; }; }).EXOS_POLICY_MODE).success;
# The directory of the key is in the list only if ExOS makes the key.
assert lib.attrNames (configured { }).services.exos.state == [ "exos" ];
assert lib.attrNames (configured { checkpointKey.create = true; }).services.exos.state == [ "exos" ];
assert (configured (made "/run/exos-checkpoint-key/public.key")).services.exos.state == {
  exos = { path = "/var/lib/exos"; uid = null; inherit (release) stateVersion; };
  keys = { path = "/var/lib/exos-key"; uid = 0; stateVersion = release.checkpointKeyStateVersion; };
};

pkgs.testers.runNixOSTest {
  name = "exos-service";

  nodes.machine = {
    imports = [ ../modules/exos.nix ./seed.nix ];
    services.exos.enable = true;
    services.exos.checkpointKeyFile = "/var/lib/exos-key/checkpoint.der";
    services.exos.checkpointKey.create = true;
    services.exos.policy = { mode = "baseline"; issuer = "macus"; };
    # The deployment makes the directory, but no key.
    systemd.tmpfiles.rules = [ "d /var/lib/exos-key 0700 root root -" ];
    systemd.services.exos.environment.RELEASE_VM_ARGS = "${inspectionArgs}";
    virtualisation.qemu.options = [
      "-device virtio-serial-pci,id=exchange"
      "-chardev socket,id=standalone,path=$TMPDIR/standalone.sock,server=on,wait=off"
      "-device virtserialport,bus=exchange.0,chardev=standalone,name=exos.standalone"
    ];
    users.users.agent.isNormalUser = true;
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

    key_unit = "exos-checkpoint-key.service"
    private_key = "/var/lib/exos-key/checkpoint.der"
    public_key = "/run/exos-checkpoint-key/public.key"

    def digest(path: str) -> str:
        return machine.succeed(f"sha256sum < {path}").split()[0]

    with subtest("A missing checkpoint key is made before ExOS starts, and only root can read it"):
        t.assertEqual(machine.succeed(f"stat -c '%U:%G %a %s' {private_key}").strip(), "root:root 400 54")
        t.assertEqual(machine.succeed(f"stat -c '%U:%G %a %s' {public_key}").strip(), "root:root 444 1952")
        t.assertEqual(machine.succeed("ls -A /var/lib/exos-key").split(), ["checkpoint.der"])
        t.assertEqual(machine.succeed(f"journalctl -b -u {key_unit} | grep -c 'Made a new key'").strip(), "1")
        for user in ("agent", "exos"):
            machine.succeed(f"runuser -u {user} -- cat {public_key} > /dev/null")
            machine.fail(f"runuser -u {user} -- cat {private_key}")
        keys = digest(private_key), digest(public_key)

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
        t.assertEqual((digest(private_key), digest(public_key)), keys)
        machine.fail(f"journalctl -b -u {key_unit} | grep 'new key'")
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
            '"SELECT DISTINCT principal FROM journal_entries ORDER BY principal"'
        ).strip()

    with subtest("The journal alone records the owner alongside the system principal"):
        identities = actors()
        t.assertEqual(identities.splitlines(), ["owner", "system:exos"])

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

    with subtest("The public key file verifies a checkpoint"):
        machine.succeed("${probe} checkpoint " + socket)

    def start_without_key(status: int, reason: str) -> None:
        """The step fails, so ExOS does not start and there is no public key."""
        machine.succeed(f"systemctl stop exos.service {key_unit}; systemctl reset-failed")
        machine.succeed(f"journalctl -u {key_unit} --cursor-file=/run/exos-key.cursor > /dev/null")
        machine.fail("systemctl start exos.service")
        t.assertEqual(machine.succeed(f"systemctl show -P ExecMainStatus {key_unit}").strip(), str(status))
        t.assertEqual(machine.succeed("systemctl show -P ActiveState exos.service").strip(), "inactive")
        machine.succeed(f"test ! -e {public_key} && test ! -e {socket}")
        if reason:
            machine.wait_until_succeeds(
                f"journalctl -u {key_unit} --cursor-file=/run/exos-key.cursor | grep -F '{reason}'", timeout=15
            )

    with subtest("ExOS stays off with a damaged key, and the file is unchanged"):
        machine.succeed(f"install -m 0400 {private_key} /run/exos-test-key")
        for damage, repair, reason in [
            (f"truncate -s 53 {private_key}", f"cat /run/exos-test-key > {private_key}", "wrong_size"),
            (f"chown exos {private_key}", f"chown root {private_key}", "wrong_owner"),
        ]:
            machine.succeed(damage)
            described = f"stat -c '%i %U %a %s %Y %Z' {private_key}"
            damaged = machine.succeed(described), digest(private_key)
            start_without_key(65, reason)
            t.assertEqual((machine.succeed(described), digest(private_key)), damaged)
            machine.succeed(repair)

    with subtest("A missing directory is no damaged key, and is not made"):
        machine.succeed("mv /var/lib/exos-key /var/lib/exos-key-away")
        start_without_key(1, "Could not check the directory of the key: enoent.")
        machine.succeed("test ! -e /var/lib/exos-key && mv /var/lib/exos-key-away /var/lib/exos-key")

    with subtest("A crash of the step leaves no dump"):
        dumps = (
            "find / -xdev '(' -name '*crash.dump*' -o -path '/var/lib/systemd/coredump/*' ')' "
            "-printf '%p %T@\\n' | sort"
        )
        before = machine.succeed(dumps)
        dropin = f"/run/systemd/system/{key_unit}.d/90-test-crash.conf"
        machine.succeed(f"mkdir -p $(dirname {dropin})")
        for program, status in [("${crash "~c\"crash\""}", 1), ("${crash ":abort"}", 6)]:
            machine.succeed(
                f"printf '%s\\n' '[Service]' 'ExecStart=' 'ExecStart={program}' > {dropin} && systemctl daemon-reload"
            )
            start_without_key(status, "")
        t.assertEqual(machine.succeed(dumps), before)
        machine.succeed(f"unlink {dropin} && systemctl daemon-reload")

    with subtest("The same key signs again after the repair"):
        machine.succeed("systemctl reset-failed; systemctl start exos.service")
        machine.wait_until_succeeds(f"test -S {socket}", timeout=30)
        inspect_service("key repair")
        t.assertEqual((digest(private_key), digest(public_key)), keys)
        machine.succeed("${probe} checkpoint " + socket)

    def installations() -> list[str]:
        return machine.succeed(
            "sqlite3 -readonly /var/lib/exos/exos.db \"SELECT mode, issuer, target, current_state "
            "FROM policy_installations ORDER BY started_at, id\""
        ).split()

    def load_seed(change: str) -> None:
        machine.succeed(f"cd /var/lib/exos-seed && {change} > changed.json && cat changed.json > seed.json")
        machine.succeed("journalctl -u exos --cursor-file=/run/exos-seed.cursor > /dev/null; systemctl reset-failed; systemctl restart exos.service")
        machine.wait_until_succeeds(f"curl -s --unix-socket {socket} http://localhost/admission", timeout=30)

    with subtest("The policy is for the host of the seed, and ends when that changes"):
        first = "baseline|macus|exos-test|active"
        t.assertEqual(installations(), [first])
        machine.succeed("cp /var/lib/exos-seed/seed.json /run/good-seed.json")

        load_seed("printf '{'")
        machine.wait_until_succeeds(
            "journalctl -u exos --cursor-file=/run/exos-seed.cursor | grep -F policy_host_unknown", timeout=30
        )
        t.assertEqual(installations(), [first])

        load_seed("cat /run/good-seed.json")
        t.assertEqual(installations(), [first])

        load_seed("jq '.host_id = \"exos-other\"' /run/good-seed.json")
        t.assertEqual(installations(), ["baseline|macus|exos-test|ended", "baseline|macus|exos-other|active"])
  '';
}
