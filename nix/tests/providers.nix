{ pkgs }:

let
  inherit (pkgs) lib;

  package = pkgs.callPackage ./provider/package.nix { };
  ask = "${pkgs.python3}/bin/python3 -I ${./provider/ask.py}";
  # A provider with an operation and a credential.
  first = {
    enable = true;
    inherit package;
    bundle = "${package}/share/exos/providers/exos-test";
    target = "local";
    generation = 3;
    credentials."test.key" = "/var/lib/exos-test-seed/test.key";
  };
  # The same release as another provider, which only serves a routed protocol.
  second = {
    enable = true;
    inherit package;
    executable = "${package}/bin/exos_test";
    target = "local";
    label = "other";
  };
  # With a bundle, the second provider offers the operation of the first for the same target.
  otherBundle = pkgs.runCommand "exos-other-bundle" { } ''
    RELEASE_COOKIE=build RELEASE_DISTRIBUTION=none RELEASE_TMP="$TMPDIR" \
      ${package}/bin/exos_test eval 'ExOS.TestProvider.package("exos-other", System.fetch_env!("out"))'
  '';
  # The next release of the first provider.
  upgrade = package.overrideAttrs {
    version = "0.2.0";
    postPatch = "substituteInPlace mix.exs --replace-fail 0.1.0 0.2.0";
  };

  configured = module: settings: (import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = null;
    modules = [
      ../modules/exos.nix
      ../modules/providers.nix
      module
      { nixpkgs.pkgs = pkgs; services.exos = { enable = lib.mkDefault true; } // settings; }
    ];
  }).config;

  # Whether NixOS accepts a set of providers beside another module. The first use is the
  # control.
  accepts = acceptsWith { };
  acceptsWith = module: settings:
    let
      config = configured module settings;
      refused = lib.filter (a: !a.assertion && lib.hasPrefix "services.exos." a.message) config.assertions;
      used = lib.mapAttrsToList (name: _: [
        config.environment.etc."exos/providers.d/${name}.json".text
        config.systemd.services.${name}.serviceConfig.LoadCredential
      ]) settings.providers;
      result = builtins.tryEval (builtins.deepSeq used (refused == [ ]));
    in
    result.success && result.value;

  # What a host lists of the state of these providers, and of its own.
  stateOf = module: providers: (configured module { inherit providers; }).services.exos.state;
  core = {
    path = "/var/lib/exos";
    uid = null;
    inherit (pkgs.callPackage ../package.nix { }) stateVersion;
  };
  versioned = number: provider: provider // {
    package = provider.package.overrideAttrs (old: { passthru = old.passthru // { stateVersion = number; }; });
  };

  # NixOS itself refuses a number that two users or two groups have.
  uniqueNumbers = module: providers: lib.all
    (a: a.assertion || a.message != "UIDs and GIDs must be unique!")
    (configured module { inherit providers; }).assertions;

  # What the number of a provider may change: its user and group, and no unit.
  hostOf = provider:
    let config = configured { } { providers.exos-test = provider; };
    in {
      numbers = [ config.users.users.exos-test.uid config.users.groups.exos-test.gid ];
      units = lib.mapAttrs (_: unit: unit.text)
        (lib.filterAttrs (name: _: lib.hasPrefix "exos" name) config.systemd.units);
    };
in
assert accepts { providers.exos-test = first; };
assert !accepts { enable = false; providers.exos-test = first; };
# An ID that would take over the user of another service.
assert !accepts { providers.exos = first; };
assert !accepts { providers.caddy = first; };
# A user or group that something else on the host defines.
assert !acceptsWith { users.users.exos-test.uid = 1234; } { providers.exos-test = first; };
assert !acceptsWith { users.groups.exos-test.members = [ "nobody" ]; } { providers.exos-test = first; };
assert acceptsWith { users.groups.exos-tests = { }; } { providers.exos-test = first; };
assert !accepts { providers.exos-test = removeAttrs first [ "target" ]; };
assert !accepts { providers.exos-test = first // { label = "Not.a.label"; }; };
# A secret in the store, which every user can read.
assert !accepts { providers.exos-test = first // { credentials."test.key" = "${package}/test.key"; }; };
# The numbers are compared as numbers.
assert import ../state-version.nix lib (builtins.toFile "state.json" ''{"9": "", "10": "", "1": ""}'') == 10;
assert lib.isInt core.stateVersion;
assert (configured { } { enable = false; }).services.exos.state == { };
assert stateOf { } { } == { exos = core; };
# One without any of the values, beside one that is off.
assert stateOf { } { exos-test = first; exos-other = second // { enable = false; }; } == {
  exos = core;
  exos-test = { path = "/var/lib/exos-test"; uid = null; stateVersion = null; };
};
assert stateOf { users.users.exos.uid = 449; } {
  exos-test = versioned 3 first // { uid = 450; };
  exos-other = second // { uid = 451; };
} == {
  exos = core // { uid = 449; };
  exos-test = { path = "/var/lib/exos-test"; uid = 450; stateVersion = 3; };
  exos-other = { path = "/var/lib/exos-other"; uid = 451; stateVersion = null; };
};
assert uniqueNumbers { users.users.exos.uid = 449; } { exos-test = first // { uid = 450; }; exos-other = second // { uid = 451; }; };
assert !uniqueNumbers { } { exos-test = first // { uid = 450; }; exos-other = second // { uid = 450; }; };
assert !uniqueNumbers { users.users.exos.uid = 450; } { exos-test = first // { uid = 450; }; };
assert (hostOf first).numbers == [ null null ];
assert (hostOf (first // { uid = 450; })).numbers == [ 450 450 ];
assert (hostOf first).units ? "exos-test.service";
assert (hostOf first).units == (hostOf (first // { uid = 450; })).units;

pkgs.testers.runNixOSTest {
  name = "exos-providers";

  nodes.machine = {
    imports = [ ../modules/exos.nix ../modules/providers.nix ];

    services.exos.enable = true;
    services.exos.providers = {
      exos-test = first // { uid = 450; };
      exos-other = second;
      # A client that is not a user of the host.
      exos-stray = second // { label = null; clients = [ "ghost" ]; };
    };
    # A switch fails if a unit does not start, so exos-stray goes as well.
    specialisation.without-other.configuration.services.exos.providers = {
      exos-other.enable = lib.mkForce false;
      exos-stray.enable = lib.mkForce false;
    };
    specialisation.conflict.configuration.services.exos.providers = {
      exos-other.bundle = "${otherBundle}";
      exos-stray.enable = lib.mkForce false;
    };
    specialisation.upgraded.configuration.services.exos.providers = {
      exos-test.package = lib.mkForce upgrade;
      exos-test.bundle = lib.mkForce "${upgrade}/share/exos/providers/exos-test";
      exos-other.enable = lib.mkForce false;
      exos-stray.enable = lib.mkForce false;
    };
    system.switch.enable = true;

    users.users.mallory.isNormalUser = true;
    environment.systemPackages = [ pkgs.jq ];

    # The deployment provisions credentials outside the shared Nix store.
    systemd.services.exos-test-seed = {
      before = [ "exos-test.service" ];
      requiredBy = [ "exos-test.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "exos-test-seed";
        StateDirectoryMode = "0700";
        UMask = "0077";
      };
      script = "head -c 32 /dev/urandom > /var/lib/exos-test-seed/test.key";
    };
  };

  testScript = ''
    import hashlib
    import json
    import shlex

    first = "/run/exos-providers/exos-test"
    second = "/run/exos-providers/exos-other"

    def ask(user, directory, route="health", *body):
        return machine.succeed(
            f"runuser -u {user} -- ${ask} {directory}/http.sock /provider/{route} {shlex.join(body)}"
        ).strip()

    def show(unit, name):
        return machine.succeed(f"systemctl show -P {name} {unit}").strip()

    def groups_of(unit):
        """The groups that the kernel holds for the running process."""
        status = machine.succeed(f"grep ^Groups: /proc/{show(unit, 'MainPID')}/status")
        return {machine.succeed(f"getent group {gid} | cut -d: -f1").strip() for gid in status.split()[1:]}

    def switch(generation):
        machine.succeed(f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test")
        machine.wait_for_unit("exos.service")

    def core_log():
        """Prints what the running core has logged since it started."""
        return f"journalctl -b -o cat _SYSTEMD_INVOCATION_ID={show('exos', 'InvocationID')}"

    def wait_for_report(name, state):
        """Waits until `state` is the last thing that the running core said about a provider."""
        machine.wait_until_succeeds(
            f"{core_log()} | grep -F 'Provider {name} ' | tail -n 1 | grep -F '{state}'", timeout=60
        )

    machine.wait_for_unit("exos.service")
    for name, directory in [("exos-test", first), ("exos-other", second)]:
        machine.wait_for_unit(f"{name}.service")
        machine.wait_until_succeeds(f"test -S {directory}/http.sock")

    with subtest("Each provider runs as its own user on a private socket and state directory"):
        for name, directory in [("exos-test", first), ("exos-other", second)]:
            t.assertEqual(show(name, "User"), name)
            stat = machine.succeed(f"stat -c '%n %U:%G %a' {directory} {directory}/http.sock /var/lib/{name}")
            t.assertEqual(stat.splitlines(), [
                f"{directory} {name}:{name} 750",
                f"{directory}/http.sock {name}:{name} 660",
                f"/var/lib/{name} {name}:{name} 700",
            ])

    with subtest("The user, the group and the files have the number that the deployment set"):
        numbers = [machine.succeed(f"id {option} exos-test").strip() for option in ["-u", "-g"]]
        numbers.append(machine.succeed("getent group exos-test | cut -d: -f3").strip())
        t.assertEqual(numbers, ["450"] * 3)
        # The provider has made its files before it opened its socket.
        machine.succeed("test -e /var/lib/exos-test/receipts.sqlite3")
        owners = machine.succeed("find /var/lib/exos-test -printf '%U:%G\\n' | sort -u").split()
        t.assertEqual(owners, ["450:450"])
        t.assertNotEqual(machine.succeed("id -u exos-other").strip(), "450")

    with subtest("ExOS activates the provider from its entry, its package and its live manifest"):
        wait_for_report("exos-test", "is active")

    with subtest("ExOS can open every provider socket"):
        t.assertLessEqual({"exos-test", "exos-other"}, groups_of("exos"))
        for directory in [first, second]:
            t.assertEqual(json.loads(ask("exos", directory)), {"status": "ok"})

    with subtest("A provider with an unknown client does not start"):
        # systemd starts it again and again, and counts it as active for a moment each time.
        # So look at what a start leaves behind.
        for line in ["The client ghost is not a user of this host.", "Failed with result 'exit-code'."]:
            machine.wait_until_succeeds(f'journalctl -b -u exos-stray | grep -F "{line}"', timeout=60)
        # A provider creates its receipts before it opens its socket, and they stay.
        machine.succeed("test -e /var/lib/exos-other/receipts.sqlite3")
        t.assertEqual(machine.succeed("ls -A /var/lib/exos-stray"), "")
        machine.fail("test -e /run/exos-providers/exos-stray/http.sock")

    with subtest("Neither a foreign process nor another provider can open a provider socket"):
        for user, directory in [
            ("mallory", first), ("mallory", second), ("nobody", first), ("nobody", second),
            ("exos-other", first), ("exos-test", second),
        ]:
            t.assertEqual(ask(user, directory), "PermissionError", f"{user} at {directory}")

    with subtest("With the socket's modes opened by mistake, the provider still refuses the user"):
        machine.succeed(f"chmod 0755 {first} && chmod 0666 {first}/http.sock")
        for user in ["mallory", "exos-other"]:
            t.assertEqual(json.loads(ask(user, first))["error"]["kind"], "peer_refused")
            uid = machine.succeed(f"id -u {user}").strip()
            machine.wait_until_succeeds(
                f"journalctl -b -u exos-test | grep 'Refused a local peer on the provider socket: {uid}$'"
            )
        t.assertEqual(json.loads(ask("exos", first)), {"status": "ok"})
        machine.succeed("systemctl restart exos-test")
        machine.wait_until_succeeds(f"test -S {first}/http.sock")
        t.assertEqual(ask("mallory", first), "PermissionError")

    with subtest("The enabled set names the packaged bundle, the socket and the binding"):
        entry = "/etc/exos/providers.d/exos-test.json"
        t.assertEqual(machine.succeed(f"stat -L -c '%U %a' {entry}").strip(), "root 644")
        enabled = json.loads(machine.succeed(f"cat {entry}"))
        t.assertEqual(enabled, {
            "provider": "exos-test",
            "version": "${package.version}",
            "target": "local",
            "generation": "3",
            "label": None,
            "socket": f"{first}/http.sock",
            "manifest": "${first.bundle}/manifest.json",
            "cassette": "${first.bundle}/cassette.sqlite3",
        })
        packaged = json.loads(machine.succeed(f"cat {enabled['manifest']}"))
        machine.succeed(f"echo '{packaged['cassette']['sha256']}  {enabled['cassette']}' | sha256sum -c")

        # What runs is what the entry says.
        live = json.loads(ask("exos", first, "manifest"))
        live.pop("guard")
        t.assertEqual(live, packaged | {"target": "local", "generation": "3"})

        routed = json.loads(machine.succeed("cat /etc/exos/providers.d/exos-other.json"))
        t.assertEqual((routed["label"], routed["manifest"], routed["cassette"]), ("other", None, None))

    with subtest("A credential reaches only its provider"):
        source = "/var/lib/exos-test-seed/test.key"
        credential = "/run/credentials/exos-test.service/test.key"
        digest = machine.succeed(f"sha256sum < {source}").split()[0]
        t.assertEqual(machine.succeed("cat /var/lib/exos-test/test.key.sha256"), digest)
        machine.succeed(f"runuser -u exos-test -- cat {credential} >/dev/null")
        for user in ["exos", "exos-other", "mallory"]:
            machine.fail(f"runuser -u {user} -- cat {credential}")
        for user in ["exos", "exos-test", "exos-other", "mallory"]:
            machine.fail(f"runuser -u {user} -- cat {source}")

    with subtest("State stays apart between ExOS and its providers"):
        for user, directory in [
            ("exos", "exos-test"), ("exos-other", "exos-test"), ("mallory", "exos-test"),
            ("exos-test", "exos"), ("exos-test", "exos-other"),
        ]:
            machine.fail(f"runuser -u {user} -- ls /var/lib/{directory}")

    with subtest("ExOS follows a provider that hangs, stops or starts late"):
        wait_for_report("exos-test", "is active")
        core = show("exos", "MainPID")
        machine.succeed("systemctl kill -s STOP exos-test")
        wait_for_report("exos-test", ":no_answer")
        machine.succeed("systemctl kill -s CONT exos-test")
        wait_for_report("exos-test", "is active")
        machine.succeed("systemctl stop exos-test")
        wait_for_report("exos-test", ":not_sent")
        t.assertEqual(show("exos", "MainPID"), core)

        # A new core knows nothing about the provider until it answers.
        machine.succeed("systemctl restart exos")
        wait_for_report("exos-test", ":not_sent")
        core = show("exos", "MainPID")
        machine.fail(f"{core_log()} | grep -F 'is active'")
        machine.succeed("systemctl start exos-test")
        wait_for_report("exos-test", "is active")
        t.assertEqual(show("exos", "MainPID"), core)

    with subtest("A provider that runs with another target or generation is not active"):
        override = "/run/systemd/system/exos-test.service.d"
        for name, value in [("TARGET", "elsewhere"), ("GENERATION", "4")]:
            machine.succeed(
                f"mkdir -p {override}",
                f"printf '[Service]\\nEnvironment=EXOS_PROVIDER_{name}={value}\\n' > {override}/test.conf",
                "systemctl daemon-reload && systemctl restart exos-test",
            )
            wait_for_report("exos-test", ":binding_mismatch")
            live = json.loads(ask("exos", first, "manifest"))
            t.assertEqual(live[name.lower()], value)
            machine.succeed(f"rm -r {override} && systemctl daemon-reload && systemctl restart exos-test")
            wait_for_report("exos-test", "is active")

    with subtest("Two providers with one operation for one target are both unavailable"):
        switch("conflict")
        for name, directory in [("exos-test", first), ("exos-other", second)]:
            wait_for_report(name, ":conflict")
            # It is not because one of them does not run.
            machine.wait_until_succeeds(f"test -S {directory}/http.sock")
            operations = json.loads(ask("exos", directory, "manifest"))["operations"]
            t.assertEqual([one["operation_id"] for one in operations], ["echo"])
        # Neither was active for a moment, and later rounds do not change that.
        machine.sleep(12)
        machine.fail(f"{core_log()} | grep -F 'is active'")

    with subtest("The next generation removes a disabled provider and restarts ExOS"):
        before = show("exos", "MainPID")
        guard = json.loads(ask("exos", first, "manifest"))["guard"]
        switch("without-other")
        machine.fail("systemctl is-active exos-other")
        machine.fail(f"test -e {second}")
        machine.fail("test -e /etc/exos/providers.d/exos-other.json")
        # Its receipts are kept in case it is enabled again.
        machine.succeed("test -e /var/lib/exos-other/receipts.sqlite3")
        t.assertNotEqual(show("exos", "MainPID"), before)
        t.assertNotIn("exos-other", groups_of("exos"))
        # The other provider was not touched. A restart would have changed its guard.
        t.assertEqual(json.loads(ask("exos", first, "manifest"))["guard"], guard)
        # Without the conflict it is active again, and ExOS knows only this one.
        wait_for_report("exos-test", "is active")
        machine.fail(f"{core_log()} | grep -F 'Provider exos-other '")

    with subtest("An upgraded provider is active with its new version"):
        # Core does not submit yet, so the test does it in its place.
        operation = {
            "provider": "exos-test", "target": "local", "generation": "3",
            "operation_id": "echo", "contract_version": "1",
        }
        plan = json.loads(ask("exos", first, "plans", json.dumps(operation | {"input": {"text": "kept"}})))
        submission = operation | {
            "execution_id": "execution", "step_id": "step", "policy": "test", "restricted": [],
            "plan": plan["plan"], "guard": plan["guard"],
        }
        receipt = json.loads(ask("exos", first, "submissions", json.dumps(submission), plan["digest"]))
        t.assertEqual(receipt["receipt"]["stage"], "completed")
        t.assertEqual(receipt["receipt"]["result"], {"text": "kept"})

        switch("upgraded")
        wait_for_report("exos-test", "is active")
        enabled = json.loads(machine.succeed("cat /etc/exos/providers.d/exos-test.json"))
        live = json.loads(ask("exos", first, "manifest"))
        t.assertEqual((enabled["version"], live["version"]), ("0.2.0", "0.2.0"))
        # The new version still has the receipt of the old one.
        step = hashlib.sha256(b'["execution","step"]').hexdigest()
        t.assertEqual(json.loads(ask("exos", first, f"receipts/sha256:{step}")), receipt)
  '';
}
