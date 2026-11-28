{ config, lib, ... }:

let
  cfg = config.nixbuild-net;
in
{
  config = lib.mkIf cfg.enable {
    secrets.nixbuild.ownership.user = "root";

    systemd.services.nixbuild-net-generate-key = {
      description = "Generate SSH key for nixbuild.net";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      before = [ "nix-daemon.service" ];
      unitConfig.ConditionPathExists = "!${cfg.identity.key}";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = cfg.identity.keygenScript;
      };
    };
  };
}
