{
  pkgs,
  ...
}:

{
  imports = [
    ./hardware-configuration.nix
    ./additional-sessions.nix
    ./stardust.nix
  ];

  # Graphical greeter
  services.displayManager.cosmic-greeter.enable = true;
  services.desktopManager.cosmic.enable = true;
  services.gnome.gnome-keyring.enable = false; # For some reason enabling cosmic enables gnome keyring. I want to use keepassxc thank you very much.

  # Monado
  services.monado = {
    enable = true;
    defaultRuntime = true;
  };

  # Motoc
  environment.systemPackages = with pkgs; [
    motoc
  ];

  # Hummingbird does not build on Linux yet: see Hummingbird branch work/pandapipbot/linux-compat-isolation and docs/linux-platform-abstractions.md
  programs.hummingbird-gtk.enable = false;

  services.openssh.enable = true;

  # Non-root access to the FPGA USB adapters (USB-Blaster, FT2232, J-Link)
  services.udev.packages = [
    pkgs.openocd
    pkgs.openfpgaloader
  ];

  system.stateVersion = "26.11";

  services.qd-criu = {
    enable = true;
    users = [ "gavin" ];
  };

  services.qd-ioswap = {
    enable = true;
    users = [ "gavin" ];
  };
}
