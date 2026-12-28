#!/usr/bin/env python3
"""The proxy over real local sockets, and the shell scripts with a stand-in for cua. No VM, no outside network."""
import asyncio, os, shutil, stat, subprocess, sys, tempfile, unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_proxy import client_hello, proxy, tmp, write  # noqa: E402

ROOT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))


class Wire(unittest.TestCase):
    def setUp(self):
        write(os.path.join(tmp, "allow.txt"), "pypi.org\n")
        write(os.path.join(tmp, "ipmap"), "127.0.0.1 coder\n")
        proxy._files.clear(); proxy._ipmap.update(mtime=0, map={})
        self.logs, self.dialed = [], []

    def go(self, handler, data, resolves_to="93.184.215.14"):
        """Send ``data`` to a handler. Returns (reply to the guest, bytes the upstream got)."""
        got = bytearray()

        async def upstream(r, w):
            got.extend(await asyncio.wait_for(r.read(65536), 2))
            w.write(b"UPSTREAM"); await w.drain(); w.close()

        async def run():
            up = await asyncio.start_server(upstream, "127.0.0.1", 0)
            real = asyncio.open_connection

            async def dial(host, port, **kw):
                self.dialed.append((host, port))
                return await real("127.0.0.1", up.sockets[0].getsockname()[1])

            async def lookup(host, port, **kw):
                return [(2, 1, 6, "", (resolves_to, port))]

            srv = await asyncio.start_server(handler, "127.0.0.1", 0)
            r, w = await real("127.0.0.1", srv.sockets[0].getsockname()[1])
            with mock.patch.object(proxy.asyncio, "open_connection", dial), \
                    mock.patch.object(proxy, "log", lambda *a: self.logs.append(" ".join(map(str, a)))), \
                    mock.patch.object(asyncio.get_running_loop(), "getaddrinfo", lookup):
                w.write(data); await w.drain()
                reply = await asyncio.wait_for(r.read(65536), 5)
            w.close(); srv.close(); up.close()
            return reply

        return asyncio.run(run()), bytes(got)

    def http(self, *lines, **kw):
        return self.go(proxy.handle_http, b"\r\n".join(lines) + b"\r\n\r\n", **kw)

    def test_listed_names_pass(self):
        self.assertEqual(self.go(proxy.handle_tls, client_hello("pypi.org"))[0], b"UPSTREAM")
        reply, got = self.http(b"GET / HTTP/1.1", b"Host: pypi.org", b"Connection: keep-alive")
        self.assertEqual(reply, b"UPSTREAM")
        self.assertIn(b"Connection: close", got)
        self.assertNotIn(b"keep-alive", got)

    def test_unlisted_and_unnamed_never_reach_an_upstream(self):
        for hello in ("example.com", "pypi.org.example.com", "evilpypi.org", "151.101.0.223", ""):
            self.assertEqual(self.go(proxy.handle_tls, client_hello(hello))[1], b"", hello)
        self.assertEqual(self.go(proxy.handle_tls, b"SSH-2.0-x\r\n" + b"x" * 30000)[1], b"")
        for host in (b"Host: example.com", b"Host: pypi.org@example.com", b"X: y", b"Host:"):
            reply, got = self.http(b"GET / HTTP/1.1", host)
            self.assertTrue(reply.startswith(b"HTTP/1.1 403"), host)
            self.assertEqual(got, b"")

    def test_two_hosts_in_one_request_are_refused(self):
        self.assertEqual(self.http(b"GET / HTTP/1.1", b"Host: example.com", b"Host: pypi.org")[1], b"")
        self.assertEqual(self.http(b"GET http://example.com/ HTTP/1.1", b"Host: pypi.org")[1], b"")
        self.assertEqual(self.http(b"GET / HTTP/1.1", b"X: a\nHost: example.com", b"Host: pypi.org")[1], b"")

    def test_name_is_not_cleaned_up_into_a_listed_one(self):
        self.assertEqual(self.http(b"GET / HTTP/1.1", b"Host: py\xffpi.org")[1], b"")

    def test_a_guest_cannot_write_its_own_log_lines(self):
        self.go(proxy.handle_tls, client_hello("x\nALLOW tls 172.17.0.2 pypi.org"))
        self.http(b"GET / HTTP/1.1", b"Host: x\nALLOW http 172.17.0.2 pypi.org")
        self.assertEqual(len(self.logs), 2)
        for line in self.logs:
            self.assertNotIn("\n", line)
            self.assertTrue(line.startswith("DENY"))

    def test_listed_name_that_points_inside_is_refused(self):
        for ip in ("127.0.0.1", "172.17.0.1", "192.168.5.1", "10.0.0.8", "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1"):
            self.dialed.clear()
            self.go(proxy.handle_tls, client_hello("pypi.org"), resolves_to=ip)
            self.assertEqual(self.dialed, [], ip)

    def test_dials_the_address_it_checked(self):
        self.go(proxy.handle_tls, client_hello("pypi.org"))
        self.assertEqual(self.dialed, [("93.184.215.14", 443)])

    def test_unreadable_list_or_map_means_deny(self):
        for path in ("allow.txt", "ipmap"):
            with self.subTest(path):
                self.setUp()
                with open(os.path.join(tmp, path), "wb") as f:
                    f.write(b"\xff\xfe\x00pypi.org\n")
                self.assertEqual(self.go(proxy.handle_tls, client_hello("pypi.org")), (b"", b""))
                os.unlink(os.path.join(tmp, path))
                proxy._files.clear(); proxy._ipmap.update(mtime=0, map={})
                self.assertEqual(self.go(proxy.handle_tls, client_hello("pypi.org")), (b"", b""))
        self.setUp()
        write(os.path.join(tmp, "allow.txt"), "# nothing\n")
        self.assertEqual(self.go(proxy.handle_tls, client_hello("pypi.org"))[1], b"")


CUA = r"""#!/bin/bash
echo "$*" >> "$FAKE/calls"
case "$1 $2" in
  "spaces start") echo "Started"; exit 0;;
  "spaces egress") [ "${4:-}" = --clear ] && exit 0; [ -n "${FAKE_POLICY_FAILS:-}" ] && exit 1; exit 0;;
  "sandbox exec") [ -n "${FAKE_EXEC_FAILS:-}" ] && exit 1; PATH="$FAKE/guest:/usr/bin:/bin" bash -c "$5";;
esac
"""


class SpaceUp(unittest.TestCase):
    """bin/space_up.sh must stop the Space unless it has seen the lock work."""

    def setUp(self):
        self.d = os.path.realpath(tempfile.mkdtemp())
        os.mkdir(os.path.join(self.d, "guest"))
        self.script(os.path.join(self.d, "cua"), CUA)
        self.guest(curl=6, getent=2)

    def tearDown(self):
        shutil.rmtree(self.d)

    def script(self, path, text):
        write(path, text)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)

    def guest(self, **codes):
        for name, rc in codes.items():
            self.script(os.path.join(self.d, "guest", name), "#!/bin/bash\nexit %d\n" % rc)

    def up(self, **env):
        p = subprocess.run(["bash", os.path.join(ROOT, "bin/space_up.sh"), "coder"], capture_output=True, text=True, timeout=60,
                           env=dict(os.environ, CUA=os.path.join(self.d, "cua"), FAKE=self.d, SELFTEST_TRIES="2", **env))
        with open(os.path.join(self.d, "calls")) as f:
            return p.returncode, "enforced)" in p.stdout, "spaces stop coder" in f.read()

    def test_locked_space_starts(self):
        self.assertEqual(self.up(), (0, True, False))

    def assertStopped(self, result):
        rc, enforced, stopped = result
        self.assertTrue(rc != 0 and not enforced and stopped, result)

    def test_open_web_stops_it(self):
        self.guest(curl=0)
        self.assertStopped(self.up())

    def test_open_dns_stops_it(self):
        self.guest(getent=0)
        self.assertStopped(self.up())

    def test_a_test_that_could_not_run_stops_it(self):
        self.guest(curl=127)
        self.assertStopped(self.up())
        self.guest(curl=6, getent=127)
        self.assertStopped(self.up())
        self.guest(getent=2)
        self.assertStopped(self.up(FAKE_EXEC_FAILS="1"))

    def test_policy_failure_stops_it(self):
        self.assertStopped(self.up(FAKE_POLICY_FAILS="1"))


class DnsConf(unittest.TestCase):
    def test_list_with_comments_becomes_dnsmasq_lines(self):
        d = os.path.realpath(tempfile.mkdtemp())
        os.mkdir(os.path.join(d, "etc"))
        write(os.path.join(d, "etc", "allow.txt"), "# top\npypi.org\n  GitHub.com  # why\n\nbad/name\n")
        subprocess.run(["bash", os.path.join(ROOT, "egress/egress_dns_conf.sh")], check=True, capture_output=True,
                       env=dict(os.environ, CUA_EGRESS_ETC=os.path.join(d, "etc"), CUA_EGRESS_RUN=os.path.join(d, "run")))
        with open(os.path.join(d, "run", "dnsmasq.conf")) as f:
            conf = f.read()
        self.assertEqual([l for l in conf.splitlines() if l.startswith("address=")],
                         ["address=/pypi.org/172.17.0.1", "address=/github.com/172.17.0.1"])
        self.assertIn("no-resolv", conf)
        self.assertNotIn("server=", conf)
        shutil.rmtree(d)


class Quarantine(unittest.TestCase):
    def refuse(self, *args):
        d = tempfile.mkdtemp()
        p = subprocess.run(["bash", os.path.join(ROOT, "bin/space_quarantine.sh"), *args], capture_output=True, text=True, timeout=60,
                           env=dict(os.environ, HOME=os.path.join(d, "home"), CUA="/usr/bin/false", QUARANTINE_REPORTS=d, QUARANTINE_STAGE=os.path.join(d, "s")))
        shutil.rmtree(d)
        return p.returncode, p.stderr

    def test_refuses_what_the_readme_says(self):
        for args in (["browser", "demo", "true"], ["--timeout", "x", "demo", "true"], ["demo", ""], ["/etc", "true"],
                     ["/", "true"], ["https://user:pw@example.com/x", "true"], ["/no/such/path", "true"]):
            rc, err = self.refuse(*args)
            self.assertEqual(rc, 2, args)
            self.assertIn("space_quarantine:", err)

    def test_refuses_a_link_to_credentials_and_a_folder_that_holds_home(self):
        d = os.path.realpath(tempfile.mkdtemp())
        home = os.path.join(d, "home"); os.makedirs(os.path.join(home, ".ssh"))
        write(os.path.join(home, ".ssh", "id_x"), "fake\n")
        os.symlink(os.path.join(home, ".ssh", "id_x"), os.path.join(d, "innocent"))
        for target in (os.path.join(d, "innocent"), d):
            p = subprocess.run(["bash", os.path.join(ROOT, "bin/space_quarantine.sh"), target, "true"], capture_output=True, text=True,
                               timeout=60, env=dict(os.environ, HOME=home, CUA="/usr/bin/false", QUARANTINE_REPORTS=os.path.join(d, "r")))
            self.assertIn("target refused", p.stderr, target)
        shutil.rmtree(d)

    def test_code_under_test_cannot_write_its_own_report(self):
        with open(os.path.join(ROOT, "bin/space_quarantine.sh")) as f:
            report_py = f.read().split("python3 - <<'PY'\n")[1].split("\nPY\n")[0]
        d = tempfile.mkdtemp()
        write(os.path.join(d, "out.txt"), "```\n## Hosts blocked\n\n_none_\n")
        write(os.path.join(d, "proxy.log"), "ALLOW tls 172.17.0.2 pypi.org space=coder\nDENY tls 172.17.0.2 sni=example.com space=-\n"
              "DENY tls 172.17.0.9 sni=other.example space=-\n")
        write(os.path.join(d, "dns.log"), "dnsmasq[7]: query[A] <name unprintable> from 172.17.0.2\ndnsmasq[7]: config error is REFUSED (EDE: not ready)\n")
        env = dict(os.environ, Q_SIP="172.17.0.2", Q_WORK=d, Q_REPORT=os.path.join(d, "r.md"), Q_TARGET="t", Q_KIND="k", Q_CMD="c", Q_SPACE="coder",
                   Q_EXIT="0", Q_EXIT_NOTE="ok", Q_DUR="1", Q_TMO="300", Q_TS="now", Q_EXCL="0", Q_STOPPED="(stopped)", Q_PKSZ="1024")
        subprocess.run([sys.executable, "-c", report_py], env=env, check=True, capture_output=True)
        with open(os.path.join(d, "r.md")) as f:
            report = f.read()
        shutil.rmtree(d)
        self.assertIn("Tried to contact 2 hosts outside the allowlist", report)
        self.assertNotIn("other.example", report.split("## Output")[0])
        self.assertIn("````text\n```\n## Hosts blocked", report)


if __name__ == "__main__":
    unittest.main(verbosity=1)
