{ pkgs }:

let
  inherit (pkgs) lib;

  program = pkgs.callPackage ../exos-incus-access.nix { };
  provider = pkgs.callPackage ../exos-incus.nix { };
  ask = "${pkgs.python3}/bin/python3 -I ${./provider/ask.py}";
  access = "${pkgs.python3}/bin/python3 -I ${./incus_access.py}";

  modules = [
    ../modules/exos.nix
    ../modules/providers.nix
    ../modules/incus-access.nix
  ];
  enabled = {
    enable = true;
    url = "https://127.0.0.1:8443";
    authority = "macus";
  };

  configured = settings: (import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = null;
    modules = modules ++ [
      {
        nixpkgs.pkgs = pkgs;
        services.exos = { enable = lib.mkDefault true; seedFile = lib.mkDefault "/seed/seed.json"; } // settings;
      }
    ];
  }).config;

  # Whether NixOS accepts these settings. The first use is the control.
  accepts = settings:
    let
      config = configured settings;
      refused = lib.filter (a: !a.assertion && lib.hasPrefix "services.exos." a.message) config.assertions;
      unit = config.systemd.services.exos-incus-access;
      # Evaluates every setting, and of a script only its path.
      settled = builtins.toJSON { inherit (unit) environment serviceConfig; };
      result = builtins.tryEval (builtins.seq settled (refused == [ ]));
    in
    result.success && result.value;
  acceptsWith = changes: accepts { incusAccess = enabled // changes; };
  serviceWith = changes:
    (configured { incusAccess = enabled // changes; }).systemd.services.exos-incus-access.serviceConfig;
in
assert acceptsWith { };
assert !accepts { incusAccess = enabled; seedFile = null; };
assert !accepts { incusAccess = enabled; enable = false; };
# A gateway without an ID.
assert !accepts { incusAccess = removeAttrs enabled [ "authority" ]; };
assert !acceptsWith { authority = ""; };
assert !accepts { incusAccess = removeAttrs enabled [ "url" ]; };
assert !acceptsWith { url = "http://127.0.0.1:8443"; };
assert !acceptsWith { url = "https://127.0.0.1:8443/1.0"; };
assert !acceptsWith { url = "https://127.0.0.1:99999"; };
assert !acceptsWith { url = "https://127.0.0.1:0"; };
assert !acceptsWith { url = "https://127.0.0.1:"; };
assert lib.all (url: acceptsWith { inherit url; })
  [ "https://127.0.0.1:65535/" "https://[::1]:8443" "https://[::1]" "https://incus.internal" ];
# What ProtectHome hides from the unit.
assert !accepts { incusAccess = enabled; seedFile = "/root/exos/seed.json"; };
assert !acceptsWith { stateDirectory = "/home/exos"; };
assert acceptsWith { stateDirectory = "/homes/exos"; };
# A key in the store, which every user can read.
assert !acceptsWith { stateDirectory = "${provider}/state"; };
assert !acceptsWith { stateDirectory = "exos-incus-access"; };
# systemd makes a directory only where a missing disk does not matter.
assert (serviceWith { }).StateDirectory == "exos-incus-access";
assert !(serviceWith { stateDirectory = "/persist/access"; }) ? StateDirectory;
assert (serviceWith { stateDirectory = "/persist/access"; }).ReadWritePaths == [ "/persist/access" ];
# What a host has to keep, and with which version.
assert (configured { incusAccess = enabled // { stateDirectory = "/persist/access"; }; }).services.exos.state.exos-incus-access == {
  path = "/persist/access";
  uid = 0;
  inherit (program) stateVersion;
};
assert !(configured { }).services.exos.state ? exos-incus-access;
assert lib.isInt program.stateVersion && lib.isInt provider.stateVersion;
# The program does not need the provider.
assert !(configured { incusAccess = enabled; }).systemd.services ? exos-incus;

pkgs.testers.runNixOSTest {
  name = "exos-incus-access";

  nodes.machine = {
    imports = modules ++ [ ./seed.nix ];

    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;

    virtualisation.incus = {
      enable = true;
      preseed = {
        config."core.https_address" = "127.0.0.1:8443";
        projects = [
          { name = "agents"; config.restricted = "true"; }
          { name = "open"; config.restricted = "false"; }
        ];
      };
    };
    networking.nftables.enable = true;

    services.exos.enable = true;
    services.exos.incusAccess = enabled;
    services.exos.providers.exos-incus = {
      enable = true;
      target = "local";
    };
    # The program starts only with a seed.
    systemd.services.exos-test-seed = {
      before = [ "exos-incus-access.service" ];
      requiredBy = [ "exos-incus-access.service" ];
    };

    users.users.mallory.isNormalUser = true;
    environment.systemPackages = [ pkgs.openssl ];
  };

  testScript = ''
    import json
    import shlex

    run = "/run/exos-incus-access"
    state = "/var/lib/exos-incus-access"
    provider = "/run/exos-providers/exos-incus/http.sock"
    credentials = "/run/credentials/exos-incus.service"

    def show(unit, name):
        return machine.succeed(f"systemctl show -P {name} {unit}").strip()

    def status():
        return json.loads(machine.succeed("${access} status"))

    def wait_for_answer():
        # The socket stays in its directory while the program is off.
        machine.wait_until_succeeds("${access} status | grep '^{'", timeout=60)

    def hand_over(**changes):
        """Signs a list as the owner's gateway does. Returns the answer."""
        line = shlex.join(["${pkgs.openssl}/bin/openssl", "/var/lib/exos-seed/key.pem", json.dumps(changes)])
        return json.loads(machine.succeed(f"${access} list {line}"))

    def wait_for_state(name, reason=None):
        """Waits for the next comparison with Incus, which comes at the latest after a minute."""
        def reached(_last):
            now = status()
            return (now["state"], now.get("reason")) == (name, reason)
        retry(reached, 120)
        return status()

    def entries():
        """The certificates in Incus by fingerprint."""
        listed = json.loads(machine.succeed("incus config trust list --format json"))
        return {entry["fingerprint"]: entry for entry in listed}

    def digest(path):
        return machine.succeed(f"sha256sum < {path}").split()[0]

    def instances(project):
        """Reads the instances of a project through the provider, as ExOS core would."""
        body = {
            "provider": "exos-incus", "target": "local", "generation": "1",
            "operation_id": "incus_instance_list", "contract_version": "1", "input": {"project": project},
        }
        return json.loads(machine.succeed(
            f"runuser -u exos -- ${ask} {provider} /provider/reads {shlex.quote(json.dumps(body))}"
        ))

    def wait_for_provider(fingerprint):
        """Waits until the running provider has the certificate with this fingerprint."""
        machine.wait_until_succeeds(
            f"openssl x509 -in {credentials}/incus-client.crt -outform DER | sha256sum | grep ^{fingerprint}",
            timeout=60,
        )
        machine.wait_until_succeeds(f"test -S {provider}", timeout=60)

    # Another user of this Incus. It is the same at the end.
    machine.wait_for_unit("incus-preseed.service")
    machine.succeed(
        "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -days 30"
        " -subj /CN=somebody -keyout /root/other.key -out /root/other.crt",
        "incus config trust add-certificate /root/other.crt --name somebody",
    )
    others = entries()
    address = machine.succeed("incus config get core.https_address")
    t.assertEqual(len(others), 1)

    machine.wait_for_unit("multi-user.target")
    wait_for_answer()

    with subtest("Without a list the program waits, and the provider does not start"):
        t.assertIn("incus.service", show("exos-incus-access", "After").split())
        now = status()
        t.assertEqual((now["state"], now["projects"]), ("waiting", []))
        t.assertEqual(entries(), others)
        machine.fail(f"test -e {run}/provider.json")
        t.assertEqual(show("exos-incus", "ConditionResult"), "no")
        t.assertEqual(show("exos-incus", "ActiveState"), "inactive")
        machine.succeed("systemctl is-active exos.service")

    with subtest("Nobody but root reaches the program, its files or the socket of Incus"):
        t.assertEqual(machine.succeed(f"stat -c '%U %a' {run} {state} {run}/control.sock").split("\n")[:3],
                      ["root 700", "root 700", "root 600"])
        for user in ["exos", "exos-incus", "mallory"]:
            t.assertEqual(machine.succeed(f"runuser -u {user} -- ${access} status").strip(), "PermissionError")
            machine.fail(f"runuser -u {user} -- ls {state}")
            machine.fail(f"runuser -u {user} -- ls {run}")
            machine.fail(f"runuser -u {user} -- test -w /var/lib/incus/unix.socket")
        machine.succeed("test -w /var/lib/incus/unix.socket")

    with subtest("With the modes opened by mistake, the program still answers only root"):
        machine.succeed(f"chmod 0755 {run} && chmod 0666 {run}/control.sock")
        for user in ["exos", "exos-incus"]:
            t.assertEqual(machine.succeed(f"runuser -u {user} -- ${access} status").strip(), "closed")
            uid = machine.succeed(f"id -u {user}").strip()
            machine.wait_until_succeeds(
                f"journalctl -b -u exos-incus-access | grep 'Refused a user on the control socket: {uid}$'"
            )
        t.assertEqual(status()["state"], "waiting")
        machine.succeed(f"chmod 0600 {run}/control.sock && chmod 0700 {run}")

    with subtest("The first list leads to a restricted certificate, and then the provider starts"):
        answer = hand_over(revision=1, projects=["agents", "open"])
        t.assertNotIn("error", answer)
        now = wait_for_state("ready")
        t.assertEqual(now["projects"], ["agents"])
        t.assertEqual(now["skipped"], [{"project": "open", "reason": "unrestricted"}])
        first = now["certificate"]["fingerprint"]
        own = entries()[first]
        t.assertEqual((own["type"], own["restricted"], own["projects"]), ("client", True, ["agents"]))
        wait_for_provider(first)

    with subtest("The provider reads its key, address and fingerprint only as credentials"):
        t.assertEqual(digest(f"{credentials}/incus-client.key"), digest(f"{run}/pair/client.key"))
        given = json.loads(machine.succeed(f"cat {credentials}/incus.json"))
        served = machine.succeed("openssl x509 -in /var/lib/incus/server.crt -outform DER | sha256sum").split()[0]
        t.assertEqual(given, {"url": "${enabled.url}", "fingerprint": served})
        machine.succeed(f"runuser -u exos-incus -- cat {credentials}/incus-client.key >/dev/null")
        for user in ["exos", "mallory"]:
            machine.fail(f"runuser -u {user} -- cat {credentials}/incus-client.key")
        key = machine.succeed(f"sed -n 2p {run}/pair/client.key").strip()
        for unit in ["exos-incus", "exos-incus-access"]:
            machine.fail(f"tr '\\0' '\\n' < /proc/{show(unit, 'MainPID')}/environ | grep -F {shlex.quote(key)}")
        machine.fail(f"journalctl -b | grep -F {shlex.quote(key)}")

    with subtest("Incus lets the provider read the open project and no other"):
        t.assertEqual(instances("agents")["result"]["count"], 0)
        for project in ["open", "default"]:
            t.assertIn("error", instances(project))

    with subtest("Everything runs on while the program is off"):
        before = show("exos-incus", "MainPID")
        machine.succeed("systemctl stop exos-incus-access")
        machine.succeed("systemctl is-active exos.service incus.service exos-incus.service")
        t.assertEqual(instances("agents")["result"]["count"], 0)
        machine.succeed("systemctl start exos-incus-access")
        wait_for_answer()
        # It goes on with the last list, and the provider is not touched.
        wait_for_state("ready")
        t.assertEqual(entries()[first], own)
        t.assertEqual(show("exos-incus", "MainPID"), before)

    with subtest("The program can be stopped at every moment of its start"):
        unit = "exos-incus-access"
        # Erlang drops a signal that comes too early, see ../modules/stop.nix.
        machine.succeed(f"systemctl stop {unit}")
        whole = float(machine.succeed(
            f"begin=$(date +%s%N); systemctl start {unit}; "
            "timeout 120 sh -c 'until ${access} status | grep -q \"^{\"; do sleep 0.02; done' && "
            "echo $(( ($(date +%s%N) - begin) / 1000000 ))"
        )) / 1000
        machine.succeed(f"systemctl stop {unit}")
        for part in range(12):
            delay = whole * part / 9
            machine.succeed(f"systemctl reset-failed {unit}")
            took = int(machine.succeed(
                f"systemctl start {unit} && sleep {delay:.3f} && begin=$(date +%s) && "
                f"systemctl stop {unit} && echo $(( $(date +%s) - begin ))"
            ))
            print(f"{unit} stopped {delay:.2f} s after its start, of {whole:.2f} s, in {took} s")
            t.assertEqual((show(unit, "ActiveState"), show(unit, "Result")), ("inactive", "success"))
            t.assertLess(took, 30)
        machine.succeed(f"systemctl reset-failed {unit}; systemctl start {unit}")
        wait_for_answer()
        wait_for_state("ready")
        t.assertEqual(entries()[first], own)

    with subtest("After a replacement the provider runs with the new key"):
        hand_over(revision=2, generation=2, projects=["agents"])
        second = wait_for_state("ready")["certificate"]["fingerprint"]
        t.assertNotEqual(second, first)
        wait_for_provider(second)
        t.assertEqual(set(entries()), set(others) | {second})
        t.assertEqual(digest(f"{credentials}/incus-client.key"), digest(f"{run}/pair/client.key"))
        t.assertEqual(instances("agents")["result"]["count"], 0)

    with subtest("A certificate that somebody removed stops the provider and is not added again"):
        machine.succeed(f"incus config trust remove {second}")
        wait_for_state("refused", "entry_removed")
        machine.wait_until_succeeds("test $(systemctl show -P ActiveState exos-incus) = inactive", timeout=120)
        t.assertEqual(entries(), others)
        machine.succeed("systemctl is-active exos.service")

    with subtest("The owner gets a new one with a higher generation"):
        hand_over(revision=3, generation=3, projects=["agents"])
        third = wait_for_state("ready")["certificate"]["fingerprint"]
        wait_for_provider(third)

    with subtest("Root can take ExOS off this Incus"):
        machine.fail("exos-incus-access")
        # While the program runs it would make a new one.
        machine.fail("exos-incus-access remove")
        t.assertIn(third, entries())
        machine.succeed("systemctl stop exos-incus-access", "exos-incus-access remove")
        t.assertEqual(machine.succeed(f"ls -A {state}"), "")
        machine.wait_until_succeeds("test $(systemctl show -P ActiveState exos-incus) = inactive", timeout=120)

    with subtest("Everything of others in Incus is as before"):
        t.assertEqual(entries(), others)
        t.assertEqual(machine.succeed("incus config get core.https_address"), address)
  '';
}
