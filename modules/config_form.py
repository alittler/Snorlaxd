#!/usr/bin/env python3
import curses
import locale
import os
import re
import shlex
import sys
import tempfile
from pathlib import Path

MAX_LENGTH = 100
ASSIGNMENT = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*)= *(.*)$')


def read_assignment(rhs):
    try:
        parts = shlex.split(rhs, posix=True)
        if len(parts) == 1:
            return parts[0]
    except ValueError:
        pass
    return rhs.strip().strip('"').strip("'")


def load_fields(path):
    fields = []
    line_numbers = {}
    lines = path.read_text(encoding="utf-8").splitlines()
    for line_index, line in enumerate(lines):
        match = ASSIGNMENT.match(line)
        if not match:
            continue
        name, rhs = match.groups()
        line_numbers[name] = line_index
        fields.append([name, read_assignment(rhs)])
    return lines, fields, line_numbers


def text_from_key(key):
    if isinstance(key, str):
        return key
    if 0 <= key <= 255:
        return chr(key)
    return ""


def escape_suffix(screen):
    suffix = []
    screen.timeout(80)
    while len(suffix) < 6:
        try:
            char = text_from_key(screen.get_wch())
        except curses.error:
            break
        if not char:
            break
        suffix.append(char)
        value = "".join(suffix)
        if value in ("[200~", "[201~", "[A", "[B", "[C", "[D"):
            break
    screen.timeout(-1)
    return "".join(suffix)


def read_paste(screen):
    pasted = []
    overflow = False
    while True:
        key = screen.get_wch()
        char = text_from_key(key)
        if char == "\x1b":
            suffix = escape_suffix(screen)
            if suffix == "[201~":
                break
            char += suffix
        if len(pasted) < 4096:
            pasted.append(char)
        else:
            overflow = True
    return "".join(pasted), overflow


def put(screen, row, column, text, width, attr=curses.A_NORMAL):
    height, columns = screen.getmaxyx()
    if row < 0 or row >= height or column >= columns:
        return
    available = max(0, min(width, columns - column - 1))
    if available:
        try:
            screen.addnstr(row, column, text, available, attr)
        except curses.error:
            pass


def save(path, lines, fields, line_numbers):
    saved_lines = list(lines)
    for name, value in fields:
        line_index = line_numbers[name]
        saved_lines[line_index] = f'{name}={shlex.quote(value)}'

    temp_fd = None
    temp_name = None
    try:
        original = path.stat()
        temp_fd, temp_name = tempfile.mkstemp(prefix=".config.env.", dir=str(path.parent))
        os.fchmod(temp_fd, 0o600)
        with os.fdopen(temp_fd, "w", encoding="utf-8") as output:
            temp_fd = None
            output.write("\n".join(saved_lines))
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.chown(temp_name, original.st_uid, original.st_gid)
        os.replace(temp_name, path)
        temp_name = None
        return "Saved config.env"
    except OSError as error:
        return f"Could not save: {error}"
    finally:
        if temp_fd is not None:
            os.close(temp_fd)
        if temp_name:
            try:
                os.unlink(temp_name)
            except OSError:
                pass


def display_value(name, value):
    if name.endswith("TOKEN") or name.endswith("API_KEY") or name.endswith("PASS") or name.endswith("LICENSE"):
        return "*" * min(len(value), MAX_LENGTH)
    return value


def form(screen, path):
    lines, fields, line_numbers = load_fields(path)
    focused = 0
    top_row = 0
    message = "Tab/Up/Down moves | Ctrl+U clears | Enter ignored | Ctrl+S saves | Esc quits"

    curses.raw()
    curses.noecho()
    screen.timeout(-1)
    os.write(sys.stdout.fileno(), b"\x1b[?2004h")

    try:
        while True:
            height, columns = screen.getmaxyx()
            visible_rows = max(1, height - 7)
            if focused < top_row:
                top_row = focused
            if focused >= top_row + visible_rows:
                top_row = focused - visible_rows + 1

            screen.erase()
            put(screen, 0, 2, "Snorlaxd paste-safe config editor", 70)
            put(screen, 1, 2, str(path), columns - 4)
            put(screen, 2, 2, "Values are limited to 100 characters; multiline pastes are rejected.", columns - 4)

            for view_index in range(visible_rows):
                field_index = top_row + view_index
                if field_index >= len(fields):
                    break
                name, value = fields[field_index]
                row = 4 + view_index
                attr = curses.A_REVERSE if field_index == focused else curses.A_NORMAL
                put(screen, row, 2, f"{name}:", 30)
                shown = display_value(name, value)
                put(screen, row, 32, f"[{shown}]", 106, attr)

            put(screen, height - 2, 2, message, columns - 4)
            put(screen, height - 1, 2, "Ctrl+S saves and remains open | Esc quits", columns - 4)
            screen.refresh()

            key = screen.get_wch()
            char = text_from_key(key)

            if char == "\x1b":
                suffix = escape_suffix(screen)
                if suffix == "[200~":
                    pasted, overflow = read_paste(screen)
                    if overflow:
                        message = "Paste too large; ignored."
                    elif any(c in pasted for c in ("\r", "\n", "\t")):
                        message = "Multiline paste rejected; field unchanged."
                    elif any(ord(c) < 32 or ord(c) == 127 for c in pasted):
                        message = "Paste contained control characters; ignored."
                    else:
                        available = MAX_LENGTH - len(fields[focused][1])
                        fields[focused][1] += pasted[:max(0, available)]
                        message = "Paste limited to 100 characters." if len(pasted) > available else "Paste accepted."
                elif suffix in ("[A",):
                    focused = max(0, focused - 1)
                elif suffix in ("[B",):
                    focused = min(len(fields) - 1, focused + 1)
                elif not suffix:
                    return
                continue

            if char == "\t":
                focused = (focused + 1) % len(fields)
            elif char in ("\r", "\n"):
                message = "Enter does not submit. Use Tab to move; Ctrl+S saves."
            elif char == "\x13":
                message = save(path, lines, fields, line_numbers)
            elif char == "\x15":
                fields[focused][1] = ""
                message = "Field cleared."
            elif char in ("\b", "\x7f"):
                fields[focused][1] = fields[focused][1][:-1]
                message = ""
            elif char and char.isprintable():
                if len(fields[focused][1]) < MAX_LENGTH:
                    fields[focused][1] += char
                    message = ""
                else:
                    message = "Field limit reached (100 characters)."
    finally:
        os.write(sys.stdout.fileno(), b"\x1b[?2004l")


def main():
    locale.setlocale(locale.LC_ALL, "")
    if len(sys.argv) < 2:
        print("Usage: config_form.py /path/to/config.env", file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    if not path.is_file():
        print(f"Missing config file: {path}", file=sys.stderr)
        return 1
    curses.wrapper(form, path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
