"""Exercise the installed watchdog in an isolated Linux temporary directory."""

import fcntl
import os
import subprocess
import runpy
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch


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
echo request >> "$TEST/curl-requests"
case "${@: -1}" in
  *gstatic.com/generate_204) echo '204 0.1' ;;
  *youtube.com/)
    . "$TEST/environment"
    while [ "$1" != -o ]; do shift; done
    printf '{"GL":"%s"}' "$EGRESS_REGION" > "$2"
    echo '4096.0 200' ;;
  *ipify.org)
    if [ -e "$TEST/pin-ip" ]; then cat "$TEST/pin-ip";
    else printf '198.51.100.%s\n' "$((1 + $(cat "$TEST/start")))"; fi ;;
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
  stop) grep -q '^retry_count=[12]$' "$TEST/state" || exit 91 ;;
  start)
    if [ -e "$TEST/fail-start" ]; then rm "$TEST/fail-start"; exit 1; fi
    echo "$((1 + $(cat "$TEST/start")))" > "$TEST/start"
    . "$TEST/environment"
    mkdir -p "$CONF_DIR/ca.psiphon.PsiphonTunnel.tunnel-core" ;;
  *) exit 90 ;;
esac''')
        program(root / 'probe', 'echo probe >> "$TEST/probes"; cat "$TEST/reply"; exit "$(cat "$TEST/reply-code")"')

        replacements = {
            '/etc/default/vps-psiphon': environment,
            '/run/lock/vps-psiphon-watchdog.lock': root / 'lock',
            '/var/log/vps-psiphon-watchdog.log': root / 'log',
            '/var/lib/vps-psiphon-watchdog.state': root / 'state',
            '/var/lib/vps-psiphon-watchdog.seen': root / 'seen',
            '/var/lib/remna-node-setup/gemini-check.lock': root / 'gemini-gate',
            '/usr/local/libexec/vps-psiphon/gemini-check': root / 'probe',
        }
        assert 'vps-psiphon-advance-region' not in watchdog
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

        def report(now, timer='healthy', started=None):
            with patch('time.time', return_value=now):
                return ADAPTER['report'](root / 'state', started or 'start-' + (root / 'start').read_text().strip(),
                                         'healthy', timer)

        forbidden = 'inconclusive (page answered 403, without the session fields)'
        challenge = 'inconclusive (StreamGenerate sent to /sorry)'
        reply = 'ok — Gemini replies, and places this exit in USA'
        refused = 'REFUSED — Gemini declines this exit'
        check(2, forbidden, 1200, 1, 'NL')
        assert not (data / 'previous').exists()
        check(2, challenge, 1210, 1, 'NL')
        assert (root / 'probes').read_text() == 'probe\n'
        check(2, challenge, 1260, 1, 'NL')
        check(2, challenge, 1320, 2, 'NL')
        check(1, refused, 1380, 2, 'NL')
        result = report(1380)
        assert result['status'] == result['application'] == 'failed' and result['local'] == 'healthy'
        assert result['exhausted'] and result['retries'] == 2 and result['failure_class'] == 'gemini-refused'
        assert result['last_attempt'] == 1380 and result['last_success'] is None
        probes = (root / 'probes').read_text()
        requests = (root / 'curl-requests').read_text()
        check(0, reply, 1440, 2, 'NL')
        check(0, reply, 2279, 2, 'NL')
        assert (root / 'probes').read_text() == probes
        assert (root / 'curl-requests').read_text() == requests
        check(1, refused, 2280, 2, 'NL')
        assert report(2280)['last_attempt'] == 2280
        assert (root / 'log').read_text().count('automatic IP retries exhausted') == 1
        check(0, reply, 3180, 2, 'NL')
        result = report(3180)
        assert result['status'] == result['application'] == 'healthy'
        assert result['last_success'] == 3180 and result['retries'] == 0 and not result['exhausted']
        assert report(3180, timer='failed')['status'] == 'degraded'
        assert report(3180, started='another')['status'] == 'unknown'
        assert report(3481)['reason'] == 'stale' and report(3481)['application'] == 'unknown'
        assert report(3179)['status'] == 'unknown'
        check(0, reply, 3240, 2, 'NL')
        assert (root / 'log').read_text().count('exit healthy') == 1
        check(2, 'inconclusive (StreamGenerate answered 429)', 3300, 2, 'NL')
        assert (root / 'gemini-gate').read_text() == '3600 google\n'
        probes = (root / 'probes').read_text()
        check(2, forbidden, 3360, 2, 'NL')
        check(2, forbidden, 3599, 2, 'NL')
        assert report(3599)['last_attempt'] == 3300 and report(3599)['last_success'] == 3240
        with (root / 'gemini-gate').open() as interactive_probe:
            fcntl.flock(interactive_probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
            check(2, forbidden, 3600, 2, 'NL')
            assert (root / 'probes').read_text() == probes
        check(2, forbidden, 3600, 3, 'NL')
        (data / 'restored').touch()
        (root / 'fail-start').touch()
        check(1, refused, 3660, 4, 'NL')
        assert (data / 'restored').exists()
        assert report(3660)['exhausted']
        check(1, refused, 3720, 4, 'NL')
        check(0, reply, 4560, 4, 'NL')
        (root / 'pin-ip').write_text('198.51.100.5\n')
        check(2, forbidden, 4620, 6, 'NL')
        assert (data / 'restored').exists()
        (root / 'pin-ip').unlink()
        check(2, forbidden, 4680, 7, 'NL')
        environment.write_text(environment.read_text().replace('EGRESS_REGION=NL\n', 'EGRESS_REGION=\n'))
        (config / 'psiphon.config').write_text('{"EgressRegion":""}\n')
        check(0, reply, 4740, 7, '')
        check(124, '', 4800, 7, '')
        check(124, '', 4860, 8, '')
        (root / 'state').write_text('report_version=99\nfails=5896\n')
        assert report(4860)['status'] == 'unknown'
        assert "REGION_POOL='NL DE US'\n" in environment.read_text()
        log = (root / 'log').read_text()
        assert 'in NL (gemini-http-403)' in log and 'in auto (gemini-no-reply)' in log
        assert 'new tunnel failed, restoring previous configuration' in log
        assert 'automatic IP retries exhausted' in log
        assert 'rotated: 198.51.100.5 -> 198.51.100.5' not in log
        assert not list(root.glob('.psiphon-rotation.*'))
        print('OK: bounded same-region and auto retries, 403, /sorry, timeout, 429 pause and restoration')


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
