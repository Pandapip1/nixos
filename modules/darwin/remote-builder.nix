{ ... }:

let
  berry = "berry.pandapip1.com";
in
{
  # Linux builds go to berry over SSH. A local Linux VM could not be resident
  # alongside macOS in ilama's 8 GB, so a busy build made the host thrash.
  nix.distributedBuilds = true;
  nix.settings.builders-use-substitutes = true;
  nix.buildMachines = [
    {
      hostName = berry;
      protocol = "ssh-ng";
      sshUser = "nixremote";
      sshKey = "/etc/nix/builder_ed25519";
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      maxJobs = 4;
      supportedFeatures = [
        "big-parallel"
        "benchmark"
        "kvm"
        "nixos-test"
      ];
    }
  ];

  programs.ssh.knownHosts.berry = {
    hostNames = [ berry ];
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPHhQnlxSYnQ4GCo+vREhFxhGnf+KTvuOLZyBeet+EKs";
  };
}
