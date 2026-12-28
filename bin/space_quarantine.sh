#!/bin/bash
# space_quarantine.sh - run code you have not reviewed inside an egress-locked Cua Space and report every host it tried to reach.
#
#   space_quarantine.sh [--space NAME] [--timeout SECONDS] TARGET "COMMAND"
#   space_quarantine.sh NAME TARGET "COMMAND"          (space as first of three positionals)
#
#   TARGET   a local file or directory, OR a public https git URL (cloned on the HOST, shallow, no credentials,
#            then copied in; nothing secret ever enters the Space).
#   COMMAND  one shell line, run inside the copy of TARGET (cwd = the target dir) with `timeout` (default 300 s).
#
# Only Spaces named in QUARANTINE_SPACES (egress/seats.conf; first = default) are allowed. Anything else is refused.
# Flow: start Space (space_up.sh, enforced allowlist) -> copy target in -> run command -> pull proxy ALLOW/DENY lines
# and filtered-DNS queries for that window and that Space's IP -> stop the Space -> markdown report in
# $QUARANTINE_REPORTS (default ./reports). The Space is always stopped at the end (trap). A Space that is already
# running is refused (it may be in use).
# Limits: raw-IP connections with no SNI/Host are dropped by cua before the proxy and are not
# logged; the report says what the proxy and DNS saw, plus the command's own exit code and output.
set -u
export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../egress/cua-env.sh
. "$HERE/../egress/cua-env.sh"
# shellcheck source=../egress/seats.conf
. "${SEATS_CONF:-$HERE/../egress/seats.conf}"
REPORTS="${QUARANTINE_REPORTS:-$PWD/reports}"
STAGE_ROOT="${QUARANTINE_STAGE:-${XDG_CACHE_HOME:-$HOME/.cache}/cua-quarantine}"
GUEST_BASE=/home/cua/quarantine
SPACE="${QUARANTINE_SPACES%% *}"; TMO=300

die() { echo "space_quarantine: $*" >&2; exit 2; }

# ---- args
POS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --space) SPACE="${2:?--space needs a value}"; shift 2;;
    --timeout) TMO="${2:?--timeout needs seconds}"; shift 2;;
    -h|--help) sed -n '2,16p' "$0"; exit 0;;
    *) POS+=("$1"); shift;;
  esac
done
case ${#POS[@]} in
  2) TARGET="${POS[0]}"; CMD="${POS[1]}";;
  3) SPACE="${POS[0]}"; TARGET="${POS[1]}"; CMD="${POS[2]}";;
  *) die "usage: space_quarantine.sh [--space NAME] [--timeout S] TARGET \"COMMAND\"";;
esac
case " $QUARANTINE_SPACES " in *" $SPACE "*) ;; *) die "space '$SPACE' refused: only $QUARANTINE_SPACES (QUARANTINE_SPACES in egress/seats.conf)";; esac
case "$TMO" in ''|*[!0-9]*) die "timeout must be whole seconds";; esac
[ "$TMO" -ge 1 ] || die "timeout must be >= 1"
[ -n "$CMD" ] || die "empty command"

# ---- single run at a time
mkdir -p "$STAGE_ROOT" "$REPORTS"
LOCK="$STAGE_ROOT/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  old=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then die "another quarantine run is in progress (pid $old)"; fi
  rm -rf "$LOCK"; mkdir "$LOCK" || die "cannot take lock"
fi
echo $$ > "$LOCK/pid"

TS=$(date '+%Y%m%d-%H%M%S'); TS_HUMAN=$(date '+%Y-%m-%d %H:%M:%S %Z')
WORK="$STAGE_ROOT/run-$TS-$$"; mkdir -p "$WORK"
SPACE_STARTED=0
cleanup() {
  if [ "$SPACE_STARTED" = 1 ]; then "$CUA" spaces stop "$SPACE" >/dev/null 2>&1; SPACE_STARTED=0; fi
  rm -rf "$WORK" "$LOCK"
}
trap cleanup EXIT
trap 'echo "interrupted"; exit 130' INT TERM HUP

# ---- resolve target (host side only)
NOTE_EXCL=""
if printf '%s' "$TARGET" | grep -qE '^https://'; then
  URL="$TARGET"
  printf '%s' "$URL" | grep -qE '^https://[A-Za-z0-9._-]+(:[0-9]+)?/[A-Za-z0-9._~%/+-]+$' || die "git URL refused (must be a plain https URL with no credentials/query)"
  TNAME=$(basename "${URL%.git}")
  SRC="$WORK/src/$TNAME"; mkdir -p "$WORK/src"
  # no credentials: no helper, no terminal prompt, no user/system gitconfig, no hooks
  GIT_TERMINAL_PROMPT=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git -c credential.helper= -c core.hooksPath=/dev/null clone --depth 1 -q "$URL" "$SRC" 2>"$WORK/clone.err" \
    || { cat "$WORK/clone.err" >&2; die "git clone of $URL failed"; }
  KIND="git URL (cloned on the host, shallow; copied in)"
  DISPLAY_TARGET="$URL @ $(git -C "$SRC" rev-parse --short HEAD 2>/dev/null)"
else
  [ -e "$TARGET" ] || die "target not found: $TARGET"
  # follow links first, so a harmless-looking link to a key is judged by what it points at
  SRC=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$TARGET") || die "cannot resolve target"
  HOME=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HOME")
  case "$HOME/" in "${SRC%/}/"*) die "target refused (it holds your home directory): $SRC";; esac
  case "$SRC" in
    /|"$HOME"|"$HOME/.ssh"*|"$HOME/.aws"*|"$HOME/.gnupg"*|"$HOME/.config"*|"$HOME/Library"*|/etc*|/private/etc*|/Volumes)
      die "target refused (credentials/system area): $SRC";;
  esac
  TNAME=$(basename "$SRC"); KIND="local path"; DISPLAY_TARGET="$SRC"
fi
SAFE=$(printf '%s' "$TNAME" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-60); [ -n "$SAFE" ] || SAFE=target
REPORT="$REPORTS/$TS-$SPACE-$SAFE.md"

# ---- pack (secret-looking files never go in)
PK="$WORK/target.tar"
EXCL=(--exclude='.env' --exclude='.env.*' --exclude='*.pem' --exclude='*.key' --exclude='id_rsa*' --exclude='id_ed25519*' --exclude='.netrc' --exclude='.npmrc' --exclude='.pypirc' --exclude='.aws' --exclude='.ssh' --exclude='.DS_Store')
if [ -d "$SRC" ]; then
  NOTE_EXCL=$(find "$SRC" \( -name '.env' -o -name '.env.*' -o -name '*.pem' -o -name '*.key' -o -name 'id_rsa*' -o -name 'id_ed25519*' -o -name '.netrc' -o -name '.npmrc' -o -name '.pypirc' -o -name .aws -o -name .ssh \) 2>/dev/null | wc -l | tr -d ' ')
  COPYFILE_DISABLE=1 tar "${EXCL[@]}" -C "$(dirname "$SRC")" -cf "$PK" "$(basename "$SRC")" || die "tar failed"
  RUNDIR_NAME=$(basename "$SRC")
else
  mkdir -p "$WORK/single"; cp "$SRC" "$WORK/single/" || die "cannot copy target file"
  COPYFILE_DISABLE=1 tar -C "$WORK/single" -cf "$PK" . || die "tar failed"
  RUNDIR_NAME="."
fi
SZ=$(stat -f %z "$PK"); [ "$SZ" -le 209715200 ] || die "target is $((SZ/1048576)) MB packed; limit 200 MB"

# ---- VM access (same mechanism as egress/install.sh; env set up by cua-env.sh)
vm() { colima ssh -p cua -- "$@"; }

# ---- start the Space (refuse if already running; retry once for the gvisor first-start quirk)
if "$CUA" spaces ls 2>/dev/null | grep -E "^local:$SPACE " | grep -qvE '\((stopped|suspended|exited)'; then
  die "$SPACE is already running (maybe in use); stop it first or use another Space"
fi
echo "[quarantine] starting $SPACE ..."
SPACE_STARTED=1
up=$("$HERE/space_up.sh" "$SPACE" 2>&1); rc=$?
if [ $rc -ne 0 ]; then
  echo "[quarantine] first start failed ($(echo "$up" | tail -1)); retrying in 45 s"; sleep 45
  up=$("$HERE/space_up.sh" "$SPACE" 2>&1); rc=$?
fi
if [ $rc -ne 0 ]; then echo "$up" | tail -3 >&2; die "could not start $SPACE with enforced egress (stopped)"; fi
echo "$up" | grep -q 'enforced' || die "egress enforcement not confirmed (stopped)"
echo "[quarantine] $up"

SIP=$("$CUA" sandbox exec "$SPACE" -- "hostname -I" 2>/dev/null | awk '{print $1}')
[ -n "$SIP" ] || die "could not read the Space IP"

# ---- copy in
GDIR="$GUEST_BASE/run-$TS"
"$CUA" sandbox exec "$SPACE" -- "mkdir -p $GDIR" >/dev/null 2>&1 || die "mkdir in Space failed"
"$CUA" sandbox cp "$PK" "$SPACE:$GDIR/target.tar" >/dev/null 2>&1 || die "copy into Space failed"
"$CUA" sandbox exec "$SPACE" -- "cd $GDIR && mkdir -p work && tar -xf target.tar -C work && rm target.tar" >/dev/null 2>&1 || die "unpack in Space failed"
if [ "$RUNDIR_NAME" = "." ]; then RUNCWD="$GDIR/work"; else RUNCWD="$GDIR/work/$RUNDIR_NAME"; fi

# ---- run
QCMD=$(printf '%q' "$CMD")
T0=$(vm date +%s | tr -d '\r'); T0=$((T0 - 1))
HT0=$(date +%s)
echo "[quarantine] running (timeout ${TMO}s, Space IP $SIP): $CMD"
"$CUA" sandbox exec --timeout $((TMO + 30)) "$SPACE" -- "cd $RUNCWD && timeout -k 5 $TMO bash -c $QCMD 2>&1" > "$WORK/out.txt" 2>&1
EXIT=$?
HT1=$(date +%s); DUR=$((HT1 - HT0))
sleep 2
T1=$(vm date +%s | tr -d '\r'); T1=$((T1 + 1))
case $EXIT in 124) EXIT_NOTE="TIMED OUT after ${TMO}s";; 137) EXIT_NOTE="killed";; 0) EXIT_NOTE="ok";; *) EXIT_NOTE="non-zero";; esac

# ---- pull proxy + DNS logs for the window
vm sudo journalctl -u cua-egress-proxy --since "@$T0" --until "@$T1" -o cat --no-pager 2>/dev/null | tr -d '\r' > "$WORK/proxy.log"
vm sudo journalctl -u cua-egress-dns -u "cua-egress-dns@$SPACE" --since "@$T0" --until "@$T1" -o cat --no-pager 2>/dev/null | tr -d '\r' > "$WORK/dns.log"

# ---- stop the Space now (before reporting)
"$CUA" spaces stop "$SPACE" >/dev/null 2>&1; SPACE_STARTED=0
STOPPED_STATE=$("$CUA" spaces ls 2>/dev/null | grep -E "^local:$SPACE " | sed -E 's/.*(\(.*\)).*/\1/')

# ---- analyse + write report
export Q_SIP="$SIP" Q_WORK="$WORK" Q_REPORT="$REPORT" Q_TARGET="$DISPLAY_TARGET" Q_KIND="$KIND" Q_CMD="$CMD" \
  Q_SPACE="$SPACE" Q_EXIT="$EXIT" Q_EXIT_NOTE="$EXIT_NOTE" Q_DUR="$DUR" Q_TMO="$TMO" Q_TS="$TS_HUMAN" Q_EXCL="$NOTE_EXCL" Q_STOPPED="$STOPPED_STATE" Q_PKSZ="$SZ"
python3 - <<'PY'
import os, re, collections
E = os.environ; W = E["Q_WORK"]; ip = E["Q_SIP"]
def rd(n):
    try: return open(os.path.join(W, n), errors="replace").read().splitlines()
    except OSError: return []
allowed_conn = collections.Counter(); denied = collections.Counter(); fails = collections.Counter()
for l in rd("proxy.log"):
    m = re.match(r"^(ALLOW|DENY) (tls|http) (\S+) (?:sni=|host=)?(\S+)", l)
    if m:
        verb, proto, peer, host = m.groups()
        if peer != ip: continue
        host = host.lower().rstrip(".")
        (allowed_conn if verb == "ALLOW" else denied)[(host, proto)] += 1
        continue
    m = re.match(r"^FAIL (\S+):(\d+) upstream (\S+)", l)
    if m: fails[m.group(1)] += 1
# DNS: pair each "query[T] name from IP" with the next status line
dns_ok = collections.Counter(); dns_ref = collections.Counter(); qtypes = collections.defaultdict(collections.Counter)
lines = rd("dns.log"); i = 0
while i < len(lines):
    m = re.match(r"^dnsmasq\[\d+\]: query\[(\w+)\] (.+) from (\S+)$", lines[i])
    if m and m.group(3) == ip:
        qt, name = m.group(1), m.group(2).lower().rstrip(".")
        nxt = lines[i+1] if i+1 < len(lines) else ""
        qtypes[name][qt] += 1
        refused = "REFUSED" in nxt or "NXDOMAIN" in nxt
        if qt == "A":
            (dns_ref if refused else dns_ok)[name] += 1
        i += 2 if ("config" in nxt or "cached" in nxt or "forwarded" in nxt) else 1
        continue
    i += 1
# hosts reached = proxy ALLOW; blocked = proxy DENY or DNS-refused name that did not resolve
allowed_hosts = collections.OrderedDict()
for (h, p), n in sorted(allowed_conn.items(), key=lambda x: -x[1]):
    d = allowed_hosts.setdefault(h, {"conn": 0, "protos": set(), "dns": 0}); d["conn"] += n; d["protos"].add(p)
for h, n in dns_ok.items():
    allowed_hosts.setdefault(h, {"conn": 0, "protos": set(), "dns": 0})["dns"] += n
blocked = collections.OrderedDict()
for h, n in sorted(dns_ref.items(), key=lambda x: -x[1]):
    blocked.setdefault(h, {"dns": 0, "proxy": 0, "protos": set()})["dns"] += n
for (h, p), n in denied.items():
    d = blocked.setdefault(h, {"dns": 0, "proxy": 0, "protos": set()}); d["proxy"] += n; d["protos"].add(p)
bl = list(blocked.keys())
if bl:
    verdict = f"Tried to contact {len(bl)} host{'s' if len(bl)!=1 else ''} outside the allowlist: {', '.join(bl)} (all blocked)."
    if allowed_hosts: verdict += f" Also reached {len(allowed_hosts)} allowlisted host{'s' if len(allowed_hosts)!=1 else ''}: {', '.join(allowed_hosts)}."
elif allowed_hosts:
    verdict = f"Stayed inside the allowlist: reached {len(allowed_hosts)} host{'s' if len(allowed_hosts)!=1 else ''} ({', '.join(allowed_hosts)}); nothing blocked."
else:
    verdict = "Made no network contact that the proxy or DNS saw."
if E["Q_EXIT_NOTE"].startswith("TIMED"): verdict += f" The command timed out after {E['Q_TMO']}s."
out = rd("out.txt"); tail = out[-80:]
# longer than any run of backticks in the output, so the code under test can't close the block and write its own report
fence = "`" * max(3, 1 + max([len(m) for l in tail for m in re.findall(r"`+", l)] or [0]))
def esc(s): return s.replace("|", "\\|")
r = []
r.append(f"# Quarantine report: {os.path.basename(E['Q_REPORT'])[:-3]}\n")
r.append(f"**Verdict:** {verdict}\n")
r.append("| Field | Value |\n|---|---|")
r.append(f"| Target | `{E['Q_TARGET']}` ({E['Q_KIND']}) |")
r.append(f"| Command | `{esc(E['Q_CMD'])}` |")
r.append(f"| Space | {E['Q_SPACE']} (guest IP {ip}), egress allowlist enforced; state after run: {E['Q_STOPPED'] or 'unknown'} |")
r.append(f"| Started | {E['Q_TS']} |")
r.append(f"| Exit code | **{E['Q_EXIT']}** ({E['Q_EXIT_NOTE']}), {E['Q_DUR']}s, timeout {E['Q_TMO']}s |")
r.append(f"| Packed size | {int(E['Q_PKSZ'])//1024} KB; secret-looking files left out: {E['Q_EXCL'] or '0'} |\n")
r.append("## Hosts reached (allowed)\n")
if allowed_hosts:
    r.append("| Host | Connections via proxy | DNS lookups (A) |\n|---|---|---|")
    for h, d in allowed_hosts.items(): r.append(f"| {h} | {d['conn']} ({'/'.join(sorted(d['protos'])) or '-'}) | {d['dns']} |")
else: r.append("_none_")
r.append("\n## Hosts blocked\n")
if blocked:
    r.append("| Host | Blocked by | Attempts |\n|---|---|---|")
    for h, d in blocked.items():
        how = []
        if d["dns"]: how.append(f"DNS refused x{d['dns']}")
        if d["proxy"]: how.append(f"proxy DENY ({'/'.join(sorted(d['protos']))}) x{d['proxy']}")
        r.append(f"| {h} | {'; '.join(how)} | {d['dns'] + d['proxy']} |")
else: r.append("_none_")
if fails: r.append("\nUpstream connection failures after an allowed request: " + ", ".join(f"{h} x{n}" for h, n in fails.items()))
r.append(f"\n## Output (last {len(tail)} of {len(out)} lines)\n\n{fence}text")
r.extend(tail); r.append(fence + "\n")
r.append("## Raw network log for this run window\n\n```text")
pl = [l for l in rd("proxy.log") if ip in l]
dl = [re.sub(r"^dnsmasq\[\d+\]: ", "", l) for l in rd("dns.log") if ip in l or l.startswith("dnsmasq") and "config" in l]
r.append("# proxy (ALLOW/DENY peer host)"); r.extend(pl[-120:] or ["(none)"])
r.append("# filtered DNS"); r.extend(dl[-160:] or ["(none)"]); r.append("```\n")
r.append("_Limits: connections to a raw IP with no SNI/Host header are dropped by cua before the proxy and are not logged here. Domain-fronting through an allowed CDN name is not detected. The Space is memory-backed and was stopped after the run, so nothing it wrote survives._")
open(E["Q_REPORT"], "w").write("\n".join(r) + "\n")
print(verdict)
PY
echo "[quarantine] exit=$EXIT ($EXIT_NOTE), Space state: ${STOPPED_STATE:-unknown}"
echo "[quarantine] report: $REPORT"
exit 0
