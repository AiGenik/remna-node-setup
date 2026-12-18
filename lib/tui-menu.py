"""Interactive tabbed terminal UI for Remna Node Setup.

Pure Python stdlib (3.8+). Renders flicker-free single-write frames on the
alternate screen buffer, handles arrow keys / Tab / digits / resize / session
handoff, and always restores terminal state on exit or signal.
"""
import json
import os
import re
import select
import shutil
import signal
import sys
import termios
import time
from copy import deepcopy

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def vis_len(text):
    return len(ANSI_RE.sub("", text))


def fit_plain(text, width):
    if width < 1:
        return ""
    if len(text) <= width:
        return text
    if width == 1:
        return text[:1]
    return text[: width - 1] + "…"


class Style:
    def __init__(self, no_color):
        self.bold = "\033[1m"
        self.reset = "\033[0m"
        if no_color:
            self.accent = self.bold
            self.ok = self.bold
            self.warn = self.bold
            self.danger = self.bold
            self.muted = ""
            self.tab_active = self.bold
            self.row_active = self.bold
        else:
            self.accent = "\033[1;96m"
            self.ok = "\033[1;92m"
            self.warn = "\033[1;93m"
            self.danger = "\033[1;91m"
            self.muted = "\033[2m"
            self.tab_active = "\033[1;96m"
            self.row_active = "\033[1;97m"


def get_size():
    size = shutil.get_terminal_size((80, 24))
    cols = size.columns if size.columns > 0 else 80
    rows = size.lines if size.lines > 0 else 24
    return rows, cols


def check_session():
    session = os.environ.get("UI_MENU_SESSION_ID")
    path = os.environ.get("UI_MENU_SESSION_PATH")
    if not session:
        return True
    try:
        with open(path, encoding="ascii") as marker:
            return marker.readline().rstrip("\n") == session
    except OSError:
        return False


def render_frame(payload, tab_idx, cursor, notice, notice_kind, style):
    rows, cols = get_size()
    max_w = max(20, cols - 1)
    inner_w = min(70, max(20, cols - 4))
    compact = cols < 58 or rows < 22
    very_short = rows <= 18
    tabs = payload["tabs"]
    tab = tabs[tab_idx]
    items = tab["items"]
    if cursor >= len(items):
        cursor = max(0, len(items) - 1)
    pending = payload.get("pending") or []
    version = payload.get("version", "")

    lines = []

    # 1. Header
    if not compact and inner_w >= 46:
        box_in = inner_w - 2
        eye = "╭─[  ◉  ]─╮"
        title = "REMNA NODE SETUP"
        ver = f"v{version}" if version else ""
        pad = max(1, box_in - len(eye) - len(title) - len(ver) - 4)
        rule = "─" * box_in
        lines.append(f"  {style.muted}╭{rule}╮{style.reset}")
        lines.append(
            f"  {style.muted}│{style.reset} {style.accent}{eye}{style.reset}  "
            f"{style.bold}{title}{style.reset}{' ' * pad}"
            f"{style.muted}{ver}{style.reset} {style.muted}│{style.reset}"
        )
        lines.append(f"  {style.muted}╰{rule}╯{style.reset}")
    else:
        ver = f"v{version}" if version else ""
        brand = "╭─[ ◉ ]─╮ REMNA NODE SETUP"
        ver_part = f"  {ver}" if ver else ""
        if len(brand) + len(ver_part) + 2 > max_w:
            brand = "REMNA NODE SETUP"
        brand = fit_plain(brand, max(8, max_w - len(ver_part) - 2))
        if ver:
            lines.append(f"  {style.accent}{brand}{style.reset}  {style.muted}{ver}{style.reset}")
        else:
            lines.append(f"  {style.accent}{brand}{style.reset}")

    # 2. Top Tab Bar
    full_tab_plain = "  " + "  ".join(
        f"[▸ {t['title']}]" if i == tab_idx else t["title"]
        for i, t in enumerate(tabs)
    )
    if len(full_tab_plain) <= max_w:
        parts = []
        for i, t in enumerate(tabs):
            if i == tab_idx:
                parts.append(f"{style.tab_active}[▸ {t['title']}]{style.reset}")
            else:
                parts.append(f"{style.muted}{t['title']}{style.reset}")
        lines.append("  " + "  ".join(parts))
    else:
        compact_tab = f"◀ [▸ {tab['title']} {tab_idx + 1}/{len(tabs)}] ▶"
        compact_tab = fit_plain(compact_tab, max_w - 2)
        lines.append(f"  {style.tab_active}{compact_tab}{style.reset}")

    if not very_short:
        lines.append(f"  {style.muted}{'─' * inner_w}{style.reset}")

    # 3. Pending Network Alert OR Start Status Dashboard
    if pending:
        for pline in pending:
            lines.append(f"  {style.danger}{fit_plain(pline, max_w - 2)}{style.reset}")
        if not very_short:
            lines.append("")
    elif tab["id"] == "start":
        summary = payload.get("summary") or {}
        dot = summary.get("dot", "○")
        st_kind = summary.get("kind", "muted")
        dot_c = style.ok if st_kind == "ok" else (style.warn if st_kind == "warn" else style.muted)
        title_line = fit_plain(summary.get("title", ""), max_w - 5)
        lines.append(f"  {dot_c}{dot}{style.reset} {style.bold}{title_line}{style.reset}")
        card_rows = payload.get("card") or []
        col_w = (inner_w - 2) // 3
        if not compact and card_rows and rows >= 22 and col_w >= 18:
            for row_cells in card_rows:
                rendered_cells = []
                for cell in row_cells:
                    lbl = cell["label"]
                    val = cell["value"]
                    ck = cell.get("kind", "muted")
                    vc = style.ok if ck == "ok" else (style.warn if ck == "warn" else style.muted)
                    plain_cell = f"{lbl}: {val}"
                    if len(plain_cell) > col_w - 1:
                        val = fit_plain(val, max(3, col_w - len(lbl) - 3))
                        plain_cell = f"{lbl}: {val}"
                    pad = " " * max(1, col_w - len(plain_cell))
                    rendered_cells.append(f"{style.muted}{lbl}:{style.reset} {vc}{val}{style.reset}{pad}")
                lines.append("    " + "".join(rendered_cells).rstrip())
        else:
            subtitle = summary.get("subtitle", "")
            if subtitle and not very_short:
                lines.append(f"    {style.muted}{fit_plain(subtitle, max_w - 4)}{style.reset}")
        if not very_short:
            lines.append("")

    # 4. Items list (adapt visible count if terminal is tiny)
    footer_budget = (2 if notice else 1) if very_short else (4 if notice else 3)
    avail_for_items = max(3, rows - len(lines) - footer_budget)
    start_i = 0
    if len(items) > avail_for_items:
        start_i = max(0, min(cursor - avail_for_items + 1, len(items) - avail_for_items))
    visible_items = items[start_i : start_i + avail_for_items]

    for rel_i, item in enumerate(visible_items):
        idx = start_i + rel_i
        is_cur = idx == cursor
        key_str = f"[{item['key']}]"
        badge = item.get("badge") or ""
        bkind = item.get("badge_kind", "muted")
        prefix_plain = f"  {'▸' if is_cur else ' '} {key_str} "
        row_target = min(inner_w + 2, max_w)
        min_lbl = min(len(item["label"]), 24)
        show_badge = bool(badge) and (row_target - len(prefix_plain) - len(badge) - 2 >= min_lbl)
        if show_badge:
            lbl_max = max(6, row_target - len(prefix_plain) - len(badge) - 2)
            lbl = fit_plain(item["label"], lbl_max)
            gap = " " * max(2, row_target - len(prefix_plain) - len(lbl) - len(badge))
            bc = style.ok if bkind == "ok" else (style.warn if bkind == "warn" else style.muted)
            badge_fmt = f"{gap}{bc}{badge}{style.reset}"
        else:
            lbl = fit_plain(item["label"], max(6, max_w - len(prefix_plain)))
            badge_fmt = ""

        if is_cur:
            lines.append(
                f"  {style.accent}▸ {key_str}{style.reset} "
                f"{style.row_active}{lbl}{style.reset}{badge_fmt}"
            )
        else:
            lines.append(
                f"    {style.accent}{key_str}{style.reset} "
                f"{lbl}{badge_fmt}"
            )

    # 5. Live Hint + Notice + Controls Footer
    if notice:
        nc = style.warn if notice_kind == "warn" else (style.danger if notice_kind == "danger" else style.ok)
        lines.append(f"  {nc}{fit_plain(notice, max_w - 2)}{style.reset}")

    if not very_short:
        lines.append(f"  {style.muted}{'─' * inner_w}{style.reset}")
        cur_tip = items[cursor].get("tip", "") if items else ""
        if cur_tip:
            tip_text = fit_plain(cur_tip, max_w - 4)
            lines.append(f"  {style.accent}ℹ{style.reset} {tip_text}")

    last_key = items[-1]["key"] if items else "1"
    if cols >= 60:
        controls = f"←/→ вкладки · ↑/↓ выбор · Enter или 1–{last_key} запуск · q выход"
    else:
        controls = f"←/→ вкладки · 1–{last_key} · q выход"
    lines.append(f"  {style.muted}{fit_plain(controls, max_w - 2)}{style.reset}")

    # Guarantee total lines never exceed terminal rows
    if len(lines) > rows:
        lines = lines[:rows]

    return "\033[H\033[2J" + "\n".join(lines)


def read_key(fd):
    """Read one logical keystroke or escape sequence, polling session validity."""
    next_check = 0.0
    while True:
        now = time.monotonic()
        if now >= next_check:
            if not check_session():
                return ("session_lost", None)
            next_check = now + 0.2
        wait = max(0.02, min(0.2, next_check - now))
        try:
            ready, _, _ = select.select([fd], [], [], wait)
        except InterruptedError:
            return ("resize", None)
        if not ready:
            continue
        try:
            ch = os.read(fd, 1)
        except InterruptedError:
            return ("resize", None)
        except OSError:
            return ("eof", None)
        if not ch:
            return ("eof", None)

        if ch == b"\x1b":
            # Read escape sequence if bytes follow quickly
            seq = bytearray()
            while len(seq) < 8:
                try:
                    r, _, _ = select.select([fd], [], [], 0.03)
                except InterruptedError:
                    break
                if not r:
                    break
                try:
                    b = os.read(fd, 1)
                except OSError:
                    break
                if not b:
                    break
                seq.extend(b)
                if seq != b"[" and seq != b"O" and 0x40 <= b[0] <= 0x7E:
                    break
            s = bytes(seq)
            if s in (b"[A", b"OA"):
                return ("up", None)
            if s in (b"[B", b"OB"):
                return ("down", None)
            if s in (b"[C", b"OC"):
                return ("right", None)
            if s in (b"[D", b"OD"):
                return ("left", None)
            if s == b"[Z":
                return ("left", None)
            if s == b"":
                return ("quit", None)
            continue

        if ch in (b"\r", b"\n"):
            return ("enter", None)
        if ch == b"\t":
            return ("right", None)
        if ch in (b"\x03", b"\x04"):
            return ("quit", None)
        if ch in (b"q", b"Q", b"0"):
            return ("quit", None)
        if ch in (b"h", b"H", b"<"):
            return ("left", None)
        if ch in (b"l", b"L", b">"):
            return ("right", None)
        if ch in (b"k", b"K"):
            return ("up", None)
        if ch in (b"j", b"J"):
            return ("down", None)
        if b"1" <= ch <= b"9":
            return ("digit", ch.decode("ascii"))
        # UTF-8 Cyrillic convenience (й=quit)
        if ch[0] >= 0xC0:
            rest = bytearray(ch)
            need = 1 if (ch[0] & 0xE0) == 0xC0 else 2
            for _ in range(need):
                if select.select([fd], [], [], 0.03)[0]:
                    rest.extend(os.read(fd, 1))
            try:
                u = rest.decode("utf-8")
            except UnicodeError:
                continue
            if u in ("й", "Й"):
                return ("quit", None)
            if u in ("р", "Р"):
                return ("left", None)
            if u in ("д", "Д"):
                return ("right", None)
            if u in ("л", "Л"):
                return ("up", None)
            if u in ("о", "О"):
                return ("down", None)


def main():
    if len(sys.argv) != 3:
        return 2
    payload_path, result_path = sys.argv[1], sys.argv[2]
    with open(payload_path, encoding="utf-8") as fh:
        payload = json.load(fh)

    tabs = payload["tabs"]
    tab_ids = [t["id"] for t in tabs]
    initial_tab = payload.get("tab", "start")
    tab_idx = tab_ids.index(initial_tab) if initial_tab in tab_ids else 0
    cursor = int(payload.get("cursor", 0))
    notice = payload.get("notice", "")
    notice_kind = payload.get("notice_kind", "ok")
    no_color = "NO_COLOR" in os.environ
    style = Style(no_color)

    fd = sys.stdin.fileno()
    original = termios.tcgetattr(fd)
    raw = deepcopy(original)
    raw[3] &= ~(termios.ICANON | termios.ECHO)
    raw[6][termios.VMIN] = 1
    raw[6][termios.VTIME] = 0

    exit_signal = None

    def handle_signal(signum, _frame):
        nonlocal exit_signal
        exit_signal = signum
        raise SystemExit(128 + signum)

    def handle_winch(_signum, _frame):
        pass

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGHUP, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)
    if hasattr(signal, "SIGWINCH"):
        signal.signal(signal.SIGWINCH, handle_winch)

    result_text = "quit\n"
    termios.tcsetattr(fd, termios.TCSANOW, raw)
    try:
        os.write(1, b"\033[?25l")
        while True:
            frame = render_frame(payload, tab_idx, cursor, notice, notice_kind, style)
            os.write(1, frame.encode("utf-8"))
            kind, val = read_key(fd)
            items = tabs[tab_idx]["items"]
            if kind == "resize":
                continue
            if kind == "session_lost":
                result_text = "session_lost\n"
                break
            if kind in ("quit", "eof"):
                result_text = "quit\n"
                break
            if kind == "right":
                tab_idx = (tab_idx + 1) % len(tabs)
                cursor = 0
                notice = ""
            elif kind == "left":
                tab_idx = (tab_idx - 1) % len(tabs)
                cursor = 0
                notice = ""
            elif kind == "down":
                if items:
                    cursor = (cursor + 1) % len(items)
                notice = ""
            elif kind == "up":
                if items:
                    cursor = (cursor - 1) % len(items)
                notice = ""
            elif kind == "enter":
                if items:
                    key = items[cursor]["key"]
                    result_text = f"run {tabs[tab_idx]['id']} {cursor} {key}\n"
                    break
            elif kind == "digit":
                matched = next((i for i, it in enumerate(items) if it["key"] == val), None)
                if matched is not None:
                    result_text = f"run {tabs[tab_idx]['id']} {matched} {val}\n"
                    break
                notice = f"Выберите пункт от 1 до {len(items)}."
                notice_kind = "warn"
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 1
        return code
    finally:
        try:
            os.write(1, b"\033[?25h")
        except OSError:
            pass
        termios.tcsetattr(fd, termios.TCSANOW, original)

    with open(result_path, "w", encoding="utf-8") as fh:
        fh.write(result_text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
