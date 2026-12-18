import json
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path


PROBE = Path(__file__).resolve().parents[1] / "lib/port-probe.py"
SERVER = '''
import asyncio, ipaddress, runpy, sys
path, source, mode, *ports = sys.argv[1:]
probe = runpy.run_path(path)["probe"]
ticket = "a" * 32 if mode != "manual" else None
auto_source = mode == "discover"
sources = set() if auto_source else {ipaddress.ip_address(source)}
sys.exit(not asyncio.run(probe("127.0.0.1", sources, list(map(int, ports)),
                              2, ticket=ticket, auto_source=auto_source)))
'''


def reserve(host="127.0.0.1"):
    sock = socket.socket()
    sock.bind((host, 0))
    return sock


@contextmanager
def running(source, *ports):
    with subprocess.Popen(
        [sys.executable, "-u", "-c", SERVER, str(PROBE), source, "manual", *map(str, ports)],
        stdout=subprocess.PIPE, text=True,
    ) as process:
        try:
            lines = []
            for line in process.stdout:
                if line.startswith("python3 - "):
                    lines.append(line)
                    break
            assert lines, "Не сформирована команда для панели"
            for line in process.stdout:
                lines.append(line)
                if line.strip() == "REMNA_PROBE":
                    break
            yield process, "".join(lines), shlex.split(lines[0])[3]
        finally:
            if process.poll() is None:
                process.kill()


with reserve() as first, reserve() as second:
    first_port, second_port = first.getsockname()[1], second.getsockname()[1]
with running("127.0.0.1", first_port, second_port) as (server, command, _):
    client = subprocess.run(["bash", "-c", command], capture_output=True, text=True, timeout=6, check=True)
    assert client.stdout.count("обмен в обе стороны прошёл") == 2
    output, _ = server.communicate(timeout=4)
    assert server.returncode == 0 and output.count("обмен с 127.0.0.1 прошёл") == 2

with running("127.0.0.1", first_port) as (server, _, token):
    with socket.create_connection(("127.0.0.1", first_port), timeout=2) as connection:
        with connection.makefile("rb") as reply:
            payload = token.encode() * 128
            connection.sendall(payload)
            assert reply.read(len(payload)) == payload
    output, _ = server.communicate(timeout=4)
    assert server.returncode == 1 and "запрос дошёл, получение ответа не подтверждено" in output

with running("127.0.0.1", first_port) as (server, _, token):
    with socket.create_connection(("127.0.0.1", first_port), timeout=2) as connection:
        connection.sendall(token.encode() * 64)
    output, _ = server.communicate(timeout=4)
    assert server.returncode == 1 and "TCP открыт, тестовые данные не дошли целиком" in output

with subprocess.Popen([sys.executable, "-u", "-c", SERVER, str(PROBE), "", "discover", str(first_port)],
                      stdout=subprocess.PIPE) as server:
    frame = bytearray()
    for byte in iter(lambda: server.stdout.read(1), b""):
        if byte == b"\x1f":
            break
        frame.extend(byte)
    token = json.loads(frame.removeprefix(b"\x1e"))["token"]
    wrong_token = ("1" if token[0] == "0" else "0") + token[1:]
    with socket.create_connection(("127.0.0.1", first_port), timeout=2) as connection:
        connection.sendall(wrong_token.encode() * 128)
        assert connection.recv(1) == b""
    output, _ = server.communicate(timeout=4)
    assert server.returncode == 1
    assert "Исходящий IP панели".encode() not in output

with subprocess.Popen([sys.executable, "-u", "-c", SERVER, str(PROBE), "127.0.0.1", "auto", str(first_port)],
                      stdout=subprocess.PIPE) as server:
    frame = bytearray()
    for byte in iter(lambda: server.stdout.read(1), b""):
        if byte == b"\x1f":
            break
        frame.extend(byte)
    token = json.loads(frame.removeprefix(b"\x1e"))["token"]
    with socket.create_connection(("127.0.0.1", first_port), timeout=2) as connection:
        connection.sendall(token.encode() * 64)
    report, _ = server.communicate(timeout=4)
    assert server.returncode == 1
    assert report.decode().splitlines() == [f"  × {first_port:>5}/tcp · TCP открыт, данные дошли не полностью."]

with running("127.0.0.2", first_port) as (server, command, _):
    client = subprocess.run(["bash", "-c", command], capture_output=True, text=True, timeout=6)
    assert client.returncode == 1
    output, _ = server.communicate(timeout=4)
    assert server.returncode == 1 and "нет подключения с разрешённого IP" in output
    assert "Тестовый пакет панели пришёл с другого IP (127.0.0.1)" in output

with tempfile.TemporaryDirectory() as session_dir:
    marker = Path(session_dir) / "menu-session"
    marker.write_text("session-1\n", encoding="ascii")
    with subprocess.Popen(
        [sys.executable, "-u", str(PROBE), "127.0.0.1", "127.0.0.1", str(first_port)],
        stdout=subprocess.PIPE, text=True,
        env={**os.environ, "UI_MENU_SESSION_ID": "session-1", "UI_MENU_SESSION_PATH": str(marker)},
    ) as superseded_srv:
        try:
            for line in superseded_srv.stdout:
                if line.strip() == "REMNA_PROBE":
                    break
            with socket.create_connection(("127.0.0.1", first_port), timeout=2):
                started = time.monotonic()
                marker.write_text("session-2\n", encoding="ascii")
                superseded_srv.communicate(timeout=2)
                assert time.monotonic() - started < 1.5
                assert superseded_srv.returncode == 1
            with reserve() as check_free:
                assert check_free.getsockname()[1] > 0
        finally:
            if superseded_srv.poll() is None:
                superseded_srv.kill()

with reserve("0.0.0.0") as occupied:
    occupied.listen()
    with running("127.0.0.1", occupied.getsockname()[1], first_port) as (server, command, _):
        subprocess.run(["bash", "-c", command], capture_output=True, text=True, timeout=6, check=True)
        server.communicate(timeout=4)
        assert server.returncode == 1
        with socket.create_connection(occupied.getsockname(), timeout=2):
            incoming, _ = occupied.accept()
            incoming.close()

with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp_sock:
    udp_sock.bind(("127.0.0.1", 0))
    udp_port = udp_sock.getsockname()[1]
with subprocess.Popen(
    [sys.executable, "-u", str(PROBE), "--udp", str(udp_port), "127.0.0.1", "127.0.0.1"],
    stdout=subprocess.PIPE, text=True,
) as udp_srv:
    try:
        lines = []
        for line in udp_srv.stdout:
            if line.startswith("python3 - "):
                lines.append(line)
                break
        assert lines, "Не сформирована UDP-команда для панели"
        for line in udp_srv.stdout:
            lines.append(line)
            if line.strip() == "REMNA_PROBE":
                break
        udp_client = subprocess.run(["bash", "-c", "".join(lines)], capture_output=True, text=True, timeout=6, check=True)
        assert f"{udp_port}/udp: обмен в обе стороны прошёл" in udp_client.stdout
        udp_out, _ = udp_srv.communicate(timeout=4)
        assert udp_srv.returncode == 0 and f"✓ {udp_port}/udp · обмен с 127.0.0.1 прошёл" in udp_out
    finally:
        if udp_srv.poll() is None:
            udp_srv.kill()

outbound = subprocess.run([sys.executable, str(PROBE), "--outbound", "127.0.0.1"],
                          capture_output=True, text=True, timeout=6, check=True)
assert "нода → 127.0.0.1 · маршрут и отклик подтверждены" in outbound.stdout

print("Проверены обмен TCP/UDP в обе стороны, --outbound, неполный обмен, ограничение по IP и занятый порт.")
