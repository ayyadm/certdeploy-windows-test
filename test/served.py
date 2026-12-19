"""Says which certificate this server sends for a host name, as a browser would get it.

    served.py HOST ROOT_PEM [PORT]

Prints JSON: the certificate's thumbprint, and whether the server sent everything a client needs to trust it. Python
trusts only ROOT_PEM here, and doesn't look in Windows' own store, so a missing intermediate shows.
"""

import hashlib
import json
import socket
import ssl
import sys

HOST, ROOT = sys.argv[1], sys.argv[2]
PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 443


def connect(context):
    with socket.create_connection(("127.0.0.1", PORT), timeout=10) as connection:
        with context.wrap_socket(connection, server_hostname=HOST) as secure:
            return secure.getpeercert(True)


anything = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
anything.check_hostname = False
anything.verify_mode = ssl.CERT_NONE
thumbprint = hashlib.sha1(connect(anything)).hexdigest().upper()

try:
    connect(ssl.create_default_context(cafile=ROOT))
    trust = "trusted"
except ssl.SSLCertVerificationError as error:
    trust = error.verify_message

print(json.dumps({"thumbprint": thumbprint, "trust": trust}))
