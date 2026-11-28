{
  options,
  config,
  lib,
  pkgs,
  ...
}:

let
  # Both switches are NixOS-only; a host that lacks them gets Thunderbird.
  enabled =
    (!(options ? services.graphical-desktop) || config.services.graphical-desktop.enable)
    && (!(options ? optimizations.lean) || !config.optimizations.lean.enable);
in
# NixOS installs the desktop entry and update policy through its module;
# nix-darwin links Thunderbird.app into /Applications/Nix Apps from the
# package itself. The option is selected through optionalAttrs so that neither
# module class defines an option the other one lacks.
lib.mkIf enabled (
  lib.optionalAttrs (options ? programs.thunderbird) {
    programs.thunderbird.enable = true;
  }
  // lib.optionalAttrs (!(options ? programs.thunderbird)) {
    environment.systemPackages = [ pkgs.thunderbird ];
  }
)
