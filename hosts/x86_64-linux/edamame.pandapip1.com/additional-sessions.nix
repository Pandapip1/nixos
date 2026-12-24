{
  lib,
  pkgs,
  ...
}:

{
  services.displayManager.sessionPackages = [
    (
      (pkgs.makeDesktopItem {
        destination = "/share/wayland-sessions";
        name = "kmscon";
        comment = "TODO";
        exec = lib.getExe pkgs.kmscon;
        type = "Application";
        desktopName = "kmscon";
      }).overrideAttrs (oldAttrs: {
        passthru = (oldAttrs.passthru or {}) // {
          providedSessions = [ "kmscon" ];
        };
      })
    )
  ];
}
