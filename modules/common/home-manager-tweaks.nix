{ config, lib, ... }:

{
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    verbose = true;
    sharedModules = [
      {
        # Enable shell integration
        programs.bash.enable = true;
        programs.zsh.enable = true;
        programs.fish.enable = true;
        programs.nushell.enable = true;
        # Same session variables as the other shells.
        programs.nushell.loadSessionVariables = true;
      }
    ];
  } // lib.optionalAttrs (config.moduleClass == "nixos") {
    startAsUserService = true;
  };
}
