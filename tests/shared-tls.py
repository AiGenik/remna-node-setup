"""Offline regression tests. No system SSH configuration or real node credentials."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
from unittest.mock import patch

mod = runpy.run_path(str(Path(__file__).resolve().parents[1] / "lib/shared-tls.py"))
tls = mod["fetch"].__globals__
name = "origin.example.test"


def reject(call, *args):
    try:
        call(*args)
    except (OSError, ValueError, subprocess.SubprocessError):
        return
    raise AssertionError("invalid input accepted")


with tempfile.TemporaryDirectory() as work:
    root = Path(work)
    tls.update(STATE=root, SSH=root / "ssh", HOST_KEY=root / "host.pub")
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(root / "host")], check=True)
    with redirect_stdout(io.StringIO()) as out:
        mod["replica_key"]()
    key = out.getvalue().strip()
    keys = root / "ssh/authorized_keys"
    keys.parent.mkdir(mode=0o700)
    original = b"# keep unrelated entries\n"
    keys.write_bytes(original)
    with patch.dict(tls, verify_live=lambda *args: "test"), redirect_stdout(io.StringIO()) as out:
        mod["authorize"](name, "2222", key)
        mod["authorize"](name, "2222", key)
        reject(mod["authorize"], name, "2222", key + " unsafe")
        reject(mod["authorize"], "host.example;cmd", "2222", key)
    assert keys.read_text().count('restrict,command=') == 1
    assert keys.stat().st_mode & 0o777 == 0o600
    source = out.getvalue().splitlines()[0]
    assert source == f"{name} 2222 {mod['read_public'](root / 'host.pub')}"
    mod["authorize"]("", "", key, True)
    assert keys.read_bytes() == original
    reject(mod["export"], name, "0" * 64)

    def issue(prefix):
        subprocess.run(["openssl", "req", "-x509", "-nodes", "-newkey", "rsa:2048", "-days", "2",
                        "-subj", f"/CN={name}", "-addext", f"subjectAltName=DNS:{name}",
                        "-keyout", str(root / (prefix + ".key")), "-out", str(root / (prefix + ".crt"))],
                       check=True, stderr=subprocess.DEVNULL)
        return (root / (prefix + ".crt")).read_text(), (root / (prefix + ".key")).read_text()

    cert, private = issue("test")
    other, mismatch = issue("other")
    stage = root / "stage"
    stage.mkdir()
    raw = json.dumps([name, cert, private]).encode()
    with patch.dict(os.environ, SSL_CERT_FILE=str(root / "test.crt")):
        assert mod["unpack"](name, raw, stage) == mod["fingerprint"](cert)
        assert (stage / "privkey.pem").stat().st_mode & 0o777 == 0o600
        for invalid in [[name, cert, mismatch], [name, other, mismatch], [name, cert + private, private],
                        ["different.example", cert, private]]:
            reject(mod["unpack"], name, json.dumps(invalid).encode(), stage)
        reject(mod["unpack"], "different.example", json.dumps(["different.example", cert, private]).encode(), stage)
        (stage / "source").write_text(source)
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("ssh", 1)) as ssh:
            reject(mod["fetch"], stage)
            cmd = ssh.call_args.args[0]
            assert "-oStrictHostKeyChecking=yes" in cmd and "-oIdentitiesOnly=yes" in cmd
            assert "-oHostKeyAlias=remna-primary" in cmd and "-oBatchMode=yes" in cmd
            assert private not in str(cmd)
print("Проверены привязка SSH, отзыв, проверка домена, цепочки и соответствия ключа.")
