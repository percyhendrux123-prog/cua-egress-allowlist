#!/bin/bash
# Linux only, needs root, nft, dnsmasq, dig and a docker0 bridge at 172.17.0.1. Loads the real files and asks real questions.
set -eu
cd "$(dirname "$0")/.."
nft -c -f egress/cuaegress.nft && echo "nft ok"
d=$(mktemp -d); mkdir "$d/etc"; cp egress/allow.txt "$d/etc/"
CUA_EGRESS_ETC="$d/etc" CUA_EGRESS_RUN="$d/run" bash egress/egress_dns_conf.sh
dnsmasq -k --conf-file="$d/run/dnsmasq.conf" --pid-file= 2>"$d/log" & pid=$!
trap 'kill $pid 2>/dev/null; rm -rf "$d"' EXIT
sleep 2
ask() { dig @172.17.0.1 -p 5353 +time=2 +tries=1 "$@"; }
[ "$(ask +short pypi.org A)" = 172.17.0.1 ]
echo "listed name: proxy address"
for q in "example.com A" "example.com TXT" "data.example.com TXT" "pypi.org.example.com A"; do
  # shellcheck disable=SC2086  # name and type are two words
  ask $q | grep -q "status: REFUSED"
  echo "refused: $q"
done
