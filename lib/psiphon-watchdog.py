#!/usr/bin/env python3
"""Extend the vps-psiphon watchdog and reuse its Gemini probe adapter."""

import re
import runpy
import sys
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

POLICY = r'''
probe=/usr/local/libexec/vps-psiphon/gemini-check
block=''; limit=${FAIL_THRESHOLD:-2}; gem_rc=-1
if [ "$alive" = 1 ] && [ "$decisive" = 0 ]; then
  gem="$("$probe")"; gem_rc=$?
  log "gemini: $gem"
  case "$gem_rc:$gem" in
    1:REFUSED*) block=gemini-refused; limit=1 ;;
    3:CAPTCHA*) block=google-captcha; limit=1 ;;
    2:'inconclusive (page answered 403,'*|2:'inconclusive (StreamGenerate answered 403)'*)
      block=gemini-http-403 ;;
    2:'inconclusive (page sent to /sorry without browser fingerprint)'*|2:'inconclusive (StreamGenerate sent to /sorry)'*)
      block=gemini-sorry ;;
  esac
fi

if [ "$started" != "$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-vps-psiphon}" 2>/dev/null)" ]; then
  log 'check not judged: the tunnel restarted during it'
  exit 0
fi

if [ -z "$reason" ]; then
  [ "$fails" -gt 0 ] && log "recovered (exit $(curl -s --max-time 15 "${S[@]}" https://api.ipify.org 2>/dev/null), country ${gl:-?})"
  fails=0
else
  fails=$(( fails + 1 ))
  log "check failed ($reason), $fails in a row"
fi
[ -n "$kbps" ] && log "throughput ${kbps} KB/s (country ${gl:-?}, server ${sr:-?}${pooltag})${bulk:+; $bulk}${t204:+; generate_204 in ${t204}s}"

mode=''
if [ -n "$block" ]; then
  gemini_blocks=$(( gemini_blocks + 1 ))
  log "check failed ($block), $gemini_blocks in a row"
else
  gemini_blocks=0
  [ "$gem_rc" = 0 ] && gemini_retry_tunnel=''
fi

if [ "$decisive" = 1 ] || [ "$fails" -ge "${FAIL_THRESHOLD:-2}" ]; then
  mode=region
elif [ -n "$block" ] && [ "$gemini_blocks" -ge "$limit" ]; then
  now=$(date +%s)
  # Leave time for a new tunnel to settle. A confirmed failed retry can
  # escalate at the next check instead of starting another rotation cycle.
  interval=600
  if [ -n "$gemini_retry_tunnel" ]; then interval=60; fi
  if [ "$(( now - last_gemini_rotation ))" -ge "$interval" ]; then
    last_gemini_rotation=$now
    if [ -n "$gemini_retry_tunnel" ]; then mode=region; else mode=same; fi
  else
    log "Gemini rotation on cooldown ($block)"
  fi
fi

exit_ip() {
  local ip
  ip="$(curl -fsS --max-time 6 "${S[@]}" https://api.ipify.org 2>/dev/null)" || return 1
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  printf '%s\n' "$ip"
}

restore_tunnel() {
  local backup=$1 config=$2 data=$3
  log "new tunnel failed, restoring previous configuration"
  systemctl stop vps-psiphon.service || return 1
  if [ -e "$data" ]; then mv -T -- "$data" "$backup/failed-data" || return 1; fi
  if [ -e "$backup/data" ]; then mv -T -- "$backup/data" "$data" || return 1; fi
  cp -p -- "$backup/environment" "$ENV_FILE" &&
    cp -p -- "$backup/psiphon.config" "$config/psiphon.config" &&
    systemctl start vps-psiphon.service
}

rotate() {
  local config="${CONF_DIR:-/opt/vps-psiphon/config}" data backup old new='' moved='' delay
  if [[ "$config" != /* || "$config" == / || -L "$config" || ! -f "$config/psiphon.config" ]]; then
    log "rotation skipped: invalid Psiphon configuration directory"
    return 1
  fi
  data="$config/ca.psiphon.PsiphonTunnel.tunnel-core"
  backup=$(mktemp -d -- "$(dirname -- "$config")/.psiphon-rotation.XXXXXXXX") || return 1
  if ! cp -p -- "$ENV_FILE" "$backup/environment" || ! cp -p -- "$config/psiphon.config" "$backup/psiphon.config"; then
    rm -rf -- "$backup"
    return 1
  fi
  old=$(exit_ip) || old='?'
  log "rotating away from exit $old ($mode, ${block:-$reason})"
  if ! systemctl stop vps-psiphon.service; then
    rm -rf -- "$backup"
    return 1
  fi
  if [ -e "$data" ] && ! mv -T -- "$data" "$backup/data"; then
    systemctl start vps-psiphon.service
    rm -rf -- "$backup"
    return 1
  fi

  if [ "$mode" = region ]; then
    moved="$(/usr/local/sbin/vps-psiphon-advance-region)"
    if [ -n "$moved" ]; then log "region $moved"; fi
  else
    log "retrying in ${EGRESS_REGION:-auto}"
  fi

  if systemctl start vps-psiphon.service; then
    for delay in 0 3 5 8 12 17; do
      sleep "$delay"
      new=$(exit_ip) && break
    done
    new_tunnel="$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-vps-psiphon}" 2>/dev/null)"
    if [ -n "$new_tunnel" ] && [ "$new_tunnel" != "$started" ] &&
       { [ -n "$new" ] || { systemctl is-active --quiet vps-psiphon.service &&
         curl -fsS --max-time 8 "${S[@]}" -o /dev/null https://www.gstatic.com/generate_204; }; }; then
      log "rotated: $old -> ${new:-?}"
      rm -rf -- "$backup"
      return 0
    fi
  fi
  if restore_tunnel "$backup" "$config" "$data"; then
    rm -rf -- "$backup"
  else
    log "restore incomplete, configuration backup: $backup"
  fi
  return 1
}

if [ -n "$mode" ]; then
  new_tunnel=''
  if rotate; then
    fails=0
    gemini_blocks=0
    gemini_retry_tunnel=''
    if [ "$mode" = same ]; then gemini_retry_tunnel=$new_tunnel; fi
    started=$new_tunnel
    log_tunnels
  fi
fi

state_tmp=$(mktemp "${STATE}.XXXXXXXX") || exit 1
if ! printf 'fails=%q\ntunnel=%q\ngemini_blocks=%q\ngemini_retry_tunnel=%q\nlast_gemini_rotation=%q\n' \
    "$fails" "$started" "$gemini_blocks" "$gemini_retry_tunnel" "$last_gemini_rotation" > "$state_tmp" ||
    ! mv -f -- "$state_tmp" "$STATE"; then
  rm -f -- "$state_tmp"
  exit 1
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
        (TRIGGERS, "# Retry Gemini in the current region before moving to the next."),
        (
            RUN_SETUP,
            'set -uo pipefail\numask 077\n'
            'ENV_FILE=/etc/default/vps-psiphon\n. "$ENV_FILE"\n'
            'exec 9>/run/lock/vps-psiphon-watchdog.lock || exit 1\n'
            'flock -n 9 || exit 0\n',
        ),
        (
            TUNNEL_STATE,
            TUNNEL_STATE + '\ngemini_blocks=0; gemini_retry_tunnel=""; last_gemini_rotation=0',
        ),
        (
            TUNNEL_RESET,
            'if [ "$tunnel" != "$started" ]; then\n'
            '  fails=0\n  gemini_blocks=0\nfi\n'
            '[ "$gemini_retry_tunnel" = "$started" ] || gemini_retry_tunnel=""',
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
    sys.exit(main(*sys.argv[1:]))
