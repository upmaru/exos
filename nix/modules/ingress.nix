{ config, lib, pkgs, ... }:

let
  cfg = config.services.exos.ingress;
  serviceData = "/var/lib/caddy";
  runtime = "/run/exos-ingress";
  startupConfig = (pkgs.formats.json { }).generate "exos-ingress.json" {
    admin = {
      listen = "unix/${runtime}/admin.sock";
      config.persist = false;
    };
  };
in
{
  options.services.exos.ingress = {
    enable = lib.mkEnableOption "the on-demand exOS Caddy ingress service";

    stateDirectory = lib.mkOption {
      type = lib.types.path;
      default = serviceData;
      description = ''
        Persistent service data and local PKI storage. For a custom path, the
        appliance must prepare this directory with mode 0700 and owner caddy:caddy
        on its persistent filesystem before starting caddy.service. The local CA
        public certificate is under caddy/pki/authorities/local/root.crt.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.caddy = {
      enable = true;
      configFile = startupConfig;
      adapter = null;
      enableReload = false;
      resume = false;
      openFirewall = false;
    };

    systemd.services.caddy = {
      wantedBy = lib.mkForce [ ];
      environment = {
        XDG_DATA_HOME = serviceData;
        XDG_CONFIG_HOME = runtime;
      };
      serviceConfig = {
        RuntimeDirectory = "exos-ingress";
        RuntimeDirectoryMode = "0700";
        StateDirectoryMode = "0700";
        UMask = "0077";
        AmbientCapabilities = "";
        CapabilityBoundingSet = "";
        # Bind only the dedicated service subtree, inside Caddy's mount namespace.
        BindPaths = lib.optional (cfg.stateDirectory != serviceData) "${cfg.stateDirectory}:${serviceData}";
      };
    };
  };
}
