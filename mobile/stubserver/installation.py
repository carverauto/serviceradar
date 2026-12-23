"""The stub server as an installation that a simulator or an emulator can trust.

The certificate comes from an authority made for one test run. The caller installs that authority
on the device, because the apps accept only what the system trusts.
"""

import os
from pathlib import Path
import subprocess
import sys

# The tests have it in the addresses they type.
PORT = 8443

_AUTHORITY = """
[req]
prompt = no
distinguished_name = name
x509_extensions = extensions
[name]
CN = ServiceRadar UI test authority
[extensions]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign
subjectKeyIdentifier = hash
"""
_SERVER = """
[req]
prompt = no
distinguished_name = name
[name]
CN = localhost
[extensions]
basicConstraints = CA:FALSE
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost, IP:127.0.0.1
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
"""


def authority(directory: Path) -> Path:
    return directory / "authority.pem"


def make_certificates(directory: Path) -> None:
    directory.mkdir(parents=True)
    (directory / "authority.cnf").write_text(_AUTHORITY)
    (directory / "server.cnf").write_text(_SERVER)
    _openssl(
        directory,
        *("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "2", "-config", "authority.cnf"),
        *("-keyout", "authority.key", "-out", authority(directory).name),
    )
    _openssl(
        directory,
        *("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "server.cnf"),
        *("-keyout", "server.key", "-out", "server.csr"),
    )
    _openssl(
        directory,
        *("x509", "-req", "-in", "server.csr", "-CA", authority(directory).name, "-CAkey", "authority.key"),
        *("-set_serial", "2", "-sha256", "-days", "2", "-extfile", "server.cnf", "-extensions", "extensions"),
        *("-out", "server.pem"),
    )


def start(directory: Path, log: Path, port: int = PORT) -> tuple[subprocess.Popen, int]:
    """Returns the process and its port when it accepts connections. It runs until somebody stops it."""
    server = Path(__file__).with_name("stub_server.py")
    options = ["--port", port, "--sign-in-page", "--log-connections"]
    options += ["--certificate", "server.pem", "--key", "server.key"]
    with log.open("w") as errors:
        process = subprocess.Popen(
            [sys.executable, server.absolute(), *map(str, options)],
            cwd=directory,
            # Under Bazel, Python does not look for modules next to the script.
            env={**os.environ, "PYTHONPATH": str(server.absolute().parent)},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=errors,
            text=True,
            start_new_session=True,
        )
    port_line = process.stdout.readline()
    if not port_line:
        raise RuntimeError(f"the stub server did not start:\n{log.read_text()}")
    return process, int(port_line)


def _openssl(directory: Path, *arguments: str) -> None:
    subprocess.run(["openssl", *arguments], cwd=directory, check=True, capture_output=True, text=True)
