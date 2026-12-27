{ config, lib, pkgs, ... }:

let
  cfg = config.services.exos;

  limit = type: description: lib.mkOption {
    type = lib.types.nullOr type;
    default = null;
    inherit description;
  };
in
{
  options.services.exos = {
    enable = lib.mkEnableOption "the ExOS management runtime";

    checkpointKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/exos-seed/checkpoint.der";
      description = "Absolute path to the provisioned ML-DSA-65 host signing key outside the Nix store.";
    };

    seedFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/var/lib/exos-seed/seed.json";
      description = ''
        The appliance seed: host ID, domain, targets and the gateway public keys that
        sign exos-assertion/1 (see the gateway-assertions capability). The appliance
        provisioner writes it outside the Nix store; systemd passes it to the service
        with LoadCredential=, so the exos account needs no access to its directory.
        The file must exist when the service starts. Without a seed, ExOS runs and
        admission answers keys_unavailable.
      '';
    };

    # Without a value ExOS uses its own default.
    journal = with lib.types.ints; {
      contentMiB = limit positive "Budget for sealed journal content, in MiB. The default is 1024.";
      contentDays = limit positive "Age limit for sealed journal content, in days. The default is 30.";
      metadataDays = limit positive "Age limit for journal entries, in days. The default is 365.";
      freeMiB = limit unsigned "Free space below which ExOS refuses new work, in MiB. The default is 512. 0 turns the check off.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.exos = {};
    users.users.exos = {
      isSystemUser = true;
      group = "exos";
    };

    systemd.services.exos = {
      description = "ExOS management runtime";
      wantedBy = [ "multi-user.target" ];
      environment = {
        RELEASE_DISTRIBUTION = "none";
        RELEASE_COOKIE = "unused";
        RELEASE_TMP = "/run/exos";
        ERL_CRASH_DUMP = "/var/lib/exos/erl_crash.dump";
        EXOS_STATE_DIRECTORY = "/var/lib/exos";
        # The router and, on the Macus VZ appliance, the guest bridge reach ExOS here.
        EXOS_HTTP_SOCKET = "/run/exos/http.sock";
      } // lib.mapAttrs (_: toString) (lib.filterAttrs (_: value: value != null) {
        EXOS_JOURNAL_CONTENT_MIB = cfg.journal.contentMiB;
        EXOS_JOURNAL_CONTENT_DAYS = cfg.journal.contentDays;
        EXOS_JOURNAL_METADATA_DAYS = cfg.journal.metadataDays;
        EXOS_JOURNAL_FREE_MIB = cfg.journal.freeMiB;
      });
      serviceConfig = {
        ExecStart = "${pkgs.callPackage ../package.nix {}}/bin/exos start";
        User = "exos";
        Group = "exos";
        Restart = "on-failure";
        RestartSec = "2s";
        RuntimeDirectory = "exos";
        # The group may reach the socket. Only the router joins it.
        RuntimeDirectoryMode = "0750";
        StateDirectory = "exos";
        StateDirectoryMode = "0700";
        WorkingDirectory = "/var/lib/exos";
        UMask = "0077";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        LoadCredential = lib.optional (cfg.seedFile != null) "seed.json:${cfg.seedFile}"
          ++ lib.optional (cfg.checkpointKeyFile != null) "checkpoint.der:${cfg.checkpointKeyFile}";
      };
    };
  };
}
