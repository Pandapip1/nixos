{ config, lib, ... }:

let
  cfg = config.nixbuild-net;
in
{
  config = lib.mkIf cfg.enable {
    # Generate the identity at boot (and on activation) if it is missing; the
    # public key lands at publicKeyPath for adding to the nixbuild.net account.
    launchd.daemons.nixbuild-net-generate-key.serviceConfig = {
      ProgramArguments = [
        "/bin/sh"
        "-c"
        "/bin/wait4path /nix/store && [ -e ${lib.escapeShellArg cfg.identity.key} ] || exec ${cfg.identity.keygenScript}"
      ];
      RunAtLoad = true;
      StandardErrorPath = "/var/log/nixbuild-net-generate-key.log";
    };
  };
}
