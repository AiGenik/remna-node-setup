"""Exercise the installed watchdog in an isolated Linux temporary directory."""

import os
import subprocess
import runpy
import sys
import tempfile
from pathlib import Path


PROJECT_DIR = Path(__file__).resolve().parents[1]
ADAPTER = runpy.run_path(str(PROJECT_DIR / 'lib/psiphon-watchdog.py'))

UPSTREAM_WATCHDOG = r'''#!/usr/bin/env bash
# Rotation triggers, in order of how certain they are:
#   6. Gemini refuses
# With a pool (TUNNEL_POOL_SIZE > 1)
set -uo pipefail
. /etc/default/vps-psiphon
LOG=/var/log/vps-psiphon-watchdog.log
STATE=/var/lib/vps-psiphon-watchdog.state
SEEN=/var/lib/vps-psiphon-watchdog.seen
S=(--socks5-hostname "127.0.0.1:${SOCKS_PORT}")
log() { printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG"; }
log_tunnels() { [ -f "$SEEN" ]; }
fails=0; tunnel=""
[ -r "$STATE" ] && . "$STATE"
started="$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-vps-psiphon}")"
[ "$tunnel" = "$started" ] || fails=0
alive=1; decisive=0; reason=""; gl=""; sr=""; kbps=""; bulk=""; tn=""; pooltag=""; t204=""
# Gemini is asked at every check:
:
# Recorded against the tunnel this check judged:
'''


def simulation(watchdog):
    with tempfile.TemporaryDirectory(prefix='psiphon-guard-test-') as directory:
        root = Path(directory)
        commands = root / 'bin'
        commands.mkdir()
        config = root / 'config'
        config.mkdir()
        data = config / 'ca.psiphon.PsiphonTunnel.tunnel-core'
        data.mkdir()
        (data / 'previous').touch()
        (config / 'psiphon.config').write_text('{"EgressRegion":"NL"}\n')
        environment = root / 'environment'
        environment.write_text(
            f'CONF_DIR={config}\nSOCKS_PORT=1080\nEGRESS_REGION=NL\n'
            "REGION_POOL='NL DE US'\nFAIL_THRESHOLD=2\n"
        )
        (root / 'start').write_text('0')
        (root / 'seen').write_text('1\n')
        (root / 'now').write_text('1200')

        def program(path, content):
            path.write_text('#!/usr/bin/env bash\n' + content + '\n')
            path.chmod(0o700)

        program(commands / 'date', 'case "$1" in +%s) cat "$TEST/now" ;; *) echo 2026-12-09T18:00:00+00:00 ;; esac')
        program(commands / 'sleep', 'exit 0')
        program(commands / 'curl', r'''
case "${@: -1}" in
  *gstatic.com/generate_204) echo '204 0.1' ;;
  *youtube.com/)
    . "$TEST/environment"
    while [ "$1" != -o ]; do shift; done
    printf '{"GL":"%s"}' "$EGRESS_REGION" > "$2"
    echo '4096.0 200' ;;
  *ipify.org) printf '198.51.100.%s\n' "$((1 + $(cat "$TEST/start")))" ;;
  *) exit 90 ;;
esac''')
        program(commands / 'docker', r'''
case "$1" in
  inspect) printf 'start-%s\n' "$(cat "$TEST/start")" ;;
  logs) . "$TEST/environment"; printf '{"serverRegion":"%s"}\n' "$EGRESS_REGION" ;;
  *) exit 90 ;;
esac''')
        program(commands / 'systemctl', r'''
[ "$2" = vps-psiphon.service ] || exit 90
case "$1" in
  stop) ;;
  start)
    if [ -e "$TEST/fail-start" ]; then rm "$TEST/fail-start"; exit 1; fi
    echo "$((1 + $(cat "$TEST/start")))" > "$TEST/start"
    . "$TEST/environment"
    mkdir -p "$CONF_DIR/ca.psiphon.PsiphonTunnel.tunnel-core" ;;
  *) exit 90 ;;
esac''')
        program(root / 'probe', 'cat "$TEST/reply"; exit "$(cat "$TEST/reply-code")"')
        program(root / 'advance', r'''
. "$TEST/environment"
case "$EGRESS_REGION" in NL) next=DE ;; DE) next=US ;; *) next=NL ;; esac
sed -i "s/^EGRESS_REGION=.*/EGRESS_REGION=$next/" "$TEST/environment"
printf '%s -> %s\n' "$EGRESS_REGION" "$next"''')

        replacements = {
            '/etc/default/vps-psiphon': environment,
            '/run/lock/vps-psiphon-watchdog.lock': root / 'lock',
            '/var/log/vps-psiphon-watchdog.log': root / 'log',
            '/var/lib/vps-psiphon-watchdog.state': root / 'state',
            '/var/lib/vps-psiphon-watchdog.seen': root / 'seen',
            '/usr/local/libexec/vps-psiphon/gemini-check': root / 'probe',
            '/usr/local/sbin/vps-psiphon-advance-region': root / 'advance',
        }
        for old, new in replacements.items():
            assert old in watchdog
            watchdog = watchdog.replace(old, str(new))
        fixture = root / 'watchdog'
        fixture.write_text(watchdog)
        env = dict(os.environ, TEST=str(root), PATH=f'{commands}:{os.environ["PATH"]}')

        def check(code, reply, now, count, region):
            (root / 'now').write_text(str(now))
            (root / 'reply-code').write_text(str(code))
            (root / 'reply').write_text(reply)
            subprocess.run(['bash', str(fixture)], env=env, check=True, timeout=12)
            assert int((root / 'start').read_text()) == count, (reply, (root / 'log').read_text())
            assert f'EGRESS_REGION={region}\n' in environment.read_text()

        forbidden = 'inconclusive (page answered 403, without the session fields)'
        challenge = 'inconclusive (StreamGenerate sent to /sorry)'
        reply = 'ok — Gemini replies, and places this exit in USA'
        check(2, forbidden, 1200, 0, 'NL')
        check(2, challenge, 1500, 1, 'NL')
        assert not (data / 'previous').exists()
        check(2, 'inconclusive (StreamGenerate answered 403)', 1530, 1, 'NL')
        check(2, challenge, 1559, 1, 'NL')
        check(2, challenge, 1560, 2, 'DE')
        check(2, 'inconclusive (StreamGenerate answered 429)', 1600, 2, 'DE')
        check(2, forbidden, 1700, 2, 'DE')
        check(0, reply, 1800, 2, 'DE')
        check(2, forbidden, 1900, 2, 'DE')
        check(2, challenge, 2000, 2, 'DE')
        check(2, challenge, 2160, 3, 'DE')
        check(0, reply, 2200, 3, 'DE')
        check(1, 'REFUSED — Gemini declines this exit', 2760, 4, 'DE')
        (data / 'restored').touch()
        (root / 'fail-start').touch()
        check(1, 'REFUSED — Gemini declines this exit', 2820, 5, 'DE')
        assert (data / 'restored').exists()
        log = (root / 'log').read_text()
        assert 'retrying in NL' in log and 'region NL -> DE' in log
        assert 'new tunnel failed, restoring previous configuration' in log
        assert 'Gemini rotation on cooldown' in log
        assert not list(root.glob('.psiphon-rotation.*'))
        print('OK: 403, /sorry, same region, next region, cooldown, reply reset, 429 and restoration')


def installer_fixture():
    probe = runpy.run_path(str(PROJECT_DIR / 'lib/psiphon-gemini.py'))
    check = (
        '#!/usr/bin/env bash\n'
        + probe['GET_REDIRECT']
        + 'curl ' + probe['POST_TRANSFER'] + 'https://gemini.google.com/_/StreamGenerate\n'
        + '# 1060 decides first:\n'
        + probe['POST_BODY_HEURISTIC']
    )
    print(f'put "/usr/local/sbin/$P-watchdog" <<\'WATCHDOG\'\n{UPSTREAM_WATCHDOG}WATCHDOG')
    print(f'put "/usr/local/sbin/$P-gemini-check" <<\'GEMINI\'\n{check}GEMINI')


if __name__ == '__main__':
    if sys.argv[1:] == ['--installer-fixture']:
        installer_fixture()
        sys.exit(0)
    original = UPSTREAM_WATCHDOG
    if len(sys.argv) == 2:
        installer = Path(sys.argv[1]).read_text(encoding='utf-8')
        original = ADAPTER['installer_script'](installer, 'watchdog')
    assert ADAPTER['adapt'](original.replace('# Gemini is asked', '# Unknown layout')) is None
    watchdog = ADAPTER['adapt'](original)
    assert watchdog is not None
    simulation(watchdog)
