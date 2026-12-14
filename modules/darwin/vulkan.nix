{ pkgs, ... }:

{
  # The nixpkgs darwin vulkan-loader already searches MoltenVK's icd.d.
  environment.systemPackages = with pkgs; [
    moltenvk
    vulkan-loader
    vulkan-tools
    shaderc
  ];
}
