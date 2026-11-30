#!/bin/bash
# Start a Cua Space. For the egress-filtered Spaces (SEATS in egress/seats.conf) it also puts the egress
# policy back, because cua refuses to start a stopped Space that still has one
# ("must be recreated for its egress policy before it runs again"). Order: clear policy -> start ->
# apply policy -> self-test (SELFTEST_URL must NOT load); on any failure the Space is stopped (fail closed).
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
if "$CUA" sandbox exec "$s" -- "curl -s -m 6 -o /dev/null ${SELFTEST_URL:-https://example.org/} && echo OPEN" 2>/dev/null | grep -q OPEN; then
  echo "EGRESS NOT ENFORCED for $s (${SELFTEST_URL:-https://example.org/} reachable): stopping it (fail closed)"; "$CUA" spaces stop "$s" >/dev/null 2>&1; exit 4
fi
echo "Started local:$s. (egress allowlist enforced)"
