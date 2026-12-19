"""Makes the test's certificates, with a certificate authority that exists only during the run.

    certificates.py ca FOLDER
        A root, and an intermediate that signs the certificates. Between them is what Let's Encrypt has too: chain.pem
        has three certificates, and the last one is the root again, signed by an older root. Windows trusts both roots.

    certificates.py issue FOLDER VERSION KEY_TYPE DAYS_AGO NAME...
        A certificate, valid for 90 days from DAYS_AGO, which can have a fraction. VERSION is its file name, such as
        101-1. KEY_TYPE is ec, rsa, rsa3072 or rsa4096.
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
    "rsa3072": ["-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:3072"],
    "rsa4096": ["-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:4096"],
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
    for name, key_type in (("old-root", "rsa"), ("root", "ec")):
        openssl(folder, "genpkey", *KEYS[key_type], "-out", f"{name}.key")
        openssl(folder, "req", "-new", "-x509", "-key", f"{name}.key", "-subj", f"/CN=certdeploy test {name}", "-days", 30,
                "-extensions", "root", "-config", "openssl.cnf", "-out", f"{name}.pem")
    links = (("root", "old-root", "root", "root-from-old-root"), ("new-root", "root", "root", "new-root"),
             ("intermediate", "new-root", "intermediate", "intermediate"))
    for number, (name, issuer, extensions, file) in enumerate(links, 2):
        if name != "root":
            openssl(folder, "genpkey", *KEYS["ec"], "-out", f"{name}.key")
        openssl(folder, "req", "-new", "-key", f"{name}.key", "-subj", f"/CN=certdeploy test {name}",
                "-config", "openssl.cnf", "-out", f"{name}.csr")
        openssl(folder, "x509", "-req", "-in", f"{name}.csr", "-CA", f"{issuer}.pem", "-CAkey", f"{issuer}.key",
                "-set_serial", number, "-days", 30, "-extfile", "openssl.cnf", "-extensions", extensions,
                "-out", f"{file}.pem")
    chain = [(folder / f"{file}.pem").read_text() for file in ("intermediate", "new-root", "root-from-old-root")]
    (folder / "chain.pem").write_text("".join(chain))


def issue(folder, version, key_type, days_ago, names):
    # Some certificate authorities leave the subject empty, and put the names only in the list of names.
    subject = f"/CN={names[0]}" if not key_type.startswith("rsa") else "/"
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
        "keyUsage = critical, digitalSignature" + (", keyEncipherment" if key_type.startswith("rsa") else ""),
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
        issue(folder, sys.argv[3], sys.argv[4], float(sys.argv[5]), sys.argv[6:])
    elif action == "sign":
        sign(folder, sys.argv[3], "rsa", sys.argv[4], float(sys.argv[5]), sys.argv[6:])
    else:
        sys.exit(f"There's no action {action}.")
