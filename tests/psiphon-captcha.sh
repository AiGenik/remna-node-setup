#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT

# These transfer and parser fragments represent the installed vps-psiphon 1.3
# probe (MIT, Chara Freedom). The rest is local test setup.
cat > "$fixture/original" <<'PROBE'
#!/usr/bin/env bash
set -uo pipefail
d=$(mktemp -d)
trap 'rm -rf -- "$d"' EXIT
imp=$BROWSER_PROFILE
note=''
code="$(curl --max-time 30 -o "$d/app" -D "$d/head" -w '%{http_code}' https://gemini.google.com/app)"
if [ "$imp" = 1 ] && [ "$code" = 302 ] &&
   grep -qiE '^location: *https://[^/]*google\.[a-z.]+/sorry/' "$d/head" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser on this exit to /sorry, Gemini not asked"; exit 3
fi
if [[ $code != 200 ]]; then
  echo "inconclusive (page answered ${code}, without the session fields)"; exit 2
fi
curl --parallel --max-time 130 -o "$d/out" -w '%{stderr}message-done' \
    https://gemini.google.com/_/StreamGenerate >/dev/null 2>"$d/w"
# 1060 decides first:
if grep -q '^REFUSED$' "$d/out"; then echo 'REFUSED'; exit 1; fi
if grep -q '^reply$' "$d/out"; then echo 'ok — Gemini replies, and places this exit in Canada'; exit 0; fi
if grep -qiE 'https://[^/"]*google\.[a-z.]+/sorry/' "$d/out" 2>/dev/null; then
  echo "inconclusive (StreamGenerate sent to /sorry)$note"; exit 2
fi
echo 'inconclusive (no reply)'; exit 2
PROBE
cat > "$fixture/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
code=$TEST_GET_STATUS header=$TEST_GET_HEADERS body=''
while (( $# )); do
    case $1 in
        --parallel) code=$TEST_POST_STATUS header=$TEST_POST_HEADERS body=$TEST_POST_BODY ;;
        -D) printf '%s\r\n' "$header" > "$2"; shift ;;
        -o) printf '%s\n' "$body" > "$2"; shift ;;
        -w)
            case $2 in
                *message-http*) printf '\nmessage-http=%s\nmessage-done' "$code" >&2 ;;
                *message-done*) printf 'message-done' >&2 ;;
                *) printf '%s' "$code" ;;
            esac
            shift
            ;;
    esac
    shift
done
CURL
chmod +x "$fixture/curl"
export PATH="$fixture:$PATH"
export BROWSER_PROFILE=1 TEST_GET_STATUS=200 TEST_POST_STATUS=200
export TEST_GET_HEADERS='' TEST_POST_HEADERS='' TEST_POST_BODY=''

python3 "$PROJECT_DIR/lib/psiphon-gemini.py" "$fixture/original" "$fixture/adapted"
bash -n "$fixture/adapted"
check() {
    local expected_rc=$1 expected_text=$2 output rc=0
    output=$(bash "$fixture/adapted") || rc=$?
    if [[ $rc != "$expected_rc" || $output != "$expected_text"* ]]; then
        printf 'Wrong probe result (%s): %s\n' "$rc" "$output" >&2
        return 1
    fi
}
TEST_GET_STATUS=302 TEST_GET_HEADERS=$'HTTP/2 302\nLocation: https://www.google.com/sorry/index' \
    check 3 'CAPTCHA — browser-profile GET'
TEST_GET_STATUS=307 TEST_GET_HEADERS=$'HTTP/2 103\n\nHTTP/2 307\nLOCATION: https://GOOGLE.COM/sorry?continue=a' \
    check 3 'CAPTCHA — browser-profile GET'
BROWSER_PROFILE=0 TEST_GET_STATUS=302 TEST_GET_HEADERS=$'HTTP/2 302\nlocation: /sorry/index' \
    check 2 'inconclusive (page sent to /sorry without browser fingerprint)'
for location in https://notgoogle.com/sorry/index https://google.com.evil.example/sorry/index \
    https://www.google.com@evil.example/sorry/index //evil.example/sorry/index http://www.google.com/sorry/index; do
    TEST_GET_STATUS=302 TEST_GET_HEADERS=$'HTTP/2 302\nLocation: '"$location" \
        check 2 'inconclusive (page answered 302'
done
TEST_GET_STATUS=302 TEST_GET_HEADERS=$'HTTP/2 103\nlocation: /sorry/index\nHTTP/2 302\nlocation: /home' \
    check 2 'inconclusive (page answered 302'
TEST_GET_STATUS=429 TEST_GET_HEADERS=$'HTTP/2 429\nlocation: /sorry/index' \
    check 2 'inconclusive (page answered 429'
TEST_GET_STATUS=403 check 2 'inconclusive (page answered 403'
TEST_POST_STATUS=429 TEST_POST_BODY=REFUSED check 2 'inconclusive (StreamGenerate answered 429)'
TEST_POST_STATUS=403 TEST_POST_BODY=REFUSED check 2 'inconclusive (StreamGenerate answered 403)'
TEST_POST_STATUS=303 TEST_POST_HEADERS=$'HTTP/2 303\nLocation: https://www.google.com/sorry/' \
    check 2 'inconclusive (StreamGenerate sent to /sorry)'
TEST_POST_BODY='https://notgoogle.com/sorry/index' check 2 'inconclusive (no reply)'
TEST_POST_BODY=REFUSED check 1 'REFUSED'
TEST_POST_BODY=reply check 0 'ok — Gemini replies'

printf 'before\n' > "$fixture/result"
rc=0
python3 "$PROJECT_DIR/lib/psiphon-gemini.py" "$fixture/adapted" "$fixture/result" || rc=$?
[[ $rc == 2 && $(<"$fixture/result") == before ]]
printf '%s\n' 'Проверены CAPTCHA страницы и POST, HTTP 403/429, доверенный Location и совместимость проб.'
