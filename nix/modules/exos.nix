{ config, lib, pkgs, ... }:

let
  cfg = config.services.exos;
  key = cfg.checkpointKey;
  delivery = cfg.policy.directory;
  package = pkgs.callPackage ../package.nix {};
  stop = import ./stop.nix { inherit pkgs; };

  publicDirectory = dirOf key.publicKeyFile;
  runtimeDirectory = lib.removePrefix "/run/" publicDirectory;
  # Every directory below /run that another unit owns. systemd takes a list or words, and
  # null for none. `toString` makes words of all of these.
  taken = lib.concatMap
    (name: lib.splitString " "
      (toString (config.systemd.services.${name}.serviceConfig.RuntimeDirectory or null)))
    (lib.remove "exos-checkpoint-key" (lib.attrNames config.systemd.services));

  limit = type: description: lib.mkOption {
    type = lib.types.nullOr type;
    default = null;
    inherit description;
  };

  # Each directory that has to outlive the root of the host.
  state = lib.optionalAttrs cfg.enable ({
    exos = {
      path = "/var/lib/exos";
      inherit (config.users.users.exos) uid;
      inherit (package) stateVersion;
    };
    # Without a file the assertion below fails, and its message has to be the one to see.
  } // lib.optionalAttrs (key.create && cfg.checkpointKeyFile != null) {
    keys = {
      path = dirOf cfg.checkpointKeyFile;
      inherit (config.users.users.root) uid;
      stateVersion = package.checkpointKeyStateVersion;
    };
    # A host may use this module without the one for access to Incus.
  } // lib.optionalAttrs (cfg.incusAccess.enable or false) {
    exos-incus-access = {
      path = cfg.incusAccess.stateDirectory;
      inherit (config.users.users.root) uid;
      stateVersion = cfg.incusAccess.package.stateVersion or null;
    };
  } // lib.mapAttrs (name: provider: {
    path = "/var/lib/${name}";
    inherit (provider) uid;
    stateVersion = provider.package.stateVersion or null;
    # A host may use this module without the one for providers.
  }) (lib.filterAttrs (_: provider: provider.enable) (cfg.providers or { })));
in
{
  options.services.exos = {
    enable = lib.mkEnableOption "the ExOS management runtime";

    checkpointKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/exos-seed/checkpoint.der";
      description = ''
        Absolute path to the ML-DSA-65 host signing key outside the Nix store. The
        deployment provisions the file, or lets `checkpointKey.create` make it.
      '';
    };

    checkpointKey = {
      create = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether `exos-checkpoint-key.service` checks `checkpointKeyFile` before ExOS
          starts, and makes a key if no file has that name. It never replaces one. ExOS
          stays off if the check fails. The directory must exist, belong to root and be
          closed to everybody else.
        '';
      };

      publicKeyFile = lib.mkOption {
        type = lib.types.str;
        default = "/run/exos-checkpoint-key/public.key";
        description = ''
          Where that service writes the raw public key, for every local user to read. The
          directory is `/run/exos-<name>`, belongs to the service and is made new at each
          of its starts.
        '';
      };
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

    state = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          path = lib.mkOption {
            type = lib.types.str;
            description = "The directory.";
          };
          uid = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            description = "The user ID that the deployment set for its owner, or null.";
          };
          stateVersion = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            description = "The state version that the package states, or null.";
          };
        };
      });
      readOnly = true;
      default = state;
      defaultText = lib.literalMD "the directories of what is enabled";
      description = ''
        The directories whose content has to outlive the root of the host: `exos`, each
        enabled provider by its ID, `keys` if `checkpointKey.create` is on, and
        `exos-incus-access` if `incusAccess.enable` is on. A null means that nobody has set
        the value. See docs/state-versions.md.
      '';
    };

    policy = {
      mode = lib.mkOption {
        type = lib.types.nullOr (lib.types.enum [ "baseline" "standalone" ]);
        default = null;
        example = "baseline";
        description = ''
          The deployment policy mode of this host. The policy is for the host ID of the
          seed, so hosts with the same configuration each have their own. Null means that
          there is no policy, and ExOS refuses every governed operation. See
          docs/deployment-policy.md.
        '';
      };

      issuer = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9._:@/+-]{1,256}");
        default = null;
        example = "macus";
        description = "Who issues the baseline or the standalone policy of this host.";
      };

      directory = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/var/lib/exos-policy";
        description = ''
          Absolute path outside the Nix store where the provisioner of this host puts the
          policy document: `baseline.json` or `standalone.json`, after the mode. The
          directory is made if it is missing. It belongs to root, and ExOS can only read
          it. ExOS looks at the file when it starts and says in `/run/exos/policy.json`
          what became of it. Null means that ExOS looks for no document.
        '';
      };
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
    assertions = [
      {
        assertion = (cfg.policy.mode == null) == (cfg.policy.issuer == null);
        message = "services.exos.policy needs both mode and issuer, or neither.";
      }
      {
        assertion = delivery == null || cfg.policy.mode != null;
        message = "services.exos.policy.directory needs services.exos.policy.mode.";
      }
      {
        assertion = delivery == null
          || lib.hasPrefix "/" delivery && !lib.hasPrefix "${builtins.storeDir}/" "${delivery}/";
        message = "services.exos.policy.directory must be an absolute path outside the Nix store.";
      }
    ] ++ lib.optionals key.create [
      {
        assertion = cfg.checkpointKeyFile != null
          && lib.hasPrefix "/" cfg.checkpointKeyFile
          && !lib.hasPrefix "${builtins.storeDir}/" cfg.checkpointKeyFile;
        message = "services.exos.checkpointKey.create needs an absolute services.exos.checkpointKeyFile outside the Nix store.";
      }
      {
        assertion = builtins.match "/run/exos-[a-z0-9-]+/[A-Za-z0-9][A-Za-z0-9._-]*" key.publicKeyFile != null
          && !lib.any (directory: directory == runtimeDirectory || lib.hasPrefix "${runtimeDirectory}/" directory) taken
          && !lib.hasPrefix "${publicDirectory}/" (toString cfg.checkpointKeyFile);
        message = "services.exos.checkpointKey.publicKeyFile must be a file in a directory /run/exos-<name> that nothing else uses.";
      }
    ];

    users.groups.exos = {};
    users.users.exos = {
      isSystemUser = true;
      group = "exos";
    };

    systemd.tmpfiles.settings = lib.mkIf (delivery != null) {
      "10-exos-policy".${delivery}.d = { user = "root"; group = "exos"; mode = "0750"; };
    };

    systemd.services.exos-checkpoint-key = lib.mkIf key.create {
      description = "ExOS checkpoint signing key";
      requiredBy = [ "exos.service" ];
      before = [ "exos.service" ];
      unitConfig.RequiresMountsFor = [ (dirOf cfg.checkpointKeyFile) ];
      environment = {
        RELEASE_DISTRIBUTION = "none";
        RELEASE_COOKIE = "unused";
        # The release copies its configuration here, before the step starts. No public key
        # file can have this name, because of the dot.
        RELEASE_TMP = "${publicDirectory}/.release";
        # A crash dump could have the key.
        ERL_CRASH_DUMP = "/dev/null";
        ERL_CRASH_DUMP_SECONDS = "0";
        EXOS_CHECKPOINT_KEY_FILE = cfg.checkpointKeyFile;
        EXOS_CHECKPOINT_PUBLIC_KEY_FILE = key.publicKeyFile;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${package}/bin/exos eval ExOS.Journal.KeyFile.main()";
        LimitCORE = 0;
        RuntimeDirectory = runtimeDirectory;
        RuntimeDirectoryMode = "0755";
        # Without the directory the step itself has to fail, so that its status is right.
        ReadWritePaths = [ "-${dirOf cfg.checkpointKeyFile}" ];
        UMask = "0077";
        NoNewPrivileges = true;
        AmbientCapabilities = "";
        CapabilityBoundingSet = "";
        PrivateNetwork = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectControlGroups = true;
        ProtectKernelTunables = true;
      };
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
        EXOS_POLICY_MODE = cfg.policy.mode;
        EXOS_POLICY_ISSUER = cfg.policy.issuer;
        EXOS_POLICY_FILE =
          if delivery == null || cfg.policy.mode == null then null
          else "${delivery}/${cfg.policy.mode}.json";
      });
      unitConfig = lib.mkIf (delivery != null) { RequiresMountsFor = [ delivery ]; };
      serviceConfig = stop // {
        ExecStart = "${package}/bin/exos start";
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
