{
  options,
  config,
  lib,
  pkgs,
  ...
}:

# optimizations.lean is NixOS-only; a host that lacks it gets Claude Code.
lib.mkIf (!(options ? optimizations.lean) || !config.optimizations.lean.enable) {
  environment.systemPackages = [ pkgs.claude-code ];
}
