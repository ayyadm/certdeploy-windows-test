"""Answers certdeploy as https://ssl.redbit.net does, with the test's own certificates.

    api.py FOLDER PORT

FOLDER is the one certificates.py filled. Each request reads state.json in it, so the test can change what's current:

    {"token": "ck_deploy_...", "certificates": {"101": "101-1", "102": "102-1"}}

Every request goes into requests.log, without its token.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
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
             "-certfile", "intermediate.pem", "-name", name, "-passout", "env:PFX_PASSWORD", "-out", str(pfx)],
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
            body = (FOLDER / f"{version}.pem").read_bytes() + (FOLDER / "intermediate.pem").read_bytes()
            return 200, {"ETag": etag, "Content-Type": "application/x-pem-file"}, body

        password = self.headers.get("X-Pfx-Password", "")
        if not 8 <= len(password) <= 128:
            raise Refused(422, "validation_failed", "Send the PFX password, 8 to 128 characters, in the X-Pfx-Password header.")
        return 200, {"ETag": etag, "Content-Type": "application/x-pkcs12"}, make_pfx(version, details, password)

    def log_message(self, *arguments):
        """requests.log has them."""


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
