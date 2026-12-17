"""Local observations only. Do not copy container configuration or command output to the report."""
import ipaddress
import json
from pathlib import Path
import re
import socket
import ssl
import subprocess
import sys
import time

import storage

DOCKER = ("docker", "--host", "unix:///var/run/docker.sock")


def run(*args):
    try:
        return subprocess.check_output(args, timeout=5, stderr=subprocess.DEVNULL, text=True).strip()
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return None


def read(path):
    try:
        return Path(path).read_text().strip()
    except (OSError, UnicodeError):
        return None


def check(status, **extra):
    return {"status": status, **extra}


def service(unit):
    state = run("systemctl", "show", unit, "-p", "ActiveState", "--value")
    return {"active": "healthy", "activating": "starting", "reloading": "starting",
            "inactive": "failed", "failed": "failed", "deactivating": "failed"}.get(state, "unknown")


def reboot():
    images = [p.name[8:] for p in Path("/boot").glob("vmlinuz-*") if p.is_file()]
    latest = max(images, default=None, key=lambda x: [int(n) for n in re.findall(r"\d+", x)])
    return dict(required=Path("/run/reboot-required").exists(),
                reason=read("/run/reboot-required"), packages=(read("/run/reboot-required.pkgs") or "").split(),
                running_kernel=run("uname", "-r"),
                newest_kernel=latest)


def certificate(domain, directory):
    try:
        context = ssl.create_default_context()
        with socket.create_connection(("127.0.0.1", 8443), timeout=3) as sock:
            with context.wrap_socket(sock, server_hostname=domain) as tls:
                expiry = ssl.cert_time_to_seconds(tls.getpeercert()["notAfter"])
                der = tls.getpeercert(binary_form=True)
        same = None
        if directory is not None:
            if not re.fullmatch(r"[a-zA-Z0-9.-]+", domain) or ".." in domain:
                return check("unknown")
            cert = directory / domain.rstrip(".") / "fullchain.pem"
            first = cert.read_text().split("-----END CERTIFICATE-----", 1)[0] + "-----END CERTIFICATE-----"
            same = der == ssl.PEM_cert_to_DER_cert(first)
        status = "failed" if same is False else "degraded" if expiry < time.time() + 14 * 86400 else "healthy"
        return check(status, expires_at=int(expiry), disk_matches=same)
    except (OSError, ValueError, KeyError):
        return check("failed", reason="local_tls_or_certificate")


def logging_status(log):
    driver = log.get("Type")
    options = log.get("Config") or {}
    size, count = options.get("max-size", ""), options.get("max-file", "")
    if driver == "local":
        size, count = size or "20m", count or "5"
    bounded = bool(re.fullmatch(r"[1-9][0-9]*[kmg]?", size, re.I) and re.fullmatch(r"[1-9][0-9]*", count))
    if driver not in ("json-file", "local"):
        return check("unknown", driver=driver)
    return check("healthy" if bounded else "degraded", driver=driver, max_size=size, max_file=count)


def profile_checks(profile):
    # Compare only the explicitly reviewed sockopt fields and Xray release.
    raw = run(*DOCKER, "exec", "remnanode", "/usr/local/bin/rw-core", "version")
    match = re.match(r"Xray (\d+\.\d+\.\d+)\b", raw or "")
    version = match[1] if match else None
    unsupported = set()
    for item in (profile.get("inbounds") or []) + (profile.get("outbounds") or []):
        sockopt = ((item.get("streamSettings") or {}).get("sockopt") or {})
        unsupported.update({"tcpKeepAliveCount", "tcpNoDelay", "healthCheckTimeout"}.intersection(sockopt))
    return dict(version=version, unsupported_sockopt=sorted(unsupported) if version == "26.11.9" else None)


def public(address):
    if address == "*":
        return True
    try:
        addr = ipaddress.ip_address(address.strip("[]").split("%")[0])
        addr = getattr(addr, "ipv4_mapped", None) or addr
        return not (addr.is_loopback or addr.is_link_local or addr.is_multicast)
    except ValueError:
        return False


def owned_inbounds(pids, detected):
    sockets = run("ss", "-H", "-lntup")
    if sockets is None:
        return None
    owned = set()
    for line in sockets.splitlines():
        fields = line.split()
        if len(fields) < 6:
            continue
        address, _, port = fields[4].rpartition(":")
        owners = set(re.findall(r"pid=(\d+),", line))
        if public(address) and owners and all(pids.get(pid) in ("rw-core", "xray") for pid in owners):
            owned.add(port + "/" + fields[0])
    return sorted(owned.intersection(detected))


def node_checks(checks, docker_state, port, expected, detected, external, seen):
    docker = {"active": "healthy", "activating": "starting", "reloading": "starting",
              "inactive": "failed", "failed": "failed"}.get(docker_state, "unknown")
    checks["docker"] = check(docker)
    for name in ("container", "management", "xray", "inbounds", "logging"):
        checks[name] = check("unknown")
    if docker != "healthy":
        return False
    fmt = '{"state":{{json .State.Status}},"log":{{json .HostConfig.LogConfig}}}'
    raw = run(*DOCKER, "container", "inspect", "--format", fmt, "remnanode")
    if not raw:
        if run(*DOCKER, "info", "--format", "{{.ServerVersion}}"):
            checks["container"] = check("failed", reason="missing")
        else:
            checks["docker"] = check("failed", reason="unreachable")
        return False
    data = json.loads(raw)
    state = data["state"]
    checks["logging"] = logging_status(data["log"])
    checks["container"] = check("healthy" if state == "running" else
                                "starting" if state in ("restarting", "created") else "failed",
                                state=state, external=external)
    if state != "running":
        return False
    processes = run(*DOCKER, "top", "remnanode", "-eo", "pid,comm")
    pids = dict(re.findall(r"^\s*(\d+)\s+(\S+)\s*$", processes or "", re.M))
    sockets = run("ss", "-H", "-ltnp", "sport = :" + port) if port.isdecimal() else None
    if sockets is not None and pids:
        owners = set(re.findall(r"pid=(\d+),", sockets))
        reachable = any(public(line.split()[3].rsplit(":", 1)[0])
                        for line in sockets.splitlines() if len(line.split()) >= 5)
        checks["management"] = check("healthy" if reachable and owners and owners <= pids.keys() else "failed", port=port)
    # This command reads the node's local control socket. Only filtered findings leave this process.
    raw = run(*DOCKER, "exec", "remnanode", "cli", "--dump-config-raw")
    try:
        profile = json.loads(raw) if raw else None
    except ValueError:
        profile = None
    xray = any(comm in ("xray", "rw-core") for comm in pids.values())
    waiting = (not seen and not external and bool(pids) and not xray and profile == {} and
               checks["management"]["status"] == "healthy")
    if waiting:
        checks["xray"] = check("starting", reason="waiting_profile")
        checks["inbounds"] = check("starting", expected=expected)
        return True
    if pids:
        checks["xray"] = check("healthy" if xray else "failed", profile=bool(profile) if isinstance(profile, dict) else None)
        if xray and isinstance(profile, dict) and profile:
            details = profile_checks(profile)
            checks["xray"].update(details)
            if details["unsupported_sockopt"]:
                checks["xray"].update(status="degraded", reason="unsupported_sockopt")
    actual = owned_inbounds(pids, detected.split()) if pids and detected != "unknown" else None
    if actual is not None:
        missing = sorted(set(expected) - set(actual))
        checks["inbounds"] = check("healthy" if xray and actual and not missing else "failed",
                                    expected=expected, listening=actual, missing=missing)
    return False


def overall(checks):
    # A broken optional exit does not imply failure of the node or direct traffic.
    states = {v["status"] if k != "psiphon" or v["status"] == "healthy" else "degraded"
              for k, v in checks.items()}
    for level in ("failed", "degraded", "starting", "unknown", "healthy"):
        if level in states:
            return level
    return "unknown"


def diagnose(args, probes):
    config, state, backup, mode, external, docker, port, vpn, detected, guard, web, domain, owned = args
    firewall, psi = probes
    checks = {}
    waiting = False
    if mode == "invalid":
        checks["configuration"] = check("failed")
    if firewall is not None:
        checks["firewall"] = firewall
        checks["fail2ban"] = check("healthy" if run("fail2ban-client", "status", "sshd") is not None else "failed")
    if guard != "off":
        checks["traffic_guard"] = check(guard)
    if psi is not None:
        checks["psiphon"] = psi
    if web:
        checks[web] = check(service(web + ".service"))
        cert_dir = Path(state) / "nginx-certbot/config/live" if owned == "yes" else None
        if cert_dir and (Path(state) / "shared-tls/source").is_file():
            cert_dir = Path(state) / "shared-tls/live"
        if web == "nginx":
            timer = "remna-node-setup-certbot.timer" if cert_dir else "certbot.timer"
            checks["renewal"] = check(service(timer) if run("systemctl", "is-enabled", timer) == "enabled" else "failed")
        checks["certificate"] = certificate(domain, cert_dir)
    node = bool(port or external == "yes")
    if node:
        seen = read(Path(state) / "profile-port") == port
        waiting = node_checks(checks, docker, port, vpn.split(), detected, external == "yes", seen)
    elif vpn:
        checks["inbounds"] = check("unknown" if detected == "unknown" else
                                    "healthy" if set(vpn.split()) <= set(detected.split()) else "failed")
    configured = mode != "no" or bool(checks)
    checks["storage"] = storage.report(state, backup, config, (node or psi is not None) and docker == "active")
    routes = run("ip", "-j", "route", "show", "default")
    checks["local_route"] = check("unknown" if routes is None else "healthy" if json.loads(routes) else "failed")
    return dict(schema=1, checked_at=int(time.time()), boot_id=read("/proc/sys/kernel/random/boot_id"),
                status=overall(checks) if configured else "unknown", configured=configured, checks=checks,
                waiting_profile=waiting, reboot=reboot())


if __name__ == "__main__":
    try:
        report = diagnose(sys.argv[1:], json.load(sys.stdin))
    except (ValueError, KeyError, TypeError, OSError):
        report = dict(status="unknown", boot_id=read("/proc/sys/kernel/random/boot_id"), checks={"doctor": check("unknown")})
    print(json.dumps(report, ensure_ascii=False))
    sys.exit(0 if report["status"] == "healthy" else 1)
