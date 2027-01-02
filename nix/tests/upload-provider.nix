{ pkgs, nixpkgsRevision }:

# Macus's recorded uploads through the packaged router, ExOS itself and a provider on
# `providers/kit`. ./uploads.nix covers more invalid uploads, with a program in place of
# ExOS and of the provider.
let
  inherit (pkgs) lib;

  package = pkgs.callPackage ./provider/package.nix { };
  requests = ./uploads/macus-requests.json;
  python = "${pkgs.python3}/bin/python3";

  provider = {
    enable = true;
    inherit package;
    executable = "${package}/bin/exos_test";
    target = "exos-test";
  };

  # A provider whose package does not say that it takes uploads.
  without = provider // { package = pkgs.hello; };

  host = providers: (import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = null;
    modules = [
      ../modules/exos.nix
      ../modules/providers.nix
      { nixpkgs.pkgs = pkgs; services.exos = { enable = true; inherit providers; }; }
    ];
  }).config;
  # Whether ExOS admits streamed bodies with these providers.
  admits = providers: (host providers).systemd.services.exos.environment ? EXOS_STREAMED_BODIES;
  # Why NixOS refuses these providers.
  refusals = providers: map (a: a.message) (lib.filter
    (a: !a.assertion && lib.hasPrefix "services.exos." a.message)
    (host providers).assertions);
in
assert !admits { };
assert !admits { exos-one = provider; };
assert !admits { exos-one = provider // { enable = false; uploadMiB = 8; }; exos-two = provider; };
assert admits { exos-one = provider // { uploadMiB = 8; }; exos-two = provider; };
assert refusals { exos-one = provider // { uploadMiB = 8; }; exos-two = without; } == [ ];
assert refusals { exos-one = without // { enable = false; uploadMiB = 8; }; exos-two = provider; } == [ ];
assert refusals { exos-one = without // { uploadMiB = 8; }; }
  == [ "services.exos.providers.exos-one.uploadMiB: the package hello does not take uploads." ];

pkgs.testers.runNixOSTest {
  name = "exos-upload-provider";

  nodes.machine = {
    imports = [ ../modules/exos.nix ../modules/providers.nix ../modules/router.nix ./seed.nix ];

    services.exos = {
      enable = true;
      router = { enable = true; domain = "macus.internal"; };
      providers.exos-test = provider // { label = "docker"; uploadMiB = 8; };
    };
    # The test starts both once the clock is right.
    systemd.services.exos.wantedBy = lib.mkForce [ ];
    systemd.services.exos-test.wantedBy = lib.mkForce [ ];
    environment.systemPackages = [ pkgs.jq pkgs.sqlite ];
  };

  testScript = { nodes, ... }: ''
    import base64
    import hashlib
    import json

    with open("${requests}") as file:
        recorded = json.load(file)

    def claims(request):
        head = dict(line.split(": ", 1) for line in request["head"].split("\r\n")[1:])
        payload = head["exos-assertion"].split(".")[1]
        return json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))

    def body(length):
        """The body that capture.exs gave to Macus."""
        blocks = (hashlib.sha256(str(n).encode()).digest() for n in range(length // 32 + 1))
        return b"".join(blocks)[:length]

    def journal(kind):
        query = f"SELECT metadata FROM journal_entries WHERE kind = '{kind}' ORDER BY sequence"
        lines = machine.succeed(f'sqlite3 -readonly /var/lib/exos/exos.db "{query}"').splitlines()
        return [json.loads(line) for line in lines]

    machine.wait_for_unit("exos-router.service")
    version = machine.succeed("${lib.getExe pkgs.caddy} version").split()[0]
    print(f"Caddy {version} from nixpkgs ${nixpkgsRevision}, Macus {recorded['macus_commit']}")

    # The recorded assertions were valid for 15 seconds. ExOS allows 30 more on both sides,
    # so this leaves a minute to start and to send.
    first = claims(recorded["requests"][0])
    machine.succeed("systemctl start exos-test-seed")
    machine.succeed(
        "cd /var/lib/exos-seed && jq --arg id '" + first["key_id"] + "' --arg key '" + recorded["public_key"] + "' "
        "'.gateways[0].keys = [{key_id: $id, public_key: $key}]' seed.json > new.json && mv new.json seed.json"
    )
    machine.succeed(f"date -s @{first['issued_at'] // 1000 - 20}")
    machine.succeed("systemctl start exos exos-test")
    machine.wait_until_succeeds("test -S /run/exos/http.sock && test -S ${nodes.machine.services.exos.providers.exos-test.socket}")
    # Once the provider has removed its start, it has read what ExOS sends first. A provider
    # may refuse uploads before that.
    machine.wait_until_succeeds(
        "sqlite3 -readonly /var/lib/exos/exos.db \"SELECT 1 FROM journal_entries "
        "WHERE json_extract(metadata, '$.event') = 'routed_start'\" | grep 1"
    )
    machine.wait_until_succeeds(
        "sqlite3 -readonly /var/lib/exos-test/outcomes.sqlite3 'SELECT count(*) FROM outcomes' | grep -x 0"
    )

    with subtest("Every size that Macus sends is verified and handled once"):
        answers = json.loads(machine.succeed(
            "${python} -B ${./uploads}/provider.py ${requests} ${nodes.machine.services.exos.router.socket}"
        ))
        print(answers)
        sizes = {"empty": 0, "inline-limit": 4194304, "over-limit": 4194305, "unknown-length": 300_000, "unknown-empty": 0}
        t.assertEqual({name: answers[name] for name in sizes}, {name: [200, None] for name in sizes})
        loaded = machine.succeed("cat /var/lib/exos-test/loaded").splitlines()
        t.assertEqual(loaded, [f"{size} {hashlib.sha256(body(size)).hexdigest()}" for size in sizes.values()])

    with subtest("A changed upload is refused by the provider, and a repeated one by ExOS"):
        t.assertEqual(answers["changed byte"], [403, "body_integrity"])
        t.assertEqual(answers["sent again"], [401, "assertion_replayed"])
        # Neither reached the handler, which would have added a line.
        t.assertEqual(len(machine.succeed("cat /var/lib/exos-test/requests").splitlines()), len(sizes))

    with subtest("The journal has every admission, and what became of each"):
        admitted = [entry["body"] for entry in journal("routed_request")]
        t.assertEqual(admitted.count({"streamed": True}), 4)
        t.assertEqual(len(admitted), 6)
        machine.wait_until_succeeds(
            "sqlite3 -readonly /var/lib/exos/exos.db "
            "\"SELECT count(*) FROM journal_entries WHERE kind = 'routed_outcome'\" | grep -x 6"
        )
        outcomes = sorted(journal("routed_outcome"), key=lambda entry: entry["admission_sequence"])
        # Of a body over 64 KiB only the length and the SHA-256 are kept, without the end record.
        requests = [
            {"length": size, "sha256": hashlib.sha256(body(size)).hexdigest()} if size else None
            for size in sizes.values()
        ]
        # The changed upload was admitted last. The one that was sent again was not admitted.
        t.assertEqual(
            [(entry["status"], entry.get("request"), entry.get("response")) for entry in outcomes],
            [(200, request, {"length": 0}) for request in requests] + [(403, None, None)],
        )
  '';
}
