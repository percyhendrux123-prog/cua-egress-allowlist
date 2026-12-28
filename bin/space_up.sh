#!/bin/bash
# Start a Cua Space. For the egress-filtered Spaces (SEATS in egress/seats.conf) it also puts the egress
# policy back, because cua refuses to start a stopped Space that still has one
# ("must be recreated for its egress policy before it runs again"). Order: clear policy -> start ->
# apply policy -> self-test: from inside the Space, SELFTEST_URL must not load and its name must not resolve.
# A test that could not run counts as a failure. On any failure the Space is stopped (fail closed).
# Usage: space_up.sh <space>      Last line of output on success: "Started local:<space>. (egress allowlist enforced)"
# Known quirk: a gvisor 'filestore' error on the first start after a VM boot -> run it again ~45 s later.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../egress/cua-env.sh
. "$HERE/../egress/cua-env.sh"
# shellcheck source=../egress/seats.conf
. "${SEATS_CONF:-$HERE/../egress/seats.conf}"
s="${1:?usage: space_up.sh <space>}"
case " $SEATS " in
  *" $s "*) ;;
  *) "$CUA" spaces start "$s" 2>&1 | tail -1; exit "${PIPESTATUS[0]}" ;;
esac
"$CUA" spaces egress "$s" --clear >/dev/null 2>&1          # no-op when none set
out=$("$CUA" spaces start "$s" 2>&1); rc=$?
[ $rc -eq 0 ] || { echo "$out" | tail -2; exit $rc; }
if ! "$CUA" spaces egress "$s" $POLICY >/dev/null 2>&1; then
  echo "EGRESS POLICY FAILED for $s: stopping it (fail closed)"; "$CUA" spaces stop "$s" >/dev/null 2>&1; exit 3
fi
url="${SELFTEST_URL:-https://example.org/}"; host=$(printf '%s' "$url" | sed -E 's#^[a-z]+://([^/:]+).*#\1#')
# The DNS filter follows a new Space within a few seconds, so an open answer is asked again before it counts.
for _ in $(seq "${SELFTEST_TRIES:-10}"); do
  t=$("$CUA" sandbox exec "$s" -- "getent hosts $host >/dev/null 2>&1; echo dns=\$?; curl -s -m 6 -o /dev/null $url; echo web=\$?" 2>/dev/null | tr -d '\r')
  dns=$(printf '%s\n' "$t" | sed -n 's/^dns=//p'); web=$(printf '%s\n' "$t" | sed -n 's/^web=//p')
  [ "$dns" = 2 ] && break
  sleep 1
done
# getent: 2 = name not found. curl: 0 = it loaded; 6, 7, 28, 35, 52, 56 = no name, no route, time-out, cut off.
case "$dns/$web" in
  2/6|2/7|2/28|2/35|2/52|2/56) ;;
  *) echo "EGRESS NOT ENFORCED for $s (self-test: dns=${dns:-no answer} web=${web:-no answer}): stopping it (fail closed)"
     "$CUA" spaces stop "$s" >/dev/null 2>&1; exit 4;;
esac
echo "Started local:$s. (egress allowlist enforced)"
