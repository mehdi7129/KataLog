"""Loopback-only GCS, private ephemeral CA and standard MQTT/HTTPS endpoints for tests."""
import json
from pathlib import Path
import ssl
import subprocess
import sys

from test_gcs_collect import Simulator


def issue(directory, name, hostname="localhost", *, issuer=None):
    folder = Path(directory) / name
    folder.mkdir()
    config = folder / "cert.cnf"
    config.write_text(f"""[req]
distinguished_name=dn
prompt=no
[dn]
CN={name}
[ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
[server]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:{hostname}
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
""")

    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=folder, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    if issuer is None:
        issuer = folder
        openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-config", "cert.cnf",
                "-extensions", "ca", "-keyout", "ca.key", "-out", "ca.pem")
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-config", "cert.cnf", "-keyout", "server.key", "-out", "server.csr")
    openssl("x509", "-req", "-in", "server.csr", "-CA", str(issuer / "ca.pem"), "-CAkey", str(issuer / "ca.key"), "-CAcreateserial",
            "-days", "2", "-extfile", "cert.cnf", "-extensions", "server", "-out", "server.pem")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(folder / "server.pem", folder / "server.key")
    return issuer / "ca.pem", context


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    ca, server = issue(folder, "gateway")
    with Simulator(mqtt_tls=server, http_tls=server) as sim:
        ready = folder / "ready.tmp"
        ready.write_text(json.dumps(dict(mqtt=sim.port, https=sim.http_port, ca=str(ca))))
        ready.replace(folder / "ready.json")
        sys.stdin.buffer.read(1)
