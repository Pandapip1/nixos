{
  pkgs,
  ...
}:

let
  # gvproxy's socket for the guest's network link. Inside the builder's
  # working directory, so it is root's and short enough for sockaddr_un.
  gvproxySocket = "/var/lib/linux-builder/gvproxy.sock";
in
{
  # A small aarch64-linux NixOS VM that nix-daemon offloads Linux builds to,
  # since macOS cannot run Linux binaries via binfmt. NixOS tests still run
  # their VMs on the Mac itself (apple-virt); this only builds the guests.
  # Bootstrapping it the first time requires the binary cache.
  nix.linux-builder = {
    enable = true;
    ephemeral = true;
    maxJobs = 4;
    # Run the guest on Virtualization.framework (vzvm) instead of QEMU, so that
    # x86_64-linux builds go through Rosetta rather than QEMU user-mode
    # emulation. QEMU user-mode could not run Quartus (segfault loading its
    # device database), and its x86_64 bwrap cannot create user namespaces.
    # Keeps the `<hostname>.qcow2` disk name, SSH port and host key, so the
    # nix-darwin module (ephemeral wipe, buildMachines entry) works unchanged.
    package = pkgs.darwin.linux-builder-vz;
    systems = [
      "aarch64-linux"
      "x86_64-linux"
    ];
    config.virtualisation = {
      # Leave cores for the host's UI while the guest builds.
      cores = 4;
      # Rosetta registers the x86_64-linux binfmt handler itself (on by
      # default for the vz builder); no boot.binfmt.emulatedSystems.
      vz.rosetta.enable = true;
      vz.package = pkgs.vzvm;
      # Virtualization.framework's NAT is macOS Internet Sharing, which turns
      # on IP forwarding and loads its own pf ruleset with `set skip on lo0`.
      # That disables the pf redirect that carries BIND's DNS through Tor
      # (modules/darwin/dns.nix). gvproxy gives the guest DHCP, DNS and
      # outbound NAT in user space instead, touching nothing on the host.
      vz.extraConfig.network = {
        mode = "unixgram";
        path = gvproxySocket;
      };
      # (The guest's own settings follow below, in nix.linux-builder.config.)
      darwin-builder = {
        # ilama has 8 GB of RAM in total. A guest that size can never be
        # resident alongside macOS, so a busy build made the host thrash
        # (kernel_task compressing and swapping the guest's pages) and
        # stalled the whole display. 4 GB leaves room for the host.
        memorySize = 4 * 1024;
        diskSize = 40 * 1024;
      };
    };

    # Name lookups are slow, not broken: the guest asks gvproxy, which asks
    # the Mac's BIND, which resolves everything over Tor (an uncached name
    # takes several seconds, sometimes over 10). gvproxy's own forward gives
    # up after a few seconds (Go's resolver: 5 s, 2 tries, no knob), but
    # BIND keeps resolving and has the answer cached for the next try. So
    # the guest waits longer and asks again rather than failing a download:
    # glibc's maximums (30 s per try, 5 tries), and Nix's and fetchurl's
    # curl retrying with pauses. Never a public resolver.
    config.networking.resolvconf.extraOptions = [
      "timeout:30"
      "attempts:5"
    ];
    config.nix.settings = {
      connect-timeout = 60;
      download-attempts = 10;
    };
    # fetchurl passes these (impureEnvVars) from the daemon's environment
    # to curl in every fixed-output build.
    config.systemd.services.nix-daemon.environment = {
      NIX_CONNECT_TIMEOUT = "60";
      NIX_CURL_FLAGS = "--retry 10 --retry-delay 10 --retry-all-errors --connect-timeout 60";
    };
  };

  # The guest's network: DHCP on 192.168.127.0/24, with gvproxy as gateway and
  # DNS server. SSH reaches the guest over vsock, so no host port forwards
  # (-ssh-port -1 drops gvproxy's default one).
  launchd.daemons.linux-builder-gvproxy.serviceConfig = {
    ProgramArguments = [
      "/bin/sh"
      "-c"
      "/bin/wait4path /nix/store && exec ${pkgs.gvproxy}/bin/gvproxy -ssh-port -1 -listen-vfkit unixgram://${gvproxySocket}"
    ];
    RunAtLoad = true;
    KeepAlive = true;
    WorkingDirectory = "/var/lib/linux-builder";
    StandardErrorPath = "/var/log/linux-builder-gvproxy.log";
  };
}
