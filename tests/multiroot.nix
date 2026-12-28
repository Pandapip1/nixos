# VM test for the multiroot plugin and root contexts (our BIND patch,
# modules/common/patches/bind/multiroot/multiroot.c) as configured by
# modules/common/security/dns.nix.
#
#   nix build .#checks.<system>.multiroot
#
# Two signed test roots stand in for ICANN's ("icann", the clients' view)
# and OpenNIC's ("opennic", a root context preferred for geek and bbs).
# Every branch of the combining rules is a query below.
{ pkgs }:

let
  inherit (pkgs) lib;

  # The two test roots' server addresses (on lo in the test VM).
  ips = {
    icann = "10.53.0.1";
    opennic = "10.53.0.2";
    # The "dead" zone's only server: on lo, but every packet to it is
    # dropped, so it never answers (a server that blocks the resolver, like
    # Intel's name servers for most Tor exits). Not a private address, so
    # the resolver reaches it over TCP only, as it does public servers.
    unreachable = "192.0.2.53";
  };

  # Delegated from both roots, unsigned, to a server that never answers.
  unreachableDelegation = ''
    dead.           300 NS ns.dead.
    ns.dead.        300 A ${ips.unreachable}
  '';

  # Data in each root zone itself (no delegation needed), plus unsigned
  # delegations (no DS) for the insecure cases.
  icannData = ''
    www.com.        300 A 192.0.2.1
    both.com.       300 A 192.0.2.2
    both.geek.      300 A 192.0.2.3
    bad.com.        300 A 192.0.2.4
    org.            300 NS ns.org.
    ns.org.         300 A ${ips.icann}
    ${unreachableDelegation}
  '';
  opennicData = ''
    www.geek.       300 A 198.51.100.1
    both.com.       300 A 198.51.100.2
    both.geek.      300 A 198.51.100.3
    bad.com.        300 A 198.51.100.4
    tampered.geek.  300 A 198.51.100.6
    bbs.            300 NS ns.bbs.
    ns.bbs.         300 A ${ips.opennic}
    net.            300 NS ns.net.
    ns.net.         300 A ${ips.opennic}
    ${unreachableDelegation}
  '';

  # Sign "." for one root; tamper with the names in 'tamper' afterwards (the
  # signatures no longer match). Writes the zone and the KSK's DS fields.
  signRoot =
    name: data: tamper:
    pkgs.runCommand "multiroot-test-${name}-root" { nativeBuildInputs = [ pkgs.bind ]; } ''
      mkdir $out
      cd $TMPDIR
      ksk=$(dnssec-keygen -q -a ECDSAP256SHA256 -f KSK .)
      zsk=$(dnssec-keygen -q -a ECDSAP256SHA256 .)
      {
        echo '$TTL 300'
        echo '. 300 SOA ns.root. hostmaster.root. 1 3600 600 86400 300'
        echo '. 300 NS ns.root.'
        echo 'ns.root. 300 A ${ips.${name}}'
        cat ${pkgs.writeText "${name}-data" data}
        cat $ksk.key $zsk.key
      } > root.zone
      dnssec-signzone -q -O full -e +315360000 -o . -f root.signed root.zone $ksk.private $zsk.private
      ${lib.concatMapStrings (n: ''
        sed -i -E 's/^(${lib.escapeRegex n}\.[[:space:]].*[[:space:]]A[[:space:]]+[0-9.]+)\.[0-9]+$/\1.99/' root.signed
        grep -q '^${n}\..*A.*\.99$' root.signed
      '') tamper}
      cp root.signed $out/root.zone
      dnssec-dsfromkey -2 $ksk.key | awk '{ printf "%s", $4 > "'$out'/keytag"; printf "%s", $5 > "'$out'/algorithm"; printf "%s", $7 > "'$out'/digest" }'
    '';
  icannRoot = signRoot "icann" icannData [ "bad.com" ];
  opennicRoot = signRoot "opennic" opennicData [
    "bad.com"
    "tampered.geek"
  ];
  anchorOf = root: {
    kind = "initial-ds";
    keyTag = lib.toInt (builtins.readFile "${root}/keytag");
    algorithm = lib.toInt (builtins.readFile "${root}/algorithm");
    digestType = 2;
    digest = builtins.readFile "${root}/digest";
  };

  unsignedZone =
    ip: zone: data:
    pkgs.writeText "${zone}.zone" ''
      $TTL 300
      @ SOA ns.${zone}. hostmaster.${zone}. 1 3600 600 86400 300
      @ NS ns.${zone}.
      ns A ${ip}
      ${data}
    '';

  # Both test roots, and their unsigned children, served by one authoritative
  # named in the same VM, a view per root address (the test builder has no
  # KVM, so one VM it is).
  rootsConf = pkgs.writeText "test-roots.conf" ''
    options {
      directory "/run/test-roots";
      pid-file none;
      listen-on { ${ips.icann}; ${ips.opennic}; };
      listen-on-v6 { none; };
      recursion no;
      dnssec-validation no;
      allow-query { any; };
      querylog yes;
    };
    view "icann" {
      match-destinations { ${ips.icann}; };
      zone "." { type primary; file "${icannRoot}/root.zone"; };
      zone "org" { type primary; file "${unsignedZone ips.icann "org" "www A 192.0.2.9"}"; };
    };
    view "opennic" {
      match-destinations { ${ips.opennic}; };
      zone "." { type primary; file "${opennicRoot}/root.zone"; };
      zone "bbs" { type primary; file "${unsignedZone ips.opennic "bbs" "www A 198.51.100.5"}"; };
      zone "net" { type primary; file "${unsignedZone ips.opennic "net" "www A 198.51.100.8"}"; };
    };
  '';
in
pkgs.testers.runNixOSTest {
  name = "multiroot";

  # The resolver needs our patched BIND (an overlay, bind-patches.nix).
  node.pkgsReadOnly = false;

  nodes.machine =
    { config, pkgs, ... }:
    {
      imports = [
        ../modules/common/patches/bind/bind-patches.nix
        ../modules/common/security/dns.nix
      ];
      virtualisation.memorySize = 1024;
      environment.systemPackages = [ pkgs.dig ];

      # The roots' addresses.
      systemd.services.test-roots = {
        wantedBy = [ "multi-user.target" ];
        before = [ "bind.service" ];
        path = [
          pkgs.iproute2
          pkgs.nftables
        ];
        preStart = ''
          ip address replace ${ips.icann}/32 dev lo
          ip address replace ${ips.opennic}/32 dev lo
          ip address replace ${ips.unreachable}/32 dev lo
          nft -f ${pkgs.writeText "drop-unreachable.nft" ''
            table inet unreachable {
              chain input {
                type filter hook input priority 0;
                ip daddr ${ips.unreachable} drop
              }
            }
          ''}
          install -d /run/test-roots
        '';
        serviceConfig.ExecStart = "${pkgs.bind}/bin/named -f -c ${rootsConf}";
      };

      localDns = {
        # The resolver options as deployed (TCP to public servers, the
        # timeouts); every server here but the unreachable one is private.
        recurseOverTor = true;
        defaultRoot = {
          rootServers = [ ips.icann ];
          trustAnchor = anchorOf icannRoot;
        };
        rootContexts.opennic = {
          rootServers = lib.mkForce [ ips.opennic ];
          priority = lib.mkForce [
            "geek"
            "bbs"
          ];
          forwardZones = lib.mkForce { };
          trustAnchor = lib.mkForce (anchorOf opennicRoot);
        };
      };

      services.bind = {
        enable = true;
        configFile = config.localDns.bindConfig {
          directory = "/run/named";
          keysDirectory = "/var/lib/named";
        };
      };
      systemd.services.bind = {
        serviceConfig.StateDirectory = "named";
        after = [ "test-roots.service" ];
        requires = [ "test-roots.service" ];
      };
      systemd.tmpfiles.rules = [
        "d /run/named 0755 named named -"
        "f /run/named/captive-portal.conf 0644 named named -"
      ];
    };

  testScript =
    { nodes, ... }:
    ''
    import re
    import time

    resolver = machine
    machine.start()
    machine.wait_for_unit("test-roots.service")
    machine.wait_for_unit("bind.service")
    machine.wait_for_open_port(53, "127.0.0.1")
    resolver.wait_until_succeeds("dig +time=5 +tries=1 @127.0.0.1 . NS | grep -q 'status: NOERROR'", timeout=60)


    def ask(name):
        out = resolver.succeed(f"dig +dnssec +time=20 +tries=1 @127.0.0.1 {name} A || true")
        status = re.search(r"status: (\w+)", out)
        flags = re.search(r";; flags: ([a-z ]+);", out)
        answer = re.findall(r"^\S+\s+\d+\s+IN\s+A\s+(\S+)$", out, re.M)
        return (
            status.group(1) if status else "TIMEOUT",
            "ad" in (flags.group(1).split() if flags else []),
            answer,
        )


    def expect(name, status, ad, answer):
        got = ask(name)
        assert got == (status, ad, answer), f"{name}: expected {(status, ad, answer)}, got {got}"


    with subtest("secure in the ICANN root only: its answer, AD"):
        expect("www.com", "NOERROR", True, ["192.0.2.1"])

    with subtest("secure in the OpenNIC root only: its answer, AD"):
        expect("www.geek", "NOERROR", True, ["198.51.100.1"])

    with subtest("secure in both: the priority root's answer"):
        expect("both.com", "NOERROR", True, ["192.0.2.2"])
        expect("both.geek", "NOERROR", True, ["198.51.100.3"])

    with subtest("bogus in both: SERVFAIL"):
        expect("bad.com", "SERVFAIL", False, [])

    with subtest("tampered OpenNIC answer: rejected; ICANN's proof of nonexistence stands"):
        expect("tampered.geek", "NXDOMAIN", True, [])

    with subtest("insecure from the priority root: accepted, no AD"):
        expect("www.bbs", "NOERROR", False, ["198.51.100.5"])
        expect("www.org", "NOERROR", False, ["192.0.2.9"])

    with subtest("insecure from a root without priority: not accepted"):
        expect("www.net", "NXDOMAIN", True, [])

    with subtest("nonexistent in both: NXDOMAIN, AD"):
        expect("nothere.com", "NXDOMAIN", True, [])

    with subtest("the clients' view knows its root context"):
        resolver.succeed("journalctl -u bind | grep -q \"view 'default': root context 'opennic'\"")

    with subtest("unreachable authority: one fetch, then SERVFAIL naming why"):
        timeout_ms = int(resolver.succeed(
            "grep -oE 'resolver-query-timeout [0-9]+' ${nodes.machine.services.bind.configFile} | grep -oE '[0-9]+'"
        ))
        cursor = resolver.succeed("journalctl -u bind --show-cursor -n 1 | sed -n 's/^-- cursor: //p'").strip()
        fetch_s = timeout_ms / 1000
        # Long enough for the two fetches the resolver used to make, and one more.
        start = time.monotonic()
        out = resolver.succeed(f"dig +time={int(3 * fetch_s)} +tries=1 @127.0.0.1 www.dead A || true")
        elapsed = time.monotonic() - start
        log = resolver.succeed(f"journalctl -u bind --after-cursor='{cursor}' -o cat")
        print(f"www.dead: {elapsed:.1f} s, resolver-query-timeout {timeout_ms} ms")
        print(log)
        status = re.search(r"status: (\w+)", out)
        assert status and status.group(1) == "SERVFAIL", f"www.dead: expected SERVFAIL, got {out}"
        fetches = elapsed / fetch_s
        assert fetches < 1.5, f"www.dead: SERVFAIL after {elapsed:.1f} s, {fetches:.1f} fetches' time, not one"
        assert "recursion loop detected" not in log, "www.dead: recursed again after the failed fetch"
        assert re.search(r"www\.dead A resolver failure \(timed out\)", log), "www.dead: the fetch's error is not logged"

    with subtest("names under the clients' view's own zones stay there"):
        resolver.succeed("dig +time=3 +tries=1 @127.0.0.1 abcdefghijklmnop.onion A || true")
        machine.fail("journalctl -u test-roots | grep -i 'query: .*onion'")
  '';
}
