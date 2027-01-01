#!/bin/bash
# Tests of linux/install.sh and linux/fleet-sccache-server. Run: bash Tests/linux/install.test.sh
#
# Why: a mistake here stops every cargo build of a user, on a host that others share. Each case has a home folder of its own,
# and stand-ins for systemctl, sccache and ss record what they were asked, so the user's own service and config stay out of it.
# The cases of the server start the real script with a stand-in sccache that prints its environment.
set -u
root=$(cd "$(dirname "$0")/../.." && pwd); failed=0; ran=0
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT

fresh() { # NAME: a home of its own; the stand-ins read their answers from files in it
  H=$work/$1; mkdir -p "$H/bin" "$H/.cargo/bin"
  printf '#!/bin/bash\necho "sccache $*" >> "%s/calls"\nenv | grep -E "^(SCCACHE|AWS)_" | sort > "%s/env"\n' "$H" "$H" > "$H/.cargo/bin/sccache"
  cat > "$H/bin/systemctl" <<X
#!/bin/bash
echo "systemctl \$*" >> "$H/calls"
case "\$*" in *is-active*) [ -e "$H/active" ];; *restart*) [ -e "$H/broken" ] || touch "$H/active" "$H/listens";; *--now*) rm -f "$H/active" "$H/listens";; esac
X
  printf '#!/bin/bash\ncase "$*" in *established*) cat "%s/busy" 2>/dev/null;; *) [ -e "%s/listens" ] && echo LISTEN;; esac; exit 0\n' "$H" "$H" > "$H/bin/ss"
  printf '#!/bin/bash\n' > "$H/bin/sleep"; printf '#!/bin/bash\necho 8\n' > "$H/bin/nproc"
  chmod +x "$H"/bin/* "$H/.cargo/bin/sccache"
}
go() { out=$(env -i HOME="$H" PATH="$H/bin:/usr/bin:/bin" bash "$root/linux/install.sh" "$@" 2>&1); rc=$?; }
check() { ran=$((ran + 1)); if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "     rc=${rc:-} out=${out:-}"; failed=1; fi; }
C() { cat "$H/.cargo/config.toml" 2>/dev/null; }

fresh new; go
check "a host without a config gets the values and the service" '[ $rc = 0 ] && [ "$(C)" = "$(printf "[build]\nrustc-wrapper = \"%s\" # fleet-sccache\nincremental = false # fleet-sccache\njobs = 4 # fleet-sccache" "$H/.local/lib/fleet-sccache/fleet-rustc")" ] && grep -q "enable fleet-sccache.service" "$H/calls"'
go; check "a second run changes nothing" '[ $rc = 0 ] && [ "$(grep -c rustc-wrapper <<< "$(C)")" = 1 ] && [ "$(grep -c "^jobs" <<< "$(C)")" = 1 ]'
go --uninstall; check "the way back leaves no file" '[ $rc = 0 ] && [ -z "$(find "$H" -name "*fleet*")" ] && [ ! -e "$H/.cargo/config.toml" ]'

fresh kept; own=$(printf '[net]\nretry = 3\n\n[build] # mine\njobs = 2\n\n[target.x]\nrustc-wrapper = "not this one"\n'); echo "$own" > "$H/.cargo/config.toml"; go
check "a value of the user stays, the missing one joins its section" '[ $rc = 0 ] && grep -q "jobs is set" <<< "$out" && [ "$(C | sed -n 4,7p)" = "$(printf "[build] # mine\nrustc-wrapper = \"%s\" # fleet-sccache\nincremental = false # fleet-sccache\njobs = 2" "$H/.local/lib/fleet-sccache/fleet-rustc")" ]'
go; go --uninstall; check "the way back restores the user's file after two runs" '[ "$(C)" = "$own" ] && [ -z "$(find "$H" -name "*fleet*")" ]'

# Detects: a config that is valid TOML in another form, changed into one that cargo cannot read: then no build starts at all.
i=0; while IFS= read -r form; do
  i=$((i + 1)); fresh "form$i"; printf '%b\n' "$form" > "$H/.cargo/config.toml"; go
  check "refused, and left as it is: $form" '[ $rc = 2 ] && [ "$(C)" = "$(printf "%b" "$form")" ] && [ -z "$(find "$H" -name "*fleet*")" ]'
done <<'FORMS'
build.jobs = 2
"build".jobs = 2
build = { jobs = 2 }
[build]\n"jobs" = 2
[build]\n'rustc-wrapper' = "x"
[ build ]\njobs = 2
["build"]\njobs = 2
FORMS
fresh tab; printf '\t[build]\t\n\tjobs\t= 2\n' > "$H/.cargo/config.toml"; go
check "tabs around the names: still one section and one value" '[ $rc = 0 ] && [ "$(C | grep -c "build\]")" = 1 ] && [ "$(C | grep -c "jobs")" = 1 ] && [ "$(C | grep -c "^rustc-wrapper")" = 1 ]'
fresh lookalike; printf '# build.jobs = 2\n[build-dependencies]\nx = 1\n[build]\ntarget-dir = "build"\n' > "$H/.cargo/config.toml"; go
check "a comment and a similar name are no such form (the control)" '[ $rc = 0 ] && [ "$(C | grep -c "^jobs = 4 ")" = 1 ]'

fresh inc; printf '[build]\nincremental = true\n' > "$H/.cargo/config.toml"; go
check "a user who wants incremental compilation keeps it" '[ $rc = 0 ] && [ "$(C | grep -c "^incremental")" = 1 ] && grep -q "^incremental = true$" <<< "$(C)"'

# Detects: an installer that checks the sccache of another cargo home, and a service and a wrapper that start ~/.cargo's.
fresh elsewhere; mkdir -p "$H/other home/bin"; mv "$H/.cargo/bin/sccache" "$H/other home/bin/"; rm -r "$H/.cargo"
out=$(env -i HOME="$H" CARGO_HOME="$H/other home" PATH="$H/bin:/usr/bin:/bin" bash "$root/linux/install.sh" 2>&1); rc=$?
check "another cargo home: installed, and recorded for the service" '[ $rc = 0 ] && grep -qxF "FLEET_SCCACHE_PROGRAM=\"$H/other home/bin/sccache\"" "$H/.local/lib/fleet-sccache/host.env"'
rm "$H/calls"; env -i HOME="$H" PATH=/usr/bin:/bin "$H/.local/lib/fleet-sccache/fleet-rustc" rustc --crate-name x
check "the wrapper uses that sccache without CARGO_HOME" 'grep -qx "sccache rustc --crate-name x" "$H/calls"'
env -i HOME="$H" PATH=/usr/bin:/bin bash -c 'set -a; . "$HOME/.local/lib/fleet-sccache/host.env"; exec "$HOME/.local/lib/fleet-sccache/fleet-sccache-server"' > /dev/null
check "the server too, and it leaves that home out of the keys" 'grep -qxF "SCCACHE_BASEDIRS=$H/other home" "$H/env"'

go; check "a second cargo home at the same time: refused" '[ $rc = 2 ] && [ ! -e "$H/.cargo/config.toml" ] && [ -e "$H/.local/lib/fleet-sccache/fleet-rustc" ]'
go --uninstall; check "the way back finds the other home without CARGO_HOME" '[ $rc = 0 ] && [ -z "$(find "$H" -name "*fleet*")" ] && [ ! -e "$H/other home/config.toml" ]'

fresh link; echo '[net]' > "$H/dotfile"; ln -s "$H/dotfile" "$H/.cargo/config.toml"; go
check "a config that is a link stays one" '[ $rc = 0 ] && [ -L "$H/.cargo/config.toml" ] && grep -q "^rustc-wrapper" "$H/dotfile"'
fresh edited; go; printf 'target-dir = "x"\n[net]\nretry = 5\n' >> "$H/.cargo/config.toml"; go; go --uninstall
check "what the user wrote after the installation stays, also after a second run" '[ $rc = 0 ] && [ "$(C)" = "$(printf "[build]\ntarget-dir = \"x\"\n[net]\nretry = 5")" ]'

fresh nobuild; printf '[net]\nretry = 3\n' > "$H/.cargo/config.toml"; go
check "a config without the section gets one of its own" '[ $rc = 0 ] && [ "$(C | grep -c "^\[build\]$")" = 1 ] && [ "$(C | head -2)" = "$(printf "[net]\nretry = 3")" ]'

fresh busy; touch "$H/listens"; echo ESTAB > "$H/busy"; go
check "a server that compiles for somebody is not stopped" '[ $rc = 2 ] && ! grep -q "stop-server" "$H/calls" && [ ! -e "$H/.cargo/config.toml" ]'
fresh idle; touch "$H/listens"; go; check "an idle one is replaced (the control)" '[ $rc = 0 ] && grep -q "stop-server" "$H/calls"'

fresh again; go; : > "$H/calls"; echo ESTAB > "$H/busy"; go
check "our own service is not restarted either while it compiles" '[ $rc = 2 ] && ! grep -q "restart" "$H/calls" && grep -q "rustc-wrapper" <<< "$(C)"'

fresh broken; echo '[net]' > "$H/.cargo/config.toml"; touch "$H/broken"; go
check "a server that does not come up leaves cargo as it was" '[ $rc = 1 ] && [ "$(C)" = "[net]" ] && [ -z "$(find "$H" -name "*fleet*")" ]'
fresh again2; go; rm "$H/active" "$H/listens"; touch "$H/broken"; before=$(C); go
check "a second run that fails keeps the wrapper that the config names" '[ $rc = 1 ] && [ "$(C)" = "$before" ] && [ -x "$H/.local/lib/fleet-sccache/fleet-rustc" ]'
fresh 'a&b|c'; echo '[build]' > "$H/.cargo/config.toml"; go
check "a home with characters that sed reads as its own" '[ $rc = 0 ] && grep -qF "rustc-wrapper = \"$H/.local/lib/fleet-sccache/fleet-rustc\"" <<< "$(C)"'
fresh blind; printf '#!/bin/bash\nexit 127\n' > "$H/bin/ss"; go
check "no way to see who uses the port: refused before anything is written" '[ $rc = 2 ] && [ ! -e "$H/.cargo/config.toml" ] && ! grep -q restart "$H/calls"'
fresh none; rm "$H/.cargo/bin/sccache"; go; check "no sccache: refused before anything is written" '[ $rc = 2 ] && [ ! -e "$H/.cargo/config.toml" ]'
fresh two; : > "$H/.cargo/config"; go; check "a second config file that wins: refused" '[ $rc = 2 ] && [ ! -e "$H/.cargo/config.toml" ]'

wrap() { out=$(env -i HOME="$H" PATH=/usr/bin:/bin "$root/linux/fleet-rustc" "$H/rustc" "$@" 2>&1); rc=$?; }
fresh wrapper; printf '#!/bin/sh\necho "rustc $*"\n' > "$H/rustc"; chmod +x "$H/rustc"
as() { printf '#!/bin/sh\necho "cached $*"; exit %s\n' "$1" > "$H/.cargo/bin/sccache"; }
as 0; wrap --crate-name x; check "a compile goes through the cache" '[ $rc = 0 ] && [ "$out" = "cached $H/rustc --crate-name x" ]'
wrap -vV; check "the first question of cargo does not" '[ $rc = 0 ] && [ "$out" = "rustc -vV" ]'
as 2; wrap --crate-name "a b"; check "a cache that fails costs the compile nothing but time" '[ $rc = 0 ] && grep -q "^rustc --crate-name a b$" <<< "$out"'
as 1; wrap --crate-name x; check "an error in the code stays one, and is not compiled twice (the control)" '[ $rc = 1 ] && ! grep -q "^rustc" <<< "$out"'
# Detects: a wrapper that runs under dash, which drops each variable whose name is no shell name. cargo hands a test the path of
# its program as CARGO_BIN_EXE_<name>, often with hyphens, and that test did not compile any more (2026-12-31).
printf '#!/bin/bash\nenv > "%s/env"; exit 2\n' "$H" > "$H/.cargo/bin/sccache"; cp "$H/.cargo/bin/sccache" "$H/rustc2"; sed -i "s|/env\"; exit 2|/env2\"|" "$H/rustc2"
env -i HOME="$H" PATH=/usr/bin:/bin 'CARGO_BIN_EXE_my-tool.x=/p' "$root/linux/fleet-rustc" "$H/rustc2" --crate-name x 2> /dev/null
check "a variable with a hyphen in its name reaches the cache and rustc" 'grep -qxF "CARGO_BIN_EXE_my-tool.x=/p" "$H/env" && grep -qxF "CARGO_BIN_EXE_my-tool.x=/p" "$H/env2"'
rm "$H/.cargo/bin/sccache"; wrap --crate-name x; check "no sccache: rustc alone" '[ $rc = 0 ] && [ "$out" = "rustc --crate-name x" ]'

check "the slice of the compilers has no parent of its own, and the service names it" '[ -e "$root/linux/fleetbuild.slice" ] && grep -qx "Slice=fleetbuild.slice" "$root/linux/fleet-sccache.service"'

serve() { # REDIS S3: the server script with a stand-in sccache; what the shell held of other stores must not get through
  out=$(env -i HOME="$H" PATH=/usr/bin:/bin FLEET_SCCACHE_REDIS="$1" FLEET_SCCACHE_S3="$2" "${@:3}" SCCACHE_GHA_ENABLED=true SCCACHE_REDIS_PASSWORD=x AWS_SESSION_TOKEN=x \
    timeout 20 bash "$root/linux/fleet-sccache-server" 2>&1); rc=$?; }
free() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
store() { # PORT ANSWER: answers every request with ANSWER, or never when it is empty
  python3 - "$1" "$2" <<'P' &
import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(8)
while True:
    c, _ = s.accept(); c.recv(999)
    if sys.argv[2]: c.sendall(sys.argv[2].encode().decode("unicode_escape").encode()); c.close()
    else: time.sleep(30)
P
  stores="${stores:-} $!"; for _ in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && break; sleep 0.1; done; }
good=$(free); store "$good" '+PONG\r\n'; asks=$(free); store "$asks" '-NOAUTH Authentication required.\r\n'
s3=$(free); store "$s3" 'HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n'; ill=$(free); store "$ill" 'HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n'; mute=$(free); store "$mute" ''; closed=$(free)
E() { grep -q "^$1\$" "$H/env"; }
fresh both; serve "127.0.0.1:$closed 127.0.0.1:$asks 127.0.0.1:$good" "http://127.0.0.1:$s3"
check "the first Redis that answers without a password is taken, then S3" 'E SCCACHE_MULTILEVEL_CHAIN=disk,redis,s3 && E "SCCACHE_REDIS_ENDPOINT=redis://127.0.0.1:$good"'
check "settings of other stores do not get through" '! grep -qE "GHA|PASSWORD|SESSION_TOKEN" "$H/env"'
check "without the setting the store is written as before" '! grep -q "RW_MODE" "$H/env"'
# Detects: a host set to read the shared store only whose server still writes it, a mode that reaches the server without a
# store, and a misspelled mode that starts a server which writes.
for mode in READ_ONLY READ_WRITE; do
  fresh "mode-$mode"; serve "" "http://127.0.0.1:$s3" "FLEET_SCCACHE_S3_RW_MODE=$mode" SCCACHE_S3_RW_MODE=other
  check "FLEET_SCCACHE_S3_RW_MODE=$mode reaches the server" 'E "SCCACHE_S3_RW_MODE=$mode" && E SCCACHE_MULTILEVEL_CHAIN=disk,s3'
done
for off in "" "http://127.0.0.1:$ill"; do
  fresh "mode-off-${off##*:}"; serve "127.0.0.1:$good" "$off" FLEET_SCCACHE_S3_RW_MODE=READ_ONLY
  check "without a serving S3 store (${off:-none set}) the mode changes nothing" '[ $rc = 0 ] && ! grep -qE "RW_MODE|SCCACHE_BUCKET" "$H/env" && E SCCACHE_MULTILEVEL_CHAIN=disk,redis'
done
for off in "" "http://127.0.0.1:$s3"; do
  fresh "mode-bad-${off##*:}"; serve "127.0.0.1:$good" "$off" FLEET_SCCACHE_S3_RW_MODE=READONLY
  check "an unknown mode is refused and no server starts (${off:-no S3 set})" '[ $rc = 2 ] && [ ! -e "$H/env" ] && grep -q "READ_ONLY or READ_WRITE" <<< "$out"'
done
fresh dead; serve "127.0.0.1:$closed 127.0.0.1:$mute" "http://127.0.0.1:$ill"
check "stores that are closed, silent or ill are left out, and the disk serves alone" '[ $rc = 0 ] && ! grep -qE "MULTILEVEL|REDIS|AWS|ENDPOINT" "$H/env" && E "SCCACHE_DIR=$H/.cache/sccache"'
kill $stores 2>/dev/null; wait 2>/dev/null
echo "$ran cases, $([ $failed = 0 ] && echo all passed || echo FAILED)"; exit $failed
