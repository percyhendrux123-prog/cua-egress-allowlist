#!/usr/bin/env python3
"""cua-egress transparent allowlist proxy (runs in the Cua Spaces VM, not on the Mac).

Seat Spaces (those with a `cua spaces egress` policy) can reach only 172.17.0.1 (cua's own rule)
plus DNS. The filtered DNS (cua-egress-dns) answers 172.17.0.1 for allowlisted names and REFUSES
everything else, so allowed sites land here: port 80 = plain HTTP (checks the Host header), port 443 =
TLS (checks the SNI in the ClientHello). The upstream connection is made BY NAME from this proxy, never
to an IP the guest chose, so a guest cannot reach a blocked site by IP or by lying in DNS. A listed name that
resolves to a private, loopback or link-local address is refused too.
Allowlist: /etc/cua-egress/allow.txt (exact hostnames, one per line, # comments) for the default (code) seats. Spaces with
their own file /etc/cua-egress/allow.d/SPACE.txt use that instead. Which Space a guest IP belongs to comes from
/run/cua-egress/ipmap ("IP SPACE" lines, written by egress_sync.sh from docker); an IP not in the map is denied.
Lists are re-read live.
stdlib only.
"""
import asyncio, ipaddress, os, re, socket, struct

ALLOW_FILE = os.environ.get("CUA_EGRESS_ALLOW", "/etc/cua-egress/allow.txt")
BIND = os.environ.get("CUA_EGRESS_BIND", "172.17.0.1")
HTTP_PORT, TLS_PORT = 80, 443
IDLE = 600

ALLOW_DIR = os.environ.get("CUA_EGRESS_ALLOW_DIR", "/etc/cua-egress/allow.d")
IPMAP = os.environ.get("CUA_EGRESS_IPMAP", "/run/cua-egress/ipmap")

# What a hostname may look like. Anything else is refused, and never printed raw into the log.
NAME = re.compile(r"(?=.{1,253}\.?\Z)[a-z0-9_]([a-z0-9_-]{0,62})(\.[a-z0-9_]([a-z0-9_-]{0,62}))*\.?\Z")

_files = {}   # path -> (mtime, frozenset of hosts)
_ipmap = {"mtime": 0, "map": {}}


def load(path):
    """Hosts in an allowlist file; None when the file does not exist."""
    try:
        m = os.stat(path).st_mtime
    except OSError:
        _files.pop(path, None)
        return None
    c = _files.get(path)
    if c is None or c[0] != m:
        hosts = set()
        for line in open(path):
            line = line.split("#", 1)[0].strip().lower().rstrip(".")
            if line:
                hosts.add(line)
        c = _files[path] = (m, frozenset(hosts))
    return c[1]


def space_of(ip):
    try:
        m = os.stat(IPMAP).st_mtime
        if m != _ipmap["mtime"]:
            mp = {}
            for line in open(IPMAP):
                f = line.split()
                if len(f) >= 2:
                    mp[f[0]] = f[1]
            _ipmap.update(mtime=m, map=mp)
    except OSError:
        return None
    return _ipmap["map"].get(ip)


def allowed(host, peer):
    """(ok, space). Unknown guest IP, or a list or map that is missing or can't be read = deny (fail closed)."""
    try:
        return _allowed(host, peer)
    except (OSError, ValueError) as e:
        log(f"DENY {peer}: cannot read the allowlist or the guest map ({type(e).__name__})")
        return False, None


def _allowed(host, peer):
    sp = space_of(peer)
    if sp is None or "/" in sp:
        return False, sp
    hosts = load(os.path.join(ALLOW_DIR, sp + ".txt"))
    if hosts is None:
        hosts = load(ALLOW_FILE)
    if hosts is None:
        return False, sp
    return host.lower().rstrip(".") in hosts, sp


def log(*a):
    print(*a, flush=True)


async def pipe(r, w):
    try:
        while True:
            data = await asyncio.wait_for(r.read(65536), IDLE)
            if not data:
                break
            w.write(data)
            await w.drain()
    except Exception:
        pass
    finally:
        try:
            w.close()
        except Exception:
            pass


def shown(host):
    """The name for the log. A guest picks it, so anything odd is quoted: it can't start a new line."""
    return host if host is None or NAME.match(host) else ascii(host[:80]).replace(" ", "_")


async def public_ip(host, port):
    """The first public IPv4 address of a listed name. The caller dials this address, not the name again."""
    infos = await asyncio.get_running_loop().getaddrinfo(host, port, family=socket.AF_INET, type=socket.SOCK_STREAM)
    for info in infos:
        ip = ipaddress.ip_address(info[4][0])
        if ip.is_global and not ip.is_multicast:
            return str(ip)
    raise PermissionError("no public address")


async def splice(cr, cw, host, port, first):
    try:
        ip = await asyncio.wait_for(public_ip(host, port), 10)
        ur, uw = await asyncio.wait_for(asyncio.open_connection(ip, port, family=socket.AF_INET), 15)
    except Exception as e:
        log(f"FAIL {host}:{port} upstream {type(e).__name__}")
        cw.close()
        return
    uw.write(first)
    await uw.drain()
    await asyncio.gather(pipe(cr, uw), pipe(ur, cw))


def parse_sni(rec):
    """rec = full first TLS record. Returns SNI hostname or None."""
    try:
        if rec[0] != 22 or rec[5] != 1:
            return None
        p = 5 + 4 + 2 + 32  # record hdr, handshake hdr, version, random
        p += 1 + rec[p]  # session id
        p += 2 + struct.unpack(">H", rec[p:p + 2])[0]  # cipher suites
        p += 1 + rec[p]  # compression
        end = p + 2 + struct.unpack(">H", rec[p:p + 2])[0]
        p += 2
        while p + 4 <= end:
            t, l = struct.unpack(">HH", rec[p:p + 4])
            p += 4
            if t == 0:  # server_name
                q = p + 2
                while q + 3 <= p + l:
                    nt, nl = rec[q], struct.unpack(">H", rec[q + 1:q + 3])[0]
                    if nt == 0:
                        return rec[q + 3:q + 3 + nl].decode("latin-1").lower()
                    q += 3 + nl
            p += l
    except Exception:
        return None
    return None


async def handle_tls(cr, cw):
    peer = cw.get_extra_info("peername", ("?",))[0]
    try:
        hdr = await asyncio.wait_for(cr.readexactly(5), 10)
        n = struct.unpack(">H", hdr[3:5])[0]
        rec = hdr + await asyncio.wait_for(cr.readexactly(n), 10)
    except Exception:
        cw.close()
        return
    sni = parse_sni(rec)
    ok, sp = allowed(sni, peer) if sni and NAME.match(sni) else (False, "-")
    if not ok:
        log(f"DENY tls {peer} sni={shown(sni)} space={sp}")
        cw.close()
        return
    log(f"ALLOW tls {peer} {sni} space={sp}")
    await splice(cr, cw, sni, 443, rec)


async def handle_http(cr, cw):
    peer = cw.get_extra_info("peername", ("?",))[0]
    try:
        buf = b""
        while b"\r\n\r\n" not in buf and len(buf) < 65536:
            chunk = await asyncio.wait_for(cr.read(8192), 10)
            if not chunk:
                break
            buf += chunk
        head, sep, body = buf.partition(b"\r\n\r\n")
        lines = head.split(b"\r\n")
        host, hosts = None, 0
        keep = [lines[0]]
        target = lines[0].split(b" ")[1] if lines[0].count(b" ") == 2 else b""
        clean = target.startswith((b"/", b"*")) and b"\n" not in head.replace(b"\r\n", b"") and b"\r" not in head.replace(b"\r\n", b"")
        for ln in lines[1:]:
            k = ln.split(b":", 1)[0].strip().lower()
            if k == b"host":
                host = ln.split(b":", 1)[1].strip().decode("latin-1").lower().split(":")[0]
                hosts += 1
            if k in (b"connection", b"proxy-connection", b"upgrade"):
                continue  # one request per connection so a later Host cannot dodge the check
            keep.append(ln)
        keep.append(b"Connection: close")
        # One Host header and a plain path: two names in one request could mean one to us and another upstream.
        ok, sp = allowed(host, peer) if (sep and clean and hosts == 1 and NAME.match(host)) else (False, "-")
        if not ok:
            log(f"DENY http {peer} host={shown(host)} space={sp}")
            cw.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 28\r\nConnection: close\r\n\r\nblocked by cua-egress policy")
            await cw.drain()
            cw.close()
            return
        log(f"ALLOW http {peer} {host} space={sp}")
        await splice(cr, cw, host, 80, b"\r\n".join(keep) + b"\r\n\r\n" + body)
    except Exception:
        try:
            cw.close()
        except Exception:
            pass


async def serve(handler, port):
    while True:  # docker0 may not have its address yet at boot
        try:
            return await asyncio.start_server(handler, BIND, port, backlog=256)
        except OSError as e:
            log(f"bind {BIND}:{port} failed ({e}); retry in 3s")
            await asyncio.sleep(3)


async def main():
    s1 = await serve(handle_http, HTTP_PORT)
    s2 = await serve(handle_tls, TLS_PORT)
    log(f"cua-egress proxy up on {BIND}:{HTTP_PORT}/{TLS_PORT}, allowlist {ALLOW_FILE} + {ALLOW_DIR}/SPACE.txt")
    await asyncio.gather(s1.serve_forever(), s2.serve_forever())


if __name__ == "__main__":
    asyncio.run(main())
