"""Filesystem checks shared by doctor, backups and image downloads."""
import json
import os
from pathlib import Path
import subprocess
import sys

MIB = 1024 ** 2
DEFAULTS = dict(warn_percent=80, critical_percent=90, warn_mib=2048, critical_mib=1024, image_mib=512)


def thresholds(directory):
    path = Path(directory) / "storage.json"
    try:
        values = json.loads(path.read_text())
    except FileNotFoundError:
        return DEFAULTS
    if not isinstance(values, dict) or values.keys() - DEFAULTS.keys():
        raise ValueError
    limits = {**DEFAULTS, **values}
    if not (all(type(v) is int and v > 0 for v in limits.values()) and
            limits["warn_percent"] < limits["critical_percent"] <= 100 and
            limits["warn_mib"] > limits["critical_mib"]):
        raise ValueError
    return limits


def existing(path):
    path = Path(path).resolve()
    while not path.exists():
        path = path.parent
    return path


def docker_root(timeout=5):
    try:
        root = subprocess.check_output(
            ["docker", "--host", "unix:///var/run/docker.sock", "info", "--format", "{{.DockerRootDir}}"],
            stderr=subprocess.DEVNULL, text=True, timeout=timeout).strip()
        if root.startswith("/") and Path(root).is_dir():
            return root
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def inspect(path, limits, reserve=0, files=0):
    fs = os.statvfs(existing(path))
    used = fs.f_blocks - fs.f_bfree
    free = fs.f_bavail * fs.f_frsize - reserve
    total = used + fs.f_bavail
    if total <= 0:
        raise ValueError
    percent = 100 * (used * fs.f_frsize + reserve) // (total * fs.f_frsize)
    available = fs.f_favail - files if fs.f_files else None
    inode_percent = 100 * (fs.f_files - available) // fs.f_files if fs.f_files else None
    status = "healthy"
    for level, state in (("warn", "degraded"), ("critical", "failed")):
        if (max(percent, inode_percent or 0) >= limits[level + "_percent"] or
                free < limits[level + "_mib"] * MIB):
            status = state
    return dict(status=status, path=str(path), device=existing(path).stat().st_dev, used_percent=percent, free_mib=free // MIB,
                free_inodes=available, inode_percent=inode_percent)


def report(state, backup, config, docker):
    try:
        limits = thresholds(config)
    except (OSError, ValueError):
        return dict(status="unknown", reason="storage.json")
    paths = dict(root="/", logs="/var/log", state=state, backups=backup)
    if docker:
        paths["docker"] = docker_root()
        if Path("/var/lib/containerd").is_dir():
            paths["containerd"] = "/var/lib/containerd"
    result = {}
    for key, path in paths.items():
        try:
            result[key] = inspect(path, limits) if path else dict(status="unknown")
        except (ValueError, OSError):
            result[key] = dict(status="unknown")
    status = max((x["status"] for x in result.values()), key=["healthy", "degraded", "unknown", "failed"].index)
    return dict(status=status, paths=result)


def guard(config, action, *args):
    limits = thresholds(config)
    if action == "image":
        # On a busy fresh VPS, docker info can take longer than a status probe.
        targets = [docker_root(timeout=30)]
        if Path("/var/lib/containerd").is_dir():
            targets.append("/var/lib/containerd")
        reserve, files = limits["image_mib"] * MIB, 0
    else:
        targets = args[:1]
        reserve, files = MIB, 32
        sources = [p for p in args[1:] if os.path.lexists(p)]
        if sources:
            for option in ("--bytes", "--inodes"):
                value = int(subprocess.check_output(
                    ["du", "-sc", option, "--", *sources], timeout=60).splitlines()[-1].split()[0])
                if option == "--bytes":
                    reserve += value
                else:
                    files += value
                    reserve += value * 4096
    for target in targets:
        if not target:
            raise ValueError
        data = inspect(target, limits, reserve, files)
        if data["status"] != "healthy":
            print(f"{target} с учётом резерва {reserve // MIB} МиБ останется "
                  f"{data['free_mib']} МиБ, занято {data['used_percent']}%, "
                  f"свободно inode {data['free_inodes']}.", file=sys.stderr)
        if data["status"] == "failed":
            return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(guard(*sys.argv[1:]))
    except (OSError, ValueError, subprocess.SubprocessError):
        sys.exit("Не удалось проверить запас места. Проверьте раздел, Docker и storage.json.")
