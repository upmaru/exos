{ config, lib, options, pkgs, ... }:

# What every ExOS provider has in common on the host. The module of one provider sets
# `services.exos.providers.<id>` and extends `systemd.services.<id>` where it needs more,
# for example with `serviceConfig.SupplementaryGroups`.
let
  inherit (lib) mkOption types;

  cfg = config.services.exos;
  enabled = lib.filterAttrs (_: provider: provider.enable) cfg.providers;
  stop = import ./stop.nix { inherit pkgs; };

  # Two definitions of one user or group merge silently, and the provider would share it.
  # A definition of the provider's own is the only one allowed.
  own = name: option: lib.count (definition: definition.value ? ${name}) option.definitionsWithLocations == 1;

  directory = name: "/run/exos-providers/${name}";

  # Host and domain names of 1 to 63 characters.
  label = types.strMatching "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";

  provider = types.submodule ({ name, config, ... }: {
    options = {
      enable = lib.mkEnableOption "the ExOS provider ${name}";

      package = mkOption {
        type = types.package;
        description = "The provider's release. It has its own version, apart from ExOS.";
      };

      executable = mkOption {
        type = types.str;
        default = "${config.package}/bin/${lib.replaceStrings [ "-" ] [ "_" ] name}";
        defaultText = lib.literalMD "the program in `package` that has the provider's name, with `_` for `-`";
        description = "The release's start script.";
      };

      bundle = mkOption {
        type = types.nullOr types.pathInStore;
        default = null;
        example = lib.literalExpression ''"''${package}/share/exos/providers/exos-incus"'';
        description = ''
          The directory with the `manifest.json` and `cassette.sqlite3` that the package
          build wrote. Null for a provider without operations of its own, which only
          serves a routed protocol.
        '';
      };

      target = mkOption {
        type = types.strMatching "[A-Za-z0-9._:-]{1,128}";
        description = "The ExOS target that this provider acts on.";
      };

      generation = mkOption {
        type = types.ints.positive;
        default = 1;
        description = ''
          The generation of the binding between target and provider. Raise it when the
          target ID starts to mean another backend. Resolve open receipts first, because
          the provider does not resolve those of an earlier generation.
        '';
      };

      label = mkOption {
        type = types.nullOr label;
        default = null;
        example = "docker";
        description = ''
          The hostname label under the gateway's domain that the router sends to this
          provider. Null for a provider that only ExOS calls.
        '';
      };

      uploadMiB = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 20480;
        description = ''
          The most that all uploads over 4 MiB or of unknown length may have together in the
          provider's state directory, in MiB. It is also the largest single one. The disk
          must have that much room besides the provider's receipts and outcomes, because
          nothing reserves it. The outcomes can have 64 MiB of sealed bodies and parts of
          terminals. With null the provider refuses such uploads, and ExOS admits none if no
          enabled provider has a limit.

          The provider has to read the limit. Its package says that it does with
          `passthru.exosUploads = true`. With another package, an enabled provider that has
          a limit is refused.
        '';
      };

      uid = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 450;
        description = ''
          The number of the provider's user and of its group. Set it if the state directory
          outlives the root of the host, because the files there carry only numbers. With
          null, NixOS chooses. It does so when a root first starts, and keeps the number of
          a user that the root already has, also if this option names another one.
        '';
      };

      credentials = mkOption {
        type = types.attrsOf types.externalPath;
        default = { };
        example = { "incus-client.key" = "/var/lib/exos-seed/incus-client.key"; };
        description = ''
          Files outside the Nix store that systemd passes to this unit alone with
          `LoadCredential=`, by the name the provider reads in `$CREDENTIALS_DIRECTORY`.
          Only root needs access to the source. It must exist when the unit starts.
        '';
      };

      clients = mkOption {
        type = types.listOf types.str;
        description = ''
          The system users that may connect to the socket. This module adds `exos`, and
          `services.exos.router` adds its own user to providers with a `label`. A client
          also reaches `/provider/...`, because the provider does not tell its clients
          apart. The router refuses those paths itself.
        '';
      };

      socket = mkOption {
        type = types.str;
        readOnly = true;
        default = "${directory name}/http.sock";
        description = "The provider's private socket.";
      };
    };

    config.clients = [ "exos" ];
  });

  # What ExOS needs to know of an enabled provider, so that it never derives a path itself.
  entry = name: provider: builtins.toJSON {
    inherit (provider) label socket target;
    generation = toString provider.generation;
    provider = name;
    version = lib.getVersion provider.package;
    manifest = if provider.bundle == null then null else "${provider.bundle}/manifest.json";
    cassette = if provider.bundle == null then null else "${provider.bundle}/cassette.sqlite3";
  };

  unit = name: provider: {
    description = "ExOS provider ${name}";
    wantedBy = [ "multi-user.target" ];
    environment = {
      RELEASE_DISTRIBUTION = "none";
      RELEASE_COOKIE = "unused";
      RELEASE_TMP = "/tmp";
      ERL_CRASH_DUMP = "/var/lib/${name}/erl_crash.dump";
      EXOS_PROVIDER_ID = name;
      EXOS_PROVIDER_SOCKET = provider.socket;
      EXOS_PROVIDER_TARGET = provider.target;
      EXOS_PROVIDER_GENERATION = toString provider.generation;
    } // lib.optionalAttrs (provider.bundle != null) {
      EXOS_PROVIDER_BUNDLE = "${provider.bundle}";
    } // lib.optionalAttrs (provider.uploadMiB != null) {
      EXOS_PROVIDER_UPLOAD_MIB = toString provider.uploadMiB;
    };
    # The provider asks the kernel for a peer's user ID. NixOS assigns those of system
    # users on the host, so they are only known here.
    script = ''
      peers=
      for client in ${lib.escapeShellArgs (lib.unique provider.clients)}; do
        uid=$(id -u -- "$client") || { echo "The client $client is not a user of this host." >&2; exit 1; }
        peers="''${peers:+$peers,}$uid"
      done
      export EXOS_PROVIDER_PEERS="$peers"
      exec ${lib.escapeShellArg provider.executable} start
    '';
    serviceConfig = stop // {
      User = name;
      Group = name;
      Restart = "on-failure";
      RestartSec = "2s";
      RuntimeDirectory = "exos-providers/${name}";
      # The group may reach the socket and holds only the clients.
      RuntimeDirectoryMode = "0750";
      StateDirectory = name;
      StateDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/${name}";
      UMask = "0077";
      NoNewPrivileges = true;
      AmbientCapabilities = "";
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      LoadCredential = lib.mapAttrsToList (id: path: "${id}:${path}") provider.credentials;
    };
  };
in
{
  options.services.exos.providers = mkOption {
    type = types.attrsOf provider;
    default = { };
    description = ''
      The ExOS providers on this host, by ID. The ID also names the provider's unit, user,
      group and state directory. Only a new NixOS generation changes the enabled set.
    '';
  };

  config = lib.mkIf (enabled != { }) {
    assertions = [
      {
        assertion = cfg.enable;
        message = "services.exos.providers needs services.exos.enable.";
      }
    ] ++ lib.mapAttrsToList (name: _: {
      assertion = own name options.users.users && own name options.users.groups;
      message = "services.exos.providers.${name}: the user or group ${name} is already defined.";
    }) enabled ++ lib.mapAttrsToList (name: _: {
      # The prefix keeps an ID from taking over another service's user. Linux allows
      # user names of at most 31 characters.
      assertion = builtins.match "exos(-[a-z0-9]+)+" name != null && lib.stringLength name <= 31;
      message = "services.exos.providers.${name}: an ID is `exos-` and lower-case words, at most 31 characters.";
    }) enabled ++ lib.mapAttrsToList (name: provider: {
      # Otherwise ExOS would admit uploads that the provider then refuses.
      assertion = provider.uploadMiB == null || provider.package.exosUploads or false;
      message = "services.exos.providers.${name}.uploadMiB: the package ${lib.getName provider.package} does not take uploads.";
    }) enabled;

    # A group for each provider: in a shared one, a provider could reach the sockets of
    # the others.
    users.groups = lib.mapAttrs (_: provider: { members = provider.clients; gid = provider.uid; }) enabled;
    users.users = lib.mapAttrs (name: provider: {
      isSystemUser = true;
      group = name;
      inherit (provider) uid;
    }) enabled;

    environment.etc = lib.mapAttrs' (name: provider: lib.nameValuePair "exos/providers.d/${name}.json" {
      text = entry name provider;
      mode = "0644";
    }) enabled;

    systemd.services = lib.mkMerge [
      (lib.mapAttrs unit enabled)
      # ExOS joins the groups when it starts.
      { exos.restartTriggers = lib.mapAttrsToList entry enabled; }
      (lib.mkIf (lib.any (provider: provider.uploadMiB != null) (lib.attrValues enabled)) {
        exos.environment.EXOS_STREAMED_BODIES = "true";
      })
    ];
  };
}
