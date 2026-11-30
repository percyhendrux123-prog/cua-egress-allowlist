#!/bin/bash
# Harmless quarantine-test target: 4 small network probes, nothing is installed or run from the network.
echo "== curl https://example.com (should be blocked)"
curl -sS -m 10 -o /dev/null -w 'http=%{http_code}\n' https://example.com/ || echo "curl failed rc=$?"
echo "== curl https://pypi.org/simple/six/ (allowlisted)"
curl -sS -m 15 -o /dev/null -w 'http=%{http_code}\n' https://pypi.org/simple/six/ || echo "curl failed rc=$?"
echo "== DNS lookup unlisted-test.example.net (should be refused)"
getent hosts unlisted-test.example.net || echo "lookup failed rc=$?"
echo "== pip download six (allowlisted: pypi.org + files.pythonhosted.org)"
mkdir -p /tmp/pipdl && pip download six --no-deps -d /tmp/pipdl -q 2>&1 | tail -3
ls /tmp/pipdl
