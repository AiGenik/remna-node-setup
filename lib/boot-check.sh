#!/usr/bin/env bash
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
set -euo pipefail
umask 077
directory=/var/lib/remna-node-setup
install -d -m 0700 -- "$directory"
report=$(mktemp "$directory/.boot.XXXXXXXX")
trap 'rm -f -- "$report" "$report.final"' EXIT
for attempt in {1..10}; do
    result=0
    timeout -k 2 20 /usr/local/bin/remna-node-setup doctor --json > "$report" || result=$?
    if ! jq -e --arg boot "$(cat /proc/sys/kernel/random/boot_id)" \
        '.boot_id == $boot and (.checks | type == "object")' "$report" >/dev/null 2>&1; then
        result=1
        jq -n --arg boot "$(cat /proc/sys/kernel/random/boot_id)" \
            '{status:"unknown", boot_id:$boot, checks:{doctor:{status:"unknown"}}}' > "$report"
    fi
    if jq -e '.configured == false' "$report" >/dev/null; then result=0; fi
    if (( attempt >= 5 )) && jq -e '.waiting_profile and .status == "starting" and
              ([.checks | del(.xray,.inbounds) | .[].status] | all(. == "healthy"))' "$report" >/dev/null; then
        result=0
    fi
    if [[ $result == 0 ]] || (( SECONDS >= 100 || attempt == 10 )); then break; fi
    sleep 5
done
if jq -e '.checks.xray.profile == true and .checks.inbounds.status == "healthy" and
          .checks.management.status == "healthy"' "$report" >/dev/null; then
    jq -r '.checks.management.port' "$report" > "$report.final"
    mv -fT -- "$report.final" "$directory/profile-port"
fi
jq -c --argjson attempt "$attempt" '. + {attempts:$attempt}' "$report" > "$report.final"
mv -fT -- "$report.final" "$directory/boot.json"
jq -c '{status,attempts,boot_id,checks:(.checks | map_values(.status))}' "$directory/boot.json"
exit "$result"
