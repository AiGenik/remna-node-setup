#!/usr/bin/env python3
"""Extend the vps-psiphon watchdog and reuse its Gemini probe adapter."""

import json
import re
import runpy
import sys
import time
from pathlib import Path


# Exact fragments from Chara Freedom's MIT-licensed vps-psiphon 1.3 watchdog.
# https://github.com/Chara-Freedom/vps-psiphon/blob/v1.3/psiphon_install.sh
RUN_SETUP = "set -uo pipefail\n. /etc/default/vps-psiphon\n"
TUNNEL_STATE = 'fails=0; tunnel=""'
TUNNEL_RESET = '[ "$tunnel" = "$started" ] || fails=0'
PROBE_START = '# Gemini is asked at every check:'
POLICY_END = '# Recorded against the tunnel this check judged:'
TRIGGERS = '# Rotation triggers, in order of how certain they are:'
OLD_PROBE = '#   6. Gemini refuses'
POOL = '# With a pool (TUNNEL_POOL_SIZE'

BEFORE_PROBE = r'''
if [ "$tunnel" != "$started" ]; then
  fails=0
  gemini_blocks=0
  outcome=unknown
  failure_class=none
  last_attempt=0
fi
# Skip the upstream connectivity and throughput requests too. The systemd
# timer continues ticking so a manually replaced tunnel is checked promptly.
now=$(date +%s) || exit 1
if [[ $outcome == exhausted ]] && (( now >= last_attempt && now - last_attempt < 900 )); then
  exit 0
fi
'''

POLICY = r'''
GEMINI_GATE=/var/lib/remna-node-setup/gemini-check.lock
retry_limit=2

probe_gemini() (
  local fd now deadline reply status=0
  [[ ! -L "$GEMINI_GATE" ]] || exit 125
  exec {fd}>>"$GEMINI_GATE" || exit 125
  flock -n "$fd" || exit 125
  now=$(date +%s) || exit 125
  if read -r deadline _ < "$GEMINI_GATE" && [[ $deadline =~ ^[1-9][0-9]{0,9}$ ]] &&
     (( deadline > now && deadline - now <= 300 )); then
    exit 125
  fi
  printf '%s check\n' "$((now + 60))" > "$GEMINI_GATE" || exit 125
  reply=$(timeout --kill-after=3s 30s /usr/local/libexec/vps-psiphon/gemini-check) || status=$?
  case "$status:$reply" in
    2:'inconclusive (page answered 429,'*|2:'inconclusive (StreamGenerate answered 429)'*)
      now=$(date +%s) || exit 125
      printf '%s google\n' "$((now + 300))" > "$GEMINI_GATE" || exit 125 ;;
  esac
  printf '%s\n' "$reply"
  exit "$status"
)

block=''; block_threshold=2; gem_rc=125
if [ "$alive" = 1 ] && [ "$decisive" = 0 ]; then
  gem="$(probe_gemini)"; gem_rc=$?
  case "$gem_rc:$gem" in
    1:REFUSED*) block=gemini-refused; block_threshold=1 ;;
    3:CAPTCHA*) block=google-captcha; block_threshold=1 ;;
    2:'inconclusive (page answered 403,'*|2:'inconclusive (StreamGenerate answered 403)'*)
      block=gemini-http-403; block_threshold=1 ;;
    2:'inconclusive (page sent to /sorry without browser fingerprint)'*|2:'inconclusive (StreamGenerate sent to /sorry)'*)
      block=gemini-sorry ;;
    124:*|137:*|2:'inconclusive (no reply)'*|2:'inconclusive (page answered 000,'*|2:'inconclusive (page answered nothing,'*|\
    2:"inconclusive (page answered 5"[0-9][0-9],*|2:"inconclusive (StreamGenerate answered 5"[0-9][0-9]\)*)
      block=gemini-no-reply ;;
  esac
fi

if [ "$started" != "$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-vps-psiphon}" 2>/dev/null)" ]; then
  log 'check not judged: the tunnel restarted during it'
  exit 0
fi

if [ -z "$reason" ]; then
  fails=0
else
  fails=$(( fails + 1 ))
fi

if [ -n "$block" ]; then
  gemini_blocks=$(( gemini_blocks + 1 ))
elif [ "$gem_rc" != 125 ]; then
  gemini_blocks=0
fi

exit_ip() {
  local ip
  ip="$(curl -fsS --max-time 4 "${S[@]}" https://api.ipify.org 2>/dev/null)" || return 1
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  printf '%s\n' "$ip"
}

restore_tunnel() {
  local backup=$1 config=$2 data=$3
  log "new tunnel failed, restoring previous configuration"
  systemctl stop vps-psiphon.service || return 1
  if [ -e "$data" ]; then mv -T -- "$data" "$backup/failed-data" || return 1; fi
  if [ -e "$backup/data" ]; then mv -T -- "$backup/data" "$data" || return 1; fi
  cp -p -- "$backup/psiphon.config" "$config/psiphon.config" &&
    systemctl start vps-psiphon.service
}

rotate() {
  local config="${CONF_DIR:-/opt/vps-psiphon/config}" data backup old new='' candidate delay
  if [[ "$config" != /* || "$config" == / || -L "$config" || ! -f "$config/psiphon.config" ]]; then
    log "rotation skipped: invalid Psiphon configuration directory"
    return 1
  fi
  data="$config/ca.psiphon.PsiphonTunnel.tunnel-core"
  backup=$(mktemp -d -- "$(dirname -- "$config")/.psiphon-rotation.XXXXXXXX") || return 1
  if ! cp -p -- "$config/psiphon.config" "$backup/psiphon.config"; then
    rm -rf -- "$backup"
    return 1
  fi
  old=$(exit_ip) || old='?'
  log "rotating away from exit $old in ${EGRESS_REGION:-auto} (${block:-$reason})"
  if ! systemctl stop vps-psiphon.service; then
    rm -rf -- "$backup"
    return 1
  fi
  if [ -e "$data" ] && ! mv -T -- "$data" "$backup/data"; then
    if systemctl start vps-psiphon.service; then
      rm -rf -- "$backup"
    else
      log "restore incomplete, configuration backup: $backup"
      retry_count=$retry_limit
    fi
    return 1
  fi

  if systemctl start vps-psiphon.service; then
    for delay in 0 2 3 5 7 8; do
      sleep "$delay"
      candidate=$(exit_ip) || continue
      if [ "$candidate" != "$old" ]; then new="$candidate"; break; fi
    done
    new_tunnel="$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-vps-psiphon}" 2>/dev/null)"
    if [ -n "$new_tunnel" ] && [ "$new_tunnel" != "$started" ]; then
      if [ -n "$new" ]; then
        log "rotated: $old -> $new"
        rm -rf -- "$backup"
        return 0
      fi
      if [ "$old" = '?' ] && curl -fsS --max-time 8 "${S[@]}" -o /dev/null https://www.gstatic.com/generate_204; then
        log 'tunnel connectivity restored; the exit IP remains unconfirmed'
        rm -rf -- "$backup"
        return 0
      fi
    fi
  fi
  if restore_tunnel "$backup" "$config" "$data"; then
    rm -rf -- "$backup"
  else
    log "restore incomplete, configuration backup: $backup"
    retry_count=$retry_limit
  fi
  return 1
}

save_state() {
  local temporary
  temporary=$(mktemp "${STATE}.XXXXXXXX") || return 1
  if ! printf 'fails=%q\ntunnel=%q\ngemini_blocks=%q\nretry_count=%q\nreport_version=1\noutcome=%q\nfailure_class=%q\nlast_attempt=%q\nlast_success=%q\n' \
      "$fails" "$started" "$gemini_blocks" "$retry_count" "$outcome" "$failure_class" "$last_attempt" "$last_success" > "$temporary" ||
      ! mv -f -- "$temporary" "$STATE"; then
    rm -f -- "$temporary"
    return 1
  fi
}

previous=$outcome
# A lock conflict or a rate-limit pause is not a new measurement.
if [ "$gem_rc" = 125 ] && [ -z "$reason" ]; then
  save_state
  exit $?
fi
last_attempt=$(date +%s) || exit 1
if [ -n "$reason$block" ]; then
  failure_class=${reason%% *}
  failure_class=${failure_class:-$block}
  outcome=failed
elif [[ "$gem_rc:$gem" == "0:ok — Gemini replies,"* ]]; then
  retry_count=0
  last_success=$last_attempt
  failure_class=none
  outcome=healthy
else
  outcome=unknown
  case "$gem_rc:$gem" in
    2:'inconclusive (page answered 429,'*|2:'inconclusive (StreamGenerate answered 429)'*) failure_class=rate-limited ;;
    *) failure_class=inconclusive ;;
  esac
fi

if [[ $previous == exhausted && $outcome != healthy ]] ||
   [[ $outcome == failed && $retry_count -ge $retry_limit ]]; then
  outcome=exhausted
elif [[ $outcome == failed && ( $decisive == 1 || $fails -ge ${FAIL_THRESHOLD:-2} ||
      ( -n $block && $gemini_blocks -ge $block_threshold ) ) ]]; then
  retry_count=$(( retry_count + 1 ))
  outcome=retrying
  save_state || exit 1
  if rotate; then
    fails=0
    gemini_blocks=0
    log_tunnels
  elif [ "$retry_count" -ge "$retry_limit" ]; then
    outcome=exhausted
  fi
  started="$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-vps-psiphon}" 2>/dev/null)"
fi

save_state || exit 1
if [ "$previous" != "$outcome" ]; then
  case "$outcome" in
    exhausted) log "automatic IP retries exhausted ($failure_class); checking recovery every 15 minutes" ;;
    healthy) log 'exit healthy: Gemini reply confirmed' ;;
    *) log "exit $outcome ($failure_class)" ;;
  esac
fi
'''


def adapt(text):
    prefix, separator, upstream_policy = text.partition(PROBE_START)
    if (
        not text.startswith("#!/usr/bin/env bash\n")
        or not separator
        or upstream_policy.count(POLICY_END) != 1
        or any(prefix.count(item) != 1 for item in (
            RUN_SETUP, TUNNEL_STATE, TUNNEL_RESET, TRIGGERS, OLD_PROBE, POOL
        ))
        or prefix.index(OLD_PROBE) >= prefix.index(POOL)
    ):
        return None

    prefix = prefix[:prefix.index(OLD_PROBE)] + prefix[prefix.index(POOL):]
    replacements = (
        (TRIGGERS, "# Retry a failed exit within the current region, with a bounded retry budget."),
        (
            RUN_SETUP,
            'set -uo pipefail\numask 077\n'
            'ENV_FILE=/etc/default/vps-psiphon\n. "$ENV_FILE"\n'
            'exec 9>/run/lock/vps-psiphon-watchdog.lock || exit 1\n'
            'flock -n 9 || exit 0\n',
        ),
        (
            TUNNEL_STATE,
            TUNNEL_STATE + '\ngemini_blocks=0; retry_count=0\n'
            'outcome=unknown; failure_class=none; last_attempt=0; last_success=0',
        ),
        (
            TUNNEL_RESET,
            BEFORE_PROBE,
        ),
    )
    for original, replacement in replacements:
        prefix = prefix.replace(original, replacement, 1)
    return prefix + POLICY


def installer_script(text, name):
    pattern = rf'^put "/usr/local/sbin/\$P-{name}" <<\x27([A-Za-z0-9]+)\x27\n(.*?)^\1\n'
    matches = re.findall(pattern, text, re.MULTILINE | re.DOTALL)
    return matches[0][1].replace("@P@", "vps-psiphon") if len(matches) == 1 else ""


def prepare(watchdog, check, destination):
    probe = runpy.run_path(str(Path(__file__).with_name("psiphon-gemini.py")))
    scripts = {"watchdog": adapt(watchdog), "gemini-check": probe["adapt"](check)}
    if any(script is None for script in scripts.values()):
        return 2
    for name, script in scripts.items():
        (destination / name).write_text(script, encoding="utf-8")
    return 0


def report(state, started, local, timer):
    """Read only our versioned fields. Never source the installed shell state."""
    data = dict(local=local, timer=timer, application="unknown", reason="no_data", stale=None,
                last_attempt=None, last_success=None, failure_class=None,
                retries=None, exhausted=None)
    if state:
        path = Path(state)
        try:
            if not path.is_symlink() and path.is_file() and path.stat().st_size <= 4096:
                values = dict(line.split("=", 1) for line in path.read_text().splitlines())
                update_report(data, values, started, int(time.time()))
        except (OSError, KeyError, ValueError):
            pass

    if local == "failed":
        data.update(status="failed", reason="local_unavailable")
    elif data["exhausted"] and data["application"] == "failed":
        data.update(status="failed", reason="retries_exhausted")
    elif timer == "failed":
        data.update(status="degraded", reason="timer_unavailable")
    elif data["application"] == "healthy":
        data.update(status="healthy")
    elif data["reason"] in ("no_data", "tunnel_changed"):
        data.update(status="unknown")
    else:
        data.update(status="degraded")
    return data


def update_report(data, values, started, now):
    if values["report_version"] != "1":
        return
    attempt = int(values["last_attempt"])
    success = int(values["last_success"])
    retries = int(values["retry_count"])
    outcome = values["outcome"]
    failure = values["failure_class"]
    if not (0 <= success <= attempt <= now and 0 <= retries <= 2 and
            outcome in ("unknown", "healthy", "failed", "retrying", "exhausted") and
            re.fullmatch("[a-z][a-z0-9-]{0,40}", failure)):
        return
    if outcome == "healthy" and (attempt != success or retries or failure != "none"):
        return
    if outcome == "exhausted" and retries != 2:
        return
    if not started or started != values["tunnel"]:
        data.update(reason="tunnel_changed")
        return
    if not attempt:
        return
    exhausted = outcome == "exhausted"
    data.update(last_attempt=attempt, last_success=success or None,
                failure_class=None if failure == "none" else failure,
                retries=retries, exhausted=exhausted)
    # Allow five minutes for a slow probe or a delayed timer. Exhausted exits
    # are checked only every fifteen minutes.
    data["stale"] = now - attempt > (1200 if exhausted else 300)
    if data["stale"]:
        data.update(reason="stale")
    elif outcome == "healthy":
        data.update(application="healthy", reason=None)
    elif outcome in ("failed", "exhausted"):
        data.update(application="failed", reason=failure)
    elif outcome == "retrying":
        data.update(reason="retrying")
    else:
        data.update(reason=failure)


def main(watchdog, check, destination):
    try:
        if watchdog == "--installer":
            source = Path(check).read_text(encoding="utf-8")
            return prepare(installer_script(source, "watchdog"),
                           installer_script(source, "gemini-check"), Path(destination))
        return prepare(Path(watchdog).read_text(encoding="utf-8"),
                       Path(check).read_text(encoding="utf-8"), Path(destination))
    except UnicodeError:
        return 2
    except OSError as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    if sys.argv[1:2] == ["--status"]:
        print(json.dumps(report(*sys.argv[2:])))
    else:
        sys.exit(main(*sys.argv[1:]))
