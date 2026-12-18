import errno
import fcntl
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import termios
import time


ROOT = Path(__file__).resolve().parents[1]
PENDING = "⟨ ◉ ▰▰▱ ⟩".encode()
COMPLETE = "⟨ ◉ ▰▰▰ ⟩".encode()
TUI_READY = "q выход".encode()
LINE_READY = "Номер пункта →".encode()
ENV = {
    key: value
    for key, value in os.environ.items()
    if key not in {
        "CI", "GITHUB_ACTIONS", "GITLAB_CI", "JENKINS_URL", "BUILDKITE", "CIRCLECI",
        "TRAVIS", "TF_BUILD", "NO_COLOR", "REMNA_NO_INTRO", "UI_NO_ANIMATION",
    }
}
ENV["TERM"] = "xterm-256color"
FIXTURE = r'''
set -euo pipefail
source lib/common.sh
source lib/ui.sh
PROJECT_DIR=$PWD
load_config() {
    if [[ ${TEST_WAIT_FOR_STATUS:-} == yes ]]; then IFS= read -r; fi
    return 1
}
ui_menu_status() { printf 'TEST-STATUS\n\n'; }
sleep() { printf 'UNEXPECTED SLEEP\n' >&2; exit 1; }
ui_init
ui_enter_menu_screen
show_menu '' default
'''


def run_menu(*, wait_for_status=False, rows=24, columns=80, **overrides):
    output = bytearray()
    sent_status, sent_exit = False, False
    env = {**ENV, **overrides, "TEST_WAIT_FOR_STATUS": "yes" if wait_for_status else ""}
    prompt = LINE_READY if env.get("TERM") == "dumb" else TUI_READY
    master, slave = pty.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
        with subprocess.Popen(
            ["bash", "-c", FIXTURE], cwd=ROOT, env=env, stdin=slave, stdout=slave, stderr=slave
        ) as process:
            os.close(slave)
            slave = None
            try:
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    if not select.select([master], [], [], 0.1)[0]:
                        continue
                    try:
                        chunk = os.read(master, 8192)
                    except OSError as exc:
                        if exc.errno != errno.EIO:
                            raise
                        break
                    if not chunk:
                        break
                    output.extend(chunk)
                    if wait_for_status and PENDING in output and not sent_status:
                        assert COMPLETE not in output and prompt not in output
                        os.write(master, b"\n")
                        sent_status = True
                    if prompt in output and not sent_exit:
                        os.write(master, b"0\n" if prompt == LINE_READY else b"0")
                        sent_exit = True
                assert sent_exit and process.wait(timeout=1) == 0, output
            finally:
                if process.poll() is None:
                    process.kill()
    finally:
        if slave is not None:
            os.close(slave)
        os.close(master)
    assert b"UNEXPECTED SLEEP" not in output
    return output


for size in ((24, 80), (16, 42)):
    output = run_menu(wait_for_status=True, rows=size[0], columns=size[1])
    assert output.index(PENDING) < output.index(COMPLETE) < output.index(TUI_READY)
    assert output.count(COMPLETE) == 1

for env in ({"REMNA_NO_INTRO": "1"}, {"NO_COLOR": ""}, {"TERM": "dumb"}, {"CI": "true"}):
    output = run_menu(**env)
    assert PENDING not in output and COMPLETE not in output

result = subprocess.run(
    ["bash", "-c", FIXTURE], cwd=ROOT, env=ENV, stdin=subprocess.DEVNULL, capture_output=True, check=True
)
assert COMPLETE not in result.stdout and LINE_READY in result.stderr
print("Индикатор запуска проверен в обычном и узком TTY, с отключением и без TTY.")
