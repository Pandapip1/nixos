{
  lib,
  ...
}:

# Lenovo System x3550 M5: 2x Xeon E5-2650 v4, Matrox G200eR2 (BMC) graphics,
# MegaRAID SAS-3 3108 with 7x 1.2TB SAS disks (currently unused)
{
  # GRUB, because I prefer GRUB to systemd-boot
  boot.loader = {
    grub = {
      enable = true;
      efiSupport = true;
      devices = lib.mkForce [ "/dev/disk/by-id/ata-Fanxiang_S102_Pro_1TB_MX_00000000000060519" ];
      memtest86.enable = true;
      efiInstallAsRemovable = true;
    };
  };

  # Kernel stuff
  boot.kernelParams = [ ];
  boot.initrd.availableKernelModules = [
    "ahci"
    "xhci_pci"
    "ehci_pci"
    "megaraid_sas"
    "usbhid"
    "usb_storage"
    "sd_mod"
    "sr_mod"
  ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = [ "kvm-intel" ];
  boot.extraModulePackages = [ ];

  # Use disko for filesystem management
  imports = [ ./disko-config.nix ];
}
