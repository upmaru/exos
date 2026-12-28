{ pkgs }:

let
  inherit (pkgs) lib;

  package = pkgs.callPackage ./provider/package.nix { };
  python = "${pkgs.python3}/bin/python3";
  tests = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [ ./router_client.py ./service_gateway.py ];
  };
  client = "${python} -B ${tests}/router_client.py ${pkgs.openssl}/bin/openssl /var/lib/exos-seed/key.pem";
  connect = pkgs.writeText "connect.py" ''
    import socket, sys
    try:
        socket.socket(socket.AF_UNIX).connect(sys.argv[1])
        print("connected")
    except OSError as error:
        print(type(error).__name__)
  '';

  provider = label: {
    enable = true;
    inherit package label;
    executable = "${package}/bin/exos_test";
    target = "local";
  };

  # The messages of the router's own assertions that fail for these settings.
  refusals = settings:
    let
      config = (import (pkgs.path + "/nixos/lib/eval-config.nix") {
        system = null;
        modules = [
          ../modules/exos.nix
          ../modules/providers.nix
          ../modules/router.nix
          { nixpkgs.pkgs = pkgs; services.exos = settings; }
        ];
      }).config;
      failed = lib.filter (a: !a.assertion && lib.hasPrefix "services.exos.router" a.message) config.assertions;
    in
    map (a: a.message) failed;
  router = domain: { enable = true; inherit domain; };
in
# Two labels, the control.
assert refusals {
  enable = true;
  router = router "macus.internal";
  providers = { exos-one = provider "docker"; exos-two = provider "incus"; exos-three = provider null; };
} == [ ];
assert refusals {
  enable = true;
  router = router "macus.internal";
  providers = { exos-one = provider "incus"; exos-two = provider "incus"; };
} == [ "services.exos.router: exos-one and exos-two have the same label, incus." ];
# A disabled provider does not hold its label.
assert refusals {
  enable = true;
  router = router "macus.internal";
  providers = { exos-one = provider "incus"; exos-two = provider "incus" // { enable = false; }; };
} == [ ];
assert refusals { enable = true; router = router "localhost"; }
  == [ "services.exos.router.domain cannot be localhost." ];
assert refusals { router = router "macus.internal"; }
  == [ "services.exos.router needs services.exos.enable." ];

pkgs.testers.runNixOSTest {
  name = "exos-router";

  nodes.machine = {
    imports = [ ../modules/exos.nix ../modules/providers.nix ../modules/router.nix ./seed.nix ];

    services.exos = {
      enable = true;
      router = router "macus.internal";
      providers.exos-test = provider "docker";
      # No route leads to it.
      providers.exos-other = provider null;
    };
    specialisation.without-docker.configuration.services.exos.providers.exos-test.enable = lib.mkForce false;
    system.switch.enable = true;

    users.users.gateway = { isNormalUser = true; extraGroups = [ "exos-router-clients" ]; };
    users.users.mallory.isNormalUser = true;
    environment.systemPackages = [ pkgs.iproute2 pkgs.sqlite pkgs.util-linux ];
  };

  testScript = ''
    import json
    import shlex

    router = "/run/exos-router/router.sock"
    core = "/run/exos/http.sock"
    provider = "/run/exos-providers/exos-test/http.sock"
    docker = "docker.macus.internal"
    hosts = ["macus.internal", docker, "incus.macus.internal", "localhost", "example.com"]

    def command(host="macus.internal", path="/catalog", method="GET", **more):
        request = json.dumps({"host": host, "path": path, "method": method, **more})
        return f"${client} {router} {shlex.quote(request)}"

    def send(*request, **more):
        return json.loads(machine.succeed(command(*request, **more)))

    def code(answer):
        return answer["status"], json.loads(answer["body"])["error"]["code"]

    def ready(**more):
        return send("localhost", "/ready", signed=False, **more)

    def journal(what, where):
        return f"sqlite3 -readonly /var/lib/exos/exos.db \"SELECT {what} FROM journal_entries WHERE {where}\""

    def recorded():
        """How many journal entries no provider reported. What a provider reports comes at any time."""
        others = "kind != 'journal' AND json_extract(metadata, '$.admission_sequence') IS NULL"
        return int(machine.succeed(journal("count(*)", others)))

    def last_admission():
        """The sequence of the newest request that core admitted."""
        return int(machine.succeed(journal("max(sequence)", "kind = 'routed_request'")))

    def delivered():
        """How many requests reached the provider's routed protocol."""
        return int(machine.succeed("(cat /var/lib/exos-test/requests 2>/dev/null || true) | wc -l"))

    def show(unit, name):
        return machine.succeed(f"systemctl show -P {name} {unit}").strip()

    is_ready = (200, {"protocol": "exos-router/1"})
    unavailable = (503, "exos_unavailable")

    def wait_until_ready():
        for _ in range(60):
            if ready()["status"] == 200:
                return
            machine.sleep(1)
        raise Exception("the router never became ready")

    machine.wait_for_unit("exos-router.service")
    machine.wait_for_unit("exos-test.service")
    machine.wait_until_succeeds(f"test -S {provider}")
    wait_until_ready()
    # Core sends the reader key first, and a provider refuses changes without one. Once the
    # provider has removed its start, it has read core's acknowledgement and so the key.
    machine.wait_until_succeeds(journal("1", "json_extract(metadata, '$.event') = 'routed_start'") + " | grep 1")
    machine.wait_until_succeeds(
        "sqlite3 -readonly /var/lib/exos-test/outcomes.sqlite3 'SELECT count(*) FROM outcomes' | grep -x 0"
    )

    with subtest("Only gateways reach the router, and only the router reaches ExOS"):
        stat = machine.succeed(f"stat -c '%n %U:%G %a' /run/exos-router {router} /run/exos {core}")
        t.assertEqual(stat.splitlines(), [
            "/run/exos-router exos-router:exos-router-clients 750",
            f"{router} exos-router:exos-router-clients 660",
            "/run/exos exos:exos 750",
            f"{core} exos:exos 660",
        ])
        for user, socket, expected in [
            ("gateway", router, "connected"), ("mallory", router, "PermissionError"),
            ("exos-test", router, "PermissionError"), ("gateway", core, "PermissionError"),
            ("exos-test", core, "PermissionError"), ("gateway", provider, "PermissionError"),
            ("exos-router", core, "connected"), ("exos-router", provider, "connected"),
            ("exos-router", "/run/exos-providers/exos-other/http.sock", "PermissionError"),
        ]:
            result = machine.succeed(f"runuser -u {user} -- ${python} -I ${connect} {socket}").strip()
            t.assertEqual(result, expected, f"{user} at {socket}")

    with subtest("Nothing can change the routes while the router runs"):
        pid = show("exos-router", "MainPID")
        t.assertEqual(machine.succeed(f"nsenter -t {pid} -n ss -H -ltn").strip(), "")
        listening = machine.succeed(f"nsenter -t {pid} -n ss -H -lxp").splitlines()
        sockets = [line.split()[4] for line in listening if f"pid={pid}," in line]
        t.assertEqual(sockets, [router])
        for method, path in [("GET", "/config/"), ("POST", "/load"), ("POST", "/stop")]:
            t.assertEqual(code(send("localhost", path, method, signed=False)), (401, "assertion_missing"))

    with subtest("GET /ready answers without an assertion or a journal entry, and is the only one"):
        before = recorded()
        answer = ready()
        t.assertEqual((answer["status"], json.loads(answer["body"])), is_ready)
        t.assertEqual(answer["headers"]["content-type"], "application/json")
        t.assertEqual(
            set(answer["headers"]), {"content-type", "content-length", "connection", "date", "server"}
        )
        for host, path, method in [
            ("localhost", "/catalog", "GET"), ("localhost", "/ready", "POST"),
            ("localhost", "/ready?x=1", "GET"), ("localhost", "/ready?", "GET"),
            ("localhost", "/ready/", "GET"), ("localhost", "/READY", "GET"),
            ("localhost", "/%72eady", "GET"), ("localhost", "//ready", "GET"),
            ("localhost", "/admission", "GET"), ("macus.internal", "/ready", "GET"),
            (docker, "/ready", "GET"), ("example.com", "/ready", "GET"),
            *[(host, "/", "GET") for host in hosts],
        ]:
            answer = send(host, path, method, signed=False)
            t.assertEqual(code(answer), (401, "assertion_missing"), f"{method} {host}{path}")
        t.assertEqual(send("localhost", "/ready", "HEAD", signed=False)["status"], 401)
        t.assertEqual((recorded(), delivered()), (before, 0))

    with subtest("GET /ready forwards nothing of the request"):
        # Forwarded as they are, these headers would be a request that core admits, and the
        # large one would be too much for it.
        admissible = [["x-forwarded-method", "GET"], ["x-forwarded-host", docker], ["x-forwarded-uri", "/info"]]
        large = [["x-large", "a" * 60_000]]
        claims = {"host": docker, "path": "/info"}
        for headers in [admissible, large]:
            answer = send("localhost", "/ready", headers=headers, claims=claims, body="ignored")
            t.assertEqual((answer["status"], json.loads(answer["body"])), is_ready)
        t.assertNotEqual(send(headers=large)["status"], 200)
        t.assertEqual(recorded(), before)

    with subtest("An admitted request reaches its provider unchanged, with the identity core verified"):
        spoofed = [
            ["exos-principal", "agent:mallory"], ["exos-gateway", "mallory"], ["exos-scopes", "all"],
            ["exos-target", "elsewhere"], ["exos-assertion-id", "none"], ["exos-journal-sequence", "1"],
            ["exos-client-sha256", "ab" * 32], ["exos-gateway-key", "A" * 2603],
            ["x-forwarded-host", "mallory"], ["x-forwarded-method", "PUT"],
        ]
        headers = [["content-type", "application/json"], ["x-custom", "kept"], *spoofed]
        path = "/v1.51/containers/create?name=a%2Fb&x=%20"
        answer = send(docker, path, "POST", headers=headers, body='{"Image": "one"}')
        t.assertEqual(answer["status"], 200)
        t.assertEqual(answer["headers"]["x-provider"], "answered")
        received = json.loads(answer["body"])
        t.assertEqual((received["method"], received["target"]), ("POST", path))
        t.assertEqual(received["body"], '{"Image": "one"}')
        seen = received["headers"]
        t.assertEqual((seen["host"], seen["x-custom"]), (docker, "kept"))
        t.assertEqual(seen["exos-assertion"], answer["assertion"])
        t.assertEqual(
            {name: value for name, value in seen.items() if name.startswith("exos-") and name != "exos-assertion"},
            {
                "exos-principal": "owner", "exos-gateway": "macus", "exos-target": "exos-test",
                "exos-scopes": "catalog.read docker.engine", "exos-journal-sequence": str(last_admission()),
                "exos-assertion-id": seen["exos-assertion-id"],
            },
        )
        t.assertNotEqual(seen["exos-assertion-id"], "none")
        t.assertEqual([name for name in seen if name.startswith("x-forwarded-")], [])
        t.assertNotIn("accept-encoding", seen)
        t.assertEqual((recorded(), delivered()), (before + 1, 1))

        # The provider reports how it ended, with both bodies sealed.
        outcome = f"kind = 'routed_outcome' AND json_extract(metadata, '$.admission_sequence') = {last_admission()}"
        machine.wait_until_succeeds(journal("1", outcome) + " | grep 1")
        reported = json.loads(machine.succeed(journal("metadata", outcome)))
        t.assertEqual((reported["provider"], reported["status"]), ("exos-test", 200))
        for name, body in [("request", '{"Image": "one"}'), ("response", answer["body"])]:
            # A body that was not kept would have `sha256` or `omitted` too.
            t.assertEqual(reported[name], {"length": len(body)}, name)
        machine.fail("grep -r Image /var/lib/exos-test")

        certificate = "cd" * 32
        answer = send(docker, "/info", headers=spoofed, claims={"tls_client_sha256": certificate})
        t.assertEqual(json.loads(answer["body"])["headers"]["exos-client-sha256"], certificate)

    with subtest("Every other host is ExOS itself"):
        t.assertEqual(send()["status"], 200)
        answer = send(path="/socket/websocket?vsn=2.0.0", read="websocket")
        t.assertEqual(answer["status"], 101)
        t.assertEqual(json.loads(answer["body"])[1:4], ["1", "phoenix", "phx_reply"])

    with subtest("A stream is passed on as it is produced"):
        answer = send(docker, "/events", read="event")
        t.assertEqual((answer["status"], answer["body"]), (200, "first\n"))

    with subtest("The longest path that core accepts fits"):
        t.assertEqual(send(path="/catalog?x=" + "a" * 8181)["status"], 200)

    with subtest("The largest assertion arrives, and a larger one is refused as malformed"):
        malformed = (401, "assertion_malformed")
        t.assertEqual(send(claims_size=12_048)["status"], 200)
        # With the shorter path, the scopes that core passes on are the longest.
        for path in ["/info?", "/info?x=" + "a" * 8184]:
            count = delivered()
            answer = send(docker, path, claims_size=12_048)
            t.assertEqual((answer["status"], len(answer["assertion"])), (200, 20_480))
            received = json.loads(answer["body"])
            t.assertEqual(received["target"], path)
            t.assertEqual(received["headers"]["exos-assertion"], answer["assertion"])
            t.assertEqual(code(send(docker, path, assertion=answer["assertion"] + "A")), malformed)
            # One byte more is never valid base64url. This one is, and its signature too.
            larger = send(docker, path, claims_size=12_049)
            t.assertEqual((code(larger), len(larger["assertion"])), (malformed, 20_482))
            t.assertEqual(delivered(), count + 1)

    with subtest("An upload and an answer may stall for longer than a minute"):
        # The answer is larger than what the sockets hold, so the router has to wait.
        size = 300_000
        slow = [command(docker, "/slow", "POST", size=size, pause=pause) for pause in ["body", "answer"]]
        machine.succeed(f"{slow[0]} > /tmp/body & {slow[1]} > /tmp/answer & wait")
        for name in ["body", "answer"]:
            answer = json.loads(machine.succeed(f"cat /tmp/{name}"))
            t.assertEqual(answer["status"], 200, name)
            t.assertEqual(len(json.loads(answer["body"])["body"]), size, name)

    with subtest("The router's log leaves out the request"):
        # The provider breaks off its answer, which the router logs.
        t.assertEqual(send(docker, "/broken?token=s3cr3t-value", read="event")["status"], 200)
        machine.succeed("systemctl stop exos-test")
        send(docker, "/info?token=s3cr3t-value")
        machine.succeed("systemctl start exos-test")
        machine.wait_until_succeeds(f"test -S {provider}")
        machine.wait_until_succeeds("journalctl -b -u exos-router -o cat | grep 'aborting with incomplete response'")
        written = machine.succeed("journalctl -b -u exos-router -o cat")
        t.assertNotIn("s3cr3t-value", written)
        t.assertNotIn("v1.", written)

    with subtest("A refused request reaches nothing"):
        count = delivered()
        replayed = send(docker, "/info")
        t.assertEqual(replayed["status"], 200)
        for expected, request in [
            ((401, "assertion_missing"), {"signed": False}),
            ((401, "assertion_missing"), {"signed": False, "size": 4_000_000}),
            ((401, "assertion_malformed"), {"assertion": "v1.e30.AAAA"}),
            ((401, "assertion_replayed"), {"assertion": replayed["assertion"]}),
            ((401, "unknown_key"), {"claims": {"key_id": "k2"}}),
            ((403, "request_mismatch"), {"claims": {"method": "DELETE"}}),
            ((403, "scope_missing"), {"claims": {"scopes": ["catalog.read"]}}),
            ((403, "body_integrity"), {"claims": {"body": {"streamed": True}}}),
        ]:
            t.assertEqual(code(send(docker, "/info", **request)), expected)
        t.assertEqual(code(send("example.com", "/info")), (403, "host_not_routed"))
        t.assertEqual(code(send("incus.macus.internal", "/1.0")), (403, "scope_missing"))
        t.assertEqual(delivered(), count + 1)

    with subtest("The provider protocol is refused on every host before core is asked"):
        before, count = recorded(), delivered()
        for host in hosts:
            for path in [
                "/provider", "/provider/health", "/provider/submissions?a=1", "//provider/plans",
                "/%70rovider/plans", "/provider%2Fplans", "/1.0/../provider/plans", "/PROVIDER/plans",
            ]:
                t.assertEqual(code(send(host, path)), (404, "unknown_route"), f"{host}{path}")
        t.assertEqual((recorded(), delivered()), (before, count))
        # Only the first segment names the protocol.
        t.assertEqual(send(docker, "/containers/provider/json")["status"], 200)

    with subtest("Without core every host answers 503 and nothing is forwarded"):
        count = delivered()
        machine.succeed("systemctl stop exos")
        for host in hosts:
            for signed in [False, True]:
                answer = send(host, "/info?token=s3cr3t-value", signed=signed)
                t.assertEqual(code(answer), unavailable, host)
                t.assertTrue(json.loads(answer["body"])["error"]["retryable"])
        t.assertEqual(code(ready()), unavailable)
        t.assertEqual(delivered(), count)
        machine.succeed("systemctl is-active exos-test exos-router")

    with subtest("The router follows core when it returns, hangs and loses its seed"):
        machine.succeed("systemctl start exos")
        wait_until_ready()
        t.assertEqual(send(docker, "/info")["status"], 200)

        machine.succeed("systemctl kill -s STOP exos")
        t.assertEqual(code(ready()), unavailable)
        count = delivered()
        t.assertEqual(code(send(docker, "/info")), unavailable)
        t.assertEqual(delivered(), count)
        machine.succeed("systemctl kill -s CONT exos")
        wait_until_ready()

        machine.succeed("cd /var/lib/exos-seed && cp seed.json kept.json && echo '{}' > seed.json && systemctl restart exos")
        machine.wait_until_succeeds("journalctl -b -u exos -o cat | grep 'No usable appliance seed'")
        machine.wait_until_succeeds(f"test -S {core}")
        t.assertEqual(code(ready()), unavailable)
        t.assertEqual(code(send(docker, "/info")), (503, "keys_unavailable"))
        machine.succeed("cd /var/lib/exos-seed && mv kept.json seed.json && systemctl restart exos")
        wait_until_ready()
        t.assertEqual(send(docker, "/info")["status"], 200)

    with subtest("A provider that does not answer is not mistaken for ExOS"):
        machine.succeed("systemctl stop exos-test")
        t.assertEqual(code(send(docker, "/info")), (502, "outcome_unknown"))
        t.assertEqual(send()["status"], 200)
        t.assertEqual(ready()["status"], 200)
        machine.succeed("systemctl start exos-test")
        machine.wait_until_succeeds(f"test -S {provider}")
        t.assertEqual(send(docker, "/info")["status"], 200)

    with subtest("The next generation removes the route of a disabled provider"):
        machine.succeed("/run/booted-system/specialisation/without-docker/bin/switch-to-configuration test")
        machine.wait_for_unit("exos-router.service")
        wait_until_ready()
        # Core still admits the host, and answers itself that nothing is there.
        t.assertEqual(code(send(docker, "/info")), (404, "unknown_route"))
        t.assertEqual(send()["status"], 200)
  '';
}
