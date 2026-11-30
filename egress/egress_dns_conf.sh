#!/bin/bash
# Builds a dnsmasq conf: allowlisted names resolve to 172.17.0.1 (the proxy); every other name gets REFUSED.
# No argument: the default resolver (list /etc/cua-egress/allow.txt, port 5353) -> /run/cua-egress/dnsmasq.conf.
# With a Space name (per-Space resolver): list /etc/cua-egress/allow.d/SPACE.txt, port from /etc/cua-egress/spaces.conf
#   -> /run/cua-egress/dnsmasq-SPACE.conf. Query logging on (stderr = journald; used by quarantine reports).
sp="${1:-}"
mkdir -p /run/cua-egress
if [ -n "$sp" ]; then
  case "$sp" in *[!A-Za-z0-9_-]*) echo "bad space name" >&2; exit 1;; esac
  list=/etc/cua-egress/allow.d/$sp.txt; conf=/run/cua-egress/dnsmasq-$sp.conf
  port=$(awk -v s="$sp" '$1==s {print $2}' /etc/cua-egress/spaces.conf | head -1)
  [ -n "$port" ] && [ -f "$list" ] || { echo "no port/list for $sp" >&2; exit 1; }
else
  list=/etc/cua-egress/allow.txt; conf=/run/cua-egress/dnsmasq.conf; port=5353
fi
{
  echo "port=$port"; echo "listen-address=172.17.0.1"; echo "bind-dynamic"
  echo "no-resolv"; echo "no-hosts"; echo "no-poll"; echo "cache-size=500"
  echo "log-queries"; echo "log-facility=-"   # query log to stderr = journald (quarantine reports); allowlist behaviour unchanged
  echo "user=dnsmasq"; echo "group=nogroup"
  grep -v '^\s*#' "$list" | tr -d ' \r' | grep . | while read -r h; do echo "address=/$h/172.17.0.1"; done
} > "$conf"
