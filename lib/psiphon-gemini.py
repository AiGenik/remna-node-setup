#!/usr/bin/env python3
"""Adapt known installed Gemini probes without changing their requests."""

import sys
from pathlib import Path


# Exact fragments of the MIT-licensed vps-psiphon 1.3 probe by Chara Freedom.
# https://github.com/Chara-Freedom/vps-psiphon/blob/v1.3/psiphon_install.sh
GET_REDIRECT = r'''if [ "$imp" = 1 ] && [ "$code" = 302 ] &&
   grep -qiE '^location: *https://[^/]*google\.[a-z.]+/sorry/' "$d/head" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser on this exit to /sorry, Gemini not asked"; exit 3
fi
'''
POST_TRANSFER = r'''--max-time 130 -o "$d/out" -w '%{stderr}message-done' '''
POST_BODY_HEURISTIC = r'''if grep -qiE 'https://[^/"]*google\.[a-z.]+/sorry/' "$d/out" 2>/dev/null; then
  echo "inconclusive (StreamGenerate sent to /sorry)$note"; exit 2
fi
'''

CHECK_GET = r'''google_sorry_redirect() {
  case "$1" in 301|302|303|307|308) ;; *) return 1 ;; esac
  awk '
    /^HTTP\// { location = "" }
    tolower($0) ~ /^location:[[:blank:]]*/ {
      sub(/^[^:]*:[[:blank:]]*/, "")
      sub(/[[:space:]]+$/, "")
      location = $0
    }
    END {
      path = location
      if (path ~ /^([Hh][Tt][Tt][Pp][Ss]:)?\/\//) {
        sub(/^([Hh][Tt][Tt][Pp][Ss]:)?\/\//, "", path)
        host = path
        sub(/\/.*/, "", host)
        if (tolower(host) !~ /^(www[.]google[.]com|google[.]com|gemini[.]google[.]com)$/) exit 1
        sub("^[^/]+", "", path)
      }
      exit !(path ~ "^/sorry([/?#]|$)")
    }
  ' "$2" 2>/dev/null
}

case "$code" in
  403|429) echo "inconclusive (page answered $code, without the session fields)$note"; exit 2 ;;
esac
if google_sorry_redirect "$code" "$d/head"; then
  if [ "$imp" = 1 ]; then
    echo "CAPTCHA — browser-profile GET redirected to Google /sorry"; exit 3
  fi
  echo "inconclusive (page sent to /sorry without browser fingerprint)"; exit 2
fi
'''
CHECK_POST = r'''post_code="$(sed -n 's/^message-http=\([0-9][0-9][0-9]\)$/\1/p' "$d/w" | tail -1)"
case "$post_code" in
  403|429) echo "inconclusive (StreamGenerate answered $post_code)"; exit 2 ;;
esac
if google_sorry_redirect "$post_code" "$d/post-head"; then
  echo "inconclusive (StreamGenerate sent to /sorry)"; exit 2
fi
'''


def adapt(text):
    reply_parser = '# 1060 decides first:'
    replacements = (
        (GET_REDIRECT, CHECK_GET),
        (
            POST_TRANSFER,
            r'''--max-time 130 -o "$d/out" -D "$d/post-head" -w '%{stderr}\nmessage-http=%{http_code}\nmessage-done' ''',
        ),
        (reply_parser, CHECK_POST + "\n" + reply_parser),
        (POST_BODY_HEURISTIC, ""),
    )
    if not text.startswith("#!/usr/bin/env bash\n") or any(
        text.count(original) != 1 for original, _ in replacements
    ):
        return None
    for original, replacement in replacements:
        text = text.replace(original, replacement, 1)
    return text


def main(source, destination):
    try:
        with Path(source).open("rb") as installed:
            data = installed.read(65537)
        if len(data) > 65536:
            return 2
        adapted = adapt(data.decode("utf-8"))
        if adapted is None:
            return 2
        Path(destination).write_text(adapted, encoding="utf-8")
    except UnicodeError:
        return 2
    except OSError as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
