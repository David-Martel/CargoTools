#!/bin/bash
# linux/install.sh [--uninstall]: makes the fleet's open build cache the default for this user's cargo on a Linux host.
#
#   1. a user service runs the sccache server on the default port (fleet-sccache.service)
#   2. ~/.cargo/config.toml names linux/fleet-rustc as rustc's wrapper, which compiles without the cache when that fails,
#      half of the processors as the number of jobs, and no incremental compilation, which the cache cannot store
#
# A value that is in the config already stays. Each line written there ends with "# fleet-sccache", and --uninstall removes
# exactly those. Needs no root. Exit 0 done, 1 the server did not come up (everything is put back), 2 refused.
# Tests: Tests/linux/install.test.sh. Guide: docs/remote-sccache.md, "Linux hosts".
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
lib=$HOME/.local/lib/fleet-sccache
cargo_home=${CARGO_HOME:-$HOME/.cargo} installed=$(sed -n 's/^FLEET_CARGO_HOME="\(.*\)"$/\1/p' "$lib/host.env" 2>/dev/null)
[ "${1:-}" != --uninstall ] || cargo_home=${installed:-$cargo_home} # the home that was changed, whatever this shell has
config=$cargo_home/config.toml
units=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
mark='# fleet-sccache' # ends each line that this script writes into the config
port=4226 # sccache's default: a client that is told nothing asks here
say() { echo "fleet-sccache: $*"; }

in_use() { [ -n "$(ss -Htn state established "( sport = :$port )" 2>/dev/null)" ]; }
listens() { [ -n "$(ss -Hltn "( sport = :$port )" 2>/dev/null)" ]; }

put_back() {
  systemctl --user disable --now fleet-sccache.service >/dev/null 2>&1
  [ ! -e "$config" ] || sed -i --follow-symlinks "/$mark\$/d" "$config" # our lines only: the user may have edited the file since
  [ -n "$(sed -E '/^(\[build\])?$/d' "$config" 2>/dev/null)" ] || rm -f "$config" # nothing but our empty section is left
  rm -f "$units/fleet-sccache.service" "$units/fleet-build.slice" "$lib/fleet-sccache-server" "$lib/fleet-rustc" "$lib/host.env"
  rmdir "$lib" 2>/dev/null
  systemctl --user daemon-reload
}

if [ "${1:-}" = --uninstall ]; then put_back; say "removed; a cargo build now runs as before"; exit 0; fi
[ $# = 0 ] || { say "refused: unknown argument $1"; exit 2; }
[ "${installed:-$cargo_home}" = "$cargo_home" ] || { say "refused: installed for $installed already; run --uninstall first"; exit 2; }
sccache=${FLEET_SCCACHE_PROGRAM:-$cargo_home/bin/sccache}
[ -x "$sccache" ] || { say "refused: no sccache at $sccache; run: cargo install --locked sccache"; exit 2; }
systemctl --user show-environment >/dev/null 2>&1 || { say "refused: this user has no systemd session (WSL: systemd=true in /etc/wsl.conf)"; exit 2; }
ss -Hltn >/dev/null 2>&1 || { say "refused: ss does not work here (package iproute2), so nobody can say whether the port is in use"; exit 2; }
[ ! -e "$cargo_home/config" ] || { say "refused: $cargo_home/config is read before config.toml; join the two first"; exit 2; }
# This script edits lines, it does not read TOML. Of the ways to write these keys it knows `[build]` with bare keys.
q="[\"']"
if [ -e "$config" ] && other=$(grep -nE "^[[:space:]]*($q?build$q?[[:space:]]*[.=]|\[[[:space:]]*$q?build$q?[[:space:]]*\]|${q}(jobs|incremental|rustc-wrapper)${q}[[:space:]]*=)" "$config" | grep -vE '^[0-9]+:[[:space:]]*\[build\]' | head -n 1) && [ -n "$other" ]; then
  say "refused: line $other of $config is a form that this script cannot edit; write it as [build] with plain keys below it"; exit 2
fi
if listens; then
  # sccache cannot say what it compiles, but each compile keeps a connection open.
  for _ in 1 2 3 4 5 6 7 8 9 10; do in_use && { say "refused: the server on port $port compiles for somebody; try again later"; exit 2; }; sleep 0.2; done
  systemctl --user -q is-active fleet-sccache.service || SCCACHE_SERVER_PORT=$port "$sccache" --stop-server >/dev/null 2>&1
fi

[ -e "$HOME/.config/cargotools/stores.env" ] || say "note: no ~/.config/cargotools/stores.env, so the disk alone serves (linux/stores.example)"
mkdir -p "$lib" "$units" "$cargo_home"
install -m 755 "$here/fleet-sccache-server" "$here/fleet-rustc" "$lib/" || exit 1
printf 'FLEET_SCCACHE_PROGRAM="%s"\nFLEET_CARGO_HOME="%s"\n' "$sccache" "$cargo_home" > "$lib/host.env" || exit 1
install -m 644 "$here/fleet-sccache.service" "$here/fleet-build.slice" "$units/" || exit 1
had=; [ ! -e "$config" ] || had=$(cat "$config"; echo x) # as it is now, for an installation that fails
touch "$config" || exit 1

add() { # KEY VALUE: into [build], unless it has the key
  local head='^[[:space:]]*\[build\][[:space:]]*(#.*)?$'
  if awk -v head="${head//\\/\\\\}" -v key="$1" '/^[[:space:]]*\[/ { inside = ($0 ~ head) } inside && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { found = 1 } END { exit !found }' "$config"; then
    say "$1 is set in $config already and stays"; return
  fi
  if grep -qE "$head" "$config"; then sed -i --follow-symlinks -E "0,/$head/s||&\n$1 = $(sed 's/[&|\\]/\\&/g' <<< "$2") $mark|" "$config"
  else [ ! -s "$config" ] || echo >> "$config"; printf '[build]\n%s = %s %s\n' "$1" "$2" "$mark" >> "$config"; fi
}
add jobs "$(( $(nproc) > 1 ? $(nproc) / 2 : 1 ))"
# sccache stores no crate that is compiled incrementally. CargoTools sets the same on Windows.
add incremental false
add rustc-wrapper "\"$lib/fleet-rustc\""

systemctl --user daemon-reload
systemctl --user enable fleet-sccache.service >/dev/null 2>&1
systemctl --user restart fleet-sccache.service
for _ in $(seq 60); do listens && break; sleep 0.5; done
if ! listens || ! systemctl --user -q is-active fleet-sccache.service; then
  systemctl --user --no-pager status fleet-sccache.service | tail -n 5
  # Installed before: its wrapper stays, because the config names it. It compiles without a server, too.
  [ -z "$installed" ] || { say "FAILED: the server did not come up; builds go on without the cache"; exit 1; }
  put_back; [ -z "$had" ] || printf %s "${had%x}" > "$config"
  say "FAILED: the server did not come up; everything is as before"; exit 1
fi
systemctl --user --no-pager -o cat status fleet-sccache.service | grep -m1 'levels' || say "the server listens on port $port"
say "done; take it back with: $here/install.sh --uninstall"
