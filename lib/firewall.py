"""Local UFW/Docker checks and an explicit, narrowly scoped after.rules repair."""
import difflib
import ipaddress
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import sys
import tempfile

AFTER = Path("/etc/ufw/after.rules")
START = "# BEGIN UFW AND DOCKER"
END = "# END UFW AND DOCKER"
DECLARATION = ":ufw-user-forward - [0:0]\n"
DOCKER = ("docker", "--host", "unix:///var/run/docker.sock")
PANEL = runpy.run_path(str(Path(__file__).with_name("ufw-panel.py")))


def read(*args, stdin=""):
    try:
        job = subprocess.run(args, input=stdin, text=True, capture_output=True, timeout=5,
                             env={**os.environ, "LC_ALL": "C", "DOCKER_CONTEXT": "", "DOCKER_HOST": ""})
        if job.returncode == 0:
            return job.stdout
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        pass
    return None


def setting(path, key):
    try:
        lines = Path(path).read_text().splitlines()
    except OSError:
        return None
    values = [line.split("=", 1)[1].strip().strip('"') for line in lines if line.strip().startswith(key + "=")]
    return values[-1] if values else None


def block(text):
    """Only recognize a separate filter transaction belonging to ufw-docker."""
    if START not in text and END not in text:
        if re.search(r"(?m)^-A DOCKER-USER .*?-j ufw-user-forward\b", text) and DECLARATION not in text:
            raise ValueError("after.rules содержит неизвестный блок DOCKER-USER без объявления ufw-user-forward")
        return ""
    if text.count(START) != 1 or text.count(END) != 1:
        raise ValueError("неоднозначные границы блока Docker в after.rules")
    match = re.search(r"(?ms)^# BEGIN UFW AND DOCKER\n(\*filter\n.*?^COMMIT\n)# END UFW AND DOCKER$", text)
    if not match:
        raise ValueError("неизвестный формат блока Docker в after.rules")
    body = match[1]
    directives = [s for s in body.splitlines()[1:-1] if s and not s.startswith("#")]
    if (directives.count(":DOCKER-USER - [0:0]") != 1 or
            directives.count("-A DOCKER-USER -j ufw-user-forward") != 1 or
            directives.count(DECLARATION.strip()) > 1 or
            any(not re.fullmatch(r":(?:ufw-user-forward|ufw-docker-logging-deny|DOCKER-USER) - \[0:0\]"
                                 r"|-A (?:DOCKER-USER|ufw-docker-logging-deny) .+", line)
                for line in directives)):
        raise ValueError("неподдерживаемые правила в блоке Docker в after.rules")
    if DECLARATION.strip() in directives and directives.index(DECLARATION.strip()) > directives.index("-A DOCKER-USER -j ufw-user-forward"):
        raise ValueError("объявление ufw-user-forward в after.rules находится после первого перехода")
    return body


def jumped(rules, source, target):
    for line in rules:
        if line == f"-A {source} -j {target}":
            return True
        if line in (f"-A {source} -j {action}" for action in ("ACCEPT", "RETURN", "DROP", "REJECT")):
            break
    return False


def check_input(lines, family, port, panel, ssh, vpn, managed, fail):
    prefix = "ufw" if family == 4 else "ufw6"
    before, user = prefix + "-before-input", prefix + "-user-input"
    if "-P INPUT DROP" not in lines:
        fail(f"IPv{family} отсутствует политика INPUT DROP")
    if not jumped(lines, "INPUT", before) or not jumped(lines, before, user):
        fail(f"IPv{family} отсутствует действующий переход INPUT → {before} → {user}")
    if port:
        try:
            # An earlier direct ACCEPT can bypass the UFW user chain.
            for line in lines:
                if not line.startswith(("-A INPUT ", "-A " + before + " ")) or " -j ACCEPT" not in line:
                    continue
                if " -i lo " in line and " ! " not in line:
                    continue
                if re.search(r"--(?:ct)?state (?:ESTABLISHED|RELATED|INVALID)(?:,(?:ESTABLISHED|RELATED|INVALID))* ", line):
                    continue
                PANEL["check"]([re.sub(r"^-A \S+ ", "-A " + user + " ", line)], family, int(port), "")
            # Legacy hosts may rely on the default INPUT DROP.
            result = PANEL["check"](lines, family, int(port), panel)
            if result != "protected" and managed:
                fail(f"IPv{family} нет запрета для остальных адресов на TCP {port}")
        except (ValueError, IndexError):
            fail(f"IPv{family} нарушены ограничения доступа панели на TCP {port}")
    if family != 4:
        return
    for entry in dict.fromkeys(vpn.split() + ([ssh + "/tcp"] if ssh else [])):
        number, proto = entry.split("/")
        for line in lines:
            if not line.startswith("-A " + user + " "):
                continue
            fields = shlex.split(line)
            if "-p" in fields and fields[fields.index("-p") + 1] != proto:
                continue
            key = next((k for k in ("--dport", "--dports") if k in fields), None)
            if key and not PANEL["includes"](fields[fields.index(key) + 1], int(number)):
                continue
            if "-s" in fields and number != ssh:
                continue
            if "-j" not in fields:
                continue
            target = fields[fields.index("-j") + 1]
            if target in ("ACCEPT", "ufw-user-limit-accept"):
                break
            if target in ("DROP", "REJECT") and "-s" not in fields:
                fail(f"IPv4 запрет перед разрешением {entry}")
                break
        else:
            fail(f"IPv4 нет разрешения {entry} в {user}")


def docker_policy(port, lines, body, data, fail):
    routes = []
    for family in ("-4", "-6"):
        routes.extend(json.loads(read("ip", "-j", family, "route", "show", "default") or "[]"))
    data["interfaces"] = sorted({route["dev"] for route in routes if "dev" in route})
    if not data["interfaces"]:
        fail("внешний интерфейс не определён", "unknown")
    if read("systemctl", "is-active", "--quiet", "docker.service") is None:
        if port:
            fail("Docker недоступен для проверки сети", "unknown")
        return
    ids = read(*DOCKER, "ps", "-q")
    fmt = '{"name":{{json .Name}},"mode":{{json .HostConfig.NetworkMode}},"ports":{{json .NetworkSettings.Ports}}}'
    raw = read(*DOCKER, "inspect", "--type", "container", "--format", fmt, *ids.split()) if ids and ids.strip() else ids
    if raw is None:
        fail("сеть контейнеров недоступна", "unknown")
        return
    public = set()
    for line in raw.splitlines():
        obj = json.loads(line)
        mode = obj["mode"]
        node = obj["name"] == "/remnanode"
        if node:
            data["network_mode"] = mode
        if mode in ("host", "none") or mode.startswith("container:"):
            continue
        for inside, mappings in (obj["ports"] or {}).items():
            for mapping in mappings or []:
                ip = ipaddress.ip_address(mapping["HostIp"])
                outside = mapping["HostPort"]
                data["published"].append(f"{ip}:{outside} → {inside}")
                if ip.is_loopback:
                    continue
                public.add(ip.version)
                if port and ((node and inside == port + "/tcp") or
                             (outside == port and inside.endswith("/tcp"))):
                    fail(f"Docker публикует порт управления в обход INPUT ({outside} → {inside})")
    if port and not data["network_mode"]:
        fail("не удалось определить режим сети remnanode", "unknown")
    backend = (read(*DOCKER, "info", "--format", "{{.FirewallBackend.Driver}}") or "").strip()
    if backend not in ("iptables", "nftables"):
        # iptables-nft is still Docker's iptables backend.
        if "table ip docker-bridges" in (read("nft", "list", "tables") or ""):
            backend = "nftables"
        elif "-N DOCKER" in lines or "-N DOCKER-FORWARD" in lines:
            backend = "iptables"
        else:
            backend = "unknown"
    data["docker_backend"] = backend
    if backend == "iptables" and body:
        if 4 in public and not re.search(r"(?m)^-A (?:DOCKER-USER|ufw-docker-logging-deny) .*?-j (?:DROP|REJECT)\b", body):
            fail("IPv4 ограничения опубликованных портов не подтверждены", "unknown")
        public.add(4)
    if not public:
        return
    if backend != "iptables":
        fail(f"Docker {backend} · ограничения опубликованных портов не подтверждены", "unknown")
        return
    for family in public:
        rules = lines if family == 4 else (read("ip6tables", "-w", "2", "-S") or "").splitlines()
        if family == 6 and not {"-N DOCKER", "-N DOCKER-FORWARD"}.intersection(rules):
            fail("IPv6 обработка опубликованного порта не подтверждена", "unknown")
        elif "-N DOCKER-USER" not in rules or not jumped(rules, "FORWARD", "DOCKER-USER"):
            fail(f"IPv{family} нет перехода FORWARD → DOCKER-USER")
        elif family == 4 and body:
            if not jumped(rules, "DOCKER-USER", "ufw-user-forward"):
                fail("нет перехода DOCKER-USER → ufw-user-forward")
            for rule in body.splitlines():
                if rule.startswith("-A ") and read("iptables", "-w", "2", "-C", *shlex.split(rule)[1:]) is None:
                    fail("в DOCKER-USER отсутствуют правила из after.rules")
                    break
            for iface in re.findall(r"(?m)^-A DOCKER-USER .*?-i (\S+)", body):
                if iface not in data["interfaces"] and read("ip", "link", "show", "dev", iface) is None:
                    fail(f"в DOCKER-USER указан отсутствующий интерфейс {iface}")
        else:
            fail(f"IPv{family} ограничения опубликованных портов не подтверждены", "unknown")


def report(conf, port, panel, ssh, vpn, managed="no"):
    data = {"status": "healthy", "published": [], "network_mode": None, "docker_backend": None}
    messages = []
    severity = ["healthy", "starting", "unknown", "failed"]

    def fail(reason, level="failed"):
        messages.append(("нет данных · " if level == "unknown" else "") + reason)
        if severity.index(level) > severity.index(data["status"]):
            data["status"] = level

    expected = {"LoadState": "loaded", "UnitFileState": "enabled", "ActiveState": "active",
                "SubState": "exited", "Result": "success", "ExecMainStatus": "0"}
    raw = read("systemctl", "show", "ufw.service", "--property=" + ",".join(expected))
    unit = dict(line.split("=", 1) for line in (raw or "").splitlines() if "=" in line)
    data["service"] = unit
    for field, value in expected.items():
        state = unit.get(field)
        if not state:
            fail("ufw.service " + field, "unknown")
        elif state != value:
            starting = field in ("ActiveState", "SubState") and unit.get("ActiveState") == "activating"
            fail(f"ufw.service {field}={state}", "starting" if starting else "failed")
    data["enabled"] = setting(conf, "ENABLED")
    if data["enabled"] != "yes":
        fail("ufw.conf ENABLED=" + (data["enabled"] or "?"), "failed" if data["enabled"] else "unknown")
    status = read("ufw", "status", "verbose")
    if not status:
        fail("ufw status", "unknown")
    elif not status.startswith("Status: active\n") or "Default: deny (incoming)," not in status:
        fail("UFW неактивен или нет deny incoming")
    if port and not panel:
        fail("адреса панели не определены", "unknown")
    body = ""
    try:
        body = block(AFTER.read_text())
        if body and DECLARATION not in body:
            fail("в after.rules не объявлена ufw-user-forward · выполните firewall plan")
    except OSError:
        fail("не удалось прочитать after.rules", "unknown")
    except ValueError as exc:
        fail(str(exc))
    ipv4 = []
    for family, command in ((4, "iptables"), (6, "ip6tables")):
        if family == 6 and setting("/etc/default/ufw", "IPV6") == "no":
            try:
                if Path("/proc/sys/net/ipv6/conf/all/disable_ipv6").read_text().strip() != "1":
                    fail("IPv6 включён при отключённой фильтрации UFW")
            except OSError:
                fail("состояние IPv6", "unknown")
            continue
        rules = read(command, "-w", "2", "-S")
        if not rules:
            fail(f"{command} -S", "unknown")
            continue
        if family == 4:
            ipv4 = rules.splitlines()
        try:
            check_input(rules.splitlines(), family, port, panel, ssh, vpn, managed == "yes", fail)
        except (ValueError, IndexError):
            fail(f"разбор правил IPv{family}", "unknown")
    try:
        docker_policy(port, ipv4, body, data, fail)
    except (KeyError, TypeError, ValueError):
        fail("разбор состояния сети Docker", "unknown")
    data["message"] = " · ".join(messages) or "ufw.service active (exited), автозапуск и правила UFW проверены"
    return data


def prepare(path, preview=True):
    if path.is_symlink() or not path.is_file() or path.stat().st_mode & 0o022 or path.stat().st_uid:
        raise ValueError("Для исправления нужен обычный файл after.rules под управлением root.")
    old = path.read_bytes().decode()
    body = block(old)
    if not body or DECLARATION in body:
        print("Исправление не требуется.")
        return None
    fixed = body.replace(":DOCKER-USER ", DECLARATION + ":DOCKER-USER ", 1)
    new = old.replace(body, fixed, 1)
    if preview:
        print("".join(difflib.unified_diff(old.splitlines(True), new.splitlines(True),
                                           str(path), str(path), n=1)), end="", flush=True)
    # after.rules itself relies on standard chains created by ufw-init.
    # Load only its independent Docker transaction in two fresh namespaces.
    isolate = ("unshare", "--net", "--", "iptables-restore", "-n")
    if read(*isolate, stdin=body) is not None:
        raise ValueError("Ошибка порядка не воспроизвелась, изменений нет.")
    normalized = read("unshare", "--net", "--", "sh", "-ec", "iptables-restore -n && iptables -S", stdin=fixed)
    if normalized is None:
        raise ValueError("Исправление не прошло проверку в пустой сети, изменений нет.")
    # Never redeclare ufw-user-forward on the running host: -n can still
    # flush declared chains and erase existing route permissions.
    live = read("iptables", "-w", "2", "-S")
    if not live or "-N ufw-user-forward" not in live.splitlines():
        raise ValueError("В работающем UFW нет ufw-user-forward.")
    needed = False
    for chain in ("DOCKER-USER", "ufw-docker-logging-deny"):
        if ":" + chain + " " not in fixed:
            continue
        rules = [line for line in live.splitlines() if line.startswith("-A " + chain + " ")]
        wanted = [line for line in normalized.splitlines() if line.startswith("-A " + chain + " ")]
        if rules == wanted:
            continue
        if rules and rules != ["-A DOCKER-USER -j RETURN"]:
            raise ValueError(f"В {chain} найдены действующие правила. Автозамена запрещена.")
        needed = True
    return old, new, body if needed else ""


def apply(path, backup):
    change = prepare(path, preview=False)
    if not change:
        raise ValueError("Файл изменился после проверки.")
    old, new, body = change
    stat = path.stat()
    if not backup.is_file() or backup.read_bytes() != old.encode():
        raise ValueError("Исходник не совпадает с сетевым снимком.")
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        temp.write(new.encode())
    try:
        os.chown(temp.name, stat.st_uid, stat.st_gid)
        os.chmod(temp.name, stat.st_mode & 0o777)
        if path.read_bytes() != old.encode():
            raise ValueError("after.rules изменён во время проверки.")
        os.replace(temp.name, path)
    finally:
        Path(temp.name).unlink(missing_ok=True)
    if body and read("iptables-restore", "-w", "3", "-n", stdin=body) is None:
        raise ValueError("Не удалось загрузить блок Docker.")
    for rule in body.splitlines():
        if rule.startswith("-A ") and read("iptables", "-w", "2", "-C", *shlex.split(rule)[1:]) is None:
            raise ValueError("Правила блока Docker загружены не полностью.")


def connections(port, addresses):
    if not port or not addresses:
        return []
    raw = read("ss", "-Hnt", "state", "established", f"sport = :{int(port)}")
    if raw is None:
        raise ValueError("Не удалось проверить вход с панели.")
    peers = {ipaddress.ip_address(s) for s in addresses.split()}
    sockets = []
    for line in raw.splitlines():
        remote = line.split()[3]
        addr = ipaddress.ip_address(remote.rsplit(":", 1)[0].strip("[]").split("%")[0])
        addr = getattr(addr, "ipv4_mapped", None) or addr
        if addr in peers:
            sockets.append(remote)
    return sockets


def main(args):
    action = args[0]
    if action == "plan":
        return 0 if prepare(AFTER) else 3
    if action == "apply":
        apply(AFTER, Path(args[1]))
    elif action == "record":
        port, peers = args[1:]
        print(json.dumps({"port": port, "peers": peers, "previous": connections(port, peers)}))
    elif action == "confirm":
        prior = json.loads(Path(args[1]).read_text())
        if prior["port"] and prior["peers"]:
            current = connections(prior["port"], prior["peers"])
            if not set(current).difference(prior["previous"]):
                raise ValueError("Нет нового TCP-соединения от панели. Откройте его до подтверждения SSH.")
    else:
        data = report(*args[1:])
        if action == "--json":
            print(json.dumps(data, ensure_ascii=False))
        else:
            print("UFW · " + data["message"])
            if data["network_mode"]:
                print("Docker · {} · {} · интерфейс {} · публикаций {}".format(
                    data["network_mode"], data["docker_backend"],
                    ", ".join(data["interfaces"]) or "?", len(data["published"])))
        return int(data["status"] != "healthy")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, KeyError, ValueError, IndexError) as error:
        sys.exit(f"UFW · {error}")
