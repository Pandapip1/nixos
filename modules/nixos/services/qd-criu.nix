{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.qd-criu;
  init = pkgs.writeCBin "qd-criu-init" (builtins.readFile ./qd-criu-src/init.c);
  helper = pkgs.writers.writePython3Bin "qd-criu" { flakeIgnore = [ "E501" ]; } (
    lib.replaceStrings
      [ "@criu@" "@init@" "@users@" "@minFreeGb@" ]
      [ "${pkgs.criu}" "${init}" (lib.concatStringsSep " " cfg.users) (toString cfg.minFreeGb) ]
      (builtins.readFile ./qd-criu-src/qd-criu.py)
  );
in
{
  options.services.qd-criu = {
    enable = lib.mkEnableOption "CRIU checkpoint/restore of fpgacc queue (qd) jobs through a root helper";
    users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = "Users who may run qd-criu (one NOPASSWD sudo rule for exactly that command)";
    };
    minFreeGb = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 5;
      description = "A dump is refused when it would leave less free disk than this under /var/lib/qd-criu";
    };
    stopTimeout = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = "How long user managers may take to stop, so the queue's pause of every job at shutdown can finish its dumps";
    };
  };

  config = lib.mkIf cfg.enable {
    system.requiredKernelConfig = with config.lib.kernelConfig; [ (isYes "CHECKPOINT_RESTORE") ];
    environment.systemPackages = [ helper ];
    security.sudo-rs.extraRules = [
      {
        users = cfg.users;
        runAs = "root";
        commands = [
          {
            command = "/run/current-system/sw/bin/qd-criu";
            options = [ "NOPASSWD" ];
          }
          {
            command = "${helper}/bin/qd-criu";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];
    systemd.tmpfiles.rules = [
      "d /var/lib/qd-criu 0700 root root -"
      "d /run/qd-criu 0755 root root -"
    ];
    systemd.services."user@".serviceConfig.TimeoutStopSec = cfg.stopTimeout;
  };
}
