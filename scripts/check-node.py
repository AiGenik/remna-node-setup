#!/usr/bin/env python3
"""Read one node from a controller. Never copy control-plane credentials to a node or bridge."""
import argparse
import http.client
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
from uuid import UUID


def ssh(target, command):
    if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_@.:-]*", target):
        raise ValueError
    return subprocess.run(
        ["ssh", "-n", "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oForwardAgent=no",
         "-oControlPath=none", "-oClearAllForwardings=yes", "-oConnectTimeout=6", target, command],
        capture_output=True, timeout=35, check=False)


def node(target, previous):
    try:
        result = ssh(target, "sudo -n /usr/local/bin/remna-node-setup doctor --json")
        data = json.loads(result.stdout)
        boot = UUID(data["boot_id"])
        reboot = data["reboot"]["required"]
        status = data["status"]
        if data["schema"] != 1 or status not in ("healthy", "failed", "degraded", "starting", "unknown"):
            raise ValueError
        if status == "healthy" and result.returncode:
            raise ValueError
        changed = previous != boot if previous else None
        return dict(status=status, boot_id=str(boot), changed=changed, reboot_required=reboot)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
        return dict(status="unknown")


def panel(host, token_file, uuid):
    try:
        if not re.fullmatch(r"[a-zA-Z0-9.-]+(:[0-9]+)?", host) or token_file.stat().st_mode & 0o077:
            raise ValueError
        token = token_file.read_text().strip()
        if not token:
            raise ValueError
        # Direct HTTPS only. Never send the bearer token through redirects.
        connection = http.client.HTTPSConnection(host, timeout=8)
        try:
            connection.request("GET", "/api/nodes/" + str(uuid), headers={"Authorization": "Bearer " + token})
            response = connection.getresponse()
            if response.status != 200:
                return "unknown"
            row = json.loads(response.read(1024 * 1024))["response"]
        finally:
            connection.close()
        if UUID(row["uuid"]) != uuid or not all(type(row[k]) is bool for k in ("isDisabled","isConnecting","isConnected")):
            return "unknown"
        if row["isDisabled"]:
            return "failed"
        if row["isConnecting"]:
            return "starting"
        return "healthy" if row["isConnected"] else "failed"
    except (OSError, http.client.HTTPException, ValueError, TypeError, KeyError, AttributeError):
        return "unknown"


def bridge(target, address, port):
    # A single TCP connect to the declared application endpoint, from the selected bridge.
    probe = """import socket,sys
try:
    socket.create_connection((sys.argv[1],int(sys.argv[2])),timeout=5).close()
except OSError:
    sys.exit(10)
"""
    try:
        result = ssh(target, shlex.join(["python3", "-c", probe, address, str(port)]))
        return {0: "healthy", 10: "failed"}.get(result.returncode, "unknown")
    except (OSError, ValueError, subprocess.SubprocessError):
        return "unknown"


def main():
    parser = argparse.ArgumentParser(description="Сверка локального статуса, панели и TCP с каждого моста")
    parser.add_argument("node", help="SSH-профиль ноды")
    parser.add_argument("--panel", required=True, help="имя HTTPS-сервера панели, без пути")
    parser.add_argument("--token-file", type=Path, required=True, help="файл токена на управляющей машине, режим 0600")
    parser.add_argument("--uuid", type=UUID, required=True)
    parser.add_argument("--address", required=True, help="адрес входа ноды с моста")
    parser.add_argument("--port", type=int, default=443)
    parser.add_argument("--bridge", action="append", required=True, help="SSH-профиль моста, допускается несколько")
    parser.add_argument("--previous-boot", type=UUID, help="ожидается новый boot_id после ручной перезагрузки")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Недопустимый TCP-порт.")
    local = node(args.node, args.previous_boot)
    api = panel(args.panel, args.token_file, args.uuid)
    routes = {name: bridge(name, args.address, args.port) for name in args.bridge}
    ok = (local["status"] == api == "healthy" and all(r == "healthy" for r in routes.values())
          and local["changed"] is not False and local["reboot_required"] is False)
    print(json.dumps(dict(checked_at=int(time.time()), node=args.node, local=local,
                          panel=api, bridge_tcp=routes, ready=ok), ensure_ascii=False))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
