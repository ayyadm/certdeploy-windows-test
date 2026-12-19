"""Answers certdeploy as https://ssl.redbit.net does, with the test's own certificates.

    api.py FOLDER PORT [PROXY_PORT]

With PROXY_PORT, it also answers as https://api.certdeploy.test, which only a proxy on that port can reach: no DNS server
knows the name. That needs the certificate 900-1 in the folder.

FOLDER is the one certificates.py filled. Each request reads state.json in it, so the test can change what's current:

    {"token": "ck_deploy_...", "certificates": {"101": "101-1", "102": "102-1"}}

Every request goes into requests.log, without its token.
"""

import json
import os
import re
import select
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

FOLDER = Path(sys.argv[1]).resolve()
PORT = int(sys.argv[2])


class Refused(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def make_pfx(version, details, password):
    """OpenSSL's own defaults, as the real service has them: AES-256, and each version's key under its own name."""
    name = f"{details['names'][0]} until {details['not_after']} ({details['serial'][-8:]})"
    with tempfile.TemporaryDirectory() as temporary:
        pfx = Path(temporary) / "certificate.pfx"
        subprocess.run(
            [os.environ.get("OPENSSL", "openssl"), "pkcs12", "-export", "-in", f"{version}.pem", "-inkey", f"{version}.key",
             "-certfile", "chain.pem", "-name", name, "-passout", "env:PFX_PASSWORD", "-out", str(pfx)],
            cwd=FOLDER, check=True, stdin=subprocess.DEVNULL,
            env={**os.environ, "OPENSSL_CONF": str(FOLDER / "openssl.cnf"), "PFX_PASSWORD": password},
        )
        return pfx.read_bytes()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        try:
            status, headers, body = self.answer()
        except Refused as refused:
            status, headers = refused.status, {"Content-Type": "application/json"}
            body = json.dumps({"error": {"code": refused.code, "message": refused.message, "details": {}}}).encode()
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        if status != 304:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        with open(FOLDER / "requests.log", "a", encoding="utf-8") as log:
            log.write(f"{status} {self.path} {self.headers.get('User-Agent', '')}\n")

    def answer(self):
        state = json.loads((FOLDER / "state.json").read_text(encoding="utf-8-sig"))
        if self.headers.get("Authorization") != f"Bearer {state['token']}":
            raise Refused(401, "unauthenticated", "Send a valid API token: Authorization: Bearer ck_\u2026")

        # The oldest certificate first, as the real list has them.
        current = {number: (version, json.loads((FOLDER / f"{version}.json").read_text()))
                   for number, version in sorted(state["certificates"].items(), key=lambda item: int(item[0]))}

        if self.path == "/api/v1/certificates" and self.headers.get("Accept") == "text/plain":
            lines = ["private-keys open"]
            lines += [f"certificate {number} active {' '.join(details['names'])}" for number, (_, details) in current.items()]
            return 200, {"Content-Type": "text/plain; charset=utf-8"}, ("\n".join(lines) + "\n").encode()

        match = re.fullmatch(r"/api/v1/certificates/(\d+)/latest/(fullchain\.pem|certificate\.pfx)", self.path)
        if not match or match[1] not in current:
            raise Refused(404, "not_found", "Not found.")
        version, details = current[match[1]]
        file = match[2]
        etag = f'"{details["serial"]}-{file}-pem"'
        if self.headers.get("If-None-Match") == etag:
            return 304, {"ETag": etag}, b""
        if file == "fullchain.pem":
            body = (FOLDER / f"{version}.pem").read_bytes() + (FOLDER / "chain.pem").read_bytes()
            return 200, {"ETag": etag, "Content-Type": "application/x-pem-file"}, body

        password = self.headers.get("X-Pfx-Password", "")
        if not 8 <= len(password) <= 128:
            raise Refused(422, "validation_failed", "Send the PFX password, 8 to 128 characters, in the X-Pfx-Password header.")
        return 200, {"ETag": etag, "Content-Type": "application/x-pkcs12"}, make_pfx(version, details, password)

    def log_message(self, *arguments):
        """requests.log has them."""


class Proxy(socketserver.StreamRequestHandler):
    def handle(self):
        request = self.rfile.readline().decode(errors="replace").split()
        while self.rfile.readline().strip():
            pass
        with open(FOLDER / "requests.log", "a", encoding="utf-8") as log:
            log.write(f"proxy: {' '.join(request[:2])}\n")
        if request[:2] != ["CONNECT", "api.certdeploy.test:443"]:
            self.wfile.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
            return
        with socket.create_connection(("127.0.0.1", PORT + 1)) as server:
            self.wfile.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
            both = [self.connection, server]
            while True:
                for ready in select.select(both, [], [])[0]:
                    data = ready.recv(65536)
                    if not data:
                        return
                    both[1 - both.index(ready)].sendall(data)


class ProxyServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = False
    daemon_threads = True


def serve_through_proxy(proxy_port):
    (FOLDER / "api-chain.pem").write_bytes((FOLDER / "900-1.pem").read_bytes() + (FOLDER / "chain.pem").read_bytes())
    tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    tls.load_cert_chain(FOLDER / "api-chain.pem", FOLDER / "900-1.key")
    server = ThreadingHTTPServer(("127.0.0.1", PORT + 1), Handler)
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    threading.Thread(target=ProxyServer(("127.0.0.1", proxy_port), Proxy).serve_forever, daemon=True).start()


if __name__ == "__main__":
    if len(sys.argv) > 3:
        serve_through_proxy(int(sys.argv[3]))
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
