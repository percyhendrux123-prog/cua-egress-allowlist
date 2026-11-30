# demo

`probe.sh` is a harmless quarantine target. It makes four small network probes and installs nothing from the network:

1. `curl https://example.com` (blocked by the default list)
2. `curl https://pypi.org/simple/six/` (allowed)
3. a DNS lookup of `unlisted-test.example.net` (refused)
4. `pip download six` (allowed: pypi.org and files.pythonhosted.org)

Run it from the repo root:

```sh
bin/space_quarantine.sh coder demo "bash probe.sh"
```

The Space image needs `pip`. If you changed `egress/allow.txt`, results differ accordingly.
