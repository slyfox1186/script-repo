"""Show a running greps search in the terminal and reap grep on exit."""

import curses
import os
import re
import select
import signal
import subprocess
import sys
import unicodedata
from collections.abc import Iterator
from typing import BinaryIO

SGR = re.compile(r"(\x1b\[[0-9;]*m)")
PRESS, RELEASE, DRAG, WHEEL_UP, WHEEL_DOWN = 0, 3, 32, 64, 65


def wrap(line: str, width: int) -> Iterator[str]:
    """Count terminal cells, carrying grep's highlight across wrapped rows."""
    if (
        line.isascii()
        and "\t" not in line
        and (len(line) <= width or len(SGR.sub("", line)) <= width)
    ):
        yield line
        return
    row = []
    column = 0
    style = ""
    for part in SGR.split(line):
        if SGR.fullmatch(part):
            style = part
            row.append(part)
            continue
        for char in part:
            if char == "\t":
                char = " " * max(1, min(8 - column % 8, width - column))
            size = len(char)
            if not char.isascii():
                size = (
                    0
                    if unicodedata.combining(char)
                    else 1 + (unicodedata.east_asian_width(char) in "WF")
                )
            if column + size > width:
                yield "".join(row)
                row = [style]
                column = 0
            row.append(char)
            column += size
    yield "".join(row)


def draw(screen, rows: list[str], top: int, colors: dict[str, int]) -> range:
    height, width = screen.getmaxyx()
    height -= 1
    screen.erase()
    for y, row in enumerate(rows[top : top + height]):
        screen.move(y, 0)
        attr = 0
        for part in SGR.split(row):
            if part in colors:
                attr = colors[part]
            elif part and not SGR.fullmatch(part):
                screen.addstr(part, attr)

    thumb = range(0)
    hint = "Esc/q/Ctrl+C exit"
    if len(rows) > height:
        length = max(1, height * height // len(rows))
        start = round(top * (height - length) / (len(rows) - height))
        thumb = range(start, start + length)
        for y in range(height):
            screen.addstr(y, width - 1, "█" if y in thumb else "│")
        hint += "   Drag bar   Wheel or j/k scroll   Space/b page"
    screen.addnstr(height, 0, hint, width - 1, curses.A_REVERSE)
    screen.refresh()
    return thumb


def read_key(screen) -> int:
    key = screen.getch()
    if key != 27:
        return key
    # tmux can send a different Home/End sequence from the terminal's terminfo.
    screen.timeout(0)
    if screen.getch() != ord("["):
        return 27
    code = screen.getch()
    if code in (ord("1"), ord("4")) and screen.getch() == ord("~"):
        return curses.KEY_HOME if code == ord("1") else curses.KEY_END
    return {
        ord("A"): curses.KEY_UP,
        ord("B"): curses.KEY_DOWN,
        ord("H"): curses.KEY_HOME,
        ord("F"): curses.KEY_END,
    }.get(code, -1)


def mouse_event(screen, sgr: bool) -> tuple[int, int, int] | None:
    """Read one report after KEY_MOUSE. getmouse can merge a fast press into motion."""
    screen.timeout(60)
    if not sgr:
        # Legacy X10 reports encode the button and one-based coordinates as bytes.
        button, x, y = (screen.getch() - 32 for _ in range(3))
        if min(button, x, y) < 0:
            return None
    else:
        report = bytearray()
        while len(report) < 24:
            key = screen.getch()
            if key in (ord("M"), ord("m")):
                break
            if not (48 <= key <= 57 or key == ord(";")):
                return None
            report.append(key)
        else:
            return None
        fields = report.split(b";")
        if len(fields) != 3 or not all(fields):
            return None
        button, x, y = map(int, fields)
        if key == ord("m"):
            button = RELEASE
    return button, x - 1, y - 1


def view(screen, stream: BinaryIO, pending: bytes) -> None:
    curses.curs_set(0)
    curses.set_escdelay(60)
    # Request button-held motion and match the prefix recognized by terminfo.
    sgr = curses.tigetstr("kmous") == b"\x1b[<"
    modes = "1002;1006" if sgr else "1002"
    try:
        print(f"\x1b[?{modes}h", end="", flush=True)
        show_results(screen, stream, pending, sgr)
    finally:
        print(f"\x1b[?{modes}l", end="", flush=True)


def show_results(screen, stream: BinaryIO, pending: bytes, sgr: bool) -> None:
    grab = None
    colors = {"\x1b[m": 0}
    if curses.has_colors():
        curses.use_default_colors()
        for code, number in (("35", 5), ("32", 2), ("36", 6), ("01;31", 1)):
            curses.init_pair(number, number, -1)
            colors[f"\x1b[{code}m"] = curses.color_pair(number)
        colors["\x1b[01;31m"] |= curses.A_BOLD

    lines: list[str] = []
    rows: list[str] = []
    top = processed = 0
    size = None
    done = False
    while True:
        if not done and select.select([stream], [], [], 0)[0]:
            data = os.read(stream.fileno(), 65536)
            done = not data
            pending += data
        if pending and (done or b"\n" in pending):
            batch = pending.split(b"\n")
            pending = batch.pop()
            if done and pending:
                batch.append(pending)
                pending = b""
            for raw in batch:
                line = raw.decode(errors="replace")
                lines.append(
                    re.sub(
                        r"\x1b(?!\[[0-9;]*m)|[\x00-\x08\x0b-\x1a\x1c-\x1f\x7f-\x9f]",
                        "?",
                        line,
                    )
                )

        height, width = screen.getmaxyx()
        height -= 1
        if height < 1 or width < 8:
            return
        if size != (height, width):
            grab = None
            rows.clear()
            processed = 0
            size = height, width
        # Measure at full width first so the bar never creates its own overflow.
        bar = len(rows) > height
        for line in lines[processed:]:
            rows.extend(wrap(line, width - bar))
            if not bar and len(rows) > height:
                bar = True
                rows = [
                    row
                    for item in lines[: processed + 1]
                    for row in wrap(item, width - 1)
                ]
            processed += 1

        limit = max(0, len(rows) - height)
        top = min(limit, max(0, top))
        thumb = draw(screen, rows, top, colors)
        if done:
            screen.timeout(-1)
        else:
            screen.timeout(0 if select.select([stream], [], [], 0)[0] else 50)
        key = read_key(screen)
        if key in (27, ord("q")):
            return
        if key == curses.KEY_MOUSE:
            event = mouse_event(screen, sgr)
            if event is None:
                continue
            button, x, y = event
            if button == WHEEL_UP:
                top -= 3
            elif button == WHEEL_DOWN:
                top += 3
            elif button == RELEASE:
                grab = None
            elif thumb and len(thumb) < height and button in (PRESS, DRAG):
                if button == PRESS:
                    grab = None
                    if x == width - 1 and 0 <= y < height:
                        grab = y - thumb.start if y in thumb else len(thumb) // 2
                if grab is not None and y - grab != thumb.start:
                    top = round((y - grab) * limit / (height - len(thumb)))
        elif key in (curses.KEY_DOWN, ord("j")):
            top += 1
        elif key in (curses.KEY_UP, ord("k")):
            top -= 1
        elif key in (curses.KEY_NPAGE, ord(" ")):
            top += height
        elif key in (curses.KEY_PPAGE, ord("b")):
            top -= height
        elif key in (curses.KEY_HOME, ord("g")):
            top = 0
        elif key in (curses.KEY_END, ord("G")):
            top = limit


def main() -> int:
    args = ["grep", "--line-buffered", *sys.argv[1:]]
    with subprocess.Popen(
        args, stdout=subprocess.PIPE, env={**os.environ, "GREP_COLORS": "ne"}
    ) as search:
        assert search.stdout is not None
        try:
            first = os.read(search.stdout.fileno(), 65536)
            if not first:
                return search.wait()
            curses.wrapper(view, search.stdout, first)
        finally:
            if search.poll() is None:
                search.terminate()
            try:
                status = search.wait(timeout=1)
            except subprocess.TimeoutExpired:
                search.kill()
                status = search.wait()
    if status == -signal.SIGINT:
        return 130
    if status in (-signal.SIGTERM, -signal.SIGKILL):
        return 0
    return status


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
