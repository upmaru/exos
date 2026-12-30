{ config, lib, pkgs, ... }:

# The program that keeps the certificate of ExOS in Incus, and how `exos-incus` gets it. See
# docs/incus-access.md. It needs the modules `exos` and `providers`.
let
  inherit (lib) mkDefault mkOption types;

  cfg = config.services.exos.incusAccess;
  inherit (config.services.exos) seedFile;
  provider = config.services.exos.providers.exos-incus;
  stop = import ./stop.nix { inherit pkgs; };

  runtimeDirectory = "/run/exos-incus-access";
  # ProtectHome hides these directories from the unit.
  hidden = path: lib.any (home: lib.hasPrefix "${home}/" "${toString path}/") [ "/home" "/root" "/run/user" ];
  # The program refuses any other port when it starts.
  hasPort = url:
    let
      parts = lib.splitString ":" (lib.removeSuffix "/" (lib.removePrefix "https://" url));
      port = lib.last parts;
      number = lib.toIntBase10 port;
    in
    lib.length parts == 1 || lib.hasSuffix "]" port
    || builtins.match "[0-9]{1,5}" port != null && number >= 1 && number <= 65535;
  underVarLib = lib.hasPrefix "/var/lib/" cfg.stateDirectory;

  # The release reads all of its settings here, as a service and for the command.
  environment = {
    RELEASE_DISTRIBUTION = "none";
    RELEASE_COOKIE = "unused";
    # A crash dump could have the key.
    ERL_CRASH_DUMP = "/dev/null";
    ERL_CRASH_DUMP_SECONDS = "0";
    EXOS_INCUS_ACCESS_SOCKET = cfg.socket;
    EXOS_INCUS_ACCESS_URL = cfg.url;
    EXOS_INCUS_ACCESS_AUTHORITY = cfg.authority;
    # Not a credential, which systemd copies only at a start: a changed key counts at once.
    EXOS_SEED_FILE = toString seedFile;
    STATE_DIRECTORY = cfg.stateDirectory;
    RUNTIME_DIRECTORY = runtimeDirectory;
  };

  command = pkgs.writeShellScriptBin "exos-incus-access" ''
    set -eu
    if [ "$#" -ne 1 ] || [ "$1" != remove ]; then
      echo "Usage: exos-incus-access remove" >&2
      exit 2
    fi
    ${lib.concatStrings (lib.mapAttrsToList (name: value: ''
      export ${name}=${lib.escapeShellArg value}
    '') environment)}
    RELEASE_TMP=$(mktemp -d)
    export RELEASE_TMP
    trap 'rm -rf "$RELEASE_TMP"' EXIT
    ${cfg.package}/bin/exos_incus_access eval 'ExOS.IncusAccess.Application.remove()'
  '';
in
{
  options.services.exos.incusAccess = {
    enable = lib.mkEnableOption
      "the program with administrator's access to Incus, which limits the certificate of ExOS to the projects of a signed access list";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../exos-incus-access.nix { };
      defaultText = lib.literalMD "the package of this repository";
      description = "The release of the program.";
    };

    url = mkOption {
      type = types.addCheck (types.strMatching "https://[^/?#@[:space:]]+/?") hasPort;
      example = "https://127.0.0.1:8443";
      description = ''
        The HTTPS origin of Incus for the provider. The host sets `core.https_address` to it.
        The program compares the two and never changes that setting. With a loopback address,
        a copy of the key is of use only on this machine.
      '';
    };

    authority = mkOption {
      type = types.strMatching "[A-Za-z0-9._:-]{1,128}";
      example = "macus";
      description = "The ID of the gateway in `services.exos.seedFile` that signs access lists.";
    };

    socket = mkOption {
      type = types.externalPath;
      default = "/var/lib/incus/unix.socket";
      description = "The Unix socket of Incus. Whoever can open it has full access to Incus.";
    };

    stateDirectory = mkOption {
      type = types.externalPath;
      default = "/var/lib/exos-incus-access";
      description = ''
        The directory with the key, the certificate and the record of the program. systemd
        makes it if it is below `/var/lib`. Any other one has to exist, belong to root and
        have mode 0700, so that a missing disk stops the program.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.services.exos.enable;
        message = "services.exos.incusAccess needs services.exos.enable.";
      }
      {
        assertion = seedFile != null;
        message = "services.exos.incusAccess needs services.exos.seedFile, which has the key of the gateway that signs access lists.";
      }
      {
        assertion = !hidden seedFile && !hidden cfg.stateDirectory;
        message = "services.exos.incusAccess has no access to a seedFile or stateDirectory below /home, /root or /run/user.";
      }
    ];

    environment.systemPackages = [ command ];

    # The host enables the provider and sets its target.
    services.exos.providers.exos-incus = {
      package = mkDefault (pkgs.callPackage ../exos-incus.nix { });
      bundle = mkDefault "${provider.package}/share/exos/providers/exos-incus";
      credentials = {
        "incus.json" = "${runtimeDirectory}/provider.json";
        "incus-client.crt" = "${runtimeDirectory}/pair/client.crt";
        "incus-client.key" = "${runtimeDirectory}/pair/client.key";
      };
    };

    systemd.services = {
      exos-incus-access = {
        description = "Access of ExOS to Incus";
        wantedBy = [ "multi-user.target" ];
        after = [ "incus.service" ];
        unitConfig = {
          ConditionPathExists = toString seedFile;
          RequiresMountsFor = [ cfg.stateDirectory ];
        };
        environment = environment // { RELEASE_TMP = "/tmp"; };
        serviceConfig = stop // {
          ExecStart = "${cfg.package}/bin/exos_incus_access start";
          Restart = "on-failure";
          RestartSec = "2s";
          LimitCORE = 0;
          # Only root reaches the control socket, the last list and what the provider gets.
          # They stay while the program is off, until the machine starts again.
          RuntimeDirectory = "exos-incus-access";
          RuntimeDirectoryMode = "0700";
          RuntimeDirectoryPreserve = true;
          UMask = "0077";
          # It is root because Incus and its own files ask for that, and needs no more.
          NoNewPrivileges = true;
          AmbientCapabilities = "";
          CapabilityBoundingSet = "";
          PrivateDevices = true;
          PrivateTmp = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectKernelTunables = true;
          ProtectSystem = "strict";
        } // (if underVarLib then {
          StateDirectory = lib.removePrefix "/var/lib/" cfg.stateDirectory;
          StateDirectoryMode = "0700";
        } else {
          ReadWritePaths = [ cfg.stateDirectory ];
        });
      };

      # The program leaves `changed` after each change of `provider.json`. This removes it
      # first, so a change that arrives meanwhile starts this again.
      exos-incus-follow = lib.mkIf provider.enable {
        description = "Give the ExOS provider for Incus its present certificate";
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig.Type = "oneshot";
        script = ''
          rm -f ${runtimeDirectory}/changed
          if [ -e ${runtimeDirectory}/provider.json ]; then
            # Several changes in a short time are no reason to give up.
            systemctl reset-failed exos-incus.service || true
            systemctl restart exos-incus.service
          else
            systemctl stop exos-incus.service
          fi
        '';
      };

      exos-incus = lib.mkIf provider.enable {
        unitConfig.ConditionPathExists = "${runtimeDirectory}/provider.json";
      };
    };

    systemd.paths.exos-incus-follow = lib.mkIf provider.enable {
      description = "Changes of the certificate for the ExOS provider for Incus";
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathExists = "${runtimeDirectory}/changed";
    };
  };
}
