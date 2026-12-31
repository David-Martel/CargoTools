#!/bin/sh
# tools/check-public.sh [BASE]: this repository is public. Refuses private addresses and internal names, before a push.
#
# It reads the tracked files, and each commit after BASE (default origin/main) with its message and every line it adds: an
# address that a later commit removes is public all the same. On 2026-12-31 the addresses of a private store stood here on a
# pushed branch for a few minutes; nothing had looked.
#
#   private addresses     10/8, 172.16/12, 192.168/16, 100.64/10 (carrier and tailnet), IPv6 fc and fd. Write 192.0.2.x,
#                         198.51.100.x, 203.0.113.x or 2001:db8:: in an example.
#   internal names        NAME.vpn.DOMAIN and NAME.lan.DOMAIN. Write store.example.invalid.
#   host names            the ones in tools/public-hosts.txt, with the number of lines per file. It only gets smaller.
#
# Exit 0 clean, 1 found, 2 not judged. Runs before each push (.lefthook.yml) and in CI. Tests: Tests/linux/public.test.sh.
cd "$(dirname "$0")/.." || exit 2
base=${1:-origin/main}
o='(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])'
v4="(10\.$o|192\.168|172\.(1[6-9]|2[0-9]|3[01])|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7]))\.$o\.$o"
private="(^|[^0-9A-Za-z.])$v4(\$|[^0-9A-Za-z.]|\.(\$|[^0-9]))|(^|[^0-9A-Za-z:])[fF][cCdD][0-9A-Fa-f]{2}:[0-9A-Fa-f:]*:[0-9A-Fa-f:]*|[A-Za-z0-9-]+\.(vpn|lan)\.[A-Za-z0-9-]+\.[A-Za-z]{2,}"
hosts='(^|[^A-Za-z0-9-])(dtm-[a-z0-9]|minisforum|vigil1|asuspro|spark-[0-9])'
git rev-parse -q --verify HEAD >/dev/null || { echo "check-public: no commit to look at"; exit 2; }
git rev-parse -q --verify "$base^{commit}" >/dev/null || { echo "check-public: $base is not here, so the commits cannot be judged; fetch it first"; exit 2; }
bad=0

found=$(git grep -nIE "$private" HEAD -- | cut -c1-200)
[ -z "$found" ] || { echo "check-public: a private address or an internal name in a tracked file:"; echo "$found"; bad=1; }

for commit in $(git rev-list "$base..HEAD"); do
  found=$(git show --format=%B -m --unified=0 --no-color --no-ext-diff "$commit" | grep -v '^-' | grep -nE "$private" | head -n 5 | cut -c1-200)
  [ -z "$found" ] || { echo "check-public: in commit $commit, which would be public even when a later one takes it out:"; echo "$found"; bad=1; }
done

list=tools/public-hosts.txt
now=$(git grep -cIE "$hosts" HEAD -- . ":!$list" ':!tools/check-public.sh' | sed 's/^HEAD://')
more=$(printf '%s\n' "$now" | awk -F: -v list="$list" 'BEGIN { while ((getline line < list) > 0) { split(line, p, " "); had[p[2]] = p[1] } } NF && $2 > had[$1] + 0 { print "  " $1 ": " $2 " lines, " had[$1] + 0 " are listed" }')
[ -z "$more" ] || { echo "check-public: more host names than $list has; write 'one host' and 'another host' instead:"; echo "$more"; bad=1; }
[ $bad = 0 ] && echo "check-public: clean ($(git rev-list --count "$base..HEAD") commits after $base, and all tracked files)"
exit $bad
