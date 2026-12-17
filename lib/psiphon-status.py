"""Display only the stock watchdog's last result on this tunnel. Never probe or rotate."""
from datetime import datetime
import json
from pathlib import Path
import sys
import time


def last_check(log, started):
    if not log or not started:
        return {}
    try:
        since = max(datetime.fromisoformat(t.replace("Z", "+00:00")).timestamp()
                    for t in started.split("_"))
        with Path(log).open("rb") as stream:
            stream.seek(max(0, stream.seek(0, 2) - 32768))
            lines = stream.read().decode(errors="replace").splitlines()
        for line in reversed(lines):
            if " rotated: " in line or " tunnel up: " in line or "check not judged:" in line:
                break
            stamp, _, message = line.partition(" gemini: ")
            if not message:
                continue
            at = int(datetime.fromisoformat(stamp).timestamp())
            if not int(since) <= at <= time.time():
                break
            verdict = {"ok": "native_reply", "REFUSED": "refused", "CAPTCHA": "captcha",
                       "DENIED": "denied-country", "ERROR": "error"}.get(message.split()[0], "inconclusive")
            return dict(verdict=verdict, last_attempt=at, stale=time.time() - at > 300)
    except (OSError, ValueError, IndexError, OverflowError):
        pass
    return {}


if __name__ == "__main__":
    print(json.dumps(last_check(*sys.argv[1:])))
