#!/usr/bin/env python3
"""Offline checks of egress_proxy.py: SNI parsing and the per-Space allowlist choice. No VM, no network."""
import importlib.util, os, struct, sys, tempfile, unittest

tmp = tempfile.mkdtemp()
os.makedirs(os.path.join(tmp, "allow.d"))
os.environ.update(
    CUA_EGRESS_ALLOW=os.path.join(tmp, "allow.txt"),
    CUA_EGRESS_ALLOW_DIR=os.path.join(tmp, "allow.d"),
    CUA_EGRESS_IPMAP=os.path.join(tmp, "ipmap"),
)
spec = importlib.util.spec_from_file_location(
    "egress_proxy", os.path.join(os.path.dirname(__file__), "..", "egress", "egress_proxy.py"))
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)


def client_hello(name):
    """A minimal TLS ClientHello record carrying one server_name extension."""
    n = name.encode()
    sni = b"\x00" + struct.pack(">H", len(n)) + n
    sni = struct.pack(">H", len(sni)) + sni
    ext = struct.pack(">HH", 0, len(sni)) + sni
    body = (b"\x03\x03" + b"\x00" * 32 + b"\x00"          # version, random, empty session id
            + struct.pack(">H", 2) + b"\x13\x01"            # one cipher suite
            + b"\x01\x00"                                   # null compression
            + struct.pack(">H", len(ext)) + ext)
    hs = b"\x01" + len(body).to_bytes(3, "big") + body
    return b"\x16\x03\x01" + struct.pack(">H", len(hs)) + hs


def write(path, text):
    with open(path, "w") as f:
        f.write(text)


class Tests(unittest.TestCase):
    def test_sni(self):
        self.assertEqual(proxy.parse_sni(client_hello("PyPI.org")), "pypi.org")
        self.assertIsNone(proxy.parse_sni(b"GET / HTTP/1.1\r\n\r\n"))
        self.assertIsNone(proxy.parse_sni(b"\x16\x03\x01\x00"))

    def test_allowlists(self):
        write(os.path.join(tmp, "allow.txt"), "# default\npypi.org\ngithub.com  # comment\n")
        write(os.path.join(tmp, "allow.d", "browser.txt"), "example.com\n")
        write(os.path.join(tmp, "ipmap"), "10.0.0.2 coder\n10.0.0.3 browser\n10.0.0.4 ../evil\n")
        self.assertEqual(proxy.allowed("pypi.org", "10.0.0.2"), (True, "coder"))
        self.assertEqual(proxy.allowed("github.com", "10.0.0.2"), (True, "coder"))
        self.assertEqual(proxy.allowed("api.github.com", "10.0.0.2"), (False, "coder"))   # exact names only
        self.assertEqual(proxy.allowed("example.com", "10.0.0.2"), (False, "coder"))
        self.assertEqual(proxy.allowed("example.com", "10.0.0.3"), (True, "browser"))     # own list
        self.assertEqual(proxy.allowed("pypi.org", "10.0.0.3"), (False, "browser"))
        self.assertEqual(proxy.allowed("pypi.org", "10.9.9.9"), (False, None))            # unknown IP: deny
        self.assertFalse(proxy.allowed("pypi.org", "10.0.0.4")[0])                        # bad Space name: deny


if __name__ == "__main__":
    unittest.main(verbosity=2)
