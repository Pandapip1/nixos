{
  nixpkgs.overlays = [
    (_: prev: {
      bind = prev.bind.overrideAttrs (prevAttrs: {
        patches = (prevAttrs.patches or [ ]) ++ [
          ./local-resolver.patch
          # Upstreamable on its own (applies to plain 9.20.30 too).
          ./stale-referral-servfail.patch
          # For the multiroot plugin: no second fetch after its own failed.
          ./multiroot-failed-fetch.patch
        ];
        # The multiroot query plugin (see multiroot/multiroot.c); the patch
        # adds it to bin/plugins/Makefile.in, so it is built against this
        # BIND's own configuration and installed as
        # ${placeholder "lib"}/lib/bind/multiroot.so.
        postPatch = (prevAttrs.postPatch or "") + ''
          cp ${./multiroot/multiroot.c} bin/plugins/multiroot.c
        '';
      });
    })
  ];
}
