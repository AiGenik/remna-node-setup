"""A disposable certificate authority and loopback-only client for tests/vm.sh."""
import base64
import hashlib
import hmac
import http.client
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import time


def openssl(*args, data=b""):
    result = subprocess.run(["openssl", *args], input=data, capture_output=True, timeout=30)
    if result.returncode:
        sys.exit(f"OpenSSL {args[0]} завершился с ошибкой.")
    return result.stdout


def server_name():
    # Match node 3.4.6 decode-servername.util.ts. This name is for TLS only.
    material = b"".join(line for path in ("jwt.pub", "ca.pem")
                        for line in Path(path).read_bytes().splitlines() if not line.startswith(b"-"))
    key = hmac.digest(b"", material, "sha256")
    block = hmac.digest(key, b"rw-v1\x01", "sha256")
    tlds = ("com", "net", "org", "io", "dev", "app")
    return f"{block[:16].hex()}.{block[16:21].hex()}.{tlds[block[21] % len(tlds)]}"


def create():
    config = Path("certs.cnf")
    config.write_text("""[req]
distinguished_name=dn
[dn]
[ca]
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
""")
    openssl("req", "-config", str(config), "-new", "-x509", "-nodes", "-newkey", "rsa:2048",
            "-days", "2", "-sha256", "-subj", "/CN=rns-disposable", "-extensions", "ca",
            "-keyout", "ca.key", "-out", "ca.pem")
    openssl("genrsa", "-out", "jwt.key", "2048")
    openssl("pkey", "-in", "jwt.key", "-pubout", "-out", "jwt.pub")
    for role, usage, serial in (("node", "serverAuth", "2"), ("panel", "clientAuth", "3")):
        san = "subjectAltName=DNS:" + server_name() if role == "node" else ""
        config.write_text(f"""[req]
distinguished_name=dn
[dn]
[leaf]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
extendedKeyUsage={usage}
{san}
""")
        csr = openssl("req", "-config", str(config), "-new", "-nodes", "-newkey", "rsa:2048",
                      "-keyout", role + ".key", "-subj", "/CN=rns-" + role)
        openssl("x509", "-req", "-days", "1", "-sha256", "-set_serial", serial, "-CA", "ca.pem",
                "-CAkey", "ca.key", "-extfile", str(config), "-extensions", "leaf", "-out", role + ".pem",
                data=csr)
    payload = {name: Path(file).read_text() for name, file in
               (("caCertPem", "ca.pem"), ("nodeCertPem", "node.pem"),
                ("nodeKeyPem", "node.key"), ("jwtPublicKey", "jwt.pub"))}
    for path in ("ca.key", "node.key", "certs.cnf"):
        Path(path).unlink()
    print(base64.b64encode(json.dumps(payload).encode()).decode())


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def test_token():
    now = int(time.time())
    header = b64(b'{"alg":"RS256","typ":"JWT"}')
    claims = b64(json.dumps({"sub": "rns-disposable", "iat": now, "exp": now + 120}).encode())
    data = header + b"." + claims
    return data + b"." + b64(openssl("dgst", "-sha256", "-sign", "jwt.key", data=data))


def start(tls):
    # No clients, geodata downloads or usable outbound. The node adds its own internal stats API.
    profile = {"inbounds": [{"tag": "vm-test", "listen": "0.0.0.0", "port": 443,
                             "protocol": "vless", "settings": {"decryption": "none", "clients": []}}],
               "outbounds": [{"tag": "discard", "protocol": "blackhole"}]}
    hashes = {"emptyConfig": hashlib.sha256(json.dumps(profile).encode()).hexdigest(),
              "inbounds": [{"usersCount": 0, "hash": "0", "tag": "vm-test"}]}
    body = json.dumps({"internals": {"hashes": hashes}, "xrayConfig": profile}).encode()
    tls.sendall(b"POST /node/xray/start HTTP/1.1\r\nHost: " + server_name().encode()
                + b"\r\nContent-Type: application/json\r\nAuthorization: Bearer " + test_token()
                + b"\r\nConnection: close\r\nContent-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body)
    with http.client.HTTPResponse(tls) as response:
        response.begin()
        if response.status not in (200, 201):
            sys.exit(f"Тестовая панель получила HTTP {response.status}.")
        result = json.loads(response.read(1024 * 1024))["response"]
    if result.get("isStarted") is not True or result.get("error"):
        sys.exit("Нода отклонила тестовый профиль. Проверьте запуск Xray в госте.")
    print("Тестовая панель подтвердила запуск Xray.")


def connect(port):
    if not 1 <= port <= 65535:
        sys.exit("Некорректный локальный порт.")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.load_verify_locations(cafile="ca.pem")
    context.load_cert_chain("panel.pem", "panel.key")
    deadline = time.monotonic() + 90
    while True:
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as raw:
                raw.settimeout(4)
                raw.connect(("127.0.0.1", port))
                tls = context.wrap_socket(raw, server_hostname=server_name())
        except ssl.SSLCertVerificationError:
            sys.exit("Проверка сертификата одноразовой ВМ не прошла.")
        except OSError as error:
            if time.monotonic() >= deadline:
                sys.exit(f"Нода недоступна на локальном порту {port} ({type(error).__name__}).")
            time.sleep(2)
            continue
        with tls:
            tls.settimeout(45)
            start(tls)
        return


if __name__ == "__main__":
    os.umask(0o077)
    if len(sys.argv) == 3 and sys.argv[1] == "create":
        directory = Path(sys.argv[2]) / "vm-panel"
        directory.mkdir(mode=0o700, parents=True)
        os.chdir(directory)
        create()
    elif len(sys.argv) == 4 and sys.argv[1] == "connect":
        os.chdir(Path(sys.argv[2]) / "vm-panel")
        connect(int(sys.argv[3]))
    else:
        sys.exit("vm-panel.py create DIR | connect DIR PORT")
