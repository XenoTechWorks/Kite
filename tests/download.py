#!/usr/bin/env python3
"""How Software downloads (lib/http.zig): over HTTPS, from servers it can trust, only what the index
promised. This machine plays the server, so nothing here needs the internet.

- a package comes over HTTPS, through a redirect, as GitHub sends them;
- one whose SHA-256 isn't what the index says is thrown away, and so is one cut off halfway;
- a server no authority vouches for is refused, and so is one with another's certificate;
- a redirect from https to http is refused, and one in a circle given up;
- an `http://` server still works, and `server=` beats the kernel's command line.

    python3 tests/download.py
"""

import hashlib
import http.server
import io
import os
import ssl
import subprocess
import sys
import tarfile
import tempfile
import threading

from machine import Machine

results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {detail!r}"))


def package(name, text):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as tar:
        for path, data, mode in ((".package/info", f"Package: {name}\nTitle: {name}\nRun: {name}\n", 0o644),
                                 (".package/links", f"usr/games/{name}\n", 0o644),
                                 (f"usr/games/{name}", f"#!/bin/fresh\necho {text}\n", 0o755)):
            ti = tarfile.TarInfo(path)
            ti.size, ti.mode = len(data), mode
            tar.addfile(ti, io.BytesIO(data.encode()))
    return buf.getvalue()


packages = {n: package(n, f"hello from {n}") for n in ("good", "changed", "short", "down", "circle")}


def index(which):
    out = []
    for n, data in packages.items():
        digest = hashlib.sha256(b"something else" if n == "changed" else data).hexdigest()
        out.append(f"Package: {n}\nTitle: {n}\nCategory: Games\nVersion: 1\nSize: {len(data)}\nSHA256: {digest}\nAbout: from {which}\n")
    return "\n".join(out).encode()


class Handler(http.server.BaseHTTPRequestHandler):
    """/index; /NAME.tar.gz redirects to /files/NAME.tar.gz, which has it."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        name = self.path.rsplit("/", 1)[-1].removesuffix(".tar.gz")
        if self.path == "/index":
            return self.answer(index(self.server.name))
        if self.path.startswith("/files/") and name in packages:
            data = packages[name]
            return self.answer(data, len(data) + (1000 if name == "short" else 0))
        if name not in packages:
            return self.send_error(404)
        self.send_response(302)
        self.send_header("Location", {"down": f"http://10.0.2.2:{plain}/files/down.tar.gz",
                                      "circle": "/circle.tar.gz"}.get(name, f"/files/{name}.tar.gz"))
        self.end_headers()

    def answer(self, data, length=None):
        self.send_response(200)
        self.send_header("Content-Length", str(length or len(data)))
        self.end_headers()
        self.wfile.write(data)


def serve(name, cert=None):
    """Starts a server on a free port, with TLS if it's given a certificate. Its port."""
    s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    s.name = name
    if cert:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert + ".crt", cert + ".key")
        s.socket = context.wrap_socket(s.socket, server_side=True, do_handshake_on_connect=False)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s.server_address[1]


def certificate(folder, name, host):
    path = os.path.join(folder, name)
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", f"/CN={host}/O={name}",
                    "-keyout", path + ".key", "-out", path + ".crt"], check=True, capture_output=True)
    return path


with tempfile.TemporaryDirectory() as folder:
    trusted = certificate(folder, "trusted", "10.0.2.2")
    stranger = certificate(folder, "stranger", "10.0.2.2")
    other = certificate(folder, "other", "example.org")
    plain = serve("plain")
    ports = {"trusted": serve("trusted", trusted), "stranger": serve("stranger", stranger), "other": serve("other", other)}

    with Machine() as m:
        def use(url):
            m.run(f"mkdir -p /root/.config; echo server={url} > /root/.config/software.conf")

        # Kite trusts "trusted" and "other" from here on, beside the real authorities.
        for cert in (trusted, other):
            with open(cert + ".crt") as f:
                for line in f.read().splitlines():
                    m.run(f"echo '{line}' >> /etc/ssl/certs/ca-certificates.crt")

        use(f"https://10.0.2.2:{ports['trusted']}/")
        out = m.run("pkg available", timeout=60)
        check("the list of packages comes over HTTPS", out and "from trusted" in out, out)
        out = m.run("pkg get good", timeout=60)
        check("a package comes over HTTPS, through a redirect", out and "Installed good" in out, out)
        out = m.run("good")
        check("and it runs", out and "hello from good" in out, out)

        out = m.run("pkg get changed", timeout=60)
        check("one that isn't what the list says is refused", out and "isn't what the list of packages says" in out, out)
        out = m.run("pkg get short", timeout=60)
        check("one cut off halfway is refused", out and "the connection failed" in out, out)
        out = m.run("pkg get down", timeout=60)
        check("a redirect from https to http is refused", out and "can't download down" in out, out)
        out = m.run("pkg get circle", timeout=60)
        check("a redirect in a circle is given up", out and "can't download circle" in out, out)
        out = m.run("pkg get nothing", timeout=60)
        check("a package that isn't there is said not to be", out and "no package by that name" in out, out)
        out = m.run("ls -a /var/lib/software /var/lib/software/")
        check("and none of those left anything behind",
              out and "good" in out and not any(n in out for n in ("changed", "short", "down", "circle", ".download")), out)

        use(f"https://10.0.2.2:{ports['stranger']}/")
        out = m.run("pkg available", timeout=60)
        check("a server nobody vouches for is refused", out and "couldn't prove who it is" in out, out)
        use(f"https://10.0.2.2:{ports['other']}/")
        out = m.run("pkg available", timeout=60)
        check("a server with another's certificate is refused", out and "couldn't prove who it is" in out, out)

        use(f"http://10.0.2.2:{plain}")
        out = m.run("pkg available", timeout=60)
        check("a plain http server still works (and needn't end in /)", out and "from plain" in out, out)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
