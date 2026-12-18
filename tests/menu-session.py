"""Exercise competing interactive logins on independent PTYs with an isolated state directory."""
import os
import pty
import select
import subprocess
import tempfile
import termios
import time
from contextlib import contextmanager
from pathlib import Path


PROJECT = Path(__file__).resolve().parents[1]
MENU = "Номер пункта →"
CLOSED = "Открыт новый сеанс мастера."
TICKET = "a" * 32


@contextmanager
def terminal(program, *args, transport='123', slow=False, term='dumb'):
    master, slave = pty.openpty()
    child = subprocess.Popen(
        [program, "--no-intro", *args], stdin=slave, stdout=slave, stderr=slave,
        env={**os.environ, "TERM": term, "TEST_TRANSPORT": transport, "TEST_SLOW": str(int(slow))},
    )
    pending = b""

    def expect(message):
        nonlocal pending
        marker = message.encode()
        deadline = time.monotonic() + 6
        while marker not in pending:
            timeout = max(0, deadline - time.monotonic())
            assert select.select([master], [], [], timeout)[0], (message, pending[-500:])
            pending += os.read(master, 8192)
        pending = pending.split(marker, 1)[1]

    try:
        yield child, master, expect, slave
    finally:
        if child.poll() is None:
            child.kill()
        child.wait(timeout=3)
        os.close(slave)
        os.close(master)


with tempfile.TemporaryDirectory() as directory:
    fixture = Path(directory)
    (fixture / "lib").symlink_to(PROJECT / "lib")
    (fixture / "install.sh").symlink_to(PROJECT / "install.sh")
    program = fixture / "remna-node-setup"
    script = (PROJECT / program.name).read_text()
    for path in ("/etc/remna-node-setup", "/opt/remna-node-setup-node",
                 "/var/lib/remna-node-setup", "/var/backups/remna-node-setup"):
        script = script.replace("=" + path + "\n", "=$PROJECT_DIR" + path + "\n")
    # Keep the actual entry points, menu, dispatch, prompt handling and lock.
    # Substitute host-specific operations so the suite also works without root.
    overrides = """
ensure_host() { :; }
ssh_transport_start() { echo "$TEST_TRANSPORT"; }
version_get() { echo 1.0.0; }
ui_menu_status() { :; }
psiphon_is_managed() { return 1; }
_psiphon_existing_install() { return 1; }
_psiphon_prepare_tun() { :; }
_psiphon_default_port() { echo 1080; }
release_install_main() {
    release_acquire_lock nowait || return
    echo "$TEST_TRANSPORT" >> "$STATE_DIR/checks"
    if [[ $TEST_SLOW == 1 ]]; then
        echo CHECK-START
        while [[ ! -e $STATE_DIR/checked ]]; do sleep 0.05; done
    fi
    echo UPDATED
}
release_update() { :; }
confirm_network() { echo NETWORK-CONFIRMED; }
install_wizard() { ask_secret; }
rollback_pending() {
    echo ROLLBACK-START
    while [[ ! -e $STATE_DIR/continue ]]; do sleep 0.05; done
    echo ROLLBACK-DONE
}
RELEASE_LOCK=$STATE_DIR/lock
RELEASE_COMMAND=$PROJECT_DIR/remna-node-setup
"""
    branch = 'case "${1-}" in\n    --help'
    assert branch in script
    program.write_text(script.replace(branch, overrides + "\n" + branch, 1))
    program.chmod(0o700)
    state = fixture / "var/lib/remna-node-setup"

    with terminal(program, "__ssh-menu", TICKET) as (old, fd, expect, slave):
        expect(MENU)
        os.write(fd, b"psiphon\n1\n")
        expect("Регион Psiphon")
        os.write(fd, b"N")
        if os.geteuid() == 0:
            with terminal(program, "--ensure-latest") as (preflight, _, updated, _):
                updated("UPDATED")
                assert preflight.wait(timeout=3) == 0
        with terminal(program) as (new, new_fd, opened, _):
            opened(MENU)
            expect(CLOSED)
            assert old.wait(timeout=3) == 0
            os.write(fd, b"\n")
            assert os.read(slave, 1024) == b"\n"
            os.write(new_fd, b"1\n")
            opened("SECRET_KEY")
            os.write(new_fd, b"\x1b[200~partial-secret")
            with terminal(program) as (third, third_fd, ready, _):
                ready(MENU)
                opened(CLOSED)
                assert new.wait(timeout=3) == 0
                assert termios.tcgetattr(new_fd)[3] & termios.ECHO
                marker = (state / "menu-session").read_text()
                os.write(third_fd, b"updates\n7\n")
                ready("Обновить сам скрипт")
                ready(MENU)
                ready(MENU)
                assert (state / "menu-session").read_text() == marker
                os.write(third_fd, b"q\n")
                assert third.wait(timeout=3) == 0

    with terminal(program) as (old, fd, expect, _):
        expect(MENU)
        os.write(fd, b"recovery\n4\n")
        expect("ROLLBACK-START")
        with terminal(program) as (new, new_fd, opened, _):
            opened(MENU)
            assert old.poll() is None
            blocked = subprocess.run(["flock", "-n", str(state / "lock"), "true"], check=False)
            assert blocked.returncode == 1
            (state / "continue").touch()
            expect("ROLLBACK-DONE")
            expect(CLOSED)
            assert old.wait(timeout=3) == 0
            subprocess.run(["flock", "-n", str(state / "lock"), "true"], check=True)
            os.write(new_fd, b"q\n")
            assert new.wait(timeout=3) == 0

    if os.geteuid() == 0:
        with terminal(program, "--ensure-latest", transport="100", slow=True) as (check, _, began, _):
            began("CHECK-START")
            with terminal(program, "--ensure-latest", transport="200") as (busy, _, _, _):
                assert busy.wait(timeout=4) == 1
            with terminal(program, "__ssh-menu", TICKET, transport="200") as (latest, fd, opened, _):
                opened(MENU)
                (state / "checked").touch()
                assert check.wait(timeout=3) == 0
                with terminal(program, "__ssh-menu", TICKET, transport="100") as (late, _, stale, _):
                    stale(CLOSED)
                    assert late.wait(timeout=3) == 0
                checks = (state / "checks").read_text()
                with terminal(program, "--ensure-latest", transport="100") as (late, _, _, _):
                    assert late.wait(timeout=3) == 0
                assert (state / "checks").read_text() == checks
                with terminal(program, "__ssh-menu", TICKET, "b" * 32, transport="100") as (late, _, stale, _):
                    stale("NETWORK-CONFIRMED")
                    stale(CLOSED)
                    assert late.wait(timeout=3) == 0
                assert (state / "menu-session").read_text().startswith(f"{latest.pid}.")
                os.write(fd, b"q\n")
                assert latest.wait(timeout=3) == 0

    # A previous boot or a reused PID cannot prevent a login.
    boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    start = Path("/proc/self/stat").read_text().rsplit(") ", 1)[1].split()[19]
    for previous_boot, previous_start in (("other-boot", start), (boot, "0")):
        (state / "menu-session").write_text(f"{os.getpid()}.{previous_boot}.{previous_start}.999999999\n")
        with terminal(program, "__ssh-menu", TICKET) as (login, fd, opened, _):
            opened(MENU)
            os.write(fd, b"q\n")
            assert login.wait(timeout=3) == 0

    with terminal(program) as first, terminal(program) as second:
        deadline = time.monotonic() + 6
        while all(child.poll() is None for child, _, _, _ in (first, second)):
            assert time.monotonic() < deadline, "Both menus are still running"
            time.sleep(0.05)
        for child, fd, expect, _ in (first, second):
            if child.poll() is None:
                expect(MENU)
                assert (state / "menu-session").read_text().startswith(f"{child.pid}.")
                os.write(fd, b"q\n")
            else:
                expect(CLOSED)
            assert child.wait(timeout=3) == 0

    with terminal(program, term="xterm-256color") as (old, old_fd, expect, _):
        expect("q выход")
        with terminal(program, term="xterm-256color") as (new, new_fd, opened, _):
            opened("q выход")
            expect(CLOSED)
            assert old.wait(timeout=3) == 0
            old_flags = termios.tcgetattr(old_fd)[3]
            assert (old_flags & termios.ECHO) and (old_flags & termios.ICANON)
            os.write(new_fd, b"q")
            assert new.wait(timeout=3) == 0

print("Проверены замещение TUI и меню, ввод ключа, одновременный вход, exec и активный откат.")
