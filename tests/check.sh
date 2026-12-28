#!/bin/bash
# Local checks only: no VM, no Space, no network. Run from the repo root: tests/check.sh
set -u
cd "$(dirname "$0")/.." || exit 1
fail=0
for f in bin/*.sh egress/*.sh demo/*.sh tests/*.sh; do
  bash -n "$f" && echo "bash -n ok: $f" || { echo "bash -n FAILED: $f"; fail=1; }
done
python3 -m py_compile egress/egress_proxy.py && echo "py_compile ok: egress/egress_proxy.py" || fail=1
rm -rf egress/__pycache__
if command -v shellcheck >/dev/null; then
  shellcheck -S warning bin/*.sh egress/*.sh demo/*.sh tests/*.sh && echo "shellcheck ok" || fail=1
else
  echo "shellcheck not installed; skipped"
fi
python3 -B -W ignore::ResourceWarning tests/test_proxy.py || fail=1
python3 -B -W ignore::ResourceWarning tests/test_wire.py || fail=1
exit $fail
