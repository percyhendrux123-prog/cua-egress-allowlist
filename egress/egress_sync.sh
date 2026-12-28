#!/bin/bash
# Keeps, from cua's own tables + docker, the per-seat state of the egress layer (re-checked every 2 s):
#  - nft set inet cuaegress seats = MACs of Spaces that cua has put an egress policy on (cua's table
#    cua_egress_* is the source of truth for who is a seat and drops everything except 172.17.0.1)
#  - /run/cua-egress/ipmap = "IP SPACE" for each seat (container name = Space name; read from docker), used by
#    egress_proxy.py to pick the per-Space allowlist
#  - the DNS redirect: seats with their own resolver (/etc/cua-egress/spaces.conf: "SPACE PORT") go to that port,
#    every other seat to the code-seat resolver on 5353.
nft -f /etc/cua-egress/cuaegress.nft || exit 1
mkdir -p /run/cua-egress
last="init"
while true; do
  macs=$(nft list ruleset 2>/dev/null | grep -o 'ether saddr [0-9a-f:]\{17\} jump verdict' | awk '{print $3}' | sort -u | paste -sd, -)
  map=""
  if [ -n "$macs" ]; then
    # one line per running container: "MAC IP NAME" (lowercase MAC)
    # shellcheck disable=SC2046  # word-splitting the container ids is intended
    map=$(docker inspect $(docker ps -q) --format '{{range .NetworkSettings.Networks}}{{.MacAddress}} {{.IPAddress}}{{end}} {{.Name}}' 2>/dev/null \
          | sed 's# /# #' | awk 'NF==3' | sort)
  fi
  key="$macs|$map"
  if [ "$key" != "$last" ]; then
    {
      echo "flush set inet cuaegress seats"
      [ -n "$macs" ] && echo "add element inet cuaegress seats { $macs }"
      echo "flush chain inet cuaegress nat_pre"
      # per-Space resolver ports first (first redirect wins), then the generic seat rule
      if [ -n "$map" ] && [ -f /etc/cua-egress/spaces.conf ]; then
        while read -r sp port; do
          case "$sp" in ''|\#*) continue;; esac
          mac=$(echo "$map" | awk -v n="$sp" '$3==n {print $1}' | head -1)
          [ -n "$mac" ] && echo "$macs" | tr ',' '\n' | grep -qx "$mac" || continue
          echo "add rule inet cuaegress nat_pre iifname \"docker0\" ether saddr $mac udp dport 53 redirect to :$port"
          echo "add rule inet cuaegress nat_pre iifname \"docker0\" ether saddr $mac tcp dport 53 redirect to :$port"
        done < /etc/cua-egress/spaces.conf
      fi
      echo 'add rule inet cuaegress nat_pre iifname "docker0" ether saddr @seats udp dport 53 redirect to :5353'
      echo 'add rule inet cuaegress nat_pre iifname "docker0" ether saddr @seats tcp dport 53 redirect to :5353'
    } | nft -f - || { echo "nft update failed; trying again in 2 s"; sleep 2; continue; }
    echo "seats now: ${macs:-none}"
    # ipmap: only seats (MAC in the cua policy set)
    tmp=/run/cua-egress/ipmap.tmp
    : > $tmp
    if [ -n "$map" ]; then
      while read -r mac ip name; do
        echo "$macs" | tr ',' '\n' | grep -qx "$mac" && echo "$ip $name" >> $tmp
      done <<< "$map"
    fi
    mv -f $tmp /run/cua-egress/ipmap && echo "ipmap: $(paste -sd';' /run/cua-egress/ipmap)"
    last="$key"
  fi
  sleep 2
done
