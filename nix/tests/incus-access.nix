{ pkgs }:

let
  inherit (pkgs) lib;

  program = pkgs.callPackage ../exos-incus-access.nix { };
  provider = pkgs.callPackage ../exos-incus.nix { };
  ask = "${pkgs.python3}/bin/python3 -I ${./provider/ask.py}";
  access = "${pkgs.python3}/bin/python3 -I ${./incus_access.py}";

  # An image for creates. Nothing in it ever runs.
  image = pkgs.runCommand "exos-test-image.tar.gz" { } ''
    mkdir -p rootfs/etc
    echo test > rootfs/etc/hostname
    echo '{"architecture": "${pkgs.stdenv.hostPlatform.linuxArch}", "creation_date": 1}' > metadata.yaml
    tar --owner=0 --group=0 --sort=name -czf $out metadata.yaml rootfs
  '';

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

    def request(method, path, body=None, key=f"{run}/pair"):
        """Asks Incus itself with the provider's certificate. Returns the status and the answer."""
        data = f"--data-raw {shlex.quote(json.dumps(body))}" if body is not None else ""
        answer = machine.succeed(
            f"curl -sk --max-time 30 --cert {key}/client.crt --key {key}/client.key -X {method} {data} "
            f"-w '\\n%{{http_code}}' {shlex.quote('${enabled.url}' + path)}"
        )
        text, code = answer.rsplit("\n", 1)
        return int(code), text

    def everything():
        """What Incus has in all projects, as an administrator sees it."""
        paths = ["projects?recursion=1", "certificates?recursion=1", "storage-pools?recursion=1"]
        for project in ["agents", "open", "default", "more"]:
            paths += [f"{kind}?recursion=1&project={project}" for kind in ["instances", "images", "profiles"]]
        return {path: json.loads(machine.succeed(f"incus query {shlex.quote('/1.0/' + path)}")) for path in paths}

    def ask(route, body, *digest):
        return json.loads(machine.succeed(
            f"runuser -u exos -- ${ask} {provider} /provider/{route} {shlex.join([json.dumps(body), *digest])}"
        ))

    def plan(name):
        """Plans a create in `agents`. Returns what ExOS submits after it admitted the plan."""
        operation = {
            "provider": "exos-incus", "target": "local", "generation": "1",
            "operation_id": "incus_instance_create", "contract_version": "1",
        }
        root = {"type": "disk", "path": "/", "pool": "slow"}
        planned = ask("plans", operation | {"input": {
            "project": "agents", "name": name, "image": {"alias": "tiny"}, "devices": {"root": root},
        }})
        t.assertIn("digest", planned)
        return operation | {
            "execution_id": name, "step_id": "step", "policy": "test", "restricted": [],
            "plan": planned["plan"], "guard": planned["guard"],
        }, planned["digest"]

    def receipt(name):
        step = machine.succeed(f"printf %s {shlex.quote(json.dumps([name, 'step'], separators=(',', ':')))} | sha256sum")
        return json.loads(machine.succeed(
            f"runuser -u exos -- ${ask} {provider} /provider/receipts/sha256:{step.split()[0]}"
        ))["receipt"]

    def running(operation):
        """Whether Incus still works on it. It forgets an operation five seconds after its end."""
        status, found = machine.execute(f"incus query '/1.0/operations/{operation}?project=agents'")
        return status == 0 and json.loads(found)["status"] == "Running"

    def start_create(name):
        """Has a create accepted that cannot end before `thaw`, and one more client that waits for it."""
        planned = plan(name)
        machine.succeed("fsfreeze -f /slow")
        accepted = ask("submissions", *planned)["receipt"]
        t.assertEqual((accepted["stage"], accepted["native_ref"]["project"]), ("accepted", "agents"))
        operation = accepted["native_ref"]["operation_id"]
        machine.succeed(
            f"systemd-run --unit=wait-{name} -p StandardOutput=file:/root/{name}.json -p StandardError=file:/root/{name}.log"
            f" ${pkgs.curl}/bin/curl -skv --http1.1 --cert {run}/pair/client.crt --key {run}/pair/client.key"
            f" '${enabled.url}/1.0/operations/{operation}/wait?timeout=-1&project=agents'"
        )
        # Incus has both requests, this one and the provider's own.
        for timeout in ["", "-v"]:
            machine.wait_until_succeeds(
                f"grep 'operations/{operation}/wait' /root/requests | grep {timeout} -e 'timeout=-1'", timeout=60
            )
        t.assertTrue(running(operation))
        return operation

    def thaw(name, operation):
        """Lets the create end, and returns its receipt. Nobody who waited for it was cut off."""
        t.assertTrue(running(operation))
        machine.succeed(f"systemctl is-active wait-{name}", "fsfreeze -u /slow")
        machine.wait_until_succeeds(f"grep -q metadata /root/{name}.json", timeout=60)
        waited = json.loads(machine.succeed(f"cat /root/{name}.json"))
        t.assertEqual(waited["metadata"]["status"], "Success")
        # From here on only the provider knows how it ended.
        machine.wait_until_fails(f"incus query '/1.0/operations/{operation}?project=agents'", timeout=60)
        machine.succeed(f"incus query '/1.0/instances/{name}?project=agents'")
        ended = receipt(name)
        t.assertEqual(ended["native_ref"]["operation_id"], operation)
        return ended

    def completed(ended):
        t.assertEqual((ended["stage"], ended["error"]), ("completed", None))
        t.assertEqual(ended["result"]["status"], "completed")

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

    marker = "only-for-its-project"
    with subtest("Every project has something that nobody else should see"):
        machine.succeed(
            "truncate -s 512M /slow.img && mkfs.ext4 -q /slow.img && mkdir /slow && mount -o loop /slow.img /slow",
            "mkdir /slow/pool && incus storage create slow dir source=/slow/pool",
            "incus project create more -c restricted=true",
            "systemd-run --unit=requests -p Environment=HOME=/root -p StandardOutput=file:/root/requests"
            " /run/current-system/sw/bin/incus monitor --type=logging --format=json",
        )
        for project in ["agents", "open", "default"]:
            machine.succeed(
                f"incus image import ${image} --alias tiny --project {project} marker={marker}",
                f"incus init tiny witness --project {project} -s slow -c user.marker={marker}",
                f"incus project set {project} user.marker={marker}",
                f"incus profile set default user.marker={marker} --project {project}",
            )

    with subtest("A project that is taken off is closed for the next request"):
        t.assertIn(marker, request("GET", "/1.0/instances/witness?project=agents")[1])
        hand_over(revision=4, generation=3, projects=[])
        code, text = request("GET", "/1.0/instances/witness?project=agents")
        t.assertIn(code, [403, 404])
        t.assertNotIn(marker, text)
        t.assertIn("error", instances("agents"))
        wait_for_state("ready")

    with subtest("A certificate without a project reads and changes nothing in any project"):
        t.assertEqual(status()["projects"], [])
        before = everything()
        # It sees these names, and nothing of the images and profiles of `default`.
        for kind in ["certificates", "networks", "storage-pools"]:
            t.assertNotEqual(json.loads(request("GET", f"/1.0/{kind}")[1])["metadata"], [])
        image = before["images?recursion=1&project=default"][0]["fingerprint"]
        for path in [f"images/{image}", "images/aliases/tiny"]:
            t.assertEqual(request("GET", f"/1.0/{path}")[0], 404)
        for project in ["agents", "open", "default", "more"]:
            for path in [
                f"instances?recursion=1&project={project}", f"instances/witness?project={project}",
                f"instances/witness/state?project={project}", f"projects/{project}",
                f"images?recursion=1&project={project}", f"profiles?recursion=1&project={project}",
                f"profiles/default?project={project}", "instances?recursion=1&all-projects=true",
                "projects?recursion=1", f"storage-pools/slow/volumes?recursion=1&project={project}",
            ]:
                code, text = request("GET", f"/1.0/{path}")
                if code == 200:
                    t.assertEqual(json.loads(text)["metadata"], [], path)
                else:
                    t.assertIn(code, [403, 404], path)
            for method, path, body in [
                ("POST", f"instances?project={project}", {"name": "new", "source": {"type": "image", "alias": "tiny"}}),
                ("PUT", f"instances/witness/state?project={project}", {"action": "start", "timeout": 5}),
                ("PATCH", f"instances/witness?project={project}", {"description": "changed"}),
                ("DELETE", f"instances/witness?project={project}", None),
                ("POST", f"instances/witness/exec?project={project}", {"command": ["true"], "wait-for-websocket": False}),
                ("PATCH", f"projects/{project}", {"description": "changed"}),
                ("PATCH", f"profiles/default?project={project}", {"description": "changed"}),
                ("POST", "projects", {"name": "new"}),
                ("PATCH", "", {"config": {"core.https_address": ":9443"}}),
            ]:
                code, _ = request(method, f"/1.0/{path}".rstrip("/"), body)
                t.assertIn(code, [403, 404], f"{method} {path}")
            t.assertIn("error", instances(project))
        t.assertEqual(everything(), before)

    with subtest("The certificate cannot widen its own access"):
        hand_over(revision=5, generation=3, projects=["agents"])
        fingerprint = wait_for_state("ready")["certificate"]["fingerprint"]
        entry = entries()[fingerprint]
        fields = {name: entry[name] for name in ["name", "type", "restricted", "projects", "description", "certificate"]}
        for change in [{"projects": ["agents", "open"]}, {"projects": []}, {"name": "other"}, {"restricted": False}]:
            for method, body in [("PUT", fields | change), ("PATCH", change)]:
                code, _ = request(method, f"/1.0/certificates/{fingerprint}", body)
                t.assertEqual(code, 403, f"{method} {change}")
                t.assertEqual(entries()[fingerprint], entry)

    with subtest("An exchanged certificate is removed, and the provider stops"):
        machine.succeed(
            "mkdir /root/theirs && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -nodes -days 30"
            " -subj /CN=theirs -keyout /root/theirs/client.key -out /root/theirs/client.crt",
        )
        theirs = fields | {"certificate": machine.succeed("cat /root/theirs/client.crt")}
        code, text = request("PUT", f"/1.0/certificates/{fingerprint}", theirs)
        t.assertEqual(code, 200, text)
        t.assertIn(marker, request("GET", "/1.0/instances/witness?project=agents", key="/root/theirs")[1])
        # The same list again makes the program look at once.
        hand_over(revision=5, generation=3, projects=["agents"])
        wait_for_state("refused", "entry_exchanged")
        t.assertEqual(entries(), others)
        t.assertNotIn(marker, request("GET", "/1.0/instances/witness?project=agents", key="/root/theirs")[1])
        machine.wait_until_succeeds("test $(systemctl show -P ActiveState exos-incus) = inactive", timeout=120)

    with subtest("The certificate cannot delete its entry, and one that somebody deleted is not added again"):
        hand_over(revision=6, generation=4, projects=["agents"])
        fingerprint = wait_for_state("ready")["certificate"]["fingerprint"]
        entry = entries()[fingerprint]
        t.assertEqual(request("DELETE", f"/1.0/certificates/{fingerprint}")[0], 403)
        t.assertEqual(entries()[fingerprint], entry)
        machine.succeed(f"incus config trust remove {fingerprint}")
        for _ in range(2):
            hand_over(revision=6, generation=4, projects=["agents"])
            wait_for_state("refused", "entry_removed")
            t.assertEqual(entries(), others)

    with subtest("A renamed and a deleted project are missing, and the new name is not opened"):
        both = {"revision": 7, "generation": 5, "projects": ["agents", "more"]}
        hand_over(**both)
        now = wait_for_state("ready")
        fingerprint = now["certificate"]["fingerprint"]
        t.assertIsNone(now.get("corrected"))
        wait_for_provider(fingerprint)

        def without_more(now):
            t.assertEqual((now["projects"], now["skipped"]), (["agents"], [{"project": "more", "reason": "missing"}]))
            t.assertEqual(entries()[fingerprint]["projects"], ["agents"])
            return now.get("corrected")

        t.assertEqual(entries()[fingerprint]["projects"], ["agents", "more"])
        machine.succeed("incus project rename more less")
        # Incus follows the new name, which nobody opened.
        t.assertEqual(entries()[fingerprint]["projects"], ["agents", "less"])
        # A name that somebody added looks the same, so the program reports it like one.
        corrected = without_more(hand_over(**both))
        t.assertEqual(corrected["kind"], "projects")
        t.assertIn("error", instances("less"))
        machine.succeed("incus project rename less more")
        t.assertEqual(hand_over(**both)["projects"], ["agents", "more"])
        machine.succeed("incus project delete more")
        t.assertEqual(entries()[fingerprint]["projects"], ["agents"])
        t.assertEqual(without_more(hand_over(**both)), corrected)
        machine.succeed("incus project create more -c restricted=true")
        t.assertEqual(hand_over(**both)["projects"], ["agents", "more"])

    with subtest("Another project can be opened while a create runs, and nothing is interrupted"):
        hand_over(revision=8, generation=5, projects=["agents"])
        wait_for_state("ready")
        t.assertIn("error", instances("more"))
        before = show("exos-incus", "MainPID")
        operation = start_create("adding")
        t.assertEqual(hand_over(revision=9, generation=5, projects=["agents", "more"])["projects"], ["agents", "more"])
        t.assertEqual(status()["state"], "ready")
        for project in ["agents", "more"]:
            t.assertIn("result", instances(project))
        completed(thaw("adding", operation))
        t.assertEqual((show("exos-incus", "MainPID"), show("exos-incus", "NRestarts")), (before, "0"))
        t.assertEqual(status()["certificate"]["fingerprint"], fingerprint)

    with subtest("A create that Incus accepted ends after its project was closed, and the provider sees it"):
        late = plan("late")
        operation = start_create("closing")
        t.assertEqual(hand_over(revision=10, generation=5, projects=["more"])["projects"], ["more"])
        t.assertIn("error", instances("agents"))
        # One that was admitted before and arrives now is not sent.
        refused = ask("submissions", *late)["receipt"]
        t.assertEqual((refused["stage"], refused["error"]["kind"]), ("not_submitted", "project_not_allowed"))
        # The request with which the provider waits is older than the change, and stays.
        completed(thaw("closing", operation))
        machine.fail("incus query '/1.0/instances/late?project=agents'")

    with subtest("A provider that asks again after the project was closed does not learn the end"):
        t.assertEqual(hand_over(revision=11, generation=5, projects=["agents"])["projects"], ["agents"])
        operation = start_create("unseen")
        t.assertEqual(hand_over(revision=12, generation=5, projects=["more"])["projects"], ["more"])
        t.assertEqual(request("GET", f"/1.0/operations/{operation}/wait?timeout=0&project=agents")[0], 403)
        machine.succeed("systemctl restart exos-incus")
        wait_for_provider(fingerprint)
        # The instance is there. The receipt does not claim that, and names the operation.
        ended = thaw("unseen", operation)
        t.assertEqual((ended["stage"], ended["error"]["kind"]), ("indeterminate", "unknown_outcome"))

    with subtest("Root can take ExOS off this Incus"):
        machine.fail("exos-incus-access")
        # While the program runs it would make a new one.
        machine.fail("exos-incus-access remove")
        t.assertIn(fingerprint, entries())
        machine.succeed("systemctl stop exos-incus-access", "exos-incus-access remove")
        t.assertEqual(machine.succeed(f"ls -A {state}"), "")
        machine.wait_until_succeeds("test $(systemctl show -P ActiveState exos-incus) = inactive", timeout=120)

    with subtest("Everything of others in Incus is as before"):
        t.assertEqual(entries(), others)
        t.assertEqual(machine.succeed("incus config get core.https_address"), address)
  '';
}
