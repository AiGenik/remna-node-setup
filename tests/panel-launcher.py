import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading


ROOT = Path(__file__).resolve().parents[1]
SSH = '''#!/usr/bin/env python3
import json
import os
import re
import shlex
import subprocess
import sys

args = sys.argv[1:]
if args[0] == "-G":
    panel_host = "panel.example.invalid" if os.environ.get("REMNA_TEST_PREFLIGHT") else "192.0.2.25"
    print("hostname " + (panel_host if args[-1] == "panel-alias" else "127.0.0.1"))
elif args[-2] == "panel-alias":
    assert "BatchMode=yes" in args and "ControlPath=none" in args and "ForwardAgent=no" in args
    command = shlex.split(args[-1])
    assert command[:3] == ["python3", "-I", "-"]
    if os.environ.get("REMNA_TEST_PREFLIGHT"):
        assert command[3] == "--extra" and command[5] == "127.0.0.1"
    else:
        assert command[3] == "127.0.0.1"
    with open(os.environ["REMNA_PANEL_TRACE"], "a") as trace:
        trace.write("panel\\n")
    os.execvp(command[0], command)
else:
    assert args[-2] == "node-alias" and args[0] == "-tt"
    command = args[-1].replace("/usr/local/bin/remna-node-setup", shlex.quote(os.environ["REMNA_TEST_TOOL"]))
    command = command.replace("exec sudo ", "exec ")
    if os.environ.get("REMNA_TEST_PREFLIGHT"):
        os.execvp("sh", ["sh", "-c", command])
    for supports_hint in ("yes", "no"):
        result = subprocess.check_output(["sh", "-c", command], text=True,
                                         env={**os.environ, "REMNA_TEST_SUPPORTS_HINT": supports_hint})
        menu, ticket, previous, host, *hint = result.splitlines()
        assert menu == "__ssh-menu" and re.fullmatch(r"[a-f0-9]{32}", ticket)
        assert previous == "-" and host == "127.0.0.1"
        assert hint == (["192.0.2.25"] if supports_hint == "yes" else [])
    for version in ("0.6", "1.0"):
        result = subprocess.check_output(["sh", "-c", command], text=True,
                                         env={**os.environ, "REMNA_TEST_OLD": version})
        if version == "0.6":
            assert not result.strip()
        else:
            assert result.splitlines() == ["__ssh-menu", ticket]
    print("Меню ноды", flush=True)
    forged = json.dumps({"ticket":"0" * 32, "token":"1" * 32, "ports":[22], "tls":None})
    os.write(1, b"\\x1e")
    os.write(1, forged.encode() + b"\\x1f")
    os.execvp("python3", ["python3", os.environ["REMNA_PROBE"], "--launcher", ticket,
        os.environ["REMNA_TLS_PORT"], "127.0.0.1", "127.0.0.1", os.environ["REMNA_TEST_PORT"]])
'''


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return str(listener.getsockname()[1])


with tempfile.TemporaryDirectory() as directory:
    fixture = Path(directory)
    ssh = fixture / "ssh"
    ssh.write_text(SSH, encoding="utf-8")
    ssh.chmod(0o755)
    tool = fixture / "remna-node-setup"
    tool.write_text(
        '#!/bin/sh\n'
        'if [ "$1" = --supports-ssh-menu ]; then [ "$REMNA_TEST_OLD" != 0.6 ]; exit; fi\n'
        'if [ "$1" = --supports-panel-probe ]; then [ -z "$REMNA_TEST_OLD" ]; exit; fi\n'
        'if [ "$1" = --supports-panel-source-host ]; then [ "$REMNA_TEST_SUPPORTS_HINT" = yes ]; exit; fi\n'
        'printf "%s\\n" "$@"\n',
        encoding="utf-8",
    )
    tool.chmod(0o755)
    trace = fixture / "trace"
    env = {**os.environ, "PATH": f"{fixture}:{os.environ['PATH']}",
           "REMNA_PROBE": str(ROOT / "lib/port-probe.py"), "REMNA_PANEL_TRACE": str(trace),
           "REMNA_TEST_TOOL": str(tool)}

    def test(tls_port):
        return subprocess.run(["bash", str(ROOT / "remna-ssh"), "--panel", "panel-alias", "node-alias"],
                              capture_output=True, timeout=12,
                              env={**env, "REMNA_TEST_PORT": free_port(), "REMNA_TLS_PORT": tls_port})

    cert, key = fixture / "cert.pem", fixture / "key.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-subj", "/CN=remna-panel-test", "-keyout", str(key), "-out", str(cert)],
                   check=True, capture_output=True, timeout=10)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(8)

        def serve_tls():
            connection, _ = listener.accept()
            with connection, context.wrap_socket(connection, server_side=True):
                pass

        thread = threading.Thread(target=serve_tls, daemon=True)
        thread.start()
        passed = test(str(listener.getsockname()[1]))
        thread.join(timeout=8)
        assert not thread.is_alive()

    assert passed.returncode == 0, passed
    success = passed.stdout.decode()
    assert "\r  Проверка с панели panel-alias\r\n" in success
    assert "\r  ✓ " in success and "TLS отвечает.\r\n  ✓ " in success
    assert success.count("Данные прошли в обе стороны.") == 1
    assert "REMNA_PROBE" not in success and "\x1e" not in success
    assert trace.read_text() == "panel\n"

    with socket.socket() as closed_tls:
        closed_tls.bind(("127.0.0.1", 0))
        failed = test(str(closed_tls.getsockname()[1]))
    assert failed.returncode == 1, failed
    failure = failed.stdout.decode()
    assert "\r  × " in failure
    assert any(message + "\r\n" in failure for message in (
        "Подключение отклонено.", "Панель не дождалась подключения."
    )), failure
    assert failure.count("Данные прошли в обе стороны.") == 1
    assert trace.read_text() == "panel\npanel\n"

    with socket.socket() as stalled_tls:
        stalled_tls.bind(("127.0.0.1", 0))
        stalled_tls.listen()
        stalled_tls.settimeout(8)

        def wait_for_disconnect():
            connection, _ = stalled_tls.accept()
            with connection:
                connection.settimeout(8)
                while connection.recv(4096):
                    pass

        thread = threading.Thread(target=wait_for_disconnect, daemon=True)
        thread.start()
        stalled = test(str(stalled_tls.getsockname()[1]))
        thread.join(timeout=8)
        assert not thread.is_alive()
    assert stalled.returncode == 1, stalled
    report = stalled.stdout.decode()
    assert "TCP открыт, TLS не ответил вовремя.\r\n" in report, report
    assert "timed out" not in report and "_ssl" not in report

    if sys.platform.startswith("linux"):
        # A selected SSH alias with no usable address hint still starts the real
        # preflight and exchanges TCP/UDP data through the launcher relay.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp_socket:
            udp_socket.bind(("127.0.0.1", 0))
            udp_port = str(udp_socket.getsockname()[1])
        tool.write_text(
            '#!/usr/bin/env bash\n'
            'set -euo pipefail\n'
            '[[ $1 != --supports-ssh-menu && $1 != --supports-panel-probe ]] || exit 0\n'
            '[[ $1 != --supports-panel-source-host ]] || exit 1\n'
            'source lib/common.sh\nsource lib/ui.sh\nsource lib/manager.sh\nsource lib/port-preflight.sh\n'
            'security_detect_vpn_ports() { :; }\nss() { :; }\n'
            'PROJECT_DIR=$PWD\nUI_INTERACTIVE=yes\nUI_BOLD=\nUI_RESET=\nENABLE_SELFSTEAL=no\n'
            'SSH_MENU_TICKET=$2\nSSH_PANEL_PROBE_HOST=$4\n'
            'port_preflight standalone "$REMNA_TEST_PORT" "$REMNA_TEST_UDP/udp" "" ""\n',
            encoding="utf-8",
        )
        preflight = subprocess.run(
            ["bash", str(ROOT / "remna-ssh"), "--panel", "panel-alias", "node-alias"],
            cwd=ROOT, input="\n", text=True, capture_output=True, timeout=12,
            env={**env, "REMNA_TEST_PORT": free_port(), "REMNA_TEST_UDP": udp_port, "REMNA_TEST_PREFLIGHT": "yes"},
        )
        assert preflight.returncode == 0, (preflight.stdout, preflight.stderr)
        assert "Данные прошли в обе стороны." in preflight.stdout
        assert "UDP-пакеты прошли в обе стороны." in preflight.stdout
        assert "Исходящий IP панели · 127.0.0.1" in preflight.stdout
        assert "IP панели →" not in preflight.stderr and "api.ipify.org" not in preflight.stderr

print("Проверены автоматический запуск, выравнивание отчёта и причины ошибок на русском.")
