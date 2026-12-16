"""One-node Compose handover. Never print environment values or Docker error output."""
import grp
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
from pathlib import Path


class MigrationError(Exception):
    pass


def require(ok, message):
    if not ok:
        raise MigrationError(message)


def docker(*args, cwd=None):
    command = ["docker", "--host", "unix:///var/run/docker.sock", *args]
    result = subprocess.run(command, cwd=cwd, env={"PATH": os.environ["PATH"], "HOME": "/root"},
                            capture_output=True, timeout=60, check=False)
    require(result.returncode == 0, f"Ошибка Docker ({args[0]} {args[1]}). Проверьте проект и локальный образ.")
    return result.stdout.decode()


def inspect(kind, name):
    return json.loads(docker(kind, "inspect", name))[0]


def check_path(path, *, log_bind=False):
    require(path.is_absolute() and path.resolve(strict=True) == path and str(path).isprintable(),
            "Для проекта нужны абсолютные пути без ссылок.")
    for item in (path, *path.parents):
        st = item.stat()
        # Ubuntu ships /var/log as root:syslog 0775. Never relax the check on a project file.
        if (log_bind and path == Path("/var/log/remnanode") and item == Path("/var/log")
                and st.st_uid == 0 and st.st_mode & 0o777 == 0o775 and grp.getgrgid(st.st_gid).gr_name == "syslog"):
            continue
        require(st.st_uid == 0 and not st.st_mode & 0o022,
                "Каталог проекта, файлы и их родители должны быть под контролем root.")


def permissions(path):
    st = path.stat()
    return f"uid={st.st_uid} gid={st.st_gid} {st.st_mode & 0o7777:04o}"


def report_jobs():
    found = False
    for store in (Path("/etc/letsencrypt"), Path("/var/lib/remna-node-setup/nginx-certbot/config")):
        for cert in sorted((store / "live").glob("*/fullchain.pem")):
            found = True
            print("Сертификат", ascii(str(cert)), permissions(cert))
            key = cert.with_name("privkey.pem")
            print("Ключ", permissions(key) if key.is_file() else "не найден")
    if not found:
        print("Сертификаты в хранилищах Certbot не найдены.")
    cron = [Path("/var/spool/cron/crontabs/root"), Path("/etc/crontab")]
    for directory in ("d", "hourly", "daily", "weekly", "monthly"):
        cron.extend(Path("/etc/cron." + directory).glob("*"))
    found = False
    for path in cron:
        if not path.is_file():
            continue
        for number, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
            if line.lstrip().startswith("#") or not re.search("certbot|nginx|remnanode|remnasetup", line):
                continue
            found = True
            stop = "остановка Nginx" if re.search(r"stop\s+nginx|nginx\s+stop", line) else "проверить"
            print("Cron", ascii(str(path)), "строка", number, stop)
    if not found:
        print("Cron — связанных заданий не найдено.")
    result = subprocess.run(["systemctl", "list-timers", "--all", "--plain", "--no-legend", "--no-pager"],
                            capture_output=True, timeout=10, check=False)
    timers = re.findall(r"\b[\w@.-]*(?:certbot|nginx|remna)[\w@.-]*\.timer\b", result.stdout.decode())
    print("Таймеры", ", ".join(sorted(set(timers))) or ("нет данных" if result.returncode else "не найдены"))


PREFIX = "com.docker.compose."
TOKEN = "io.remna-node-setup.migration"
PIN = re.compile(r"(?:docker\.io/)?remnawave/node:v?(\d+\.\d+\.\d+)@sha256:[a-f0-9]{64}")


def project_model(container, project):
    labels = container["Config"]["Labels"]
    source = labels[PREFIX + "project"]
    name = labels[PREFIX + "service"]
    directory = Path(labels[PREFIX + "project.working_dir"])
    require(re.fullmatch("[a-z0-9][a-z0-9_-]*", source) and source != project
            and re.fullmatch("[a-zA-Z0-9][a-zA-Z0-9_.-]*", name), "Неверная метка внешнего проекта.")
    check_path(directory)
    print("Проект", source, name, directory, permissions(directory))
    command = ["compose", "--project-name", source, "--project-directory", str(directory)]
    files = labels[PREFIX + "project.config_files"]
    env = labels.get(PREFIX + "project.environment_file") or ""
    if not env and os.path.lexists(directory / ".env"):
        env = str(directory / ".env")
    for flag, paths in (("--env-file", env or "/dev/null"), ("--file", files)):
        for path in paths.split(","):
            if flag != "--env-file" or path != "/dev/null":
                check_path(Path(path))
                require(Path(path).is_file(), "Не найден файл Compose или окружения.")
                print(flag, path, permissions(Path(path)))
            command.extend([flag, path])
    model = json.loads(docker(*command, "config", "--format", "json", cwd=directory))
    require(model["name"] == source and list(model["services"]) == [name],
            "Перенос поддерживает отдельный проект с одной нодой.")
    # Compose v2 can emit null command/entrypoint for the image defaults.
    return {key: value for key, value in model["services"][name].items() if value is not None}


def env_map(items):
    return dict(item.split("=", 1) for item in items or [])


def caps(values):
    return {item.removeprefix("CAP_") for item in values or []}


def check_ulimits(service, host):
    limits = service.get("ulimits", {})
    runtime = host.get("Ulimits") or []
    if not limits and not runtime:
        return
    require(isinstance(limits, dict) and set(limits) == {"nofile"},
            "Поддерживается только явно заданный лимит nofile.")
    value = limits["nofile"]
    if type(value) is int:
        value = {"soft": value, "hard": value}
    require(isinstance(value, dict) and set(value) == {"soft", "hard"}
            and all(type(n) is int for n in value.values()) and 0 < value["soft"] <= value["hard"],
            "Проверьте значения soft и hard для nofile.")
    require(runtime == [{"Name": "nofile", "Soft": value["soft"], "Hard": value["hard"]}],
            "Лимиты Compose и работающей ноды различаются.")
    print("Открытые файлы (nofile)", value["soft"], value["hard"])


def validate_service(service, runtime, port):
    config = runtime["Config"]
    host = runtime["HostConfig"]
    allowed = {"image", "container_name", "hostname", "network_mode", "restart", "environment",
               "volumes", "cap_add", "logging", "ulimits"}
    require(not set(service) - allowed and service.get("container_name") == "remnanode"
            and service.get("network_mode") == host["NetworkMode"] == "host"
            and not host["Privileged"] and not host["AutoRemove"],
            "Нужна обычная нода remnanode в сети host без дополнительных параметров запуска.")
    check_ulimits(service, host)
    image = service["image"]
    match = PIN.fullmatch(image)
    require(match, "Сначала закрепите в исходном Compose версию remnawave/node и digest.")
    local = inspect("image", image)
    require(local["Id"] == runtime["Image"], "ID образа Compose и запущенной ноды различаются.")
    require(all((config.get(k) or None) == (local["Config"].get(k) or None) for k in ("Cmd", "Entrypoint", "User"))
            and not host.get("CapDrop") and not host.get("ReadonlyRootfs"),
            "Пользователь, ограничения или команда запуска отличаются от параметров образа.")
    print("Образ", image, "ID", local["Id"])
    env = service["environment"]
    require(all(re.fullmatch(r"[a-zA-Z_][a-zA-Z0-9_]*", key) and isinstance(value, str)
                for key, value in env.items()), "Переменные Compose заданы неоднозначно.")
    print("Переменные", ", ".join(sorted(env)))
    secret = env.get("SECRET_KEY", "")
    require(env.get("NODE_PORT") == port and secret and "\n" not in secret and "\r" not in secret
            and {**env_map(local["Config"].get("Env")), **env} == env_map(config["Env"]),
            "Окружение Compose и контейнера различается или отсутствует ключ ноды.")
    policy = host["RestartPolicy"]["Name"]
    require(policy in ("always", "unless-stopped") and service.get("restart") == policy,
            "Нужна совпадающая политика always или unless-stopped.")
    require(caps(service.get("cap_add")) == caps(host.get("CapAdd")) <= {"NET_ADMIN"},
            "Проверьте дополнительные привилегии контейнера.")
    print("Перезапуск", policy, "Дополнительные права", ", ".join(caps(host.get("CapAdd"))) or "нет")
    mounts = []
    for volume in service.get("volumes", []):
        require(volume["type"] == "bind", "Поддерживаются только привязки каталогов хоста.")
        src, dest = volume["source"], volume["target"]
        check_path(Path(src), log_bind=src == dest)
        writable = not volume.get("read_only", False)
        mounts.append((src, dest, writable))
        print("Том", src, "→", ascii(dest), "rw" if writable else "ro", permissions(Path(src)))
    require(all(m["Type"] == "bind" for m in runtime["Mounts"]) and sorted(mounts) ==
            sorted((m["Source"], m["Destination"], m["RW"]) for m in runtime["Mounts"]),
            "Монтирования Compose отличаются от работающей ноды.")
    require(host["LogConfig"]["Type"] == "json-file", "Нестандартный драйвер журналов требует ручной проверки.")
    return match.group(1), secret


def quoted(obj):
    # Compose interpolates all string values again when reading the new file.
    if isinstance(obj, dict):
        return {key: quoted(value) for key, value in obj.items()}
    if isinstance(obj, list):
        return [quoted(value) for value in obj]
    return obj.replace("$", "$$") if isinstance(obj, str) else obj


def encoded(data):
    return (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode()


def write_new(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent) as temp:
        temp.write(data)
        temp.flush()
        os.fsync(temp.fileno())
        os.link(temp.name, path)


def checksum(data):
    return hashlib.sha256(data).hexdigest()


class Migration:
    def __init__(self, config, state, node, project):
        self.config = Path(config)
        self.node = Path(node)
        self.project = project
        self.journal = Path(state) / "node-migration.json"
        self.files = [self.config / "node.json", self.config / "node.secret", self.node / "compose.yaml"]

    def prepare(self, port, apply):
        require(not self.node.is_symlink() and (not self.node.exists() or not any(self.node.iterdir()))
                and not any(os.path.lexists(p) for p in self.files), "Целевой проект или ключ уже существует.")
        current = inspect("container", "remnanode")
        require(current["State"]["Status"] == "running", "Внешняя нода не работает.")
        service = project_model(current, self.project)
        version, secret = validate_service(service, current, port)
        report_jobs()
        require(not docker("container", "ls", "-aq", "--filter", f"label={PREFIX}project={self.project}").strip(),
                "В Docker уже есть контейнер управляемого проекта.")
        print("План — остановить исходную ноду, отключить её автозапуск и сохранить для отката.")
        print(f"Запустить тот же образ в {self.node}, закрепить версию, ограничить журналы Docker до 10 МБ × 3.")
        print("Сеть, сертификаты и расписания останутся без изменений.")
        if not apply:
            return

        self.node.mkdir(mode=0o700, exist_ok=True)
        for directory in (self.config, self.node, self.journal.parent):
            check_path(directory)
        host = self.config / "host.json"
        settings = dict(schema=1, node_domain="", panel_ips="", ssh_port=None, admin_ips="", selfsteal="no",
                        selfsteal_server="nginx", security="no", traffic_guard="no", bbr="no",
                        vpn_ports="", disable_ipv6="no")
        if host.is_file():
            check_path(host)
            saved = json.loads(host.read_bytes())
            saved.setdefault("security", "yes" if saved.get("ssh_port") else "no")
            settings.update(saved)
        settings.update(node_port=int(port), node_version=version)
        new = quoted(service)
        new["environment"]["SECRET_KEY"] = "${REMNA_NODE_SECRET:?missing node secret}"
        new["logging"] = {"driver": "json-file", "options": {"max-size": "10m", "max-file": "3"}}
        token = secrets.token_hex(16)
        new["labels"] = {TOKEN: token}
        model = {"name": self.project, "services": {"remnanode": new}}
        contents = [encoded(settings), (secret + "\n").encode(), encoded(model)]
        state = dict(original=current["Id"], image=current["Image"], restart=service["restart"],
                     backup="remnanode-before-" + token, token=token, hashes=list(map(checksum, contents)))
        write_new(self.journal, encoded(state))
        for path, data in zip(self.files, contents):
            write_new(path, data)

    def transfer(self, action):
        require(self.journal.is_file(), "Журнал переноса не найден.")
        check_path(self.journal)
        state = json.loads(self.journal.read_bytes())
        original = state["original"]
        saved = inspect("container", original)
        require(saved["Id"] == original and saved["Image"] == state["image"]
                and saved["Name"] in ("/remnanode", "/" + state["backup"]), "Исходный контейнер изменился.")
        for path, digest in zip(self.files, state["hashes"]):
            if os.path.lexists(path):
                check_path(path)
                require(checksum(path.read_bytes()) == digest, "Файлы ноды изменены после переноса. Автооткат остановлен.")
            else:
                require(action == "restore", "Не найден подготовленный файл.")
        if action == "switch":
            require(saved["Name"] == "/remnanode" and saved["State"]["Running"], "Состояние ноды изменилось.")
            docker("container", "update", "--restart=no", original)
            docker("container", "stop", original)
            docker("container", "rename", original, state["backup"])
            return
        other = docker("container", "ls", "-aq", "--no-trunc", "--filter", "name=^/remnanode$").strip()
        if other and other != original:
            active = inspect("container", other)
            labels = active["Config"]["Labels"]
            require(labels.get(TOKEN) == state["token"] and labels.get(PREFIX + "project") == self.project
                    and active["Image"] == state["image"], "Имя remnanode занял другой контейнер.")
            if action == "verify":
                require(not saved["State"]["Running"] and active["State"]["Running"]
                        and (active["HostConfig"].get("Ulimits") or []) == (saved["HostConfig"].get("Ulimits") or [])
                        and env_map(active["Config"]["Env"]) == env_map(saved["Config"]["Env"]),
                        "Работа новой ноды не подтверждена.")
                return
            docker("container", "rm", "--force", other)
        require(action == "restore", "Управляемый контейнер не найден.")
        if saved["Name"] != "/remnanode":
            docker("container", "rename", original, "remnanode")
        docker("container", "update", "--restart=" + state["restart"], original)
        if not saved["State"]["Running"]:
            docker("container", "start", original)
        for path in self.files:
            path.unlink(missing_ok=True)
        print(state["image"])


if __name__ == "__main__":
    try:
        job = Migration(*sys.argv[1:5])
        mode = sys.argv[5]
        if mode in ("plan", "prepare"):
            job.prepare(sys.argv[6], mode == "prepare")
        elif mode in ("switch", "verify", "restore"):
            job.transfer(mode)
        else:
            sys.exit(2)
    except MigrationError as error:
        sys.exit(str(error))
    except (OSError, ValueError, KeyError, TypeError, IndexError, subprocess.SubprocessError):
        sys.exit("Проверьте файлы проекта, метки Docker и доступность служб. Значения скрыты.")
