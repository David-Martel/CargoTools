#!/bin/bash
# Tests of tools/check-public.sh. Run: bash Tests/linux/public.test.sh
#
# Why: the check guards something that cannot be repaired afterwards, so a pattern that matches nothing would be worse than no
# check. Each forbidden form is planted in a repository of its own. The addresses are put together here from two parts,
# because this file is public, too, and is read by the check.
set -u
root=$(cd "$(dirname "$0")/../.." && pwd); failed=0; ran=0; work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
export HOME=$work GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$work/gitconfig; unset "${!GIT_DIR@}" "${!GIT_INDEX@}" "${!GIT_WORK@}"
git config --global user.name t; git config --global user.email t@example.invalid; git config --global init.defaultBranch main
fresh() { R=$work/$((++n)); mkdir -p "$R/tools"; cp "$root/tools/check-public.sh" "$R/tools/"; echo '2 docs.md' > "$R/tools/public-hosts.txt"
  printf 'on %s-one\non %s-two\n' $H $H > "$R/docs.md"; (cd "$R" && git init -q && git add -A && git commit -qm base && git branch base); }
n=0 H=d"tm"
add() { printf '%s\n' "$1" >> "$R/${2:-new.md}"; (cd "$R" && git add -A && git commit -qm "${3:-more}"); }
go() { out=$(cd "$R" && sh tools/check-public.sh "${1:-base}" 2>&1); rc=$?; }
check() { ran=$((ran + 1)); if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "     rc=$rc out=$out"; failed=1; fi; }

while read -r a b; do fresh; add "at $a$b, port 1"; go; check "refused: $a..." '[ $rc = 1 ] && grep -q "new.md" <<< "$out"'; done <<'BAD'
10. 1.2.3
10.0.0. 1:6390
192.168 .1.20
172.16. 0.9
172.31. 255.1
100.64. 0.8
100.127 .1.1
fd7a:11 5c:a1e0::2
nas.vp n.firm.com
http://nas.la n.firm.com:3900/
BAD
while read -r text; do fresh; add "$text"; go; check "allowed: $text" '[ $rc = 0 ]'; done <<'GOOD'
Windows Kits 10.0.26100.0 and 14.52.37025
version 10.0.19041.5 of the kit
192.0.2.10:6390 and 198.51.100.7, 203.0.113.9
100.63.1.1 and 100.128.1.1 and 172.15.0.1 and 172.32.0.1
cache-store.example.invalid:6390, 127.0.0.1 and 2001:db8::1
~/.local/bin, module.lan, 110.1.2.3, 1.10.1.2.3
GOOD
fresh; add "at 10."1.2.3; add x other.md; (cd "$R" && git rm -q new.md && git commit -qm out); go
check "an address that a later commit takes out again is found" '[ $rc = 1 ] && grep -q "in commit" <<< "$out" && ! grep -q "tracked file" <<< "$out"'
fresh; add text new.md "moved to 10."1.2.3; go; check "one in a commit message, too" '[ $rc = 1 ] && grep -q "in commit" <<< "$out"'
fresh; add "on $H-three" docs.md; go; check "a third host name where two are listed" '[ $rc = 1 ] && grep -q "docs.md: 3 lines, 2 are listed" <<< "$out"'
fresh; add "on $H-one" new.md; go; check "a host name in a new file" '[ $rc = 1 ]'
fresh; go; check "the listed ones pass (the control)" '[ $rc = 0 ] && grep -q clean <<< "$out"'
fresh; go nowhere; check "no base: not judged, never clean" '[ $rc = 2 ]'
echo "$ran cases, $([ $failed = 0 ] && echo all passed || echo FAILED)"; exit $failed
