{
  lib,
  config,
  pkgs,
  ...
}:

{
  options.programs.hummingbird-gtk.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Install the Hummingbird GTK app on graphical, non-lean hosts.";
  };

  config = lib.mkIf (
    config.services.graphical-desktop.enable
    && !(config.optimizations.lean.enable)
    && config.programs.hummingbird-gtk.enable
  ) {
    extraProfiles.singleton.packages = with pkgs; [
      hummingbird-gtk
    ];
  };
}
