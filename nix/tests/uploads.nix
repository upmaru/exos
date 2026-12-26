{ pkgs, nixpkgsRevision }:

# Qualifies the Caddy that this nixpkgs revision packages for signed uploads. It
# runs the bytes Macus's exOS client wrote through a reverse proxy between two
# Unix sockets. `services.exos.router` does not exist yet: ./uploads/router.json
# stands in for it, without admission or TLS, and must follow it once it does.
let
  router = "/run/exos-router/router.sock";
  provider = "/run/exos-uploads/provider.sock";
in
pkgs.testers.runNixOSTest {
  name = "exos-uploads";

  nodes.machine = {
    services.caddy = {
      enable = true;
      configFile = ./uploads/router.json;
      adapter = null;
      enableReload = false;
      resume = false;
    };
    systemd.services.caddy.serviceConfig.RuntimeDirectory = "exos-router";
    systemd.tmpfiles.rules = [ "d ${dirOf provider} 0755 root root -" ];
  };

  testScript = ''
    uploads = (
        "${pkgs.python3}/bin/python3 -I ${./uploads/uploads.py} "
        "${pkgs.openssl}/bin/openssl ${./uploads/macus-requests.json}"
    )

    machine.wait_for_unit("caddy.service")
    machine.wait_until_succeeds("test -S ${router}")
    version = machine.succeed("${pkgs.caddy}/bin/caddy version").split()[0]
    t.assertEqual(version.removeprefix("v"), "${pkgs.caddy.version}")
    print(f"Caddy {version} from nixpkgs ${nixpkgsRevision}")

    with subtest("Without a proxy the receiver accepts Macus's trailers and refuses every bad upload"):
        print(machine.succeed(f"{uploads} /tmp/direct /tmp/direct.sock"))

    # Caddy is expected to lose the trailers. If this subtest fails because they
    # arrive, a new Caddy has changed the finding that `gateway-assertions` rests on.
    with subtest("Through Caddy nothing invalid is committed and nothing is sent twice"):
        print(machine.succeed(f"{uploads} /tmp/routed ${provider} ${router}"))
  '';
}
