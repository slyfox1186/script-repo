"""Show a running greps search in the terminal and reap grep on exit."""

import curses
import os
import re
import select
import signal
import subprocess
import sys
import unicodedata
from collections.abc import Callable, Iterator
from contextlib import closing
from fnmatch import fnmatchcase
from itertools import batched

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


def draw(
    screen, rows: list[str], top: int, colors: dict[str, int], copying: bool
) -> range:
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
    hint = "Esc/q/Ctrl+C exit" if width >= 56 else "q exit"
    if len(rows) > height and not copying:
        length = max(1, height * height // len(rows))
        start = round(top * (height - length) / (len(rows) - height))
        thumb = range(start, start + length)
        for y in range(height):
            screen.addstr(y, width - 1, "█" if y in thumb else "│")
        hint = f"c select text   {hint}   Wheel/j/k scroll   Drag bar   Space/b page"
    elif copying:
        hint = f"c resume   Drag to select   Ctrl+Shift+C copy   {hint}"
    else:
        hint = f"Drag to select   Ctrl+Shift+C copy   {hint}"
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


def set_mouse(sgr: bool, enabled: bool) -> None:
    modes = "1002;1006" if sgr else "1002"
    print(f"\x1b[?{modes}{'h' if enabled else 'l'}", end="", flush=True)


def view(screen, stream: Iterator[bytes | int], pending: bytes) -> int:
    curses.curs_set(0)
    curses.set_escdelay(60)
    sgr = curses.tigetstr("kmous") == b"\x1b[<"
    try:
        return show_results(screen, stream, pending, sgr)
    finally:
        set_mouse(sgr, False)


def show_results(
    screen, stream: Iterator[bytes | int], pending: bytes, sgr: bool
) -> int:
    grab = None
    copying = tracking = False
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
    status = None
    while True:
        data = None if status is not None else next(stream)
        if isinstance(data, int):
            status = data
        elif data:
            pending += data
        done = status is not None
        if done and not lines and not pending:
            return status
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
            return status or 0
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
        # Native selection needs the terminal to own mouse events. Hide the bar
        # while copying so it cannot end up in a multi-line selection.
        thumb = draw(screen, rows, top, colors, copying)
        if tracking != bool(thumb):
            tracking = bool(thumb)
            set_mouse(sgr, tracking)
            grab = None
        if done:
            screen.timeout(-1)
        else:
            screen.timeout(0 if data else 50)
        key = read_key(screen)
        if key in (27, ord("q")):
            return status or 0
        if key == ord("c") and (limit or copying):
            copying = not copying
        elif key == curses.KEY_MOUSE:
            event = mouse_event(screen, sgr)
            if not tracking or event is None:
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


def files(
    root: str,
    minimum: int,
    maximum: int | None,
    included: list[str],
    excluded: list[str],
    onerror: Callable[[OSError], None],
) -> Iterator[str]:
    for directory, dirs, names in os.walk(root, onerror=onerror):
        relative = directory.removeprefix(root).lstrip(os.sep)
        parts = relative.split(os.sep) if relative else []
        depth = len(parts)
        if maximum is not None and depth >= maximum:
            dirs.clear()
        elif excluded:
            dirs[:] = [
                d
                for d in dirs
                if not any(fnmatchcase(d, pattern) for pattern in excluded)
            ]
        # Keep walking unmatched ancestors so a nested folder can still qualify.
        if depth < minimum or (
            included
            and not any(
                fnmatchcase(part, pattern) for part in parts for pattern in included
            )
        ):
            continue
        for name in names:
            path = os.path.join(directory, name)
            if not os.path.islink(path) and os.path.isfile(path):
                # GNU grep treats a bare "-" as standard input, even after --.
                yield path if path == "./-" else path.removeprefix("./")


def commands(
    args: list[str],
    minimum: int,
    maximum: int | None,
    onerror: Callable[[OSError], None],
) -> Iterator[list[str]]:
    if "--recursive" in args:
        yield ["grep", *args]
        return

    root = args[-1]
    included = [
        arg.removeprefix("--include-dir=")
        for arg in args[:-1]
        if arg.startswith("--include-dir=")
    ]
    options = [arg for arg in args[:-1] if not arg.startswith("--include-dir=")]
    excluded = [
        arg.removeprefix("--exclude-dir=")
        for arg in options
        if arg.startswith("--exclude-dir=")
    ]
    # Keep command lines bounded even with long absolute filenames.
    found = False
    paths = files(root, minimum, maximum, included, excluded, onerror)
    for batch in batched(paths, 128):
        found = True
        yield ["grep", *options, *batch]
    if not found:
        # Still validate the regular expression when the selected range is empty.
        yield ["grep", *options, os.devnull]


def results(
    args: list[str], minimum: int, maximum: int | None, page: bool
) -> Iterator[bytes | int]:
    """Stream output followed by the combined grep status. Empty bytes mean idle."""
    status = 1

    def report(error: OSError) -> None:
        nonlocal status
        print(f"greps: {error}", file=sys.stderr)
        status = 2

    if page:
        args = ["--line-buffered", *args]
    for command in commands(args, minimum, maximum, report):
        with subprocess.Popen(
            command,
            stdout=subprocess.PIPE if page else None,
            env={**os.environ, "GREP_COLORS": "ne"},
        ) as search:
            try:
                if search.stdout:
                    while True:
                        if not select.select([search.stdout], [], [], 0.02)[0]:
                            yield b""
                            continue
                        data = os.read(search.stdout.fileno(), 65536)
                        if not data:
                            break
                        yield data
                code = search.wait()
            finally:
                if search.poll() is None:
                    search.terminate()
                    try:
                        search.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        search.kill()
                        search.wait()
        if code == -signal.SIGINT:
            yield 130
            return
        if code not in (0, 1):
            status = 2
        elif code == 0:
            if "--quiet" in args:
                yield 0
                return
            if status != 2:
                status = 0
    yield status


def main() -> int:
    args = sys.argv[1:]
    minimum, maximum = 0, None
    if args[0] == "--depth":
        _, lower, upper, *args = args
        try:
            minimum = int(lower)
            maximum = int(upper) if upper else None
        except ValueError:
            print("Error: invalid recursion depth.", file=sys.stderr)
            return 2
        if maximum is not None and minimum > maximum:
            print("Error: --min-depth cannot exceed --max-depth.", file=sys.stderr)
            return 2
    page = (
        sys.stdin.isatty()
        and sys.stdout.isatty()
        and os.environ.get("TERM") not in (None, "", "dumb")
        and "--quiet" not in args
    )
    with closing(results(args, minimum, maximum, page)) as stream:
        first = next(stream)
        if isinstance(first, int):
            return first
        return curses.wrapper(view, stream, first)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except OSError as error:
        print(f"greps: {error}", file=sys.stderr)
        sys.exit(2)
