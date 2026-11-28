{ ... }:

{
  nixpkgs.overlays = [
    (_: prev: {
      # Only repackages a prebuilt binary: building it remotely means uploading
      # the binary to the builder and downloading the result again.
      claude-code = prev.claude-code.overrideAttrs { preferLocalBuild = true; };
    })
  ];
}
