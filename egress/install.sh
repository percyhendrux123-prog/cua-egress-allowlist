#!/bin/bash
# Installs (or re-installs, idempotent) the cua-egress layer inside the Cua Spaces VM, from this folder.
# Usage: install.sh install | status | uninstall      (uninstall does NOT clear per-Space cua policies:
#   run `cua spaces egress <space> --clear` for each Space in seats.conf first)
set -eu
D="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=cua-env.sh
. "$D/cua-env.sh"
vm() { colima ssh -p cua -- sudo bash -s; }
case "${1:-status}" in
install)
  { echo 'set -e; mkdir -p /usr/local/lib/cua-egress /etc/cua-egress'
    for f in egress_proxy.py egress_sync.sh egress_dns_conf.sh; do echo "cat > /usr/local/lib/cua-egress/$f <<'CUAEOF'"; cat "$D/$f"; echo CUAEOF; done
    echo "cat > /etc/cua-egress/cuaegress.nft <<'CUAEOF'"; cat "$D/cuaegress.nft"; echo CUAEOF
    echo 'mkdir -p /etc/cua-egress/allow.d'
    for f in "$D"/allow.d/*.txt; do echo "[ -f /etc/cua-egress/allow.d/$(basename "$f") ] || cat > /etc/cua-egress/allow.d/$(basename "$f") <<'CUAEOF'"; cat "$f"; echo CUAEOF; done
    echo "[ -f /etc/cua-egress/spaces.conf ] || cat > /etc/cua-egress/spaces.conf <<'CUAEOF'"; cat "$D/spaces.conf"; echo CUAEOF
    echo "cat > /etc/systemd/system/cua-egress-dns@.service <<'CUAEOF'"; cat "$D/cua-egress-dns@.service"; echo CUAEOF
    echo '[ -f /etc/cua-egress/allow.txt ] || cat > /etc/cua-egress/allow.txt <<'"'CUAEOF'"; cat "$D/allow.txt"; echo CUAEOF
    for u in cua-egress-proxy cua-egress-dns cua-egress-sync; do echo "cat > /etc/systemd/system/$u.service <<'CUAEOF'"; cat "$D/$u.service"; echo CUAEOF; done
    echo 'systemctl daemon-reload; systemctl enable --now cua-egress-proxy cua-egress-dns cua-egress-sync; systemctl restart cua-egress-proxy cua-egress-dns cua-egress-sync; for s in $(grep -v "^#" /etc/cua-egress/spaces.conf | cut -d" " -f1); do systemctl enable cua-egress-dns@$s; systemctl restart cua-egress-dns@$s; done'
  } | vm ;;
status)
  echo 'systemctl is-active cua-egress-proxy cua-egress-dns cua-egress-sync "cua-egress-dns@*"; cat /run/cua-egress/ipmap; ls /etc/cua-egress/allow.d; systemctl is-enabled cua-egress-proxy cua-egress-dns cua-egress-sync; nft list set inet cuaegress seats; cat /etc/cua-egress/allow.txt | grep -v "^#"' | vm ;;
uninstall)
  echo 'systemctl disable --now cua-egress-sync cua-egress-dns cua-egress-proxy "cua-egress-dns@*" 2>/dev/null; rm -f /etc/systemd/system/cua-egress-*.service /etc/systemd/system/multi-user.target.wants/cua-egress-*; systemctl daemon-reload; nft delete table inet cuaegress 2>/dev/null; rm -rf /usr/local/lib/cua-egress /etc/cua-egress /run/cua-egress' | vm ;;
esac
