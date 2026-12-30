#!/usr/bin/env bash
# qd-ioswap-builders.sh DIR: builds the helper from DIR (modules/darwin/qd-ioswap-src or modules/nixos/services/qd-ioswap-src)
# and checks `builders CLIENT-PID` against stand-in workers titled nix-daemon.worker-<pid>.
set -eu
src=$(cd "$1" && pwd); out=$(mktemp -d); pids=""
trap 'kill $pids 2>/dev/null || true; rm -rf "$out"' EXIT
plat=$([ "$(uname)" = Darwin ] && echo darwin.c || echo linux.c)
cc -O2 -Wall -Wextra -Werror -o "$out/qd-ioswap" "$src/main.c" "$src/$plat"
sleep 60 & client=$!; sleep 60 & other=$!; pids="$client $other"
(exec -a "nix-daemon.worker-$client" sleep 60) & w1=$!
(exec -a "nix-daemon.worker-$client" sleep 60) & w2=$!
(exec -a "nix-daemon.worker-$other" sleep 60) & w3=$!
pids="$pids $w1 $w2 $w3"; sleep 1
got=$("$out/qd-ioswap" builders "$client" | sort -n | tr '\n' ' ')
want=$(printf '%s\n' $w1 $w2 | sort -n | tr '\n' ' ')
[ "$got" = "$want" ] || { echo "FAIL builders $client: got '$got' want '$want'"; exit 1; }
[ -z "$("$out/qd-ioswap" builders $$)" ] || { echo "FAIL a client without workers lists some"; exit 1; }
[ -z "$("$out/qd-ioswap" builders 1 2>/dev/null)" ] || { echo "FAIL another user's client (pid 1) lists workers"; exit 1; }
echo "PASS qd-ioswap builders"
