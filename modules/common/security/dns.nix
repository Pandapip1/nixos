{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.localDns;
  # Addresses that are never sent through Tor: loopback (Tor's own DNSPort for
  # .onion), private and link-local networks, CGNAT (Tailscale and similar).
  privateRanges4 = [
    "127.0.0.0/8"
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "169.254.0.0/16"
    "100.64.0.0/10"
  ];
  privateRanges6 = [
    "::1/128"
    "fc00::/7"
    "fe80::/10"
  ];
  torTransPort = 9040;
  # Tor's DNSPort, for .onion only (see the "onion" zone).
  torDnsPort = 9053;
  # OpenNIC's root is a root context of its own (localDns.rootContexts.opennic,
  # below): resolved from OpenNIC's root servers, validated against
  # OpenNIC's root key, preferred for the TLDs only OpenNIC has.
  openNicPriority = lib.filter (l: l != "" && !lib.hasPrefix "#" l) (
    lib.splitString "\n" (builtins.readFile ../patches/bind/multiroot/opennic-tlds.txt)
  );
  # OpenNIC's Tier 1 (root) servers. Some no longer answer (2026-11-17: only
  # 161.97.219.84 and 188.226.146.136 did); kept: BIND prefers the ones that
  # answer and closes unanswered connections at once.
  openNicTier1 = [
    "161.97.219.84"
    "104.168.144.17"
    "163.172.168.171"
    "94.103.153.176"
    "207.192.71.13"
    "178.63.116.152"
    "209.141.36.19"
    "188.226.146.136"
  ];
  furServers = [
    "188.40.132.212"
    "178.63.26.172"
    "178.63.145.230"
    "151.236.24.112"
    "2a01:4f8:221:1e01::1f:12"
  ];
  captivePortalZones = [
    "captive.apple.com"
    "www.apple.com"
    "connectivitycheck.gstatic.com"
    "connectivitycheck.android.com"
    "connectivitycheck.android.google.com"
    "clients3.google.com"
    "msftconnecttest.com"
    "msftncsi.com"
    "detectportal.firefox.com"
    "network-test.debian.org"
    "nmcheck.gnome.org"
    "connectivity-check.ubuntu.com"
  ];
  addresses = servers: lib.concatMapStrings (server: "${server};\n") servers;
  # Root hints for a root other than ICANN's: its servers' addresses under
  # made-up names. BIND's priming query replaces them with the root's own
  # NS set.
  rootHints =
    name: servers:
    pkgs.writeText "${name}-root.hints" (
      lib.concatImapStrings (i: server: ''
        .  3600000  NS  ns${toString i}.root-hints.${name}.
        ns${toString i}.root-hints.${name}.  3600000  ${
          if lib.hasInfix ":" server then "AAAA" else "A"
        }  ${server}
      '') servers
    );
  trustAnchorStatement = a: ''
    trust-anchors {
      . ${a.kind} ${toString a.keyTag} ${toString a.algorithm} ${toString a.digestType} "${a.digest}";
    };
  '';
  # A view with any server statement ignores the top-level ones, so every
  # view gets these.
  serverStatements = lib.optionalString cfg.recurseOverTor ''
    # Recursion goes through Tor (see the firewall rules in the nixos and
    # darwin dns modules). Tor only carries TCP, and its transparent proxy
    # is IPv4 here, so: TCP to every public server, no public IPv6 servers,
    # and plain DNS on private networks. The captive-portal forwarders get
    # their own exceptions in captive-portal.conf.
    server 0.0.0.0/0 { tcp-only yes; };
    server ::/0 { bogus yes; };
    ${lib.concatMapStrings (r: "server ${r} { tcp-only no; };\n") privateRanges4}
    ${lib.concatMapStrings (r: "server ${r} { bogus no; };\n") privateRanges6}
  '';
  trustAnchorType = lib.types.submodule {
    options = {
      kind = lib.mkOption {
        type = lib.types.enum [
          "initial-ds"
          "static-ds"
        ];
        default = "initial-ds";
        description = ''
          initial-ds: trusted once, then RFC 5011 (managed keys) follows the
          root's key rollovers, keeping its state in the keys directory.
          static-ds: trusted for good; a rollover needs a new anchor here.
        '';
      };
      keyTag = lib.mkOption { type = lib.types.ints.u16; };
      algorithm = lib.mkOption { type = lib.types.ints.u8; };
      digestType = lib.mkOption { type = lib.types.ints.u8; };
      digest = lib.mkOption { type = lib.types.strMatching "[0-9A-Fa-f]+"; };
    };
  };
  rootContextType = lib.types.submodule {
    options = {
      rootServers = lib.mkOption {
        type = lib.types.nonEmptyListOf lib.types.str;
        description = "Addresses of the root's name servers (its root hints).";
      };
      trustAnchor = lib.mkOption {
        type = trustAnchorType;
        description = "The root's key-signing key, as a DS record.";
      };
      priority = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = ''
          Names (and everything below them) this root is preferred for when
          several roots answer them; for every other name the ICANN root is.
        '';
      };
      forwardZones = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
        description = ''
          Zones this context resolves by forwarding to the servers listed
          instead of from its root. They are not validated (validate-except).
        '';
      };
      maxCacheSize = lib.mkOption {
        type = lib.types.str;
        default = "32m";
        description = "This context's cache limit (each context has its own).";
      };
    };
  };
  rootContextView = name: c: ''
    # A root context (our BIND patch, and the multiroot plugin in the
    # default view): its own root, trust anchor, resolver and cache. Clients
    # never reach it directly.
    view "${name}" {
      match-clients { none; };
      root-context-priority {
        ${lib.concatMapStrings (n: "${n};\n") c.priority}
      };
      dnssec-validation yes;
      ${trustAnchorStatement c.trustAnchor}
      max-cache-size ${c.maxCacheSize};
      zone "." {
        type hint;
        file "${rootHints name c.rootServers}";
      };
      ${lib.optionalString (c.forwardZones != { }) ''
        validate-except {
          ${lib.concatMapStrings (z: "${z};\n") (lib.attrNames c.forwardZones)}
        };
      ''}
      ${lib.concatStrings (
        lib.mapAttrsToList (z: servers: ''
          zone "${z}" {
            type forward;
            forward only;
            forwarders {
              ${addresses servers}
            };
          };
        '') c.forwardZones
      )}
      ${serverStatements}
    };
  '';
  # Resolved by forwarding, which the validator cannot follow: .onion (Tor)
  # and the captive-portal probes (the network's own DNS).
  insecureZones = [ "onion" ] ++ captivePortalZones;
  testRndcKey = pkgs.writeText "rndc.key" ''
    key "rndc-key" {
      algorithm hmac-sha256;
      secret "Ini0XSebb9LrYz7zprobBLZ2iwBEK5S9vh9zj/DozR8=";
    };
  '';
  makeBindConfig =
    {
      directory,
      # Persistent: the managed-keys (RFC 5011) state of initial-ds anchors.
      keysDirectory ? directory,
      rndcKeyFile ? null,
      # Where named logs: "syslog daemon" (journal on NixOS), "stderr", or a
      # file clause (file "path" versions N size S).
      logDestination ? "syslog daemon",
      # Where the query-errors channel goes; a file channel needs a file of
      # its own, since each file channel rotates independently.
      errorLogDestination ? logDestination,
    }:
    let
      unchecked = pkgs.writeText "named.conf.unchecked" ''
        ${lib.optionalString (rndcKeyFile != null) ''
          include "${rndcKeyFile}";
          controls {
            inet 127.0.0.1 allow { localhost; } keys { "rndc-key"; };
          };
        ''}

        logging {
          channel main {
            ${logDestination};
            severity info;
            print-time yes;
            print-category yes;
            print-severity yes;
          };
          category default { main; };
          # Why each SERVFAIL happened. BIND logs these at debug level 1, so
          # they get their own channel; nothing else is logged at debug.
          channel errors {
            ${errorLogDestination};
            severity debug 1;
            print-time yes;
            print-category yes;
            print-severity yes;
          };
          category query-errors { errors; };
          # One line per unreachable or misbehaving server; mostly noise.
          category lame-servers { null; };
        };

        options {
          directory "${directory}";
          pid-file "${directory}/named.pid";
          session-keyfile "${directory}/session.key";
          managed-keys-directory "${keysDirectory}";

          listen-on port 53 { 127.0.0.1; };
          listen-on-v6 port 53 { ::1; };
          allow-query { localhost; };
          allow-recursion { localhost; };
          recursion yes;

          dnssec-validation auto;

          minimal-responses yes;
          qname-minimization relaxed;
          prefetch 2 9;
          # Also refresh a cached answer in the background once it is this far
          # (in percent) through its TTL, still answering from the cache (our
          # BIND patch); see localDns.prefetchPercent.
          prefetch-percent ${toString cfg.prefetchPercent};
          # BIND owns caching. When recursion fails, answer from the expired
          # cache rather than failing. stale-cache-enable defaults to no, and
          # without it no expired records are kept for stale-answer-enable to
          # serve.
          stale-cache-enable yes;
          stale-answer-enable yes;
          # Answer from stale data straight away (refreshing it in the
          # background) and give it TTL 0 so clients don't keep it. BIND 9.20
          # only accepts 0 here anyway; 0 for the TTL needs our patch.
          stale-answer-client-timeout 0;
          stale-answer-ttl 0;
          # Don't synthesise answers from cached NSEC ranges. With stale
          # answers served immediately, a stale covering NSEC under an expired
          # delegation made BIND report "recursion loop detected" and SERVFAIL
          # every retry without resolving again (js.hcaptcha.com, 2026-11-16).
          synth-from-dnssec no;
          # Don't remember SERVFAILs; retry recursion on the next query.
          servfail-ttl 0;
          max-stale-ttl 1d;
          notify no;
          # Never send a second query on a TCP connection before the first is
          # answered: some servers (Route 53) reset the connection, failing
          # both (our BIND patch).
          tcp-pipelining no;
${lib.optionalString cfg.recurseOverTor ''
          # Each step of a lookup is a new TCP connection through Tor, so a full
          # resolution (with its DNSSEC lookups) can take well over the default
          # 10 s. Allow the maximum.
          resolver-query-timeout 30000;
          # Each query to a server is given its measured RTT plus this long
          # (ms) before BIND tries the next server. Tor accepts BIND's TCP
          # connection at once and only then connects to the server, so the
          # first answer on a new connection takes Tor's stream setup: over
          # a warm circuit 0.7 s typically and 2 s for 90% (measured
          # 2026-11-17; the rest never connect). Upstream allows 1 s, and
          # tcp-only servers got none (an 800 ms timeout; our BIND patch).
          resolver-tcp-allowance 3000;
          # Keep TCP connections to each server open for up to 2 minutes (the
          # maximum, in tenths of a second) so repeat queries reuse them
          # instead of opening a new connection through Tor each time.
          tcp-reuse-timeout 1200;
          # ...but close a connection on which a query timed out before any
          # answer arrived: Tor accepts it locally whether or not the server is
          # reachable, and keeps trying a dead server (spoiling circuits) for
          # as long as it stays open (our BIND patch).
          tcp-close-unanswered yes;
        ''}        };

        ${lib.concatStrings (lib.mapAttrsToList rootContextView cfg.rootContexts)}

        # Clients' view: the ICANN root (BIND's built-in key and hints).
        view "default" {
          ${lib.optionalString (cfg.rootContexts != { }) ''
            # Each recursive query is also resolved in every root context
            # above, and one answer chosen (see multiroot.c).
            plugin query "${pkgs.bind.lib}/lib/bind/multiroot.so";
          ''}
          ${lib.optionalString (cfg.defaultRoot != null) ''
            # Tests only: another root in place of ICANN's.
            dnssec-validation yes;
            ${trustAnchorStatement cfg.defaultRoot.trustAnchor}
            zone "." {
              type hint;
              file "${rootHints "default" cfg.defaultRoot.rootServers}";
            };
          ''}
          validate-except {
            ${lib.concatMapStrings (zone: "${zone};\n") insecureZones}
          };

          include "${directory}/captive-portal.conf";

          ${serverStatements}

          # .onion only: Tor resolves onion names itself. Never a fallback
          # for other names, which BIND resolves itself.
          zone "onion" {
            type forward;
            forward only;
            forwarders { 127.0.0.1 port ${toString torDnsPort}; };
          };
        };
      '';
    in
    # Check against the patched BIND that will run it (it has extra options).
    pkgs.runCommand "named.conf" { nativeBuildInputs = [ pkgs.bind ]; } ''
      cp ${unchecked} named.conf.check
      substituteInPlace named.conf.check \
        --replace-fail '${directory}' "$TMPDIR"
      substituteInPlace named.conf.check \
        --replace-quiet '${keysDirectory}' "$TMPDIR"
      touch "$TMPDIR/captive-portal.conf"
      ${lib.optionalString (rndcKeyFile != null) ''
        substituteInPlace named.conf.check \
          --replace-fail '${rndcKeyFile}' '${testRndcKey}'
      ''}
      named-checkconf named.conf.check
      cp ${unchecked} "$out"
    '';
in
{
  options.localDns.bindConfig = lib.mkOption {
    type = lib.types.raw;
    readOnly = true;
    internal = true;
  };

  options.localDns.captivePortalZones = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    readOnly = true;
    internal = true;
  };

  options.localDns.rootContexts = lib.mkOption {
    type = lib.types.attrsOf rootContextType;
    default = { };
    description = ''
      DNS roots besides ICANN's. Each is a BIND view of its own (its own root
      hints, trust anchor, resolver and cache) that clients never reach
      directly; the multiroot plugin resolves every recursive query in the
      clients' view and in each of these, and answers from one of them by
      the rules in modules/common/patches/bind/multiroot/multiroot.c.
    '';
  };

  options.localDns.defaultRoot = lib.mkOption {
    type = lib.types.nullOr (
      lib.types.submodule {
        options = {
          rootServers = lib.mkOption { type = lib.types.nonEmptyListOf lib.types.str; };
          trustAnchor = lib.mkOption { type = trustAnchorType; };
        };
      }
    );
    default = null;
    internal = true;
    description = "Tests only: a root (hints and anchor) in place of ICANN's for the clients' view.";
  };

  options.localDns.recurseOverTor = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Send BIND's recursive queries through Tor's transparent proxy. When Tor
      is unavailable, recursion fails rather than going out directly; only
      the captive-portal probe domains use the network's own DNS.
    '';
  };

  options.localDns.prefetchPercent = lib.mkOption {
    type = lib.types.ints.between 0 100;
    default = 80;
    description = ''
      Refresh a cached record in the background once this percentage of its
      TTL has passed, while still answering from the cache. 0 turns it off
      (BIND's ordinary seconds-based prefetch still applies).
    '';
  };

  options.localDns.namedArgs = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    readOnly = true;
    internal = true;
    description = "Extra command-line arguments for named.";
  };

  options.localDns.firewall = lib.mkOption {
    type = lib.types.raw;
    readOnly = true;
    internal = true;
    description = "Address ranges and the Tor port the DNS-over-Tor firewall rules need.";
  };

  config.localDns = {
    # OpenNIC's root. The anchor is its root KSK (tag 60820, RSASHA256), checked
    # 2026-11-18 against the DNSKEY set served over Tor by 161.97.219.84 and
    # 188.226.146.136: the SHA-256 DS of key 60820 matched. .fur is in
    # OpenNIC's root but resolved through its own servers, as before.
    rootContexts.opennic = {
      rootServers = lib.mkDefault openNicTier1;
      priority = lib.mkDefault openNicPriority;
      forwardZones.fur = lib.mkDefault furServers;
      trustAnchor = {
        keyTag = lib.mkDefault 60820;
        algorithm = lib.mkDefault 8;
        digestType = lib.mkDefault 2;
        digest = lib.mkDefault "A01E33C8E95712E555FA9E6C09921830F3A518E36C5998F4ADBF5570AA86B538";
      };
    };
    bindConfig = makeBindConfig;
    inherit captivePortalZones;
    firewall = {
      inherit privateRanges4 privateRanges6 torTransPort torDnsPort;
    };
    # Reusable upstream TCP connections are kept per worker thread, so with
    # one worker every query shares them; that matters when each new
    # connection goes through Tor. A local resolver needs no more.
    namedArgs = lib.optionals cfg.recurseOverTor [
      "-n"
      "1"
    ];
  };
}
