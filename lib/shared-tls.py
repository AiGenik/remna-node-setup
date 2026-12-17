"""Pair a replica to one Nginx certificate. Only public pairing data is printed by the CLI."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import ssl
import subprocess
import sys
import tempfile

STATE = Path("/var/lib/remna-node-setup")
SSH = Path("/root/.ssh")
HOST_KEY = Path("/etc/ssh/ssh_host_ed25519_key.pub")
HELPER = "/opt/remna-node-setup/current/lib/shared-tls.py"
REQUEST = "remna-certificate-v1"
LIMIT = 128 * 1024


def require(condition):
    if not condition:
        raise ValueError("invalid TLS setup")


def domain(value):
    require(len(value) <= 253 and re.fullmatch(
        r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?", value))
    return value


def public(value):
    data = base64.b64decode(value, validate=True)
    require(len(data) == 51 and data.startswith(b"\0\0\0\x0bssh-ed25519\0\0\0 "))
    require(base64.b64encode(data).decode() == value)
    return value


def read_public(path):
    kind, key, *_ = path.read_text().split()
    require(kind == "ssh-ed25519")
    return public(key)


def write_private(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data)
    os.replace(tmp.name, path)


def replica_key():
    folder = STATE / "tls-identity"
    folder.mkdir(mode=0o700, exist_ok=True)
    key = folder / "id_ed25519"
    if not key.exists():
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)], check=True)
    print(read_public(folder / "id_ed25519.pub"))


def binding(name, key):
    # No shell, PTY, agent, port forwarding or user rc. The command carries no user input
    # other than a validated, fixed domain and an Ed25519 public key identifier.
    key = public(key)
    tag = hashlib.sha256(key.encode()).hexdigest()
    cmd = f"/usr/bin/python3 -I {HELPER} export {domain(name)} {tag}"
    return f'restrict,command="{cmd}" ssh-ed25519 {key} remna-tls-{tag}'


def authorize(name, port, key, revoke=False):
    key = public(key)
    tag = hashlib.sha256(key.encode()).hexdigest()
    file = SSH / "authorized_keys"
    require(not SSH.is_symlink() and not file.is_symlink())
    if not revoke:
        require(port.isdecimal() and 0 < int(port) < 65536)
        host = read_public(HOST_KEY)
        served = verify_live(name, primary(name))
        require(served)
    SSH.mkdir(mode=0o700, exist_ok=True)
    require(SSH.stat().st_uid == os.geteuid() and not SSH.stat().st_mode & 0o022)
    old = file.read_bytes() if file.exists() else b""
    if file.exists():
        require(file.is_file() and file.stat().st_uid == os.geteuid() and file.stat().st_nlink == 1)
    records = old.splitlines(keepends=True)
    matches = [line for line in records if key.encode() in line.split()]
    if revoke:
        require(len(matches) == 1 and matches[0].rstrip().endswith(f" remna-tls-{tag}".encode())
                and matches[0].startswith(f'restrict,command="/usr/bin/python3 -I {HELPER} export '.encode()))
        write_private(file, b"".join(line for line in records if line not in matches))
        return
    line = binding(name, key).encode()
    if matches:
        require(len(matches) == 1 and matches[0].rstrip() == line)
    else:
        write_private(file, old + (b"\n" if old and not old.endswith(b"\n") else b"") + line + b"\n")
    print(f"{name} {port} {host}")


def primary(name):
    return STATE / "nginx-certbot/config/live" / domain(name)


def fingerprint(chain):
    first = chain.split("-----END CERTIFICATE-----", 1)[0] + "-----END CERTIFICATE-----"
    return hashlib.sha256(ssl.PEM_cert_to_DER_cert(first)).hexdigest()


def verify_live(name, directory):
    expected = fingerprint((directory / "fullchain.pem").read_text())
    context = ssl.create_default_context()
    with socket.create_connection(("127.0.0.1", 8443), timeout=4) as sock:
        with context.wrap_socket(sock, server_hostname=domain(name)) as tls:
            actual = hashlib.sha256(tls.getpeercert(binary_form=True)).hexdigest()
    require(actual == expected)
    return actual


def export(name, tag):
    require(os.environ.get("SSH_ORIGINAL_COMMAND") == REQUEST and not sys.stdout.isatty())
    require(re.fullmatch("[a-f0-9]{64}", tag))
    require(not (STATE / "shared-tls/source").exists())
    # A revoked key cannot reuse an already authenticated multiplexed connection.
    entries = (SSH / "authorized_keys").read_bytes().splitlines()
    require(any(line.endswith(f" remna-tls-{tag}".encode()) and
                line.startswith(f'restrict,command="/usr/bin/python3 -I {HELPER} export {domain(name)} {tag}" '.encode())
                for line in entries))
    # A stale authorization must not export a certificate after a change of domain.
    directory = primary(name)
    chain = (directory / "fullchain.pem").read_text()
    require(fingerprint(chain) == verify_live(name, directory))
    key = (directory / "privkey.pem").read_text()
    sys.stdout.write(json.dumps([name, chain, key]))


def unpack(name, raw, stage):
    require(len(raw) <= LIMIT)
    received, chain, key = json.loads(raw)
    require(received == domain(name) and isinstance(chain, str) and isinstance(key, str))
    # Never allow extra objects in the chain, especially a private key.
    require(re.fullmatch(r"(?:-----BEGIN CERTIFICATE-----\s+[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----\s*)+", chain))
    require(re.fullmatch(r"-----BEGIN ((?:EC |RSA )?PRIVATE KEY)-----\s+[A-Za-z0-9+/=\s]+-----END \1-----\s*", key))
    certfile, keyfile = stage / "fullchain.pem", stage / "privkey.pem"
    write_private(certfile, chain.encode("ascii"))
    write_private(keyfile, key.encode("ascii"))
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(certfile, keyfile, password="")
    subprocess.run(["openssl", "verify", "-purpose", "sslserver", "-verify_hostname", name,
                    "-untrusted", str(certfile), str(certfile)], check=True, stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL, timeout=10)
    return fingerprint(chain)


def fetch(stage):
    name, port, host = (stage / "source").read_text().split()
    domain(name)
    require(port.isdecimal() and 0 < int(port) < 65536)
    hosts = stage / "known_hosts"
    write_private(hosts, f"remna-primary ssh-ed25519 {public(host)}\n".encode())
    cmd = ["ssh", "-4", "-F", "/dev/null", "-T", "-n", "-oBatchMode=yes", "-oIdentitiesOnly=yes",
           "-oIdentityAgent=none", "-oStrictHostKeyChecking=yes", "-oGlobalKnownHostsFile=/dev/null",
           "-oHostKeyAlias=remna-primary", "-oHostKeyAlgorithms=ssh-ed25519", "-oUpdateHostKeys=no",
           "-oClearAllForwardings=yes", "-oForwardAgent=no", "-oConnectTimeout=10",
           f"-oUserKnownHostsFile={hosts}", "-i", str(STATE / "tls-identity/id_ed25519"),
           "-p", port, "root@" + name, REQUEST]
    with tempfile.TemporaryFile(dir=stage) as response:
        subprocess.run(cmd, check=True, stdout=response, timeout=35)
        response.seek(0)
        print(unpack(name, response.read(LIMIT + 1), stage))


def main(action, *args):
    os.umask(0o077)
    if action == "key":
        replica_key()
    elif action == "allow":
        authorize(*args)
    elif action == "revoke":
        authorize("", "", args[0], True)
    elif action == "export":
        export(*args)
    elif action == "fetch":
        fetch(Path(args[0]))
    elif action == "verify":
        print(verify_live(args[0], Path(args[1])))
    else:
        raise ValueError


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, TypeError, IndexError, subprocess.SubprocessError):
        sys.exit("Не удалось подтвердить доступ, домен или сертификат общего TLS.")
