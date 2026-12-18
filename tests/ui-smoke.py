import errno
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import subprocess
import termios
import time


ROOT = Path(__file__).resolve().parents[1]
CLEAR = b"\x1b[H\x1b[2J"
MENU_ENTER = b"\x1b[?1049h"
MENU_LEAVE = b"\x1b[?1049l"
KEY_MARKER = "SYNTHETIC-UI-KEY"
TEST_KEY = KEY_MARKER + "A" * 7184
ENV = {**os.environ, "TERM": "xterm-256color", "TEST_KEY": TEST_KEY}
ENV.pop("NO_COLOR", None)
FIXTURE = r'''
set -euo pipefail
source lib/common.sh
source lib/ui.sh
source lib/manager.sh
source lib/node.sh
source lib/security.sh
source lib/standalone.sh
source lib/psiphon.sh
source lib/psiphon-profile.sh
source lib/port-preflight.sh
PROJECT_DIR=$PWD
if [[ -n ${TEST_PANEL_HOST:-} ]]; then
    SSH_PANEL_SOURCE_HOST=$TEST_PANEL_HOST
    SSH_PANEL_PROBE_HOST=node.example.com
    SSH_MENU_TICKET=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    python3() {
        if [[ $1 == "$PROJECT_DIR/lib/port-probe.py" ]]; then
            shift
            printf 'TEST-PROBE %s\n' "$*"
        else
            command python3 "$@"
        fi
    }
fi
CONFIG_DIR=$(mktemp -d)
STATE_DIR=$CONFIG_DIR
trap 'rm -rf -- "$CONFIG_DIR"' EXIT
apt_install_missing() { :; }
has_scope() { [[ " $1 " == *" $2 "* ]]; }
release_wait_for_apt() { :; }
security_ufw_active() { return 1; }
_node_owned_config() { return 1; }
_node_external_inspect() {
    if [[ ${TEST_EXTERNAL_NODE:-no} == yes ]]; then
        _NODE_EXT_STATUS=running
        _NODE_EXT_PORT=3333
        _NODE_EXT_COMPOSE=/home/ubuntu/remnanode/docker-compose.yml
        _NODE_EXT_DIR=/home/ubuntu/remnanode
        return 0
    fi
    return 1
}
_node_external_read_secret() {
    if [[ ${TEST_EXTERNAL_NODE:-no} == yes ]]; then
        printf '%s\n' "$TEST_KEY"
        return 0
    fi
    return 1
}
security_ufw_panel_ips_for_port() {
    if [[ ${TEST_EXTERNAL_NODE:-no} == yes && $1 == 3333 ]]; then
        printf '192.0.2.25\n'
        return 0
    fi
    return 1
}
get_admin_ip() { ADMIN_IP=198.51.100.8; }
detect_ssh_port() { printf '2202\n'; }
security_detect_vpn_ports() { printf '9443/tcp\n'; }
ss() {
    if [[ ${FAIL_PREFLIGHT:-no} == yes && $2 == 'sport = :2443' ]]; then printf 'TEST-OTHER-SERVICE\n'; fi
}
security_preflight() { :; }
node_preflight() { :; }
selfsteal_preflight() { :; }
selfsteal_panel_help() { :; }
node_release_image() {
    [[ ${1:-} == "${EXPECTED_NODE_VERSION:-}" ]] || return 1
    printf 'remnawave/node:%s@sha256:%064d\n' "${1:-3.4.6}" 0
}
node_prepare_image() {
    if [[ ${FAIL_IMAGE:-no} == yes ]]; then
        printf 'TEST-ERROR-%s\n' {1..8} >&2
        printf 'TEST-IMAGE-FAILED\n' >&2
        return 1
    fi
    if [[ ${TEST_SLOW_IMAGE:-no} == yes ]]; then
        printf 'TEST-LIVE-IMAGE\n'
        sleep 3
        touch "$STATE_DIR/image-finished"
        printf 'TEST-IMAGE-FINISHED\n'
    fi
}
node_apply() { [[ $EXPECTED_MODE != host-only ]]; }
node_prepare_docker() { printf 'TEST-DOCKER\n'; }
bbr_apply() { printf 'TEST-BBR\n'; }
bbr_active() { return 0; }
psiphon_is_managed() { return 1; }
_psiphon_existing_install() { return 1; }
_psiphon_prepare_tun() { :; }
_psiphon_default_port() { printf '1081\n'; }
_psiphon_transport() { echo tun; }
_psiphon_tun_tool=/bin/true
_psiphon_install() {
    [[ ( -f $STATE_DIR/node-applied || $EXPECTED_MODE == host-only ) && $1 == NL && $2 == 0 ]] || return 1
    printf 'TEST-PSIPHON\n'
    [[ ${FAIL_PSIPHON:-no} != yes ]]
}
ipv6_apply() { :; }
auto_update_configure() { printf 'TEST-AUTO-UPDATE\n'; [[ ${FAIL_AUTO_UPDATE:-no} != yes ]]; }
auto_update_enabled() { return 1; }
prepare_security() { [[ $EXPECTED_MODE == full || $EXPECTED_MODE == protection-only ]]; }
security_apply_current() { [[ $EXPECTED_MODE == full || $EXPECTED_MODE == protection-only ]]; }
selfsteal_apply() { [[ $EXPECTED_MODE == full ]]; }
run_change() {
    local scope=$1
    shift
    if [[ $EXPECTED_MODE == host-only ]]; then
        [[ $scope == 'config bbr' ]] || return 1
        "$@" || return 1
        [[ ! -e $CONFIG_DIR/node.json && ! -e $NODE_SECRET ]] || return 1
        jq -e '.bbr == "yes" and .security == "no"' "$CONFIG_DIR/host.json" >/dev/null || return 1
        printf 'TEST-HOST-ONLY\n'
        return
    fi
    if [[ $EXPECTED_MODE == protection-only ]]; then
        [[ $scope == 'config network' && -z $NODE_PORT && -z $PANEL_IPS ]] || return 1
        "$@" || return 1
        [[ ! -e $CONFIG_DIR/node.json && ! -e $NODE_SECRET ]] || return 1
        jq -e '.security == "yes" and .ssh_port == 2202' "$CONFIG_DIR/host.json" >/dev/null || return 1
        printf 'TEST-PROTECTION-ONLY\n'
        return
    fi
    [[ $NODE_PORT == 3333 && $NEW_NODE_SECRET == "$TEST_KEY" ]] || return 1
    if [[ $EXPECTED_MODE == full ]]; then
        [[ $NODE_DOMAIN == "${EXPECTED_DOMAIN:-}" && $SSH_PORT == 2202 &&
           $PANEL_IPS == 192.0.2.25 && $SELFSTEAL_SERVER == "$EXPECTED_WEBSERVER" &&
           $VPN_PORTS == '9443/tcp 2443/udp' && $scope == 'config node network'* ]] || return 1
    else
        [[ -z $NODE_DOMAIN && $ENABLE_SECURITY == no && -z $PANEL_IPS &&
           -z $SSH_PORT && $scope == 'config node' ]] || return 1
    fi
    "$@" || return 1
    load_config || return 1
    [[ $NODE_VERSION == "${EXPECTED_NODE_VERSION:-}" ]] || return 1
    [[ $ENABLE_SECURITY == "$([[ $EXPECTED_MODE == full ]] && printf yes || printf no)" ]] || return 1
    touch "$STATE_DIR/node-applied" || return 1
    printf 'TEST-APPLIED\n'
    if [[ $EXPECTED_MODE == full ]]; then ui_network_confirmation; fi
}
dispatch() {
    case "$1" in
        install) install_wizard "${2-}" ;;
        preflight) standalone_port_preflight ;;
        status) printf 'TEST-NODE-STATUS\n' ;;
        versions)
            printf 'TEST-VERSIONS\n'
            if [[ -f $STATE_DIR/image-finished ]]; then printf 'TEST-IMAGE-COMPLETED\n'; fi
            ;;
        audit) printf 'TEST-AUDIT\n' ;;
        update) [[ $2 == tool ]] ;;
    esac
}
PENDING_FILE=$CONFIG_DIR/pending
if [[ ${TEST_PENDING:-no} == yes ]]; then printf 'test\n' > "$PENDING_FILE"; fi
network_rollback_remaining() { printf '123\n'; }
NODE_SECRET=$CONFIG_DIR/node.secret
RELEASE_COMMAND=$CONFIG_DIR/active-menu
cat > "$RELEASE_COMMAND" <<'MENU'
#!/usr/bin/env bash
printf 'TEST-REOPENED\n'
rm -f -- "$0"
rmdir -- "${0%/*}"
MENU
chmod +x "$RELEASE_COMMAND"
ui_init
if [[ $1 == show_menu ]]; then
    ui_enter_menu_screen
    trap 'ui_leave_menu_screen; rm -rf -- "$CONFIG_DIR"' EXIT
fi
"$1"
'''


class Terminal:
    def __init__(self, mode="full", fail_image=False, rows=24, columns=80, pending=False, no_color=False,
                 panel_host="", slow_image=False, term="xterm-256color", node_version="", external_node=False):
        self.mode = mode
        self.fail_image = fail_image
        self.rows = rows
        self.columns = columns
        self.pending = pending
        self.no_color = no_color
        self.panel_host = panel_host
        self.slow_image = slow_image
        self.term = term
        self.node_version = node_version
        self.external_node = external_node

    def __enter__(self):
        self.fd, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", self.rows, self.columns, 0, 0))
        self.output = b""
        env = {**ENV, "TERM": self.term, "EXPECTED_WEBSERVER": "nginx", "EXPECTED_MODE": self.mode,
               "EXPECTED_DOMAIN": "node.example.com" if self.mode == "full" else "",
               "EXPECTED_NODE_VERSION": self.node_version,
               "TEST_EXTERNAL_NODE": "yes" if self.external_node else "no",
               "FAIL_IMAGE": "yes" if self.fail_image else "no",
               "TEST_PENDING": "yes" if self.pending else "no", "TEST_PANEL_HOST": self.panel_host,
               "TEST_SLOW_IMAGE": "yes" if self.slow_image else "no"}
        if self.no_color:
            env["NO_COLOR"] = "1"
        self.process = subprocess.Popen(
            ["bash", "-c", FIXTURE, "ui-test", "show_menu"],
            cwd=ROOT, env=env,
            stdin=slave, stdout=slave, stderr=slave,
        )
        os.close(slave)
        return self

    def __exit__(self, *_):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(timeout=5)
        os.close(self.fd)

    def expect(self, text):
        marker = text.encode()
        deadline = time.monotonic() + 8
        while marker not in self.output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
                raise AssertionError(f"Missing {text!r}\n{self.output.decode(errors='replace')}")
            try:
                self.output += os.read(self.fd, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                raise AssertionError(self.output.decode(errors="replace")) from error
        consumed, self.output = self.output.split(marker, 1)
        return consumed

    def expect_menu(self):
        return self.expect("Номер пункта →" if self.term == "dumb" else "q выход")

    def enter(self, text=""):
        self.type_text(text + "\n")

    def press(self, key):
        self.type_text(key)

    def tab_right(self, steps=1):
        screen = b""
        for _ in range(steps):
            self.press("\x1b[C")
            screen = self.expect_menu()
        return screen

    def tab_left(self, steps=1):
        screen = b""
        for _ in range(steps):
            self.press("\x1b[D")
            screen = self.expect_menu()
        return screen

    def type_text(self, text):
        pending = memoryview(text.encode())
        while pending:
            pending = pending[os.write(self.fd, pending):]

    def wait_for_hidden_input(self):
        deadline = time.monotonic() + 2
        while termios.tcgetattr(self.fd)[3] & termios.ECHO:
            assert time.monotonic() < deadline, "The key prompt did not turn off echo"
            time.sleep(0.01)


def without_ansi(screen):
    return re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", screen).decode()


with Terminal(node_version="3.4.5") as terminal:
    opening = terminal.expect_menu()
    assert opening.count(MENU_ENTER) == 1 and MENU_LEAVE not in opening
    screen = without_ansi(opening)
    assert "REMNA NODE SETUP" in screen and "◉" in screen
    assert "[▸ Старт]" in screen and "Модули" in screen and "Psiphon" in screen
    assert "Проверки" in screen and "Обновления" in screen and "Откат" in screen
    assert "[1] Установить всё под ключ" in screen and "ℹ Пошаговый мастер" in screen
    terminal.press("\x1b[B")
    moved = without_ansi(terminal.expect_menu().split(CLEAR)[-1])
    assert "▸ [2]" in moved and "Обновит скрипт, ноду, Psiphon 2.1" in moved
    screen = terminal.tab_right(3)
    assert CLEAR in screen and "[▸ Проверки]".encode() in screen.split(CLEAR)[-1]
    assert MENU_ENTER not in screen and MENU_LEAVE not in screen and b"\x1b[3J" not in screen
    assert "Сменить IP".encode() not in screen.split(CLEAR)[-1]
    terminal.press("4")
    assert "TEST-NODE-STATUS".encode() in terminal.expect("Enter — вернуться в меню")
    terminal.enter()
    terminal.expect_menu()
    assert "[1] Установить всё под ключ" in without_ansi(terminal.tab_left(3).split(CLEAR)[-1])
    terminal.press("\r")
    terminal.expect("Установить или настроить ноду Remnawave (требуется Docker)? [Y/n]")
    terminal.enter()
    terminal.expect("Настроить входящие порты UFW и защиту SSH через Fail2Ban? [Y/n]")
    terminal.enter()
    screen = terminal.expect("NODE_PORT из панели →")
    assert CLEAR in screen and "из Compose".encode() in screen
    assert "Адрес ноды →".encode() not in screen and "Домен self-steal →".encode() not in screen
    terminal.enter("  - NODE_PORT='3333'")
    terminal.expect("SECRET_KEY из панели →")
    terminal.wait_for_hidden_input()
    terminal.type_text(TEST_KEY)
    screen = terminal.expect(f"Введено {len(TEST_KEY)} симв.")
    assert KEY_MARKER.encode() not in screen
    terminal.type_text("\x15")
    terminal.expect("Введено 0 симв.")
    compose = f'  - SECRET_KEY="{TEST_KEY}"'
    terminal.type_text(f"\x1b[200~{compose}\n\x1b[201~")
    screen = terminal.expect(f"Введено {len(compose)} симв.")
    assert KEY_MARKER.encode() not in screen
    terminal.enter()
    terminal.expect("Настроить self-steal для REALITY (веб-сервер + Certbot)? [Y/n]")
    terminal.enter()
    terminal.expect("Домен self-steal →")
    terminal.enter("https://node.example.com")
    assert "Введите поддомен".encode() in terminal.expect("Домен self-steal →")
    terminal.enter("node.example.com")
    terminal.expect("Веб-сервер → [1]")
    terminal.enter()
    terminal.expect("Включить BBR и fq? [Y/n]")
    terminal.enter("д")
    terminal.expect("Введите y или n.")
    terminal.expect("Включить BBR и fq? [Y/n]")
    terminal.enter("n")
    terminal.expect("Отключить IPv6 на сервере? [Y/n]")
    terminal.enter("n")
    terminal.expect("Включить TrafficGuard (против сканеров)? [Y/n]")
    terminal.enter("n")
    terminal.expect("Настроить Gemini через Psiphon? [Y/n]")
    terminal.enter("y")
    terminal.expect("Регион Psiphon (auto, одна страна NL или автосмена по списку NL,DE,SE) → [NL,DE,CA,FR,US,SE,GB]")
    terminal.enter("nl")
    terminal.expect("Добавить российские домены и IP в шаблон Psiphon? [y/N]")
    terminal.enter("y")
    terminal.expect("Включить ночные автообновления (04:00)? [Y/n]")
    terminal.enter("n")
    terminal.expect("Порт SSH → [2202]")
    terminal.enter()
    assert "сервере панели".encode() in terminal.expect("IP панели →")
    terminal.enter("192.0.2.25")
    terminal.expect("Входящие порты VPN → [9443/tcp]")
    terminal.enter("9443/tcp 2443/udp")
    screen = without_ansi(terminal.expect("Показать команду для ручной проверки? [y/N]"))
    assert "Проверка соединения" in screen and "8443/tcp · локальный self-steal" in screen
    assert "3333/tcp · панель → нода" in screen and "9443/tcp · VPN" in screen
    assert "С компьютера · rns (или remna-ssh --panel)" in screen
    terminal.enter()
    terminal.expect("Версия Remnawave Node (latest или тег X.Y.Z) → [latest]")
    terminal.enter("3.4.5-beta")
    terminal.expect("Версия Remnawave Node (latest или тег X.Y.Z) → [latest]")
    terminal.enter("v3.4.5")
    screen = terminal.expect("Начать установку? [Y/n]")
    assert "Версия ноды · 3.4.5" in without_ansi(screen)
    assert KEY_MARKER.encode() not in screen
    assert b"3333" in screen and b"nginx" in screen and b"9443/tcp 2443/udp" in screen
    assert b"Psiphon 2.1 (NL)" in screen and b"TUN 10.9.1.2" in screen and b"127.0.0.1:1081" not in screen
    assert termios.tcgetattr(terminal.fd)[3] & termios.ECHO
    terminal.enter("y")
    screen = terminal.expect("Enter — вернуться в меню")
    progress = without_ansi(screen)
    assert "TEST-APPLIED" in progress and "1 / 6" in progress and "6 / 6" in progress
    assert "›  Docker и образ ноды" in progress and "›  Контейнер Remnawave" in progress
    finished = without_ansi(screen.split(CLEAR)[-1])
    assert MENU_LEAVE in screen
    assert 1 <= finished.count("✓") <= 2 and "Установка завершена" in finished
    assert "Вставьте эти объекты в outbounds" in finished and '"sendThrough": "10.9.1.2"' in finished
    assert "Вставьте эти правила в routing.rules" in finished
    assert "geosite:category-ru" in finished and "geoip:ru" in finished
    assert "Сеть ждёт подтверждения SSH" in finished
    terminal.enter()
    reopened = terminal.expect_menu()
    assert MENU_ENTER in reopened
    assert "Нода · node.example.com · 3333/tcp" in without_ansi(reopened)
    terminal.press("q")
    assert terminal.process.wait(timeout=5) == 0

for component in ("none", "bbr", "psiphon", "protection"):
    with Terminal(mode="protection-only" if component == "protection" else "host-only") as terminal:
        terminal.expect_menu()
        terminal.press("1")
        terminal.expect("Установить или настроить ноду Remnawave (требуется Docker)?")
        terminal.enter("n")
        terminal.expect("Настроить входящие порты UFW и защиту SSH через Fail2Ban?")
        terminal.enter("y" if component == "protection" else "n")
        terminal.expect("Настроить self-steal для REALITY")
        terminal.enter("n")
        terminal.expect("Включить BBR и fq?")
        terminal.enter("y" if component == "bbr" else "n")
        terminal.expect("Отключить IPv6 на сервере?")
        terminal.enter("n")
        if component == "protection":
            terminal.expect("Включить TrafficGuard")
            terminal.enter("n")
        terminal.expect("Настроить Gemini через Psiphon?")
        terminal.enter("y" if component == "psiphon" else "n")
        if component == "psiphon":
            terminal.expect("Регион Psiphon")
            terminal.enter("nl")
            terminal.expect("Добавить российские домены и IP")
            terminal.enter("y")
        terminal.expect("Включить ночные автообновления")
        terminal.enter("n")
        if component == "protection":
            terminal.expect("Порт SSH → [2202]")
            terminal.enter()
            terminal.expect("Входящие порты VPN")
            terminal.enter("9443/tcp")
            summary = without_ansi(terminal.expect("Начать установку?"))
            assert "Установка  UFW и Fail2Ban" in summary
            terminal.enter("y")
            finished = without_ansi(terminal.expect("Enter — вернуться в меню"))
            assert "TEST-PROTECTION-ONLY" in finished and "Docker и образ ноды" not in finished
        elif component == "bbr":
            summary = without_ansi(terminal.expect("Начать установку?"))
            assert "Установка  BBR + fq" in summary
            terminal.enter("y")
            finished = without_ansi(terminal.expect("Enter — вернуться в меню"))
            assert "TEST-HOST-ONLY" in finished and "TEST-BBR" in finished
            assert "Docker и образ ноды" not in finished and "Пакеты защиты" not in finished
        elif component == "psiphon":
            summary = without_ansi(terminal.expect("Начать установку?"))
            assert "Установка  Psiphon" in summary
            terminal.enter("y")
            finished = without_ansi(terminal.expect("Enter — вернуться в меню"))
            assert "TEST-DOCKER" in finished and "TEST-PSIPHON" in finished
            assert '"sendThrough": "10.9.1.2"' in finished and "geoip:ru" in finished
            assert "TEST-HOST-ONLY" not in finished and "Пакеты защиты" not in finished
        else:
            finished = without_ansi(terminal.expect("Enter — вернуться в меню"))
            assert "Ни один компонент не выбран." in finished
            assert "Начать установку?" not in finished
        terminal.enter()
        terminal.expect_menu()
        terminal.press("q")
        assert terminal.process.wait(timeout=5) == 0

base_inputs = ["NODE_PORT=3333", TEST_KEY, "n", "n", "n", "n"]
network_inputs = ["", "192.0.2.25", "9443/tcp 2443/udp", "y", ""]
plain = subprocess.run(
    ["bash", "-c", FIXTURE, "ui-test", "install_wizard"],
    cwd=ROOT, env={**ENV, "EXPECTED_WEBSERVER": "nginx", "EXPECTED_MODE": "full"},
    input="\n".join([*base_inputs, "n", "n", *network_inputs]), capture_output=True, text=True, check=True,
)
assert "TEST-APPLIED" in plain.stdout
assert "[1/4] Docker и образ ноды" in plain.stdout and "[4/4] Контейнер Remnawave" in plain.stdout
assert "TEST-PSIPHON" not in plain.stdout
assert "Домен self-steal →" not in plain.stderr and "Адрес ноды →" not in plain.stderr
assert "\x1b" not in plain.stdout + plain.stderr
assert TEST_KEY not in plain.stdout + plain.stderr

preflight_failed = subprocess.run(
    ["bash", "-c", FIXTURE, "ui-test", "install_wizard"],
    cwd=ROOT, env={**ENV, "EXPECTED_WEBSERVER": "nginx", "EXPECTED_MODE": "full", "FAIL_PREFLIGHT": "yes"},
    input="\n".join([*base_inputs, "n", "n", *network_inputs]), capture_output=True, text=True,
)
assert preflight_failed.returncode == 1
assert "Порт 2443/udp занят" in preflight_failed.stderr
assert "TEST-APPLIED" not in preflight_failed.stdout and "Начать установку" not in preflight_failed.stderr

psiphon_failed = subprocess.run(
    ["bash", "-c", FIXTURE, "ui-test", "install_wizard"],
    cwd=ROOT, env={**ENV, "EXPECTED_WEBSERVER": "nginx", "EXPECTED_MODE": "full", "FAIL_PSIPHON": "yes"},
    input="\n".join([*base_inputs, "y", "NL", "n", *network_inputs]),
    capture_output=True, text=True,
)
assert psiphon_failed.returncode == 1
assert "TEST-APPLIED" in psiphon_failed.stdout and "TEST-PSIPHON" in psiphon_failed.stdout
assert "Этап Gemini не завершён. Открыть его снова можно во вкладке «Psiphon» → [1]." in psiphon_failed.stderr
assert "Сеть ждёт подтверждения SSH" in psiphon_failed.stdout

auto_failed = subprocess.run(
    ["bash", "-c", FIXTURE, "ui-test", "install_wizard"],
    cwd=ROOT, env={**ENV, "EXPECTED_WEBSERVER": "nginx", "EXPECTED_MODE": "full", "FAIL_AUTO_UPDATE": "yes"},
    input="\n".join([*base_inputs, "n", "y", *network_inputs]), capture_output=True, text=True,
)
assert auto_failed.returncode == 1 and "TEST-APPLIED" in auto_failed.stdout
assert "Не удалось включить автообновления" in auto_failed.stderr
assert "Установка завершена" not in auto_failed.stdout

def accept_minimal_install(terminal):
    terminal.expect_menu()
    assert "Нода Remnawave".encode() in terminal.tab_right(1)
    terminal.press("1")
    screen = terminal.expect("NODE_PORT из панели →")
    assert "Адрес ноды →".encode() not in screen
    terminal.enter("3333")
    terminal.expect("SECRET_KEY из панели →")
    terminal.wait_for_hidden_input()
    terminal.type_text(TEST_KEY)
    terminal.expect(f"Введено {len(TEST_KEY)} симв.")
    terminal.enter()
    terminal.expect("Версия Remnawave Node (latest или тег X.Y.Z) → [latest]")
    terminal.enter(terminal.node_version)
    screen = terminal.expect("Начать установку? [Y/n]")
    version = terminal.node_version or "последняя стабильная"
    assert f"Версия ноды · {version}" in without_ansi(screen)
    assert b"UFW" not in screen and b"Fail2Ban" not in screen and b"Gemini" not in screen
    terminal.enter("y")


with Terminal("node-only", node_version="3.4.4") as terminal:
    accept_minimal_install(terminal)
    screen = terminal.expect("Enter — вернуться в меню")
    progress = without_ansi(screen)
    assert "TEST-APPLIED" in progress and "1 / 2" in progress and "2 / 2" in progress
    assert without_ansi(screen.split(CLEAR)[-1]).count("✓") == 1
    assert b"UFW" not in screen and b"Fail2Ban" not in screen and KEY_MARKER.encode() not in screen
    terminal.enter()
    screen = terminal.expect_menu()
    assert CLEAR in screen and MENU_ENTER not in screen and MENU_LEAVE not in screen
    assert b"TEST-APPLIED" not in screen.split(CLEAR)[-1]
    terminal.press("q")
    terminal.expect(MENU_LEAVE.decode())
    assert terminal.process.wait(timeout=5) == 0

with Terminal("node-only", fail_image=True) as terminal:
    accept_minimal_install(terminal)
    screen = without_ansi(terminal.expect("Enter — вернуться в меню").split(CLEAR)[-1])
    assert "× Docker и образ ноды" in screen and "○  Контейнер Remnawave" in screen
    assert "TEST-IMAGE-FAILED" in screen and "Установка завершена" not in screen
    assert "TEST-ERROR-5" not in screen and "TEST-ERROR-6" in screen
    terminal.enter()
    terminal.expect_menu()
    terminal.press("q")
    assert terminal.process.wait(timeout=5) == 0

with Terminal("node-only") as terminal:
    terminal.expect_menu()
    terminal.tab_right(1)
    terminal.press("1")
    terminal.expect("NODE_PORT из панели →")
    terminal.enter("3333")
    terminal.expect("SECRET_KEY из панели →")
    terminal.enter("q")
    screen = without_ansi(terminal.expect_menu().split(CLEAR)[-1])
    assert "Установка прервана." in screen and "[▸ Старт]" in screen
    assert "Команда завершилась с ошибкой" not in screen
    terminal.press("1")
    terminal.expect("Установить или настроить ноду Remnawave")
    terminal.enter("q")
    screen = without_ansi(terminal.expect_menu().split(CLEAR)[-1])
    assert "Установка прервана." in screen and "NODE_PORT из панели" not in screen
    terminal.press("0")
    assert terminal.process.wait(timeout=5) == 0

with Terminal("node-only", slow_image=True, rows=30, columns=120) as terminal:
    accept_minimal_install(terminal)
    terminal.expect("TEST-LIVE-IMAGE")
    second_frame = terminal.expect("TEST-LIVE-IMAGE")
    assert b"\x1b[s" not in second_frame and b"\n" not in second_frame
    terminal.enter("q")
    screen = without_ansi(terminal.expect_menu())
    assert "Завершаю этап перед возвратом" in screen and "TEST-IMAGE-FINISHED" in screen
    assert "Установка прервана." in screen and "TEST-APPLIED" not in screen
    terminal.tab_right(4)
    terminal.press("2")
    terminal.expect("TEST-IMAGE-COMPLETED")
    terminal.expect("Enter — вернуться в меню")
    terminal.enter()
    terminal.expect_menu()
    terminal.press("q")
    assert terminal.process.wait(timeout=5) == 0

with Terminal(rows=18, columns=42, pending=True) as terminal:
    screen = terminal.expect_menu()
    assert "\x1b[1;91m● Сеть ждёт подтверждения SSH".encode() in screen
    visible = without_ansi(screen)
    assert "[▸ Старт 1/6]" in visible and "[1] Установить всё под ключ" in visible
    assert "В новом SSH-сеансе «Откат» → [3] или" in visible
    assert "sudo remna-node-setup confirm" in visible and "Автооткат через 2 мин 3 с." in visible
    assert len(visible.splitlines()) <= 18
    assert all(len(line) < 42 for line in visible.splitlines())
    for label in (
        "[1] Нода Remnawave",
        "[3] Состояние и активная",
        "[2] Живой аудит",
        "[5] Обновить TrafficGuard",
        "[3] Подтвердить сеть",
    ):
        visible = without_ansi(terminal.tab_right(1).split(CLEAR)[-1])
        assert label in visible
        assert len(visible.splitlines()) <= 18
        assert all(len(line) < 42 for line in visible.splitlines())
    terminal.tab_right(1)
    terminal.press("4")
    visible = without_ansi(terminal.expect("Enter — вернуться в меню").split(CLEAR)[-1])
    assert "Скопируйте Node Port и Secret Key." in visible
    assert len(visible.splitlines()) <= 18
    assert all(len(line) < 42 for line in visible.splitlines())
    terminal.enter()
    terminal.expect_menu()
    terminal.press("q")
    assert terminal.process.wait(timeout=5) == 0

with Terminal(pending=True, no_color=True) as terminal:
    screen = terminal.expect_menu()
    visible = without_ansi(screen)
    assert CLEAR in screen
    assert set(re.findall(rb"\x1b\[([0-9;]+)m", screen)) == {b"0", b"1"}
    assert "● Сеть ждёт подтверждения SSH" in visible
    assert "sudo remna-node-setup confirm" in visible and "Автооткат через 2 мин 3 с." in visible
    terminal.press("0")
    assert terminal.process.wait(timeout=5) == 0

with Terminal(rows=18, columns=32) as terminal:
    screen = without_ansi(terminal.expect_menu())
    assert "REMNA NODE SETUP" in screen and "[▸ Старт 1/6]" in screen
    assert all(len(line) < 32 for line in screen.splitlines())
    screen = without_ansi(terminal.tab_right(1).split(CLEAR)[-1])
    assert "[1] Нода Remnawave" in screen and all(len(line) < 32 for line in screen.splitlines())
    terminal.press("q")
    assert terminal.process.wait(timeout=5) == 0

with Terminal() as terminal:
    terminal.expect_menu()
    terminal.tab_right(3)
    terminal.press("3")
    terminal.expect("Node Port из карточки ноды → [2222]")
    terminal.enter()
    terminal.expect("Порты VPN (TCP/UDP) → [443/tcp 9443/tcp]")
    terminal.enter()
    screen = without_ansi(terminal.expect("Показать команду для ручной проверки? [y/N]"))
    assert all(f"{port}/tcp" in screen for port in (2222, 443, 8443, 9443))
    terminal.enter()
    screen = without_ansi(terminal.expect("Enter — вернуться в меню"))
    assert "Внешний обмен не проверялся" in screen and "REMNA_PROBE" not in screen
    terminal.enter()
    terminal.expect_menu()
    terminal.press("q")
    assert terminal.process.wait(timeout=5) == 0

for entered, expected in (
    ("", ""),
    ("198.51.100.40", "198.51.100.40"),
):
    with Terminal(panel_host="panel.example.invalid") as terminal:
        terminal.expect_menu()
        terminal.tab_right(3)
        terminal.press("3")
        terminal.expect("Node Port из карточки ноды → [2222]")
        terminal.enter()
        terminal.expect("Порты VPN (TCP/UDP) → [443/tcp 9443/tcp]")
        terminal.enter()
        terminal.expect("Проверить с панели (IP для ручного ввода, n — пропустить) →")
        terminal.enter(entered)
        if expected:
            terminal.expect(f"node.example.com {expected} 2222 443 9443")
            terminal.expect(f"TEST-PROBE --outbound {expected}")
        else:
            terminal.expect("--auto-source node.example.com  2222 443 9443")
        terminal.expect("Enter — вернуться в меню")
        terminal.enter()
        terminal.expect_menu()
        terminal.press("q")
        assert terminal.process.wait(timeout=5) == 0

with Terminal() as terminal:
    terminal.expect_menu()
    screen = terminal.tab_right(4)
    assert "Актуальные версии".encode() in screen
    terminal.press("2")
    assert "TEST-VERSIONS".encode() in terminal.expect("Enter — вернуться в меню")
    terminal.enter()
    terminal.expect_menu()
    terminal.press("7")
    assert MENU_LEAVE in terminal.expect("TEST-REOPENED")
    assert terminal.process.wait(timeout=5) == 0

with Terminal() as terminal:
    assert MENU_ENTER in terminal.expect_menu()
    terminal.process.send_signal(signal.SIGTERM)
    terminal.expect(MENU_LEAVE.decode())
    assert terminal.process.wait(timeout=5) == 143

with Terminal(term="dumb") as terminal:
    screen = terminal.expect_menu()
    assert MENU_ENTER not in screen and "[▸ Старт]".encode() in screen
    terminal.enter(">")
    assert "[▸ Модули]".encode() in terminal.expect_menu()
    terminal.enter("q")
    assert terminal.process.wait(timeout=5) == 0

with Terminal(mode="full", external_node=True) as terminal:
    opening = without_ansi(terminal.expect_menu())
    assert "Внешняя нода" in opening and "перенести ноду" in opening
    terminal.press("1")
    terminal.expect("Перевести существующую ноду под управление Remna Node Setup (рекомендуется)? [Y/n]")
    terminal.enter()
    terminal.expect("Настроить входящие порты UFW и защиту SSH через Fail2Ban? [Y/n]")
    terminal.enter()
    terminal.expect("NODE_PORT из панели → [3333]")
    terminal.enter()
    terminal.expect("SECRET_KEY [Enter — взять из текущей ноды] → ")
    terminal.wait_for_hidden_input()
    terminal.enter()
    terminal.expect("Настроить self-steal для REALITY (веб-сервер + Certbot)? [Y/n]")
    terminal.enter("y")
    terminal.expect("Домен self-steal →")
    terminal.enter("node.example.com")
    terminal.expect("Веб-сервер → [1]")
    terminal.enter()
    terminal.expect("Включить BBR и fq? [Y/n]")
    terminal.enter("n")
    terminal.expect("Отключить IPv6 на сервере? [Y/n]")
    terminal.enter("n")
    terminal.expect("Включить TrafficGuard (против сканеров)? [Y/n]")
    terminal.enter("n")
    terminal.expect("Настроить Gemini через Psiphon? [Y/n]")
    terminal.enter("n")
    terminal.expect("Включить ночные автообновления (04:00)? [Y/n]")
    terminal.enter("n")
    terminal.expect("Порт SSH → [2202]")
    terminal.enter()
    terminal.expect("IP панели → [192.0.2.25]")
    terminal.enter()
    terminal.expect("Входящие порты VPN → [9443/tcp]")
    terminal.enter("9443/tcp 2443/udp")
    terminal.expect("Показать команду для ручной проверки? [y/N]")
    terminal.enter()
    terminal.expect("Версия Remnawave Node (latest или тег X.Y.Z) → [latest]")
    terminal.enter()
    screen = without_ansi(terminal.expect("Начать установку? [Y/n]"))
    assert "перевод внешней ноды под управление Remna Node Setup" in screen
    assert KEY_MARKER not in screen
    terminal.enter("y")
    screen = without_ansi(terminal.expect("Enter — вернуться в меню"))
    assert "TEST-APPLIED" in screen
    terminal.enter()
    terminal.expect_menu()
    terminal.press("q")
    assert terminal.process.wait(timeout=5) == 0

print("Проверены TUI-вкладки, мастер, проверка портов, Gemini, автоперенос внешней ноды, прогресс и перезапуск меню.")
