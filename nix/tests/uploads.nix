{ pkgs, nixpkgsRevision }:

# Qualifies the Caddy that this nixpkgs revision packages for signed uploads. It
# runs the bytes Macus's exOS client wrote through `services.exos.router`, between two
# Unix sockets. The captured assertions are old and core admits no streamed body yet, so
# a program that admits everything stands in for core.
let
  inherit (pkgs) lib;
  requests = ./uploads/macus-requests.json;

  core = pkgs.writeText "core.py" ''
    import os, socketserver

    class Admit(socketserver.StreamRequestHandler):
        def handle(self):
            while self.rfile.readline() not in (b"\r\n", b""):
                pass
            self.wfile.write(
                b"HTTP/1.1 204 No Content\r\nexos-journal-sequence: 1\r\nconnection: close\r\n"
                b"exos-gateway-key: ${(lib.importJSON requests).public_key}\r\n\r\n"
            )

    path = os.environ["EXOS_HTTP_SOCKET"]
    with socketserver.ThreadingUnixStreamServer(path, Admit) as server:
        os.chmod(path, 0o660)
        server.serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "exos-uploads";

  nodes.machine = {
    imports = [ ../modules/exos.nix ../modules/providers.nix ../modules/router.nix ];

    services.exos = {
      enable = true;
      router = { enable = true; domain = "macus.internal"; };
      # The test runs the receiver itself, on this provider's socket.
      providers.exos-uploads = {
        enable = true;
        package = pkgs.hello;
        target = "local";
        label = "docker";
      };
    };
    systemd.services.exos.serviceConfig.ExecStart = lib.mkForce "${pkgs.python3}/bin/python3 -I ${core}";
    systemd.services.exos-uploads.enable = false;
    systemd.tmpfiles.rules = [ "d /run/exos-providers/exos-uploads 0755 root root -" ];
  };

  testScript = { nodes, ... }:
    let
      exos = nodes.machine.services.exos;
      provider = exos.providers.exos-uploads.socket;
      router = exos.router.socket;
    in ''
    uploads = (
        "${pkgs.python3}/bin/python3 -I ${./uploads/uploads.py} "
        "${pkgs.openssl}/bin/openssl ${requests}"
    )

    machine.wait_for_unit("exos.service")
    machine.wait_for_unit("exos-router.service")
    machine.wait_until_succeeds("test -S ${router} -a -S /run/exos/http.sock")
    version = machine.succeed("${pkgs.caddy}/bin/caddy version").split()[0]
    t.assertEqual(version.removeprefix("v"), "${pkgs.caddy.version}")
    print(f"Caddy {version} from nixpkgs ${nixpkgsRevision}")

    with subtest("Without a proxy the receiver accepts Macus's trailers and refuses every bad upload"):
        print(machine.succeed(f"{uploads} /tmp/direct /tmp/direct.sock"))

    # Caddy is expected to lose the trailers. If this subtest fails because they
    # arrive, a new Caddy has changed the finding that `gateway-assertions` rests on.
    with subtest("Through the router nothing invalid is committed and nothing is sent twice"):
        print(machine.succeed(f"{uploads} /tmp/routed ${provider} ${router}"))
  '';
}
