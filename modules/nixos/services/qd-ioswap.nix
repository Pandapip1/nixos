{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.qd-ioswap;
  src = ./qd-ioswap-src;
  helper = pkgs.runCommandCC "qd-ioswap" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Wextra -Werror -o $out/bin/qd-ioswap ${src}/main.c ${src}/linux.c
  '';
in
{
  options.services.qd-ioswap = {
    enable = lib.mkEnableOption "qd-ioswap, the root helper that reports per-process disk I/O and page-ins to the fpgacc queue (qd) brake, and stops and resumes the nix builders of a braked job";
    users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = "Users who may run qd-ioswap (one NOPASSWD sudo rule for exactly that command)";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ helper ];
    security.sudo-rs.extraRules = [
      {
        users = cfg.users;
        runAs = "root";
        commands = [
          {
            command = "/run/current-system/sw/bin/qd-ioswap";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];
  };
}
