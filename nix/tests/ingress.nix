{ pkgs }:

let
  stateDirectory = "/var/lib/exos-ingress-fixture";
  adminSocket = "/run/exos-ingress/admin.sock";
  hostname = "fixture.macus.internal";
  port = "8444";
  routes = (pkgs.formats.json { }).generate "ingress-fixture.json" {
    admin = {
      listen = "unix/${adminSocket}";
      config.persist = false;
    };
    apps = {
      pki.certificate_authorities.local.install_trust = false;
      tls.automation.policies = [
        {
          subjects = [ hostname ];
          issuers = [ { module = "internal"; } ];
        }
      ];
      http.servers.ingress = {
        listen = [ "127.0.0.1:${port}" ];
        protocols = [ "h1" "h2" ];
        automatic_https.disable_redirects = true;
        tls_connection_policies = [ { } ];
        routes = [
          {
            match = [ { host = [ hostname ]; } ];
            handle = [ { handler = "static_response"; body = "ingress fixture"; } ];
          }
        ];
      };
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "exos-ingress";

  nodes.machine = {
    imports = [ ../modules/ingress.nix ];
    services.exos.ingress = {
      enable = true;
      inherit stateDirectory;
    };
    systemd.tmpfiles.rules = [ "d ${stateDirectory} 0700 caddy caddy -" ];
    environment.systemPackages = with pkgs; [ curl iproute2 jq util-linux ];
  };

  testScript = ''
    admin = "curl --fail --silent --show-error --unix-socket ${adminSocket}"
    loaded = "${routes}"
    ca = "${stateDirectory}/caddy/pki/authorities/local/root.crt"
    key = "${stateDirectory}/caddy/pki/authorities/local/root.key"
    https = f"curl --fail --silent --show-error --cacert {ca} --resolve ${hostname}:${port}:127.0.0.1 https://${hostname}:${port}/"
    listening = "ss -H -ltn 'sport = :${port}' | grep -q ."

    def start_empty():
        machine.succeed("systemctl start caddy.service")
        machine.wait_for_unit("caddy.service")
        machine.wait_until_succeeds(f"{admin} http://localhost/config/ | jq -e '.apps == null and .admin.config.persist == false'")
        machine.fail(listening)

    def load_routes():
        machine.succeed(f"{admin} -H 'Content-Type: application/json' --data-binary @{loaded} http://localhost/load")
        machine.wait_until_succeeds(f"test -f {ca}")
        machine.wait_until_succeeds(https)
        t.assertEqual(machine.succeed(https), "ingress fixture")
        machine.succeed(f"{admin} http://localhost/pki/ca/local | jq -ej .root_certificate | cmp {ca} -")

    with subtest("Inactive at boot and started on demand with private administration"):
        machine.wait_for_unit("multi-user.target")
        machine.fail("systemctl is-active --quiet caddy.service")
        machine.succeed("test ! -S ${adminSocket}")
        machine.fail(listening)
        start_empty()
        machine.succeed("test $(stat -c '%a:%U:%G' /run/exos-ingress) = 700:caddy:caddy")
        machine.succeed("test $(systemctl show -p User --value caddy.service) = caddy")
        pid = machine.succeed("systemctl show -p MainPID --value caddy.service").strip()
        caps = machine.succeed(f"grep -E '^Cap(Eff|Bnd):' /proc/{pid}/status").splitlines()
        t.assertEqual({name: int(value, 16) for name, value in (line.split() for line in caps)}, {"CapEff:": 0, "CapBnd:": 0})
        machine.succeed("runuser -u nobody -- id -un | grep -Fx nobody")
        machine.fail(f"runuser -u nobody -- {admin} http://localhost/config/")

    with subtest("Loads local TLS from private administration and stores its CA in the service subtree"):
        load_routes()
        machine.succeed("ss -H -ltn 'sport = :${port}' | awk '{print $4}' | grep -Fx '127.0.0.1:${port}'")
        machine.succeed(f"test $(stat -c '%a:%U:%G' {key}) = 600:caddy:caddy")
        machine.succeed(f"cp {ca} /tmp/expected-root.crt")
        machine.succeed("test ! -e /run/exos-ingress/caddy/autosave.json")

    with subtest("Restarts from empty configuration and retains the same local CA"):
        machine.succeed("systemctl stop caddy.service")
        machine.succeed("test ! -S ${adminSocket}")
        machine.fail(listening)
        start_empty()
        load_routes()
        machine.succeed(f"cmp /tmp/expected-root.crt {ca}")
        machine.succeed("systemctl stop caddy.service")
  '';
}
