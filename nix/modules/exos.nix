{ config, lib, pkgs, ... }:

let
  cfg = config.services.exos;
in
{
  options.services.exos.enable = lib.mkEnableOption "the ExOS management runtime";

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
      };
      serviceConfig = {
        ExecStart = "${pkgs.callPackage ../package.nix {}}/bin/exos start";
        User = "exos";
        Group = "exos";
        Restart = "on-failure";
        RestartSec = "2s";
        RuntimeDirectory = "exos";
        RuntimeDirectoryMode = "0700";
        StateDirectory = "exos";
        StateDirectoryMode = "0700";
        WorkingDirectory = "/var/lib/exos";
        UMask = "0077";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
      };
    };
  };
}
