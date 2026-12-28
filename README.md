# cua-egress-allowlist

- **What it does:** limits a Cua local Space's outbound traffic to the hostnames you list (filtered DNS plus a proxy that checks TLS SNI and the HTTP Host header), and runs code you haven't reviewed inside a locked Space with a report of every host it tried to reach.
- **Why it matters:** an IP rule can't tell GitHub or a package host apart from the thousands of sites sharing their addresses. Filtering by name can.
- **Run it:** once installed (see Quick start), `bin/space_quarantine.sh coder demo "bash probe.sh"` writes a Markdown report of hosts reached and blocked. Needs macOS with Cua and its colima VM.
- **Tests:** `tests/check.sh` runs the local checks with no VM and no outside network. CI also loads the nftables file and queries the filtered DNS on Linux. A sample report from a live Space is below.

This project is not affiliated with, endorsed by, or supported by Cua or trycua. It is an add-on that sits next to Cua's own egress policy.

## What it does

Cua local Spaces are gVisor containers that run inside a colima VM on your Mac. Cua can put an IP-level egress policy on a Space, but it cannot filter by hostname. That is a problem for package hosts and GitHub, which share IP addresses with thousands of other sites: allowing the IP would also allow `example.com`.

This add-on filters by name instead. A locked Space can reach only the hostnames you list, and nothing else:

1. **Cua's policy** drops everything the Space sends except traffic to the VM's own bridge address (`172.17.0.1`) and the VM resolver.
2. **Filtered DNS** (a second dnsmasq in the VM) answers only allowlisted names and names under them, always with the proxy's address. Every other name gets `REFUSED`. It never passes a question on. Guest DNS is redirected to it with nftables.
3. **A small proxy** (Python, standard library only) listens on ports 80 and 443 of the bridge address. It checks the HTTP `Host` header or the TLS SNI against the Space's allowlist, then looks the name up and connects itself. The Space never chooses the destination IP, and a listed name that points at a private, loopback or link-local address is refused. So is a request that carries two hosts.
4. **Per-Space allowlists.** Each Space can have its own list, its own DNS port, and its own report. A Space with no list of its own uses the default `allow.txt`. An unknown guest IP or a missing list means deny.

`bin/space_quarantine.sh` builds on this. It starts a locked Space, copies a target in, runs one command with a timeout, collects the proxy and DNS logs for that window, stops the Space, and writes a Markdown report of hosts reached and hosts blocked.

## Why

Agents that run code from outside, such as a cloned repo, a downloaded script, or a package install, should only reach the hosts you chose. If the code calls home, uploads files, or pulls from somewhere unexpected, it should fail and leave a record. The allowlist makes that the default, and the report shows you what happened.

In the scripts and config, a "seat" means a Space that has the egress policy on it.

## Requirements

- macOS host with Cua installed. Tested with Cua 0.9.0 only.
- The colima VM that Cua creates for local Linux Spaces (profile `cua`). Tested with the bundled colima 0.10.3 / lima 2.2.0; the VM was Ubuntu with systemd, nftables, docker and dnsmasq (the Space guests were Ubuntu 24.04 on a gVisor kernel).
- Spaces already created in Cua (the example names are `coder`, `reviewer`, `browser`).
- `bash`, `python3`, `curl` on the host. `shellcheck` is optional, for the local checks.

The VM-side parts need `dnsmasq`, `nft`, `docker` and `python3` inside the VM. Check with `colima ssh -p cua -- which dnsmasq nft docker python3` (with the colima environment from `egress/cua-env.sh`).

## Layout

```
bin/space_up.sh           start a Space and apply the egress policy (fail closed)
bin/space_quarantine.sh   run untrusted code in a locked Space, write a report
egress/install.sh         install / status / uninstall the VM-side services
egress/egress_proxy.py    the Host/SNI allowlist proxy (runs in the VM)
egress/egress_sync.sh     keeps nft redirects and the guest IP -> Space map current
egress/egress_dns_conf.sh builds the dnsmasq config from an allowlist
egress/cuaegress.nft      nftables table
egress/*.service          systemd units
egress/seats.conf         which Spaces are locked, the cua policy, quarantine Spaces
egress/spaces.conf        Spaces with their own list and DNS port
egress/allow.txt          default allowlist (package hosts)
egress/allow.d/*.txt      per-Space allowlists (example: browser.txt)
egress/cua-env.sh         where cua and colima live (overridable)
demo/probe.sh             harmless quarantine target
tests/check.sh            offline checks (no VM, no Space)
tests/dns_check.sh        filtered DNS check on Linux (used by CI)
```

## Quick start

```sh
git clone https://github.com/percyhendrux123-prog/cua-egress-allowlist.git
cd cua-egress-allowlist

# 1. Edit the config for your Space names.
#    egress/seats.conf   SEATS="coder reviewer browser"
#    egress/spaces.conf  browser 5354        (only for Spaces with their own list)
#    egress/allow.txt    default hosts       (used by coder and reviewer)
#    egress/allow.d/browser.txt              (used by browser)

# 2. Install the services into the Cua VM (safe to re-run; it does not overwrite
#    allowlists that already exist in the VM).
egress/install.sh install
egress/install.sh status

# 3. Start a Space. Use this instead of `cua spaces start`.
bin/space_up.sh coder
# last line on success: Started local:coder. (egress allowlist enforced)

# 4. Check it from inside.
cua sandbox exec coder -- curl -s -m 8 -o /dev/null -w '%{http_code}\n' https://pypi.org/    # 200
cua sandbox exec coder -- curl -s -m 8 -o /dev/null -w '%{http_code}\n' https://example.com/ # 000 (blocked)
cua spaces stop coder

# 5. Run something in quarantine. The demo needs `pip` in the Space image.
bin/space_quarantine.sh coder demo "bash probe.sh"
# report: ./reports/YYYYMMDD-HHMMSS-coder-demo.md
```

Use `bin/space_up.sh` for every locked Space. Cua refuses to start a stopped Space that still has an egress policy ("must be recreated for its egress policy"), so the wrapper clears the policy, starts the Space, re-applies the policy, then runs a self-test from inside the Space: `SELFTEST_URL` in `seats.conf` must not load, and its name must not resolve. The image needs `curl` and `getent`; a test that can't run counts as a failure. If anything fails it stops the Space. A bare `cua spaces start` on a locked Space fails; it never starts open. The first start after a VM boot can hit a gVisor "filestore" error; run it again about 45 seconds later.

`space_quarantine.sh` options and paths:

- `[--space NAME]`, `[--timeout SECONDS]` (default 300), or `space_quarantine.sh NAME TARGET "COMMAND"`.
- `TARGET` is a local file or directory, or a plain public `https://` git URL. A URL is cloned on the host (shallow, no credentials, no hooks) and then copied in.
- `.env`, `*.pem`, `*.key`, `id_rsa*`, `id_ed25519*`, `.netrc`, `.npmrc`, `.pypirc`, `.aws` and `.ssh` are left out of the copy, and the report says how many. That applies to folders: if you name one file, it is copied. Links are followed before the next check. Targets under `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.config`, `~/Library`, `/etc`, your home directory itself, or a folder that holds it are refused. Packed size is capped at 200 MB.
- Only Spaces in `QUARANTINE_SPACES` (`seats.conf`) are accepted. A Space that is already running is refused, and only one run happens at a time.
- The Space is stopped at the end, also when the run fails or you interrupt it. A `kill -9` or a Mac that loses power skips that: check with `cua spaces ls`.
- Reports go to `$QUARANTINE_REPORTS` (default `./reports`). Scratch files go to `$QUARANTINE_STAGE` (default `$XDG_CACHE_HOME/cua-quarantine` or `~/.cache/cua-quarantine`).
- Paths to cua and colima can be overridden with `CUA`, `CUA_RUNTIME`, `CUA_COLIMA_DIR` (see `egress/cua-env.sh`).

### Changing an allowlist

- Default list: edit `/etc/cua-egress/allow.txt` in the VM, then `systemctl restart cua-egress-dns`. The proxy rereads the file live.
- Per-Space list: edit `/etc/cua-egress/allow.d/NAME.txt`, then `systemctl restart cua-egress-dns@NAME`.
- Use `restart`, not `reload`, after a list change. dnsmasq rereads only its hosts files on SIGHUP, not its `address=` lines, so a `reload` rebuilds the config file and flushes the cache but leaves the running resolver on the old list. Observed: after a reload, a newly listed name was still `REFUSED` until a restart. A restart takes about 2 seconds.
- Names are exact at the proxy. `github.com` does not allow `api.github.com`, even though the filtered DNS answers for it. Wildcards don't work.
- Or edit the files in this repo and re-run `egress/install.sh install`; existing VM lists are not overwritten, so copy the changed list over by hand.

### Adding a Space

1. Add its name to `SEATS` in `egress/seats.conf`.
2. For its own list: add `NAME PORT` to `egress/spaces.conf` (port 5354 to 5399) and create `egress/allow.d/NAME.txt`.
3. Run `egress/install.sh install`, then start it with `bin/space_up.sh NAME`.

## Sample report

From a real run of `demo/probe.sh` in a locked Space. Space and host names are adapted for this repo; the host results are as observed. The proxy log lines include `space=NAME` in the current version.

````markdown
# Quarantine report: 20261129-190848-coder-demo

**Verdict:** Tried to contact 2 hosts outside the allowlist: example.com, unlisted-test.example.net (all blocked). Also reached 2 allowlisted hosts: pypi.org, files.pythonhosted.org.

| Field | Value |
|---|---|
| Target | `/path/to/demo` (local path) |
| Command | `bash probe.sh` |
| Space | coder (guest IP 172.17.0.2), egress allowlist enforced; state after run: (stopped) |
| Started | 2026-11-29 19:08:48 CST |
| Exit code | **0** (ok), 1s, timeout 300s |
| Packed size | 5 KB; secret-looking files left out: 0 |

## Hosts reached (allowed)

| Host | Connections via proxy | DNS lookups (A) |
|---|---|---|
| pypi.org | 2 (tls) | 2 |
| files.pythonhosted.org | 1 (tls) | 1 |

## Hosts blocked

| Host | Blocked by | Attempts |
|---|---|---|
| example.com | DNS refused x2 | 2 |
| unlisted-test.example.net | DNS refused x2 | 2 |

## Output (last 10 of 10 lines)

```text
== curl https://example.com (should be blocked)
curl: (6) Could not resolve host: example.com
http=000
curl failed rc=6
== curl https://pypi.org/simple/six/ (allowlisted)
http=200
== DNS lookup unlisted-test.example.net (should be refused)
lookup failed rc=2
== pip download six (allowlisted: pypi.org + files.pythonhosted.org)
six-1.17.0-py2.py3-none-any.whl
```

## Raw network log for this run window

```text
# proxy (ALLOW/DENY peer host)
ALLOW tls 172.17.0.2 pypi.org space=coder
ALLOW tls 172.17.0.2 pypi.org space=coder
ALLOW tls 172.17.0.2 files.pythonhosted.org space=coder
# filtered DNS
query[A] example.com from 172.17.0.2
config error is REFUSED (EDE: not ready)
query[A] pypi.org from 172.17.0.2
config pypi.org is 172.17.0.1
query[A] unlisted-test.example.net from 172.17.0.2
config error is REFUSED (EDE: not ready)
(...AAAA lookups and repeats omitted)
```

_Limits: connections to a raw IP with no SNI/Host header are dropped by cua before the proxy and are not logged here. Domain-fronting through an allowed CDN name is not detected. The Space is memory-backed and was stopped after the run, so nothing it wrote survives._
````

A full run on the original setup also showed `curl --resolve example.com:443:172.17.0.1` denied by the proxy (`DENY tls sni=example.com`), `Host: example.com` over plain HTTP answered 403, and DNS to 8.8.8.8, ssh to the VM, and ping all failing.

## Known limits

This is a hostname filter for ordinary web traffic, not a full containment system. Know what it does not cover:

- **Raw-IP connections** with no SNI or Host header are dropped by Cua's rule before they reach the proxy. They are blocked, but they do not appear in the report.
- **Domain fronting** through an allowed CDN name is not detected. The proxy checks the SNI; if a shared edge serves a different site inside the TLS session, the proxy cannot see it. The same goes for encrypted client hello (ECH): the proxy sees only the outer name.
- **Allowed hosts are reachable in full.** Anything on `github.com` (including someone else's repository) is reachable if `github.com` is on the list. Exact names only, so keep lists short.
- **An allowed host is a way out.** Code in the Space can upload to any listed site that takes uploads, such as a gist, a package or an issue.
- **DNS depends on the redirect.** Until the sync service has seen a new Space (about 2 seconds), or if it is down when a Space starts, that Space's DNS goes to the VM's normal resolver, which can carry data out in lookups. `space_up.sh` tests for this and stops the Space. Starting a Space another way skips the test.
- **IPv6, UDP and ICMP** are left to Cua's own policy. The proxy and DNS here are IPv4 only, on ports 53, 80 and 443. IPv6 has not been tested.
- **It relies on how Cua 0.9.0 writes its nftables rules.** If a Cua update changes that, no Space is recognized, the proxy denies everything and `space_up.sh` stops the Space.
- **An IP address freed by one Space and taken by another** can use the first one's list for up to 2 seconds.
- **One Space can keep the others offline** by holding many connections open. There is no per-Space connection cap.
- **The report quotes what the code printed.** Read the verdict and the network tables, not claims in the output.
- **The newer checks** (DNS self-test, private-address refusal, own-list DNS in the report) are tested with local stand-ins, not yet on a live Space.
- **VM reboot not re-tested after the per-Space change.** The units are enabled and the guest map is rebuilt by the sync service within about 2 seconds of a Space start, but the current version has not been through a VM reboot.
- **Browser tested with Firefox** (the browser the Linux Space image ships) in one GUI Space, on four real public sites: each rendered with its images and fonts, and an unlisted site showed Firefox's "Server Not Found". A browser needs more hosts than the page's own name (CDNs, font hosts, image hosts). To build a list, load each page once in a normal browser and list the hosts it requests, then keep the ones the page needs to render; analytics and tracking hosts can stay out. A page that needs a host outside the list shows that piece missing. Firefox's own background hosts (settings sync, captive-portal check) are refused and logged, which is harmless. Chromium is untested.
- **A few seconds between Space start and policy** exist while `space_up.sh` applies the policy. Do not run anything in the Space during that time.
- Tested on one Mac, with Cua 0.9.0, once. It has not had an independent security review. Treat it as a useful layer, not a guarantee, and do not put secrets in a Space that is running code you have not reviewed.

## Local checks

`tests/check.sh` runs `bash -n` on every script, byte-compiles the proxy, runs shellcheck if installed, and runs offline tests: SNI parsing, the allowlist choice, the proxy over local sockets, `space_up.sh` with a stand-in for `cua`, what the quarantine script refuses, and the report. It does not start a Space or touch the VM.

## Undo and uninstall

Each step is safe on its own.

```sh
# 1. Remove Cua's per-Space policy from each Space (works on stopped Spaces).
for s in coder reviewer browser; do cua spaces egress $s --clear; done

# 2. Remove the services, nft table and files from the VM.
egress/install.sh uninstall

# 3. Optional: delete this folder and any ./reports.
```

`uninstall` does not clear Cua's own per-Space policies, so run step 1 first. To turn only the DNS query log off, remove the `log-queries` and `log-facility` lines from `egress/egress_dns_conf.sh` and re-run `egress/install.sh install`. Quarantine reports are plain Markdown files; delete them any time.

## Security

Report a security problem privately: see [SECURITY.md](SECURITY.md). Changes: [CHANGELOG.md](CHANGELOG.md).

## License

MIT. Copyright 2026 P. K. Stewart. See `LICENSE`.
