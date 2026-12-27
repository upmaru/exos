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

  # Whether NixOS accepts a set of providers beside another module. The first use is the
  # control.
  accepts = acceptsWith { };
  acceptsWith = module: settings:
    let
      config = (import (pkgs.path + "/nixos/lib/eval-config.nix") {
        system = null;
        modules = [
          ../modules/exos.nix
          ../modules/providers.nix
          module
          { nixpkgs.pkgs = pkgs; services.exos = { enable = lib.mkDefault true; } // settings; }
        ];
      }).config;
      refused = lib.filter (a: !a.assertion && lib.hasPrefix "services.exos." a.message) config.assertions;
      used = lib.mapAttrsToList (name: _: [
        config.environment.etc."exos/providers.d/${name}.json".text
        config.systemd.services.${name}.serviceConfig.LoadCredential
      ]) settings.providers;
      result = builtins.tryEval (builtins.deepSeq used (refused == [ ]));
    in
    result.success && result.value;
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

pkgs.testers.runNixOSTest {
  name = "exos-providers";

  nodes.machine = {
    imports = [ ../modules/exos.nix ../modules/providers.nix ];

    services.exos.enable = true;
    services.exos.providers = {
      exos-test = first;
      exos-other = second;
      # A client that is not a user of the host.
      exos-stray = second // { label = null; clients = [ "ghost" ]; };
    };
    # A switch fails if a unit does not start, so exos-stray goes as well.
    specialisation.without-other.configuration.services.exos.providers = {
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
    import json

    first = "/run/exos-providers/exos-test"
    second = "/run/exos-providers/exos-other"

    def ask(user, directory, route="health"):
        return machine.succeed(
            f"runuser -u {user} -- ${ask} {directory}/http.sock /provider/{route}"
        ).strip()

    def show(unit, name):
        return machine.succeed(f"systemctl show -P {name} {unit}").strip()

    def groups_of(unit):
        """The groups that the kernel holds for the running process."""
        status = machine.succeed(f"grep ^Groups: /proc/{show(unit, 'MainPID')}/status")
        return {machine.succeed(f"getent group {gid} | cut -d: -f1").strip() for gid in status.split()[1:]}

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

    with subtest("The next generation removes a disabled provider and restarts ExOS"):
        before = show("exos", "MainPID")
        guard = json.loads(ask("exos", first, "manifest"))["guard"]
        machine.succeed("/run/booted-system/specialisation/without-other/bin/switch-to-configuration test")
        machine.wait_for_unit("exos.service")
        machine.fail("systemctl is-active exos-other")
        machine.fail(f"test -e {second}")
        machine.fail("test -e /etc/exos/providers.d/exos-other.json")
        # Its receipts are kept in case it is enabled again.
        machine.succeed("test -e /var/lib/exos-other/receipts.sqlite3")
        t.assertNotEqual(show("exos", "MainPID"), before)
        t.assertNotIn("exos-other", groups_of("exos"))
        # The other provider was not touched. A restart would have changed its guard.
        t.assertEqual(json.loads(ask("exos", first, "manifest"))["guard"], guard)
  '';
}
