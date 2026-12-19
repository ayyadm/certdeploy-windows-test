"""Says which certificate this server sends for a host name, as a browser would get it.

    served.py HOST ROOT_PEM [PORT] [ADDRESS]

Prints JSON: the certificate's thumbprint, and whether the server sent everything a client needs to trust it. Python
trusts only ROOT_PEM here, and doesn't look in Windows' own store, so a missing intermediate shows. A HOST with an
underscore in front is left out of the connection, as old clients do.
"""

import hashlib
import json
import socket
import ssl
import sys

HOST, ROOT = sys.argv[1], sys.argv[2]
PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 443
ADDRESS = sys.argv[4] if len(sys.argv) > 4 else "127.0.0.1"


def connect(context):
    with socket.create_connection((ADDRESS, PORT), timeout=10) as connection:
        with context.wrap_socket(connection, server_hostname=None if HOST.startswith("_") else HOST) as secure:
            return secure.getpeercert(True)


anything = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
anything.check_hostname = False
anything.verify_mode = ssl.CERT_NONE
thumbprint = hashlib.sha1(connect(anything)).hexdigest().upper()

try:
    trusting = ssl.create_default_context(cafile=ROOT)
    # The root can be one that another root signed too.
    trusting.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
    trusting.check_hostname = not HOST.startswith("_")
    connect(trusting)
    trust = "trusted"
except ssl.SSLCertVerificationError as error:
    trust = error.verify_message

print(json.dumps({"thumbprint": thumbprint, "trust": trust}))
