"""Makes the test's certificates, with a certificate authority that exists only during the run.

    certificates.py ca FOLDER
        A root, and an intermediate that signs the certificates.

    certificates.py issue FOLDER VERSION KEY_TYPE DAYS_AGO NAME...
        A certificate, valid for 90 days from DAYS_AGO. VERSION is its file name, such as 101-1. KEY_TYPE is ec or rsa.
        Prints its thumbprint, serial number and last day as JSON.

    certificates.py sign FOLDER VERSION CSR DAYS_AGO NAME...
        The same, for the key of a certificate signing request that Windows made.

It runs the openssl in the environment variable OPENSSL, or the one on the path. It needs OpenSSL 3.4 or newer.
"""

import datetime
import hashlib
import json
import os
import secrets
import ssl
import subprocess
import sys
from pathlib import Path

CONFIG = """
[req]
distinguished_name = name
[name]
[root]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[intermediate]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign, digitalSignature
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
"""

KEYS = {
    "ec": ["-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"],
    "rsa": ["-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"],
}


def openssl(folder, *arguments):
    command = [os.environ.get("OPENSSL", "openssl"), *[str(argument) for argument in arguments]]
    result = subprocess.run(command, cwd=folder, env={**os.environ, "OPENSSL_CONF": str(folder / "openssl.cnf")},
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode != 0:
        sys.exit(f"{' '.join(command)}: {result.stderr.decode(errors='replace')}")


def make_ca(folder):
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "openssl.cnf").write_text(CONFIG)
    openssl(folder, "genpkey", *KEYS["ec"], "-out", "root.key")
    openssl(folder, "req", "-new", "-x509", "-key", "root.key", "-subj", "/CN=certdeploy test root", "-days", 30,
            "-extensions", "root", "-config", "openssl.cnf", "-out", "root.pem")
    openssl(folder, "genpkey", *KEYS["ec"], "-out", "intermediate.key")
    openssl(folder, "req", "-new", "-key", "intermediate.key", "-subj", "/CN=certdeploy test intermediate",
            "-config", "openssl.cnf", "-out", "intermediate.csr")
    openssl(folder, "x509", "-req", "-in", "intermediate.csr", "-CA", "root.pem", "-CAkey", "root.key",
            "-set_serial", 2, "-days", 30, "-extfile", "openssl.cnf", "-extensions", "intermediate",
            "-out", "intermediate.pem")


def issue(folder, version, key_type, days_ago, names):
    # Some certificate authorities leave the subject empty, and put the names only in the list of names.
    subject = f"/CN={names[0]}" if key_type == "ec" else "/"
    openssl(folder, "genpkey", *KEYS[key_type], "-out", f"{version}.key")
    openssl(folder, "req", "-new", "-key", f"{version}.key", "-subj", subject, "-config", "openssl.cnf",
            "-out", f"{version}.csr")
    # A serial number that starts with f gets a zero byte in front of it. Our API leaves that out, and Windows doesn't.
    serial_start = "04" if key_type == "ec" else "f4"
    sign(folder, version, key_type, f"{version}.csr", days_ago, names, serial_start, has_subject=subject != "/")


def sign(folder, version, key_type, csr, days_ago, names, serial_start="04", has_subject=True):
    serial = serial_start + secrets.token_hex(17)
    start = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=days_ago)
    end = start + datetime.timedelta(days=90)

    (folder / f"{version}.ext").write_text("\n".join([
        "basicConstraints = critical, CA:FALSE",
        "keyUsage = critical, digitalSignature" + (", keyEncipherment" if key_type == "rsa" else ""),
        "extendedKeyUsage = serverAuth",
        "subjectKeyIdentifier = hash",
        "authorityKeyIdentifier = keyid",
        "subjectAltName = " + ("" if has_subject else "critical, ") + ", ".join(f"DNS:{name}" for name in names),
    ]))
    openssl(folder, "x509", "-req", "-in", csr, "-CA", "intermediate.pem", "-CAkey", "intermediate.key",
            "-set_serial", f"0x{serial}", "-not_before", start.strftime("%Y%m%d%H%M%SZ"),
            "-not_after", end.strftime("%Y%m%d%H%M%SZ"), "-extfile", f"{version}.ext", "-out", f"{version}.pem")

    der = ssl.PEM_cert_to_DER_cert((folder / f"{version}.pem").read_text())
    details = {
        "version": version,
        "names": names,
        "serial": serial,
        "thumbprint": hashlib.sha1(der).hexdigest().upper(),
        "not_after": end.strftime("%Y-%m-%d"),
    }
    (folder / f"{version}.json").write_text(json.dumps(details))
    print(json.dumps(details))


if __name__ == "__main__":
    action, folder = sys.argv[1], Path(sys.argv[2]).resolve()
    if action == "ca":
        make_ca(folder)
    elif action == "issue":
        issue(folder, sys.argv[3], sys.argv[4], int(sys.argv[5]), sys.argv[6:])
    elif action == "sign":
        sign(folder, sys.argv[3], "rsa", sys.argv[4], int(sys.argv[5]), sys.argv[6:])
    else:
        sys.exit(f"There's no action {action}.")
