# Changelog

## 0.2.0

- `space_up.sh` checks that DNS is filtered as well as the web, and treats a self-test that could not run as a failure.
- The proxy refuses a request with two hosts, a name with odd characters, and a listed name that points at a private address.
- A Space can't write its own lines into the proxy log or its own sections into the report.
- The report includes DNS lookups from a Space with its own list, and names dnsmasq can't print.
- The quarantine script follows links before it checks a target, and refuses a folder that holds your home.
- A list entry with a trailing comment works in DNS too. A failed nftables update is retried.
- An allowlist that can't be read means deny. It used to leave the connection hanging.

Re-run `egress/install.sh install` to update the VM.

## 0.1.0

- First version.
