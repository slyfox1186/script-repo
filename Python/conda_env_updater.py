#!/usr/bin/env python3
"""
Update Python packages in Conda environments with their owning installer.

The updater deliberately treats conda and pip as separate ownership domains. It
activates each environment through Conda's shell hook and leaves user-site packages,
editable installs and direct-URL installs alone. It rejects wheels that would
overwrite files owned by other distributions. Conda handles its own packages
first. Pip updates have a recovery journal and Conda changes use verified revisions.
"""

import argparse
import base64
import configparser
import contextlib
import csv
import curses
import dataclasses
import fcntl
import functools
import hashlib
import io
import json
import os
import re
import selectors
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import termios
import textwrap
import threading
import time
import tty
import zipfile
from collections.abc import Sequence
from email.parser import Parser
from pathlib import Path, PurePosixPath
from typing import Any
from urllib.parse import unquote, urlsplit

CACHE_ROOT = (
    Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache"))) / "pip-updater"
)
CACHE_FILE = str(CACHE_ROOT / "cache-v2.json")
CACHE_VERSION = 2
BACK_TO_ENV = "__BACK_TO_ENV__"
QUIT = "__QUIT__"
STALE_METADATA_SUFFIX = ".pip-updater-stale"
PROTECTED_BOOTSTRAP_PACKAGES = {"pip", "setuptools", "wheel"}
# Conda needs its own interpreter and executable to verify or restore revisions.
CONDA_RUNTIME = frozenset({"python", "conda"})
# Installers whose installs pip can replace exactly: both write standard
# wheel metadata with a RECORD (an install missing one is still refused).  A
# uv install becomes pip-installed once the updater replaces it.
UPDATABLE_INSTALLERS = frozenset({"pip", "uv"})
SAFE_PROJECT_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
SAFE_VERSION = re.compile(r"^[A-Za-z0-9_.!+-]+$")
PROCESS_START_ENVIRONMENT = os.environ.copy()
_CHILDREN: set[subprocess.Popen] = set()
_CHILDREN_LOCK = threading.RLock()
_SHUTTING_DOWN = threading.Event()
_TERMINATION_DEFERRALS = 0
_PENDING_TERMINATION = None
# An empty workspace can be abandoned between mkdir and the first journal write.
# Nonempty workspaces without journals require inspection, regardless of age.
ORPHAN_TRANSACTION_MAX_AGE_SECONDS = 24 * 60 * 60


class UpdaterError(RuntimeError):
    """A user-actionable safety or execution failure."""


class UnsolvableError(UpdaterError):
    """The package manager could not satisfy the requested versions."""


class WheelRefusal(UpdaterError):
    """
    File checks rejected specific wheels before anything was installed.
    A new dependency can be refused independently of its selected parents.
    """

    def __init__(self, message, wheels, cappers=()):
        super().__init__(message)
        self.wheels = frozenset(wheels)
        self.cappers = frozenset(cappers)


class UpdateInterrupted(BaseException):
    """A termination signal, raised so an active transaction can roll back.

    This derives from BaseException so that ordinary ``except Exception`` blocks
    cannot accidentally swallow a shutdown request, matching KeyboardInterrupt.
    """


def _raise_termination(signum, _frame):
    """Convert a termination signal into a rollback-triggering exception."""
    global _PENDING_TERMINATION
    if _TERMINATION_DEFERRALS:
        if _PENDING_TERMINATION is None:
            _PENDING_TERMINATION = signum
        return
    if signum == signal.SIGINT:
        raise KeyboardInterrupt
    raise UpdateInterrupted(f"terminated by signal {signum}")


def install_termination_handlers():
    """Make SIGTERM/SIGHUP unwind through the transaction rollback path.

    Without this, an orderly `kill` leaves a half-applied transaction that is
    only repaired on the next run.  Raising instead lets the running process
    roll itself back immediately.
    """
    for name in ("SIGINT", "SIGTERM", "SIGHUP"):
        number = getattr(signal, name, None)
        if number is None:
            continue
        with contextlib.suppress(OSError, ValueError):
            signal.signal(number, _raise_termination)


def run_command(args, *, capture_output=False, timeout=None, env=None):
    """Run a command with consistent missing-binary handling."""
    process = None
    try:
        with _defer_termination():
            process = _registered_popen(
                args,
                stdout=subprocess.PIPE if capture_output else None,
                stderr=subprocess.PIPE if capture_output else None,
                text=True,
                env=env,
                start_new_session=True,
            )
        stdout, stderr = process.communicate(timeout=timeout)
        return subprocess.CompletedProcess(args, process.returncode, stdout, stderr)
    except FileNotFoundError as exc:
        raise UpdaterError(
            f"Required command '{args[0]}' was not found in PATH."
        ) from exc
    except subprocess.TimeoutExpired as exc:
        raise UpdaterError(
            f"Command timed out after {timeout} seconds: {args[0]}"
        ) from exc
    finally:
        if process is not None:
            _reap(process)


def run_checked(args, action, *, timeout, env=None):
    """Run a command capturing its output; raise ``command_failure`` on failure.

    ``action`` names the step in errors, e.g. "Reading conda information".
    """
    result = run_command(args, capture_output=True, timeout=timeout, env=env)
    if result.returncode != 0:
        raise command_failure(action, result)
    return result


def json_command(args, action, *, timeout=60):
    """Run a read-only command that prints JSON and return the parsed value."""
    result = run_checked(args, action, timeout=timeout)
    return parse_json_output(result.stdout, action[:1].lower() + action[1:])


@dataclasses.dataclass
class StreamHooks:
    """Callbacks stream_command makes while a child runs; any may be None."""

    on_start: object = None  # called once with the child's pid
    on_line: object = None  # called with each decoded stdout line
    on_tick: object = None  # called at least once every `interval` seconds
    interval: float = 1.0


class _OutputLines:
    """Split a child's raw output chunks into decoded lines, per stream."""

    def __init__(self, on_line):
        self.collected = {"stdout": [], "stderr": []}
        self._pending = {"stdout": b"", "stderr": b""}
        self._on_line = on_line

    def feed(self, kind, chunk):
        """Add a chunk read from ``kind`` ("stdout" or "stderr")."""
        self._pending[kind] += chunk
        *lines, self._pending[kind] = self._pending[kind].split(b"\n")
        for line in lines:
            self._emit(kind, line)

    def flush(self):
        """Deliver any final line that had no trailing newline."""
        for kind, tail in self._pending.items():
            if tail:
                self._emit(kind, tail)

    def _emit(self, kind, chunk):
        text = chunk.decode("utf-8", "replace").rstrip("\r")
        self.collected[kind].append(text)
        if kind == "stdout" and self._on_line is not None:
            self._on_line(text)


def _spawn(args, *, merge_stderr, with_stdin):
    try:
        # Not a `with` block: stream_command's `finally` must kill the child
        # before closing its pipes and reaping it, even on a termination signal.
        return _registered_popen(
            args,
            stdin=subprocess.PIPE if with_stdin else subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT if merge_stderr else subprocess.PIPE,
            bufsize=0,
            start_new_session=True,
        )
    except FileNotFoundError as exc:
        raise UpdaterError(
            f"Required command '{args[0]}' was not found in PATH."
        ) from exc


def _registered_popen(args, **options):
    """Track background scan children as well as transaction children."""
    if Path(args[0]).name == "conda" or args[0] == os.environ.get("CONDA_EXE"):
        # Interop can discard Conda records even during a dry run. Keep
        # unrelated automatic upgrades and file overwrites out of the plan.
        options["env"] = {
            **(options.get("env") or os.environ),
            "CONDA_PREFIX_DATA_INTEROPERABILITY": "false",
            "CONDA_AGGRESSIVE_UPDATE_PACKAGES": "",
            "CONDA_PATH_CONFLICT": "prevent",
        }
    with _CHILDREN_LOCK:
        if _SHUTTING_DOWN.is_set():
            raise UpdaterError("The updater is shutting down.")
        process = subprocess.Popen(args, **options)
        _CHILDREN.add(process)
        return process


def _shutdown_subprocesses():
    _SHUTTING_DOWN.set()
    with _CHILDREN_LOCK:
        children = list(_CHILDREN)
    for child in children:
        _reap(child)


@contextlib.contextmanager
def _defer_termination():
    """Finish a short cleanup step before delivering another termination signal."""
    global _TERMINATION_DEFERRALS, _PENDING_TERMINATION
    if threading.current_thread() is not threading.main_thread():
        yield
        return
    # Deferral belongs in our Python handler: a pthread signal mask would be
    # inherited by subprocesses and does not stop signals delivered to a scan
    # thread from scheduling a Python handler on the main thread.
    _TERMINATION_DEFERRALS += 1
    try:
        yield
    finally:
        _TERMINATION_DEFERRALS -= 1
        if not _TERMINATION_DEFERRALS and _PENDING_TERMINATION is not None:
            pending = _PENDING_TERMINATION
            _PENDING_TERMINATION = None
            _raise_termination(pending, None)


def _reap(process):
    # Kill the entire session's process group, including descendants whose
    # parent has already exited. No installer may outlive the environment lock.
    with _defer_termination():
        with contextlib.suppress(ProcessLookupError):
            os.killpg(process.pid, signal.SIGKILL)
        for stream in (process.stdin, process.stdout, process.stderr):
            if stream is not None:
                with contextlib.suppress(OSError):
                    stream.close()
        process.wait()
        with _CHILDREN_LOCK:
            _CHILDREN.discard(process)


def stream_command(
    args, *, timeout=None, hooks=None, merge_stderr=True, input_data=None
):
    """Run a command, reporting each output line and a periodic liveness tick.

    ``run_command`` cannot show progress because it only returns once the child
    has exited.  Downloads take minutes, so this variant reads the merged output
    incrementally and calls ``hooks.on_tick`` at least once per
    ``hooks.interval`` seconds even while the child is silent.
    ``merge_stderr=False`` preserves machine-readable stdout such as pip's JSON
    report while still retaining stderr for failures.  Everything stays in the
    calling thread so a termination signal still unwinds straight through the
    transaction rollback.
    """
    hooks = hooks or StreamHooks()
    output = _OutputLines(hooks.on_line)
    deadline = time.monotonic() + timeout if timeout is not None else None
    selector = selectors.DefaultSelector()
    process = None
    try:
        with _defer_termination():
            process = _spawn(
                args, merge_stderr=merge_stderr, with_stdin=input_data is not None
            )
        if hooks.on_start is not None:
            hooks.on_start(process.pid)
        if input_data is not None:
            payload = memoryview(
                input_data.encode("utf-8")
                if isinstance(input_data, str)
                else input_data
            )
            os.set_blocking(process.stdin.fileno(), False)
            selector.register(process.stdin, selectors.EVENT_WRITE, "stdin")
        selector.register(process.stdout, selectors.EVENT_READ, "stdout")
        if not merge_stderr:
            selector.register(process.stderr, selectors.EVENT_READ, "stderr")
        while selector.get_map() or process.poll() is None:
            if deadline is not None and time.monotonic() > deadline:
                raise UpdaterError(
                    f"Command timed out after {timeout} seconds: {args[0]}"
                )
            interval = max(0.01, hooks.interval)
            if deadline is not None:
                interval = min(interval, max(0, deadline - time.monotonic()))
            for key, _ in selector.select(interval):
                if key.data == "stdin":
                    try:
                        if payload:
                            payload = payload[
                                os.write(key.fileobj.fileno(), payload[:65536]) :
                            ]
                    except BrokenPipeError:
                        payload = memoryview(b"")
                    except BlockingIOError:
                        continue
                    if not payload:
                        selector.unregister(key.fileobj)
                        key.fileobj.close()
                    continue
                chunk = os.read(key.fileobj.fileno(), 65536)
                if chunk:
                    output.feed(key.data, chunk)
                else:
                    selector.unregister(key.fileobj)
            if hooks.on_tick is not None:
                hooks.on_tick()
        output.flush()
    finally:
        selector.close()
        if process is not None:
            _reap(process)
    return subprocess.CompletedProcess(
        args,
        process.returncode,
        "\n".join(output.collected["stdout"]),
        "\n".join(output.collected["stderr"]),
    )


STYLE_CODES = {
    "ok": "1;32",
    "info": "1;36",
    "warn": "1;33",
    "error": "1;31",
    "repair": "1;35",
    "preview": "1;34",
    "detail": "2",
    "heading": "1;36",
    "step": "1;34",
    "counter": "1;7;36",
    "strong": "1",
    "muted": "2",
    "new": "1;32",
    "note": "33",
    "command": "36",
    "env": "1;95",
    "failed": "1;31",
}


class Palette:
    """ANSI styling for a color terminal; plain text whenever color is off.

    Color is decided once per run for stdout (``configure``), so piped or
    logged output never carries escape sequences.  NO_COLOR disables it and
    FORCE_COLOR enables it for a non-terminal stream (no-color.org and the
    FORCE_COLOR convention).
    """

    def __init__(self):
        self.enabled = False

    def configure(self, stream):
        """Enable color only for a terminal that has not opted out of it."""
        if os.environ.get("NO_COLOR"):
            self.enabled = False
        elif os.environ.get("FORCE_COLOR"):
            self.enabled = True
        else:
            is_terminal = bool(getattr(stream, "isatty", lambda: False)())
            self.enabled = is_terminal and os.environ.get("TERM") != "dumb"

    def __call__(self, text, role):
        """Return ``text`` in ``role``'s style, or unchanged when color is off."""
        if not self.enabled or not text:
            return text
        return f"\x1b[{STYLE_CODES[role]}m{text}\x1b[0m"


paint = Palette()

# Each status tag's style; the tag text itself is identical with color off.
STATUS_ROLES = {
    "OK": "ok",
    "INFO": "info",
    "!": "warn",
    "REVIEW": "warn",
    "REPAIR": "repair",
    "PREVIEW": "preview",
    "DETAIL": "detail",
}


def announce(tag, *parts):
    """Print a message led by its colored ``[TAG]``.

    Flushed at once, since it interleaves with child output and live rows.
    """
    print(paint(f"[{tag}]", STATUS_ROLES[tag]), *parts, flush=True)


def print_banner(title, role="heading"):
    """Print a full-width result banner; ``role`` sets its color."""
    width = min(68, max(1, shutil.get_terminal_size((80, 24)).columns - 1))
    rule = ("━" if paint.enabled else "=") * width
    print("\n" + paint(rule, role))
    print(paint(title, role))
    print(paint(rule, role))


def print_environment_header(name, position):
    """Keep environment boundaries distinct from the steps inside each run."""
    width = min(100, shutil.get_terminal_size((80, 24)).columns - 1)
    rule = "━" if paint.enabled else "="
    counter = f"[{position}]" if position else "Environment"
    left = paint(rule * 4, "heading") + paint(f" {counter} ", "counter")
    remaining = width - 6 - len(counter)
    if len(name) + 6 > remaining:
        print("\n" + left + paint(rule * remaining, "heading"))
        print(paint(name, "env") + "\n", flush=True)
        return
    right = paint(rule * (remaining - len(name) - 3), "heading")
    print("\n" + left + " " + paint(name, "env") + "  " + right + "\n", flush=True)


def print_section(title):
    """Print a section heading after a blank line."""
    print("\n" + paint(title, "heading"))


def print_labeled(label, text, *, role="note"):
    """Print ``label text`` indented, wrapped to the terminal width.

    Wrapping runs on the plain text, so the label's styling cannot distort the
    measured line lengths.
    """
    width = max(40, min(100, shutil.get_terminal_size((100, 24)).columns - 1))
    lines = textwrap.wrap(
        f"{label} {text}".rstrip(),
        width=width,
        initial_indent="        ",
        subsequent_indent=" "
        * (
            len(label) + 11
            if label.startswith("  With ") and len(label) + 30 <= width
            else 12
        ),
        break_on_hyphens=False,
        break_long_words=False,
    )
    if label:
        lines[0] = lines[0].replace(label, paint(label, role), 1)
    print("\n".join(lines))


def print_step(position, text):
    """Print a numbered stage of the run, such as ``[2/3]``."""
    print("  " + paint(f"[{position}]", "step"), paint(text, "strong"), flush=True)


_PROGRESS_BAR = re.compile(r"\[([#>!-]{8,})\]")
_PROGRESS_LABEL = re.compile(r"^(\s*)([A-Z][A-Za-z ]*?)(?=:|\s\[)")
_PROGRESS_ELAPSED = re.compile(r"(\d{2}:\d{2})(\s*)$")
_BAR_CELLS = {
    "#": ("█", "ok"),
    ">": ("█", "ok"),
    "-": ("░", "muted"),
    "!": ("!", "failed"),
}


def _paint_bar(match):
    cells = "".join(
        paint(glyph, role)
        for glyph, role in (_BAR_CELLS[cell] for cell in match.group(1))
    )
    return f"[{cells}]"


def colorize_progress(line):
    """Style one plain progress row without changing its visible width.

    Rows are built and fitted to the terminal as plain text; styling is added
    last, and every glyph swapped in occupies exactly one column.
    """
    if not paint.enabled:
        return line
    line = _PROGRESS_BAR.sub(_paint_bar, line)
    line = _PROGRESS_LABEL.sub(
        lambda m: m.group(1) + paint(m.group(2), "heading"), line
    )
    line = _PROGRESS_ELAPSED.sub(
        lambda m: paint(m.group(1), "muted") + m.group(2), line
    )
    return line.replace(" | ", paint(" | ", "muted"))


def format_bytes(count):
    """Return a byte count in the largest unit that keeps it readable."""
    size = float(count)
    for unit in ("B", "KB", "MB"):
        if size < 1024:
            return f"{size:.0f} {unit}" if unit == "B" else f"{size:.1f} {unit}"
        size /= 1024
    return f"{size:.1f} GB"


def format_rate(bytes_per_second):
    """Return a byte rate using the same readable units as transfer totals."""
    return f"{format_bytes(max(0, bytes_per_second))}/s"


def format_elapsed(seconds):
    """Return a whole number of seconds as MM:SS."""
    whole = int(seconds)
    return f"{whole // 60:02d}:{whole % 60:02d}"


def truncate_label(value, available):
    """Fit value into available columns, marking a cut with an ellipsis."""
    if available <= 0:
        return ""
    if len(value) <= available:
        return value
    if available <= 3:
        return value[:available]
    return value[: available - 3] + "..."


def process_figures(cpu_percent, rss_bytes):
    """Format measured process CPU and memory, skipping unmeasured values."""
    facts = []
    if cpu_percent is not None:
        facts.append(f"CPU {cpu_percent:.0f}%")
    if rss_bytes is not None:
        facts.append(f"RAM {format_bytes(rss_bytes)}")
    return facts


class ProcessSampler:
    """Thread-safe CPU and RSS sampling of one child process from /proc.

    /proc exists only on Linux, and a process can exit between reads; either
    way a sample is skipped and the last measured figures stay on display.
    """

    def __init__(self):
        self._lock = threading.Lock()
        self.pid = None
        self.cpu_percent = None
        self.rss_bytes = None
        self._last_cpu = None

    def watch(self, pid):
        """Follow a new process, forgetting the previous one's figures."""
        with self._lock:
            self.pid = pid
            self.cpu_percent = None
            self.rss_bytes = None
            self._last_cpu = None
        self.sample()

    def stop(self):
        """Stop sampling; a reaped pid can be reused by an unrelated process."""
        with self._lock:
            self.pid = None

    def sample(self):
        """Update CPU percent since the previous sample, and resident memory."""
        with self._lock:
            pid = self.pid
            previous = self._last_cpu
        if pid is None:
            return
        now = time.monotonic()
        try:
            stat_text = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
            fields = stat_text[stat_text.rfind(")") + 2 :].split()
            ticks = int(fields[11]) + int(fields[12])
            cpu_seconds = ticks / os.sysconf("SC_CLK_TCK")
            status = Path(f"/proc/{pid}/status").read_text(encoding="utf-8")
        except (OSError, ValueError, IndexError):
            return
        rss = re.search(r"^VmRSS:\s+(\d+)\s+kB$", status, re.MULTILINE)
        with self._lock:
            # A single scheduler tick over a sub-millisecond sample can show thousands of percent.
            if previous is None or now - previous[1] >= 0.1:
                if previous is not None:
                    self.cpu_percent = max(
                        0.0, 100 * (cpu_seconds - previous[0]) / (now - previous[1])
                    )
                self._last_cpu = (cpu_seconds, now)
            if rss:
                self.rss_bytes = int(rss.group(1)) * 1024

    def readings(self):
        """Return ``(cpu_percent, rss_bytes)``; None where not yet measured."""
        with self._lock:
            return self.cpu_percent, self.rss_bytes

    def figures(self):
        """Return the measured facts ("CPU n%", "RAM n MB") available so far."""
        return process_figures(*self.readings())


def open_file_names(pid):
    """Yield ``(basename, fd path)`` for each file ``pid`` holds open.

    Advisory: yields nothing where /proc is unavailable or the process is gone.
    """
    if pid is None:
        return
    try:
        handles = list(Path(f"/proc/{pid}/fd").iterdir())
    except OSError:
        return
    for handle in handles:
        with contextlib.suppress(OSError):
            yield os.path.basename(os.readlink(str(handle))), handle


class _LoggedStream:
    """Keep terminal behavior while mirroring complete lines to a private log."""

    def __init__(self, terminal, log):
        self.terminal = terminal
        self.log = log
        self.pending = ""

    def __getattr__(self, key):
        return getattr(self.terminal, key)

    def write(self, text):
        count = self.terminal.write(text)
        if self.log is not None:
            lines = (self.pending + text).split("\n")
            self.pending = lines.pop()
            for line in lines:
                self.record(line)
        return count

    def record(self, text):
        if self.log is None:
            return
        text = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", text).replace("\r", "").rstrip()
        # Error messages can contain authenticated package index URLs.
        text = re.sub(r"(?i)(https?://)[^/\s]+@", r"\1[redacted]@", text)
        text = re.sub(r"(/t/)[^/\s]+/", r"\1[redacted]/", text)
        text = re.sub(r"(https?://[^\s?]+)\?\S+", r"\1?[redacted]", text)
        try:
            stamp = time.strftime("%H:%M:%S  ") if text else ""
            self.log.write(stamp + text + "\n")
        except OSError as exc:
            self.log = None
            print(f"Could not continue writing the run log. {exc}", file=sys.__stderr__)


@contextlib.contextmanager
def run_log():
    """Keep logs from concurrent or interrupted runs separate."""
    with contextlib.ExitStack() as stack:
        try:
            log = stack.enter_context(
                tempfile.NamedTemporaryFile(
                    mode="w",
                    encoding="utf-8",
                    errors="backslashreplace",
                    buffering=1,
                    prefix=time.strftime("conda_env_updater_%Y-%m-%d_%H-%M-%S_"),
                    suffix=".log",
                    dir="/tmp",
                    delete=False,
                )
            )
        except OSError as exc:
            print(f"Could not create the run log. {exc}", file=sys.stderr)
            yield
            return
        out = _LoggedStream(sys.stdout, log)
        err = _LoggedStream(sys.stderr, log)
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            print(f"Run log  {log.name}", flush=True)
            try:
                yield
            except SystemExit as exc:
                out.record(f"Exit status {exc.code}")
                raise
            except BaseException as exc:
                err.record(f"Stopped with {type(exc).__name__}: {exc}")
                raise
            else:
                out.record("Exit status 0")


class LiveDisplay:
    """Rows repainted in place on a terminal; plain appended lines otherwise."""

    def __init__(self, stream=None):
        self.stream = stream if stream is not None else sys.stdout
        self.terminal = (
            self.stream.terminal
            if isinstance(self.stream, _LoggedStream)
            else self.stream
        )
        self.last_snapshot = 0
        self.last_rows = []
        self.interactive = bool(getattr(self.stream, "isatty", lambda: False)())
        self._painted = []

    @staticmethod
    def width():
        """Return the usable terminal width, never narrower than 40 columns."""
        return max(40, shutil.get_terminal_size((180, 24)).columns - 1)

    def draw(self, lines):
        """Overwrite the rows drawn last time, padding away longer old text."""
        rows_up = len(self._painted) - 1
        self.terminal.write(f"\r\x1b[{rows_up}A" if rows_up > 0 else "\r")
        for index, line in enumerate(lines):
            if index:
                self.terminal.write("\n")
            previous = self._painted[index] if index < len(self._painted) else 0
            self.terminal.write(colorize_progress(line.ljust(previous)))
        self.terminal.flush()
        self._painted = [len(line) for line in lines]
        self.last_rows = lines
        if (
            isinstance(self.stream, _LoggedStream)
            and time.monotonic() - self.last_snapshot >= 10
        ):
            self.stream.record(" | ".join(line.strip() for line in lines))
            self.last_snapshot = time.monotonic()

    def log(self, text):
        """Append one line, above any drawn rows; the caller repaints them."""
        if self._painted:
            rows_up = len(self._painted) - 1
            self.terminal.write(
                f"\r\x1b[{rows_up}A\x1b[J" if rows_up > 0 else "\r\x1b[J"
            )
            self._painted = []
        print(text, file=self.stream, flush=True)

    def end(self):
        """Move below drawn rows so later output starts on a clean line."""
        if self._painted:
            if isinstance(self.stream, _LoggedStream):
                self.stream.record(" | ".join(line.strip() for line in self.last_rows))
            self.terminal.write("\n")
            self.terminal.flush()


class Pacer:
    """Elapsed time plus the throttles that bound repaints and log lines."""

    def __init__(self, log_interval, refresh_interval=0.2):
        self.started = time.monotonic()
        self.log_interval = log_interval
        self.refresh_interval = refresh_interval
        self.logged_count = 0
        self._last_paint = None
        self._logged_interval = -1

    def elapsed(self):
        return time.monotonic() - self.started

    def paint_due(self, *, force=False):
        """Allow at most one repaint per refresh interval, unless forced."""
        now = time.monotonic()
        if (
            not force
            and self._last_paint is not None
            and now - self._last_paint < self.refresh_interval
        ):
            return False
        self._last_paint = now
        return True

    def log_due(self, *, force=False):
        """Allow one log line per log interval, unless forced."""
        interval = int(self.elapsed() // self.log_interval)
        if not force and interval == self._logged_interval:
            return False
        self._logged_interval = interval
        return True


@dataclasses.dataclass
class ResolverGraph:
    """Counters distilled from pip's resolver log lines."""

    _PACKAGE_EVENT = re.compile(
        r"^(?:Collecting|Requirement already satisfied:)\s+"
        r"([A-Za-z0-9][A-Za-z0-9._-]*)"
    )
    _METADATA_EVENT = re.compile(
        r"^(?:Using cached|Downloading)\s+(\S+\.whl\.metadata)\b"
    )
    _BACKTRACK_EVENT = re.compile(
        r"pip is (?:still )?looking at multiple versions of "
        r"([A-Za-z0-9][A-Za-z0-9._-]*)"
    )

    selected: set
    loaded: set = dataclasses.field(default_factory=set)
    packages: set = dataclasses.field(default_factory=set)
    candidates: set = dataclasses.field(default_factory=set)
    backtracking: set = dataclasses.field(default_factory=set)
    current: str = ""
    last_line_at: float = dataclasses.field(default_factory=time.monotonic)

    def observe(self, text):
        """Count one stripped pip log line; return the phase it implies."""
        self.last_line_at = time.monotonic()
        phase = None
        package = self._PACKAGE_EVENT.match(text)
        if package:
            name = canonicalize_name(package.group(1))
            self.packages.add(name)
            if name in self.selected:
                self.loaded.add(name)
            self.current = name
            if len(self.loaded) == len(self.selected):
                phase = "Resolving dependencies"

        metadata = self._METADATA_EVENT.match(text)
        if metadata:
            self.candidates.add(metadata.group(1))

        backtrack = self._BACKTRACK_EVENT.search(text)
        if backtrack:
            name = canonicalize_name(backtrack.group(1))
            self.backtracking.add(name)
            self.current = name
            phase = "Backtracking"

        if text.startswith(("Downloading ", "Using cached ")):
            if ".whl (" in text:
                phase = "Preparing candidate files"
        elif text.startswith("Would install "):
            phase = "Finalizing plan"
        return phase


# Resolver phases whose activity text does not depend on the graph counters.
RESOLVER_PHASE_ACTIVITY = {
    "Resolver finished": "finished",
    "Resolver stopped": "stopped",
    "Preparing candidate files": "preparing candidate wheel files",
    "Finalizing plan": "finalizing the exact plan",
    "Discovering compatible wheels": "finding compatible binary targets",
}


class _Dashboard:
    """Rows repainted in place on a terminal, or throttled log lines on a pipe.

    Subclasses supply ``terminal_lines(max_width)``; ``sampler`` follows the
    child process so its CPU and RAM stay visible.
    """

    LOG_INTERVAL = 30
    REFRESH_INTERVAL = 0.2

    def __init__(self, stream=None):
        self.display = LiveDisplay(stream)
        self.pacer = Pacer(self.LOG_INTERVAL, self.REFRESH_INTERVAL)
        self.sampler = ProcessSampler()

    def watch(self, pid):
        self.sampler.watch(pid)

    def terminal_lines(self, max_width):
        """Return the dashboard rows, each cut to ``max_width``."""
        raise NotImplementedError

    def _log_line(self):
        """Return the dashboard as one line, for output that is not a terminal."""
        return "  " + " | ".join(row.strip() for row in self.terminal_lines(10_000))

    def _paint(self):
        self.display.draw(self.terminal_lines(self.display.width()))

    def paint(self, *, force=False):
        """Redraw in place on a terminal; otherwise log at LOG_INTERVAL.

        The sampler runs on every piped call so the closing line reports the
        child's last real CPU/RAM, not the figure from the moment it spawned.
        """
        if self.display.interactive:
            if self.pacer.paint_due(force=force):
                self.sampler.sample()
                self._paint()
            return
        self.sampler.sample()
        if self.pacer.log_due(force=force):
            self.display.log(self._log_line())


class _FileProgress(_Dashboard):
    """Keep the elapsed time visible even while one large wheel is being read."""

    LOG_INTERVAL = 10

    def terminal_lines(self, max_width):
        elapsed = format_elapsed(self.pacer.elapsed())
        line = f"  {truncate_label(self.title, max_width - 10)}: {elapsed}"
        if self.current:
            line += " | " + self.current
        figures = self.sampler.figures()
        if figures:
            line += " | " + " | ".join(figures)
        return [truncate_label(line, max_width)]

    @contextlib.contextmanager
    def track(self, title):
        self.title = title
        self.current = ""
        self.watch(os.getpid())
        stop = threading.Event()

        def refresh():
            while not stop.wait(1):
                self.paint(force=self.display.interactive)

        self.paint(force=True)
        worker = threading.Thread(target=refresh, daemon=True)
        finished = False
        try:
            worker.start()
            yield self
            finished = True
        finally:
            stop.set()
            if worker.ident is not None:
                worker.join()
            if self.display.interactive:
                result = paint("done", "ok") if finished else paint("stopped", "warn")
                self.display.log(
                    f"  {title}: {result}  {format_elapsed(self.pacer.elapsed())}"
                )


class ResolverProgress(_Dashboard):
    """Explain pip's observable work while it searches a dependency graph.

    pip does not expose an overall completion percentage. It does, however,
    announce packages, candidate metadata, and the packages for which it is
    backtracking. The selected-package bar below is deliberately scoped to the
    measurable metadata-loading stage; graph size and backtracking remain counts
    so the display never implies that resolver search is linear.
    """

    WIDTH = 16
    SILENCE_SHOWN = 10

    def __init__(self, selected, stream=None):
        super().__init__(stream)
        self.graph = ResolverGraph({canonicalize_name(name) for name in selected})
        self.phase = "Loading metadata"
        self._finished = False
        self._step = ("", time.monotonic())

    @property
    def step(self):
        """Label of the solve now running, or "" before the first one."""
        return self._step[0]

    def begin_step(self, label):
        """Name the solve now running; the dashboard shows it until it ends."""
        self._step = (label, time.monotonic())
        self.phase = "Resolving dependencies"
        self.graph.backtracking.clear()
        self.graph.last_line_at = self._step[1]

    def end_step(self, result):
        """Log how the current solve ended, above the dashboard."""
        seconds = format_elapsed(time.monotonic() - self._step[1])
        self.display.log(f"  {self.step}: {result} ({seconds})")
        if self.display.interactive:
            self._paint()

    @property
    def total(self):
        """Number of selected packages whose metadata the bar tracks."""
        return len(self.graph.selected)

    def note(self, line):
        """Turn pip's human-readable resolver events into stable counters."""
        phase = self.graph.observe(line.strip())
        if phase:
            self.phase = phase

    def _selected_bar(self):
        loaded = len(self.graph.loaded)
        filled = self.WIDTH if not self.total else self.WIDTH * loaded // self.total
        return "#" * filled + "-" * (self.WIDTH - filled)

    def _log_line(self):
        rows = [row.strip() for row in self.terminal_lines(10_000)]
        if self.graph.backtracking and self.phase in RESOLVER_PHASE_ACTIVITY:
            # These phases' activity text hides the count the log must keep.
            count = count_label(len(self.graph.backtracking), "package")
            rows.insert(-1, f"backtracking {count}")
        return "  " + " | ".join(rows)

    def _resolver_activity(self):
        activity = RESOLVER_PHASE_ACTIVITY.get(self.phase)
        if activity:
            return activity
        if self.graph.backtracking:
            return (
                "backtracking across "
                f"{count_label(len(self.graph.backtracking), 'package')}"
            )
        if self.phase == "Loading metadata":
            return "loading selected package metadata"
        return "searching compatible versions"

    def terminal_lines(self, max_width):
        """Build a compact dashboard whose three rows fit the terminal."""
        graph = self.graph
        loaded = len(graph.loaded)
        line1 = (
            f"  Selected metadata [{self._selected_bar()}] {loaded}/{self.total} loaded"
        )
        if len(line1) > max_width:
            line1 = f"  Selected [{self._selected_bar()}] {loaded}/{self.total}"

        graph_prefix = (
            f"  Dependency graph: {count_label(len(graph.packages), 'package')}, "
            f"{count_label(len(graph.candidates), 'candidate')} | current: "
        )
        if len(graph_prefix) + 1 > max_width:
            graph_prefix = (
                f"  Graph {len(graph.packages)}/{len(graph.candidates)} | current: "
            )
        current = graph.current or "waiting for pip"
        line2 = graph_prefix + truncate_label(current, max_width - len(graph_prefix))

        activity = self._resolver_activity()
        if self.step:
            activity = f"{self.step} · {activity}"
        head = f"  Resolver: {activity}"
        tail = [*self.sampler.figures(), format_elapsed(self.pacer.elapsed())]
        silent = time.monotonic() - self.graph.last_line_at
        if silent >= self.SILENCE_SHOWN:
            # pip prints nothing while it backtracks through candidates it
            # already loaded; the silence is the only sign of that search.
            tail.insert(0, f"no pip output for {format_elapsed(silent)}")
        while len(" | ".join([head, *tail])) > max_width and len(tail) > 2:
            tail.pop(-2)
        room = max_width - len(" | ".join(["", *tail]))
        line3 = " | ".join([truncate_label(head, room), *tail])

        return [line[:max_width] for line in (line1, line2, line3)]

    def tick(self):
        """Refresh real telemetry or emit a bounded log heartbeat."""
        if not self._finished:
            self.paint()

    def finish(self, success):
        """Settle the telemetry without claiming success on failure."""
        if self._finished:
            return
        self._finished = True
        self.phase = "Resolver finished" if success else "Resolver stopped"
        if self.display.interactive:
            self._paint()
            self.display.end()
        else:
            self.display.log(self._log_line())


class CountedProgress:
    """One-line progress for work measured as N of a known total of items.

    Subclasses measure ``done`` and ``current`` from the filesystem.  On a
    terminal the line is repainted; on a pipe each completion is logged, plus
    a bounded heartbeat so a single multi-gigabyte item never goes silent.
    """

    HEARTBEAT_SECONDS = 30
    EMPTY_METER_FILL = 0

    def __init__(self, title, total, stream=None):
        self.title = title
        self.total = total
        self.current = ""
        self.pid = None
        self.done = 0
        self.display = LiveDisplay(stream)
        self.pacer = Pacer(self.HEARTBEAT_SECONDS)

    def watch(self, pid):
        """Follow this child so the item it is working on can be observed."""
        self.pid = pid

    def _measure(self):
        """Refresh ``done`` and ``current`` from observable state."""
        raise NotImplementedError

    def _meter_line(self):
        """Return the counted prefix; zero-total fill follows the subclass."""
        filled = (
            round(20 * self.done / self.total) if self.total else self.EMPTY_METER_FILL
        )
        meter = "#" * filled + "-" * (20 - filled)
        return f"  {self.title} [{meter}] {self.done}/{self.total}"

    def _summary(self):
        """Return the logged sentence for the current completed count."""
        raise NotImplementedError

    def _heartbeat_facts(self):
        """Return fields for a piped heartbeat, or None when none applies."""
        return []

    def _report(self):
        self.display.log(f"  {self.title.rstrip()}: {self._summary()}")
        self.pacer.logged_count = self.done
        self.pacer.log_due(force=True)

    def _heartbeat(self):
        facts = self._heartbeat_facts()
        if facts is None or not self.pacer.log_due():
            return
        current = f" | {self.current}" if self.current else ""
        fields = [f"{self.done}/{self.total} complete", *facts]
        fields.append(format_elapsed(self.pacer.elapsed()) + current)
        self.display.log(f"  {self.title.rstrip()}: " + " | ".join(fields))

    def _paint(self):
        line = self._meter_line()
        if self.current:
            available = self.display.width() - len(line) - 2
            if available > 3:
                line += "  " + truncate_label(self.current, available)
        self.display.draw([line])

    def tick(self):
        """Repaint the progress line, or report each completion when piped."""
        self._measure()
        if self.display.interactive:
            self._paint()
        elif self.done != self.pacer.logged_count:
            self._report()
        elif self.done < self.total:
            self._heartbeat()

    def finish(self):
        """Leave one settled summary line behind for the session transcript."""
        # The child has been reaped by now, so drop it before measuring rather
        # than risk reading the open files of whatever inherits its pid next.
        self.pid = None
        self._measure()
        if self.display.interactive:
            self.current = ""
            self._paint()
            self.display.end()
        elif self.done != self.pacer.logged_count:
            self._report()


class TransferRate:
    """Download speed, measured only while bytes really come off the network."""

    def __init__(self):
        self.source = ""
        self.speed = None
        self._network_start = None
        self._window = (0, time.monotonic())

    def begin(self, source, downloaded, *, restart_network=False):
        """Start timing a new fetch from ``source`` ("network" or "cache")."""
        self.source = source
        if source == "network" and (restart_network or self._network_start is None):
            self._network_start = (downloaded, time.monotonic())
        self.speed = None
        self._window = (downloaded, time.monotonic())

    def update(self, downloaded, *, settled):
        """Recompute speed; ``settled`` means a whole file just finished."""
        if self.source != "network":
            return
        now = time.monotonic()
        if settled and self._network_start is not None:
            start_bytes, start_time = self._network_start
            if now - start_time > 0:
                self.speed = max(0, downloaded - start_bytes) / (now - start_time)
        elif now - self._window[1] >= 0.1:
            window_bytes, window_time = self._window
            self.speed = max(0, downloaded - window_bytes) / (now - window_time)
            self._window = (downloaded, now)

    def status(self):
        """Return "cache", a network rate, or "" before any fetch starts."""
        if self.source == "cache":
            return "cache"
        if self.source == "network":
            return format_rate(self.speed or 0)
        return ""


class WheelFolder:
    """Which wheels in a download destination are completely written."""

    def __init__(self, destination):
        self.destination = Path(destination)
        self.complete = set()
        self._observed_sizes = {}

    def measure(self, *, require_stable):
        """Refresh ``complete`` and return the bytes of every wheel present.

        ``require_stable`` is for while aria2 runs: it can remove its control
        file just before the last write is visible, so a file must also keep
        one size across two samples.  A successful child exit settles all.
        """
        sizes = {}
        for wheel in self.destination.glob("*.whl"):
            with contextlib.suppress(OSError):
                sizes[wheel.name] = wheel.stat().st_size
        complete = set()
        for name, size in sizes.items():
            if Path(str(self.destination / name) + ".aria2").exists():
                continue
            if require_stable and self._observed_sizes.get(name) != size:
                continue
            complete.add(name)
        self.complete = complete
        self._observed_sizes = sizes
        return sum(sizes.values())

    def is_complete(self, name):
        """Whether the wheel file ``name`` was complete at the last measure."""
        return name in self.complete


class DownloadProgress(CountedProgress):
    """Live, plain-language progress for a batch of wheel downloads.

    Progress is measured from the filesystem -- finished wheels in the
    destination plus the partial wheel the child still has open -- rather than
    from pip's wording, which is not a stable interface.  Its output is parsed
    solely to name the file in flight, so a future pip that words it differently
    loses the label and nothing else.
    """

    # pip says "Downloading x.whl (5 MB)" for a fetch and "Using cached x.whl
    # (5 MB)" when it serves the same wheel from its own HTTP cache.
    FETCH_PREFIXES = ("Downloading ", "Using cached ")
    EMPTY_METER_FILL = 20

    def __init__(self, title, total, destination, stream=None):
        super().__init__(title, total, stream)
        self.folder = WheelFolder(destination)
        self.downloaded = 0
        self.rate = TransferRate()
        # "idle", "active" while aria2 runs, "settling" once it has exited.
        self._parallel = "idle"

    def note(self, line):
        """Record the wheel pip has just started fetching, for display only."""
        text = line.strip()
        for prefix in self.FETCH_PREFIXES:
            if text.startswith(prefix):
                name = text[len(prefix) :].split(" (")[0]
                if not name.endswith(".metadata"):
                    self.current = name
                    source = "network" if prefix == "Downloading " else "cache"
                    self.rate.begin(source, self.downloaded)
                return

    def network_downloads(self, count, concurrent_files, connections_per_file):
        """Describe the real queue and bounded HTTP concurrency."""
        active = min(count, concurrent_files)
        self.current = (
            f"network: {count} queued, up to {active} files x "
            f"{connections_per_file} connections"
        )
        self._parallel = "active"
        self.rate.begin("network", self.downloaded, restart_network=True)

    def parallel_finished(self):
        """Settle final files only after the parallel child has exited."""
        self._parallel = "settling"
        try:
            self.tick()
        finally:
            self._parallel = "idle"

    def parallel_failed(self):
        """Stop treating retry cleanup as an active parallel transfer."""
        self._parallel = "idle"

    def finish(self):
        """Close with the transfer's average rate, not its idle final window.

        aria2 verifies each checksum after the last byte, so the window before
        the child exits reads 0 B/s however fast the download ran.
        """
        self._parallel = "settling"
        super().finish()

    def cache_hit(self, filename):
        """Expose verified local-cache reuse without calling it network speed."""
        self.current = f"cache: {filename}"
        self.rate.source = "cache"

    def _inflight_bytes(self):
        """Return how much of the wheel pip is still fetching has arrived.

        pip downloads each wheel to a temporary file and only copies it into
        ``--dest`` once it is complete, so a counter based on the destination
        alone reads zero for the whole of a multi-gigabyte fetch.  Reading the
        child's open files gives a live figure instead.  This is advisory: where
        /proc is unavailable the counter simply advances once per finished wheel.
        """
        largest = 0
        for name, handle in open_file_names(self.pid):
            if name.endswith(".whl") and not self.folder.is_complete(name):
                # pip fetches one wheel at a time, so the largest open wheel is
                # the one in flight; max() also avoids double counting during
                # the moment a finished file is being copied into place.
                with contextlib.suppress(OSError):
                    largest = max(largest, handle.stat().st_size)
        return largest

    def _measure(self):
        previous_done = self.done
        present = self.folder.measure(require_stable=self._parallel == "active")
        self.done = len(self.folder.complete)
        # There is a moment between pip closing a finished download and copying
        # it into place where neither location holds it.  Reporting the running
        # peak keeps the counter from flicking back to zero, which reads as a
        # failure rather than as the last step of a successful fetch.
        self.downloaded = max(self.downloaded, present + self._inflight_bytes())
        settled = self._parallel == "settling" or self.done > previous_done
        self.rate.update(self.downloaded, settled=settled)

    def _summary(self):
        status = self.rate.status()
        suffix = f", {status}" if status else ""
        return (
            f"{self.done} of {self.total} downloaded "
            f"({format_bytes(self.downloaded)}{suffix})."
        )

    def _heartbeat_facts(self):
        if self.rate.source != "network":
            return None
        return [format_bytes(self.downloaded), self.rate.status()]

    def _meter_line(self):
        line = super()._meter_line() + f"  {format_bytes(self.downloaded)}"
        status = self.rate.status()
        if status:
            line += f"  {status}"
        return line + f"  {format_elapsed(self.pacer.elapsed())}"


class InstallProgress(CountedProgress):
    """Live, plain-language progress for installing verified local wheels.

    pip prints nothing between starting to install collected packages and its
    final summary line, so a multi-gigabyte install looks hung at the exact
    moment the environment is being mutated.  Progress is therefore measured
    from the filesystem -- pip writes each package's versioned
    ``.dist-info/RECORD`` as the last step of installing that package -- never
    from pip's wording.  The wheel the child currently holds open supplies the
    in-flight label; as with downloads this is advisory, and where /proc is
    unavailable only the label is lost while the completed-package counter
    keeps working.
    """

    def __init__(self, title, expected, stream=None):
        super().__init__(title, len(expected), stream)
        self.expected = expected
        self._labels = {item["wheel"]: item["label"] for item in expected}

    def _inflight_label(self):
        """Name the package whose wheel the child currently holds open."""
        for name, _ in open_file_names(self.pid):
            label = self._labels.get(name)
            if label:
                return label
        return ""

    def _measure(self):
        self.done = sum(
            1
            for item in self.expected
            if any(record.is_file() for record in item["records"])
        )
        label = self._inflight_label()
        if label:
            # Between packages no wheel is open for a moment; keep the last
            # label rather than flickering, exactly as downloads do.
            self.current = f"installing {label}"
        elif self.done >= self.total:
            self.current = ""

    def _summary(self):
        return f"{self.done} of {count_label(self.total, 'package')} in place."

    def _meter_line(self):
        return (
            super()._meter_line() + " in place  " + format_elapsed(self.pacer.elapsed())
        )


class PackageScanProgress(_Dashboard):
    """Truthful liveness telemetry for pip's non-linear outdated scan.

    ``pip list --outdated`` emits one JSON document only after checking every
    installed distribution, so there is no honest completion percentage to
    parse. The moving bar is explicitly activity, while scope, stage, process
    CPU/RAM, elapsed time, and the final update count are measured facts.
    """

    WIDTH = 20
    LOG_INTERVAL = 15

    def __init__(self, *, cached_count=None, render=True, stream=None):
        super().__init__(stream)
        self.cached_count = cached_count
        self.render = render
        self.warning = ""
        self.conda_hold = False
        self.conda_changes = set()
        self._lock = threading.Lock()
        self._state = {
            "phase": "Reading installed package metadata",
            "scope": None,
            "found": None,
            "success": None,
        }

    def update(self, **changes):
        """Record any of the scan's measured facts.

        ``phase`` is the stage shown, ``scope`` the installed distributions
        covered, and ``found`` the eligible updates.
        """
        with self._lock:
            self._state.update(changes)

    def redirect(self, stream):
        """Draw on ``stream`` from now on (a background scan gets a screen)."""
        self.display = LiveDisplay(stream)

    def snapshot(self):
        """Return a consistent copy of the measured scan state."""
        with self._lock:
            state = dict(self._state)
        state["cpu_percent"], state["rss_bytes"] = self.sampler.readings()
        return state

    def _activity_bar(self, elapsed, success):
        if success is True:
            return "#" * self.WIDTH
        if success is False:
            return "!" + "-" * (self.WIDTH - 1)
        span = self.WIDTH - 4
        step = int(elapsed * 5) % (2 * span)
        position = step if step <= span else 2 * span - step
        cells = ["-"] * self.WIDTH
        cells[position : position + 4] = ["#", "#", "#", ">"]
        return "".join(cells)

    def terminal_lines(self, max_width):
        """Return the three dashboard rows, each cut to max_width."""
        snap = self.snapshot()
        elapsed_seconds = self.pacer.elapsed()
        state = {True: "complete", False: "failed"}.get(snap["success"], "running")
        line1 = (
            "    Scan "
            f"[{self._activity_bar(elapsed_seconds, snap['success'])}] "
            f"{state} | {format_elapsed(elapsed_seconds)}"
        )
        line2 = f"    Stage: {snap['phase']}"
        facts = []
        if snap["scope"] is not None:
            facts.append(count_label(snap["scope"], "installed package"))
        if self.cached_count is not None:
            facts.append(f"cached result {count_label(self.cached_count, 'update')}")
        if snap["found"] is not None:
            facts.append(count_label(snap["found"], "eligible update"))
        facts.extend(process_figures(snap["cpu_percent"], snap["rss_bytes"]))
        line3 = "    " + (" | ".join(facts) or "Starting scan process...")
        return [truncate_label(line, max_width) for line in (line1, line2, line3)]

    def _log_line(self):
        """Keep periodic scan updates readable in redirected logs."""
        return f"        {self.snapshot()['phase']} | {format_elapsed(self.pacer.elapsed())}"

    def compact_status(self, max_width):
        """Return a one-line scan summary for the selector header."""
        snap = self.snapshot()
        elapsed = self.pacer.elapsed()
        text = (
            f" Scan [{self._activity_bar(elapsed, snap['success'])}] "
            f"{snap['phase']} | {format_elapsed(elapsed)}"
        )
        return truncate_label(text, max_width)

    def tick(self):
        """Repaint when rendering (paint throttles); otherwise just sample."""
        if self.render:
            self.paint()
        else:
            self.sampler.sample()

    def finish(self, success):
        """Mark the scan finished and draw its final state."""
        self.sampler.stop()
        self.update(
            success=success,
            phase=(
                "Package index scan complete"
                if success
                else "Package index scan failed"
            ),
        )
        if self.render:
            self.end_display()

    def end_display(self):
        """Replace the live rows with the scan result and measured resource use."""
        snap = self.snapshot()
        if not snap["success"]:
            self.display.log("        " + paint("Package scan failed.", "error"))
            return
        facts = []
        if snap["scope"] is not None:
            facts.append(f"{snap['scope']} installed")
        if snap["found"] is not None:
            facts.append(count_label(snap["found"], "eligible update"))
        resources = process_figures(snap["cpu_percent"], snap["rss_bytes"])
        resources.append(format_elapsed(self.pacer.elapsed()))
        divider = paint(" | ", "muted")
        gap = divider
        if (
            self.display.interactive
            and len(" | ".join(facts + resources)) + 8 > self.display.width()
        ):
            gap = "\n        "
        if snap["found"] is not None:
            facts[-1] = paint(facts[-1], "info")
        self.display.log(
            "        " + divider.join(facts) + gap + divider.join(resources)
        )


def parse_json_output(raw, context):
    """Parse JSON output with context-specific error messaging."""
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        raise UpdaterError(
            f"Unexpected JSON output while {context} ({len(raw)} bytes received)."
        ) from exc


def requirement_name(requirement):
    """Return the project name a PEP 508 requirement string starts with."""
    return re.split(r"[\s\[<>=!~;(]", str(requirement), maxsplit=1)[0]


def canonicalize_name(name):
    """Return the PEP 503 normalized form of a distribution name."""
    return re.sub(r"[-_.]+", "-", str(name)).lower()


def wheel_filename_from_url(url):
    """Return a safe wheel basename from a resolver-selected URL."""
    if (
        not isinstance(url, str)
        or not url
        or any(ord(c) < 33 or ord(c) == 127 for c in url)
    ):
        raise UpdaterError("pip proposed an invalid wheel URL.")
    try:
        encoded = PurePosixPath(urlsplit(url).path).name
    except ValueError as exc:
        raise UpdaterError("pip proposed an invalid wheel URL.") from exc
    filename = unquote(encoded)
    if (
        not filename.endswith(".whl")
        or "/" in filename
        or "\\" in filename
        or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.!+%-]*\.whl", filename)
        or filename in {"", ".", ".."}
    ):
        raise UpdaterError("pip proposed a URL without a safe wheel filename.")
    return filename


def secure_directory(path):
    """Create a private, non-symlinked, owner-only directory."""
    path = Path(path)
    if path.is_symlink():
        raise UpdaterError(f"Refusing symlinked updater directory {path}.")
    try:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode):
            raise UpdaterError(f"Updater path is not a directory: {path}")
        if info.st_uid != os.getuid():
            raise UpdaterError(f"Updater directory is not privately owned: {path}")
        path.chmod(0o700)
    except OSError as exc:
        raise UpdaterError(f"Could not secure updater directory {path}: {exc}") from exc
    return path


def ensure_cache_root():
    """Create the private cache root and enforce owner-only permissions."""
    return secure_directory(CACHE_ROOT)


def write_json_atomic(
    path, payload, *, cleanup_errors=(FileNotFoundError,), **dump_options
):
    """Write owner-only JSON that survives power loss whole or not at all.

    A transaction status change must survive power loss, otherwise recovery
    cannot tell whether the environment was mutated.
    """
    path = Path(path)
    tmp = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=path.parent,
            prefix=f"{path.stem}-",
            suffix=".tmp",
            delete=False,
        ) as handle:
            tmp = Path(handle.name)
            os.fchmod(handle.fileno(), 0o600)
            json.dump(payload, handle, **dump_options)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
        tmp = None  # The name now belongs to ``path``; nothing to clean up.
        _fsync_directory(path.parent)
    finally:
        if tmp is not None:
            with contextlib.suppress(*cleanup_errors):
                tmp.unlink()


def _fsync_directory(path):
    """Flush a directory entry so an atomic replace survives power loss."""
    fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def conda_executable():
    """Return the exact conda executable used by the current shell."""
    configured = os.environ.get("CONDA_EXE")
    if configured and Path(configured).is_file():
        return configured
    discovered = shutil.which("conda")
    if discovered:
        return discovered
    # Shells without `conda init` (cron, systemd, env -i) have neither of the
    # above, but the shebang runs Conda's own base interpreter.
    bundled = Path(sys.prefix) / "bin" / "conda"
    if bundled.is_file() and os.access(bundled, os.X_OK):
        return str(bundled)
    raise UpdaterError("Conda was not found. Activate Conda or set CONDA_EXE.")


def environment_python(prefix):
    """Resolve the interpreter belonging to a conda prefix."""
    prefix_path = Path(prefix)
    candidates = (
        prefix_path / "bin" / "python",
        prefix_path / "python.exe",
        prefix_path / "Scripts" / "python.exe",
    )
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    raise UpdaterError(f"No runnable Python interpreter exists in {prefix}.")


# Preserve index/authentication/transport preferences, but never inherit options
# that redirect writes, add requirements, disable resolution, or fake success.
# Load these inside the target process so credentials never enter argv/journals.
_PIP_BOOTSTRAP = r"""
import os, runpy, sys
from pip._internal.configuration import Configuration
allowed = {
    'index-url', 'extra-index-url', 'find-links', 'no-index', 'trusted-host',
    'cert', 'client-cert', 'proxy', 'timeout', 'retries', 'resume-retries',
    'cache-dir', 'no-cache-dir', 'keyring-provider', 'pre',
}
configuration = Configuration(isolated=False)
configuration.load()
items = {}
# pip 26 groups options by file; older pip returns flat section.option keys.
for key, value in configuration.items():
    if isinstance(value, dict):
        items.update(value)
    elif isinstance(value, str):
        items[key] = value
    else:
        raise RuntimeError('Unsupported pip configuration format')
values = {}
local = len(sys.argv) > 1 and sys.argv[1] == '__pip_updater_local__'
if local:
    del sys.argv[1]
command = sys.argv[1] if len(sys.argv) > 1 else ''
sections = ('global', 'list', 'install', 'download', ':env:') if command == 'config' else ('global', command, ':env:')
for section in sections:
    for key, value in items.items():
        group, _, option = key.partition('.')
        if not local and group == section and option in allowed and value:
            values['PIP_' + option.upper().replace('-', '_')] = value
for key in list(os.environ):
    if key.startswith('PIP_'):
        del os.environ[key]
os.environ.update(values)
os.environ['PIP_CONFIG_FILE'] = os.devnull
os.environ['PIP_NO_INPUT'] = '1'
os.environ['PIP_DISABLE_PIP_VERSION_CHECK'] = '1'
sys.argv[0] = 'pip'
runpy.run_module('pip', run_name='__main__')
"""


def pip_command(prefix, *, local=False):
    """Run target pip with only permitted source and transport configuration."""
    return [environment_python(prefix), "-I", "-B", "-c", _PIP_BOOTSTRAP] + (
        ["__pip_updater_local__"] if local else []
    )


def command_failure(context, result, *, max_lines=None):
    """Create a concise exception from a failed subprocess result."""
    detail = (result.stderr or result.stdout or "").strip()
    if max_lines is not None:
        lines = detail.splitlines()
        if len(lines) > max_lines:
            omitted = len(lines) - max_lines
            detail = f"[... {omitted} earlier output lines omitted ...]\n" + "\n".join(
                lines[-max_lines:]
            )
    suffix = f"\n{detail}" if detail else ""
    return UpdaterError(f"{context} failed with exit code {result.returncode}.{suffix}")


def load_cache():
    """Load the private cache, returning a normalized cache structure."""
    empty = {"version": CACHE_VERSION, "envs": {}, "holds": {}}
    try:
        with open(CACHE_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
    # ValueError covers both malformed JSON and bytes that are not UTF-8.
    except (OSError, ValueError):
        return empty

    if not isinstance(data, dict) or data.get("version") != CACHE_VERSION:
        return empty
    envs = data.get("envs", {})
    if not isinstance(envs, dict):
        envs = {}
    holds = data.get("holds", {})
    if not isinstance(holds, dict):
        holds = {}
    return {"version": CACHE_VERSION, "envs": envs, "holds": holds}


def save_cache(cache):
    """Persist cache atomically in a private, symlink-safe directory."""
    # Cache persistence must never block updater behavior.
    with contextlib.suppress(OSError):
        ensure_cache_root()
        write_json_atomic(
            CACHE_FILE, cache, cleanup_errors=(OSError,), separators=(",", ":")
        )


def _by_name(items):
    """Return ``items`` ordered by package name, case-insensitively."""
    return sorted(items, key=lambda item: item["name"].lower())


def package_entry(name, package):
    """Return the stored form of one outdated package from pip's list."""
    return {
        "name": str(name),
        "version": str(package.get("version", "?")),
        "latest_version": str(package.get("latest_version", "?")),
    }


def get_cached_packages(env_name):
    """Return cached outdated packages for one env, or None if unavailable."""
    cache = load_cache()
    entry = cache["envs"].get(env_name)
    if not isinstance(entry, dict):
        return None
    packages = entry.get("packages")
    if not isinstance(packages, list):
        return None
    return _by_name(
        {**package_entry(pkg["name"], pkg), "managed": bool(pkg.get("conda"))}
        for pkg in packages
        if isinstance(pkg, dict) and pkg.get("name")
    )


def set_cached_packages(env_name, packages):
    cache = load_cache()
    cache["envs"][env_name] = {"packages": packages}
    save_cache(cache)


def remove_cached_packages(env_name, names):
    """Drop resolved selections from the cached list of waiting updates."""
    cache = load_cache()
    entry = cache["envs"].get(env_name)
    if not isinstance(entry, dict):
        return
    packages = entry.get("packages")
    if not isinstance(packages, list):
        return

    selected = {canonicalize_name(name) for name in names}
    remaining = []
    for pkg in packages:
        if not isinstance(pkg, dict):
            continue
        pkg_name = canonicalize_name(pkg.get("name", ""))
        if pkg_name not in selected:
            remaining.append(pkg)

    entry["packages"] = remaining
    cache["envs"][env_name] = entry
    save_cache(cache)


def get_cached_holds(prefix):
    """Return the resolver's last held-back package records for one prefix.

    Each record ties a held package to the exact installed versions of the
    packages whose requirements capped it, so a hold self-invalidates the
    moment either side releases: the scan then offers the package again and
    the resolver retests it for real.
    """
    holds = load_cache()["holds"].get(str(prefix))
    return holds if isinstance(holds, dict) else {}


def set_cached_holds(prefix, holds):
    cache = load_cache()
    cache["holds"][str(prefix)] = holds
    save_cache(cache)


def prune_stale_cache():
    """Drop cached scans and holds of environments whose prefix is gone.

    Entries are keyed by absolute prefix, so a deleted or renamed environment
    would otherwise stay in the cache forever.  An environment recreated at
    the same path is simply scanned again.
    """
    cache = load_cache()
    kept = {
        section: {
            prefix: entry
            for prefix, entry in cache[section].items()
            if Path(prefix).is_absolute() and Path(prefix).is_dir()
        }
        for section in ("envs", "holds")
    }
    if any(kept[section] != cache[section] for section in kept):
        save_cache({**cache, **kept})


def _local_build(version):
    """Return the normalized local label of a version: `cu130` of `2.10+cu130`."""
    return re.sub(r"[-_]", ".", str(version).partition("+")[2].lower())


def build_change(installed, newest):
    """Say why ``newest`` would swap the installed build for another, or None.

    A local label names a build from a specific index (PyTorch's +cu130
    wheels).  A newest release with a different label is not an update of
    that build: installing it replaces, say, CUDA 13.0 torch with PyPI's.
    """
    if _local_build(installed) == _local_build(newest):
        return None
    return f"{newest} is a different build than the installed {installed}"


def _on_prerelease(version):
    """Identify an installed alpha, beta or release candidate, excluding dev builds."""
    from packaging.version import InvalidVersion, Version

    try:
        parsed = Version(version)
    except InvalidVersion:
        return False
    return parsed.pre is not None and not parsed.is_devrelease


def _same_build_update(prefix, name, installed, *, preview=False):
    """Find the highest newer wheel with the installed build label."""
    from packaging.version import InvalidVersion, Version

    result = run_command(
        [
            *pip_command(prefix),
            "index",
            "versions",
            name,
            *(["--pre"] if preview else []),
            "--json",
            "--only-binary=:all:",
        ],
        capture_output=True,
        timeout=60,
    )
    if result.returncode:
        raise command_failure(f"Checking available builds of {name}", result)
    data = parse_json_output(result.stdout, f"checking available builds of {name}")
    if not isinstance(data, dict) or not isinstance(data.get("versions"), list):
        raise UpdaterError(f"Invalid version list for {name}.")
    try:
        current = Version(installed)
        matches = {}
        for raw in data["versions"]:
            if (
                not isinstance(raw, str)
                or not SAFE_VERSION.fullmatch(raw)
                or build_change(installed, raw)
            ):
                continue
            candidate = Version(raw)
            if candidate <= current:
                continue
            if (
                preview
                and candidate.is_prerelease
                and (
                    candidate.is_devrelease
                    or not candidate.pre
                    or not current.pre
                    or candidate.pre[0] != current.pre[0]
                )
            ):
                continue
            # A newer final takes priority over continuing a prerelease series.
            matches[raw] = (not candidate.is_prerelease, candidate)
        return max(matches, key=matches.get, default=None)
    except InvalidVersion as exc:
        raise UpdaterError(f"Invalid version while checking builds of {name}.") from exc


def _is_within(path, parent):
    """Return whether path resolves within parent without requiring existence."""
    if not path:
        # An empty path would resolve to the current directory, which can itself
        # sit inside the prefix and wrongly pass a containment check.
        return False
    try:
        Path(path).resolve(strict=False).relative_to(Path(parent).resolve(strict=False))
        return True
    except (OSError, ValueError, RuntimeError):
        return False


# Run by the target interpreter: the row each inventory reader emits per
# installed distribution.
_INVENTORY_ROWS_HELPER = r"""
import json
from importlib import metadata

def inventory_rows(distributions):
    rows = []
    for dist in distributions:
        name = dist.metadata.get("Name") or ""
        if not name:
            continue
        metadata_path = getattr(dist, "_path", None)
        rows.append({
            "name": name,
            "version": dist.version,
            "installer": (dist.read_text("INSTALLER") or "").strip().lower(),
            "requires": dist.requires or [],
            "direct_url": (dist.read_text("direct_url.json") or "").strip(),
            "metadata_path": str(metadata_path) if metadata_path is not None else "",
            "location": str(dist.locate_file("")),
        })
    return rows
"""

_ENVIRONMENT_HELPER = (
    _INVENTORY_ROWS_HELPER
    + r"""
print(json.dumps(inventory_rows(metadata.distributions()), separators=(",", ":")))
"""
)


def get_environment_inventory(prefix):
    """Read installed distribution metadata using the target interpreter."""
    rows = json_command(
        [environment_python(prefix), "-I", "-c", _ENVIRONMENT_HELPER],
        f"Reading installed packages in {prefix}",
    )
    if not isinstance(rows, list):
        raise UpdaterError(f"Installed package inventory for {prefix} was not a list.")
    for row in rows:
        if (
            not isinstance(row, dict)
            or not all(
                isinstance(row.get(key), str)
                for key in (
                    "name",
                    "version",
                    "installer",
                    "metadata_path",
                    "location",
                    "direct_url",
                )
            )
            or not isinstance(row.get("requires"), list)
            or not all(isinstance(requirement, str) for requirement in row["requires"])
        ):
            raise UpdaterError(f"Malformed installed package metadata in {prefix}.")
    return rows


_USER_SITE_HELPER = (
    _INVENTORY_ROWS_HELPER
    + r"""
import os, site

path = site.getusersitepackages()
rows = inventory_rows(metadata.distributions(path=[path])) if os.path.isdir(path) else []
# site.check_enableusersite() answers False under -I; its remaining rule is
# that a process whose effective ids differ from its real ids has no user site.
enabled = not (
    (hasattr(os, "getuid") and os.geteuid() != os.getuid())
    or (hasattr(os, "getgid") and os.getegid() != os.getgid())
)
print(json.dumps({"enabled": enabled, "path": path, "rows": rows}))
"""
)


def get_user_site_inventory(prefix):
    """Read the user-site distributions the target interpreter would import.

    Python puts the user site (``~/.local/lib/pythonX.Y/site-packages``)
    ahead of an environment's own site-packages, so its packages are loaded
    by every environment of that Python version.  The updater never modifies
    the user site, but it must see those packages' requirements: a missing
    one is installed into the selected environment.  Returns an empty list
    when the interpreter would not import from the user site at all.
    """
    if os.environ.get("PYTHONNOUSERSITE"):
        return []
    report = json_command(
        [environment_python(prefix), "-I", "-c", _USER_SITE_HELPER],
        f"Reading user-site packages seen by {prefix}",
    )
    if (
        not isinstance(report, dict)
        or not isinstance(report.get("rows"), list)
        or not isinstance(report.get("path"), str)
    ):
        raise UpdaterError(f"User-site package inventory for {prefix} was malformed.")
    if not report.get("enabled"):
        return []
    rows = report["rows"]
    for row in rows:
        if (
            not isinstance(row, dict)
            or not all(
                isinstance(row.get(key), str)
                for key in (
                    "name",
                    "version",
                    "installer",
                    "metadata_path",
                    "location",
                    "direct_url",
                )
            )
            or not isinstance(row.get("requires"), list)
            or not all(isinstance(requirement, str) for requirement in row["requires"])
        ):
            raise UpdaterError(f"Malformed user-site package metadata for {prefix}.")
    return rows


def user_site_holders(prefix, inventory):
    """Return ``(foreign, shadowed)`` for the user-site packages ``prefix`` sees.

    ``foreign`` maps each user-site package the environment does not also
    hold to its row; ``shadowed`` names the environment packages a user-site
    copy hides at import time (the user site comes first on ``sys.path``).
    """
    foreign, shadowed = {}, []
    for row in get_user_site_inventory(prefix):
        normalized = canonicalize_name(row["name"])
        if normalized in inventory:
            shadowed.append(str(row["name"]))
        elif normalized not in foreign:
            foreign[normalized] = row
    return foreign, sorted(shadowed)


def _group_inventory(rows):
    grouped = {}
    for row in rows:
        if not isinstance(row, dict) or not row.get("name"):
            continue
        grouped.setdefault(canonicalize_name(row["name"]), []).append(row)
    return grouped


def index_inventory(rows, prefix):
    """Index inventory by normalized name and reject ambiguous metadata."""
    grouped = _group_inventory(rows)
    duplicates = {name: items for name, items in grouped.items() if len(items) != 1}
    if duplicates:
        raise UpdaterError(explain_duplicate_metadata(duplicates, prefix))
    return {name: items[0] for name, items in grouped.items()}


def file_sha256(path):
    """Return the SHA-256 hash object of a file, read in bounded chunks."""
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest


def _hash_field(digest):
    """Return a SHA-256 digest in RECORD's ``sha256=`` form."""
    return "sha256=" + base64.urlsafe_b64encode(digest).rstrip(b"=").decode()


def _file_hash_field(path):
    """Return a file's hash in RECORD's ``sha256=`` form, or None if unreadable."""
    try:
        return _hash_field(file_sha256(path).digest())
    except OSError:
        return None


def read_record(metadata_path):
    """Return the rows of a distribution's RECORD; raises OSError if unreadable."""
    try:
        with open(metadata_path / "RECORD", newline="", encoding="utf-8") as handle:
            return list(csv.reader(handle, strict=True))
    except (UnicodeError, csv.Error) as exc:
        raise UpdaterError(f"Malformed installed RECORD in {metadata_path}.") from exc


def _record_hashes(metadata_path, prefix_path):
    """Map the prefix-relative paths one RECORD hashes to their hash fields.

    Returns None without a readable RECORD.  Paths resolving outside the prefix
    are left out, so a RECORD cannot direct a read elsewhere.
    """
    try:
        rows = read_record(metadata_path)
    except OSError:
        return None
    hashes = {}
    for row in rows:
        if len(row) < 2 or not row[0] or not row[1].startswith("sha256="):
            continue
        target = (metadata_path.parent / Path(row[0])).resolve(strict=False)
        if _is_within(target, prefix_path):
            hashes[target.relative_to(prefix_path).as_posix()] = row[1]
    return hashes


def _is_noarch_python(record):
    noarch = record.get("noarch")
    if isinstance(noarch, dict):
        noarch = noarch.get("type")
    return noarch == "python" or record.get("package_type") == "noarch_python"


def _noarch_python_target(path, site_packages):
    """Map a noarch: python package path to where Conda installed it.

    Mirrors Conda's own link step: ``site-packages/`` goes to the environment's
    site-packages and ``python-scripts/`` to ``bin/``.
    """
    head, _, rest = path.partition("/")
    if head == "site-packages" and rest and site_packages:
        return f"{site_packages}/{rest}"
    if head == "python-scripts" and rest:
        return f"bin/{rest}"
    return path


def _conda_record_hashes(record, site_packages):
    """Map the prefix-relative files one Conda record hashes to hash fields.

    Conda hashes each file as packaged and, when it rewrites the file while
    installing (``file_mode``), again as installed in ``sha256_in_prefix``.
    Only the installed hash describes the file on disk, so a rewritten file
    without one is left out, as are links and files compiled at install time,
    which carry no hash.  A noarch: python record names its files by their
    paths inside the package, so each is mapped to where it was installed and
    kept only if the record's ``files`` list confirms that location.
    """
    installed_files = {
        path for path in record.get("files", []) if isinstance(path, str)
    }
    noarch_python = _is_noarch_python(record)
    paths_data = record.get("paths_data")
    entries = paths_data.get("paths") if isinstance(paths_data, dict) else None
    hashes = {}
    for entry in entries if isinstance(entries, list) else ():
        if not isinstance(entry, dict) or entry.get("path_type") == "softlink":
            continue
        relative = entry.get("_path")
        installed = entry.get("sha256_in_prefix")
        if installed is None and not entry.get("file_mode"):
            installed = entry.get("sha256")
        if not isinstance(relative, str) or not isinstance(installed, str):
            continue
        if noarch_python:
            relative = _noarch_python_target(relative, site_packages)
        posix_path = PurePosixPath(relative)
        if (
            relative not in installed_files
            or posix_path.is_absolute()
            or ".." in posix_path.parts
        ):
            continue
        with contextlib.suppress(ValueError):
            hashes[relative] = _hash_field(bytes.fromhex(installed))
    return hashes


def readable_conda_records(prefix):
    """Yield each readable conda-meta record of ``prefix`` as a dict, in order.

    An unreadable or malformed record is skipped, so it vouches for nothing.
    """
    for record_path in sorted((Path(prefix) / "conda-meta").glob("*.json")):
        try:
            record = json.loads(record_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(record, dict):
            yield record


def conda_metadata_hashes(prefix_path):
    """Map each Python metadata directory Conda installed to its record's hashes.

    Keys are prefix-relative directories such as
    ``lib/python3.13/site-packages/setuptools-80.10.2-py3.13.egg-info``.
    """
    ledgers = {}
    for record in readable_conda_records(prefix_path):
        directories = {
            PurePosixPath(raw_path).parent
            for raw_path in record.get("files", [])
            if isinstance(raw_path, str)
            and is_distribution_metadata(PurePosixPath(raw_path))
        }
        if not directories:
            continue
        # One site-packages is required to place noarch files; with none
        # placed, the record simply offers no evidence.
        site_dirs = {directory.parent.as_posix() for directory in directories}
        site_packages = site_dirs.pop() if len(site_dirs) == 1 else None
        hashes = _conda_record_hashes(record, site_packages)
        ledgers.update(
            dict.fromkeys((directory.as_posix() for directory in directories), hashes)
        )
    return ledgers


def _verify_hashed_file(root, relative, hash_field):
    """Check one hashed file: "matched", "changed", "missing" or None.

    None means the path resolves outside ``root`` and is not read at all.
    """
    target = root.joinpath(*PurePosixPath(relative).parts)
    if not _is_within(target, root):
        return None
    try:
        actual = _file_hash_field(target) if target.is_file() else None
    except OSError:
        actual = None
    if actual is None:
        return "missing"
    return "matched" if actual == hash_field else "changed"


class InstallLedgers:
    """Each installed copy's own ledger of its files and their SHA-256 hashes.

    pip keeps that ledger in the copy's RECORD and Conda in its conda-meta
    record.  A Conda egg-info copy has no RECORD at all, so judging copies by
    RECORD alone cannot tell it from a pip copy of the same package; that is
    what cloning or renaming an environment in which pip had replaced a Conda
    package leaves behind.  Conda's records are read only when first needed.
    """

    def __init__(self, prefix):
        self.prefix_path = Path(prefix).resolve(strict=False)
        self._conda = None

    def hashes(self, row):
        """Return (ledger name, {prefix-relative path: hash field}) for a copy.

        Conda's record judges a copy Conda installed.  pip's RECORD judges pip's
        copies, including one pip reinstalled into a Conda directory of the same
        name, because pip then rewrote its RECORD and INSTALLER.  (None, {})
        means the copy has no ledger to check.
        """
        metadata_path = Path(row.get("metadata_path") or "")
        if not row.get("metadata_path") or not _is_within(
            metadata_path, self.prefix_path
        ):
            return None, {}
        if row.get("installer") != "pip":
            if self._conda is None:
                self._conda = conda_metadata_hashes(self.prefix_path)
            relative = metadata_path.resolve(strict=False).relative_to(self.prefix_path)
            conda_hashes = self._conda.get(relative.as_posix())
            if conda_hashes is not None:
                return "Conda record", conda_hashes
        record_hashes = _record_hashes(metadata_path, self.prefix_path)
        return ("RECORD", record_hashes) if record_hashes is not None else (None, {})

    def evidence(self, row):
        """Compare one copy's ledger with the files on disk; None without one.

        The copy's own metadata directory is skipped: a RECORD cannot hash
        itself, and INSTALLER changes when another tool reinstalls in place.
        """
        source, hashes = self.hashes(row)
        if source is None:
            return None
        own = (
            Path(row["metadata_path"])
            .resolve(strict=False)
            .relative_to(self.prefix_path)
            .as_posix()
            + "/"
        )
        claims = {relative for relative in hashes if not relative.startswith(own)}
        counts = {"matched": 0, "changed": 0, "missing": 0}
        for relative in claims:
            outcome = _verify_hashed_file(self.prefix_path, relative, hashes[relative])
            if outcome:
                counts[outcome] += 1
        return {"source": source, "claims": claims, **counts}


def _duplicate_verdict(items, ledgers):
    """Return (evidence, current) for one package's metadata copies.

    ``evidence`` maps each copy with a ledger to its InstallLedgers.evidence.
    ``current`` is the one copy whose every hash matches the files on disk
    while every other copy has a mismatch, or None when the hashes do not
    single one out.  Version numbers and path overlap are never used: either
    copy may be the stale one.
    """
    evidence = {}
    for item in items:
        found = ledgers.evidence(item)
        if found is not None:
            evidence[item["metadata_path"]] = found
    current = [
        path
        for path, found in evidence.items()
        if found["matched"] and not found["changed"] and not found["missing"]
    ]
    stale = [
        path for path, found in evidence.items() if found["changed"] or found["missing"]
    ]
    decided = (
        len(evidence) == len(items)
        and len(current) == 1
        and len(stale) == len(items) - 1
    )
    return evidence, (current[0] if decided else None)


def _evidence_summary(found):
    """Summarize one copy's hash check for a copy that could not be judged."""
    if found is None:
        return "no RECORD or Conda record to check it against"
    counts = [
        f"{found[key]} {word}"
        for key, word in (
            ("matched", "matches" if found["matched"] == 1 else "match"),
            ("changed", "differs" if found["changed"] == 1 else "differ"),
            ("missing", "missing"),
        )
        if found[key]
    ]
    return f"{found['source']}: {', '.join(counts) or 'no file hashes to check'}"


def _stale_copy_lines(path, found, current_claims):
    """Describe one stale metadata copy and any files only it claims."""
    problems = found["changed"] + found["missing"]
    source = found["source"]
    problem_label = count_label(problems, f"{source} hash", f"{source} hashes")
    verb = "differs" if problems == 1 else "differ"
    lines = [f"    {path}  (stale: {problem_label} {verb})"]
    old_only = len(found["claims"] - current_claims)
    if old_only:
        lines += [
            f"      It also lists {count_label(old_only, 'file')} that the",
            "      current records do not claim. Moving this metadata does",
            "      not delete those files.",
        ]
    return lines


def explain_duplicate_metadata(duplicates, prefix):
    """Explain duplicate records and quarantine only demonstrably stale copies.

    An upgrade normally replaces a package's records; when that clean-up does
    not happen the old directory stays behind and the environment now claims two
    versions of one package at once.  The updater cannot tell which one an
    update is meant to replace, so it stops.
    """
    ledgers = InstallLedgers(prefix)
    lines = [
        "Two sets of records exist for the same package, so this environment",
        "cannot be updated safely -- there is no way to tell which copy an",
        "update is meant to replace.",
        "",
        "This is commonly left by an upgrade that did not finish cleaning up,",
        "or by cloning or renaming an environment in which pip had replaced a",
        "Conda package. Each copy is checked against its installer's own file",
        "hashes (pip's RECORD or Conda's record) before one is called stale.",
        "",
    ]
    removable = []
    for name, items in sorted(duplicates.items()):
        lines.append(f"  {name}:")
        evidence, current = _duplicate_verdict(items, ledgers)
        if current is None:
            lines += [
                f"    {item['metadata_path']}  "
                f"({_evidence_summary(evidence.get(item['metadata_path']))})"
                for item in sorted(
                    items, key=lambda row: row.get("metadata_path") or ""
                )
                if item.get("metadata_path")
            ]
            lines.append("    The hashes do not single out one current copy, so")
            lines.append(
                "    moving either one could break the package. Check by hand."
            )
            continue
        found = evidence[current]
        lines.append(f"    {current}  (all {found['source']} hashes match)")
        for path in sorted(evidence.keys() - {current}):
            lines += _stale_copy_lines(path, evidence[path], found["claims"])
            removable.append(path)
    if removable:
        lines += [
            "",
            "After reviewing this evidence, stale metadata can be moved aside",
            "manually; retain it under the following name so it can be restored:",
            "",
        ]
        lines += [f"  {path}{STALE_METADATA_SUFFIX}" for path in removable]
    return "\n".join(lines)


def _metadata_name(metadata_path):
    """Read a distribution Name field without importing the distribution."""
    try:
        with open(metadata_path, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.lower().startswith("name:"):
                    return line.split(":", 1)[1].strip()
                if not line.strip():
                    break
    except OSError:
        return None
    return None


def _metadata_directory_name(posix_path):
    """Return the distribution name encoded in a .dist-info/.egg-info path."""
    stem = re.sub(
        r"\.(dist|egg)-info$", "", posix_path.parent.name, flags=re.IGNORECASE
    )
    return re.split(r"-(?=\d)", stem, maxsplit=1)[0]


def is_distribution_metadata(posix_path):
    """Whether a record path is the metadata of a distribution pip can see.

    Only metadata directly in site-packages names a distribution; a copy such
    as setuptools/_vendor/tomli-*.dist-info is part of the vendoring package.
    """
    return (
        posix_path.as_posix()
        .lower()
        .endswith((".dist-info/metadata", ".egg-info/pkg-info"))
        and posix_path.parent.parent.name.lower() == "site-packages"
    )


def load_conda_ownership(prefix):
    """Return conda-owned distribution names, files, and record fingerprint.

    Distribution ownership comes from dist-info files in conda records rather
    than conda package names.  This correctly maps ``python-librt`` to the
    ``librt`` Python distribution and does not confuse the system ``tzdata``
    package with PyPI's unrelated same-named distribution.
    """
    prefix_path = Path(prefix).resolve(strict=False)
    meta_dir = prefix_path / "conda-meta"
    if not meta_dir.is_dir():
        raise UpdaterError(
            f"{prefix} is not a conda environment (conda-meta is missing)."
        )

    owned_paths = set()
    distribution_names = set()
    records = {}
    digest = hashlib.sha256()
    for record_path in sorted(meta_dir.glob("*.json")):
        if record_path.is_symlink() or not record_path.is_file():
            raise UpdaterError(f"Unsafe conda record {record_path}.")
        try:
            raw = record_path.read_bytes()
            record = json.loads(raw)
        # ValueError covers both malformed JSON and bytes that are not UTF-8.
        except (OSError, ValueError) as exc:
            raise UpdaterError(f"Invalid conda record {record_path}: {exc}") from exc
        if not isinstance(record, dict):
            raise UpdaterError(
                f"Invalid conda record {record_path}: not a JSON object."
            )
        digest.update(record_path.name.encode("utf-8"))
        digest.update(b"\0")
        digest.update(raw)
        files = record.get("files")
        if not isinstance(files, list) or not all(
            isinstance(path, str) and path for path in files
        ):
            raise UpdaterError(f"Invalid files list in conda record {record_path}.")
        for raw_path in files:
            posix_path = PurePosixPath(raw_path)
            if posix_path.is_absolute() or ".." in posix_path.parts:
                raise UpdaterError(
                    f"Unsafe path in conda record {record_path}: {raw_path}"
                )
            owned_paths.add(posix_path.as_posix())
            if is_distribution_metadata(posix_path):
                name = _metadata_name(
                    prefix_path / Path(*posix_path.parts)
                ) or _metadata_directory_name(posix_path)
                if name:
                    key = canonicalize_name(name)
                    if key in distribution_names:
                        records.pop(key, None)
                        continue
                    distribution_names.add(key)
                    records[key] = {
                        field: record.get(field)
                        for field in ("name", "version", "build", "channel", "subdir")
                    }
                    records[key]["metadata_path"] = str(
                        (prefix_path / posix_path).parent
                    )
    return {
        "distributions": distribution_names,
        "records": records,
        "paths": owned_paths,
        "records_digest": digest.hexdigest(),
    }


def ownership_problem(normalized, installed, ownership, prefix):
    """Return why pip must not replace this distribution, or None.

    ``installed`` is its inventory row, or None for a distribution that is not
    installed, which can only be refused as protected or Conda-owned.
    """
    if normalized in PROTECTED_BOOTSTRAP_PACKAGES or normalized in CONDA_RUNTIME:
        return "bootstrap tooling is protected"
    if normalized in ownership["distributions"]:
        return "owned by conda"
    if installed is None:
        return None
    if installed.get("installer") not in UPDATABLE_INSTALLERS:
        return f"installer is {installed.get('installer') or 'unknown'}"
    if not _is_within(installed.get("metadata_path", ""), prefix):
        return "outside the selected environment"
    if not str(installed.get("metadata_path", "")).endswith(".dist-info"):
        return "legacy package metadata has no supported wheel uninstall contract"
    legacy_scripts = Path(installed["metadata_path"]) / "scripts"
    if legacy_scripts.is_dir() or legacy_scripts.is_symlink():
        return "legacy script metadata can remove files outside its RECORD"
    direct = installed.get("direct_url")
    return "editable/direct-URL installs are not reproducible" if direct else None


def filter_outdated_packages(
    packages, inventory, conda_ownership, prefix, *, progress=None
):
    """Split pip's outdated list into eligible and excluded distributions."""
    inventory_by_name = index_inventory(inventory, prefix)
    eligible = {}
    excluded = []
    for package in packages:
        if not isinstance(package, dict) or not package.get("name"):
            continue
        name = str(package["name"])
        normalized = canonicalize_name(name)
        installed = inventory_by_name.get(normalized)
        reason = ownership_problem(normalized, installed, conda_ownership, prefix)
        if reason:
            pass
        elif installed is None:
            reason = "installed metadata is missing"
        elif not SAFE_PROJECT_NAME.fullmatch(name):
            reason = "invalid or unsafe project name"
        elif swap := build_change(
            installed.get("version") or "", package.get("latest_version") or ""
        ):
            try:
                compatible = _same_build_update(prefix, name, installed["version"])
            except UpdaterError as exc:
                excluded.append((name, f"could not check matching builds ({exc})"))
                continue
            if compatible:
                package = {**package, "latest_version": compatible}
            else:
                reason = swap

        if reason:
            excluded.append((name, reason))
        else:
            eligible[normalized] = package_entry(name, package)
    # pip list omits beta-only dependencies even when a beta is installed.
    listed = {canonicalize_name(name) for name, _ in excluded} | eligible.keys()
    for key, row in inventory_by_name.items():
        if key in listed or not _on_prerelease(row["version"]):
            continue
        name = row["name"]
        if not SAFE_PROJECT_NAME.fullmatch(name) or ownership_problem(
            key, row, conda_ownership, prefix
        ):
            continue
        try:
            candidate = _same_build_update(prefix, name, row["version"], preview=True)
        except UpdaterError as exc:
            excluded.append((name, f"could not check prereleases ({exc})"))
            continue
        if candidate:
            eligible[key] = {
                "name": name,
                "version": row["version"],
                "latest_version": candidate,
            }
    foreign, _shadowed = user_site_holders(prefix, inventory_by_name)
    holds = get_cached_holds(prefix)
    settled = _settled_holds(
        eligible, holds, imported_versions(inventory_by_name, foreign)
    )
    if settled and progress is not None:
        progress.update(phase="Checking for compatible intermediate releases")
        progress.tick()
        try:
            upgrades = _recheck_holds(
                prefix, inventory_by_name, foreign, eligible, holds, settled, progress
            )
        except UpdaterError as exc:
            if not eligible.keys() - settled.keys():
                raise
            progress.warning = (
                f"Could not recheck saved holds. Keeping them for this scan. {exc}"
            )
        else:
            for name in upgrades:
                settled.pop(name, None)
    for normalized, cappers in settled.items():
        hold = holds[normalized]
        if hold.get("files"):
            wheels = sorted(
                {
                    pair[0]
                    for pair in hold.get("refused", [])
                    if isinstance(pair, list)
                    and len(pair) == 2
                    and isinstance(pair[0], str)
                }
            )
            conflict = " and ".join([*(w for w in wheels if w != normalized), cappers])
            reason = "shares files with " + conflict
        else:
            # Cyclic pins can list the same dependents twice. Prefer the
            # packages outside the held group that prevent it from moving.
            external = [
                name
                for name in cappers.split(", ")
                if canonicalize_name(name) not in settled
            ]
            reason = "held back by " + (", ".join(external) or cappers)
        excluded.append((eligible.pop(normalized)["name"], reason))
    offered = _by_name(eligible.values())
    return offered, excluded


def _recheck_holds(prefix, inventory, foreign, eligible, holds, settled, progress):
    """
    A patch release can appear below an unchanged latest version. Check the
    ranges together, without running repairs or writing plans from a scan.
    """
    installed = InstalledRequirements.load(
        inventory, marker_environment(prefix), foreign
    )
    targets = {
        key: (item["name"], item["latest_version"]) for key, item in eligible.items()
    }
    for name in installed.exposure(targets):
        del targets[name]
    if not targets.keys() & settled.keys():
        return set()
    refused = {}
    for name in settled:
        pairs = holds[name].get("refused")
        if not isinstance(pairs, list):
            continue
        for pair in pairs:
            if (
                isinstance(pair, list)
                and len(pair) == 2
                and all(isinstance(part, str) for part in pair)
                and SAFE_PROJECT_NAME.fullmatch(pair[0])
                and SAFE_VERSION.fullmatch(pair[1])
            ):
                refused[tuple(pair)] = (holds[name].get("cappers", {}), set())
    installed = dataclasses.replace(installed, refused=refused)
    try:
        report = _solve(
            prefix,
            (targets, [], (), (), (), ()),
            installed,
            StreamHooks(on_start=progress.watch, on_tick=progress.tick),
            uv_resolver(prefix),
        )
    except UnsolvableError:
        # Only a successful resolution justifies lifting a saved hold.
        return set()
    from packaging.version import Version

    return {
        name
        for name, version in _report_versions(report)
        if name in targets and Version(version) > Version(inventory[name]["version"])
    }


def imported_versions(inventory, foreign):
    """Map every distribution the interpreter imports to its version.

    ``inventory`` holds the environment's rows, ``foreign`` the user-site rows
    the environment does not also hold (see user_site_holders); both cap
    packages, so a hold is checked and fingerprinted against both.
    """
    return {
        normalized: str(row.get("version") or "")
        for rows in (foreign, inventory)
        for normalized, row in rows.items()
    }


def _installed_version(versions, name):
    """Return the version of ``name`` in ``versions`` as text, "" when absent."""
    return versions.get(canonicalize_name(str(name)), "")


def _hold_cappers(hold, package, versions):
    """Return the packages a recorded hold depends on, or None once it lapsed.

    A hold is trusted only while nothing that produced it has moved: the held
    package's newest release and installed version are unchanged, and every
    capping package is still installed at the recorded version.  ``versions``
    maps every distribution the interpreter imports, user site included, to
    its version: a capper may live in the user site.  A cap that could not be
    named depends on the whole environment, which must be exactly as planned,
    so every imported package then counts as a capper.
    """
    installed = _installed_version(versions, package["name"])
    if (
        not isinstance(hold, dict)
        or hold.get("latest") != package["latest_version"]
        or hold.get("installed") != installed
    ):
        return None
    cappers = hold.get("cappers")
    if isinstance(cappers, dict) and cappers:
        named = {canonicalize_name(str(name)): str(v) for name, v in cappers.items()}
        unchanged = all(
            _installed_version(versions, name) == version
            for name, version in named.items()
        )
        return set(named) if unchanged else None
    fingerprint = hold.get("environment")
    if fingerprint and fingerprint == inventory_fingerprint(versions):
        return set(versions)
    return None


def _settled_holds(eligible, holds, versions):
    """
    Return the holds that still apply, keyed by normalized package name.

    A joint retry needs both packages in the picker. Hiding an untried
    capper would pin it during every retry, even with Update All selected.
    """
    pending = {}
    retry = set()
    for normalized, package in eligible.items():
        hold = holds.get(normalized)
        cappers = _hold_cappers(hold, package, versions)
        if cappers is None:
            continue
        tried = hold.get("tried")
        tried = (
            {canonicalize_name(str(name)) for name in tried}
            if isinstance(tried, list)
            else set()
        )
        movable = (cappers & eligible.keys()) - {normalized}
        pending[normalized] = (movable, hold.get("cappers"))
        retry.update(movable - tried)
    for name in retry:
        pending.pop(name, None)
    changed = True
    while changed:
        changed = False
        for normalized, (movable, _) in list(pending.items()):
            if not movable <= pending.keys():
                del pending[normalized]
                changed = True
    return {
        normalized: (
            ", ".join(sorted(named))
            if isinstance(named, dict) and named
            else "installed package requirements"
        )
        for normalized, (_, named) in pending.items()
    }


def scan_outdated_packages(prefix, *, report_exclusions=False, progress=None):
    """Scan reproducibly updatable packages with live, truthful telemetry."""
    progress = progress or PackageScanProgress()
    success = False
    eligible = []
    excluded = []
    try:
        progress.update(phase="Reading installed package metadata")
        progress.tick()
        inventory = get_environment_inventory(prefix)
        progress.update(scope=len(inventory))
        progress.update(phase="Querying configured package indexes")
        progress.tick()
        result = stream_command(
            pip_command(prefix)
            + [
                "list",
                "--outdated",
                "--format=json",
                "--disable-pip-version-check",
                # Must match the resolver and downloader, which install
                # verified wheels only; otherwise a source-only release is
                # listed as outdated on every run and never installs.
                "--only-binary=:all:",
            ],
            timeout=300,
            merge_stderr=False,
            hooks=StreamHooks(on_start=progress.watch, on_tick=progress.tick),
        )
        if result.returncode != 0:
            raise command_failure(f"Checking outdated packages in {prefix}", result)
        packages = parse_json_output(
            result.stdout, f"checking outdated packages in {prefix}"
        )
        if not isinstance(packages, list):
            raise UpdaterError(
                f"Outdated package response for {prefix} was not a list."
            )
        progress.update(phase="Checking package ownership and safety")
        progress.tick()
        ownership = load_conda_ownership(prefix)
        eligible, excluded = filter_outdated_packages(
            packages, inventory, ownership, prefix, progress=progress
        )
        progress.update(phase="Checking Conda for Python package updates")
        progress.tick()
        conda_reason = "Conda kept"
        try:
            offers = _conda_offers(
                prefix, index_inventory(inventory, prefix), ownership, progress
            )
        except UpdaterError as exc:
            if not eligible:
                raise
            offers = []
            conda_reason = "Conda scan failed"
            progress.warning = (
                f"{progress.warning} Conda scan failed. Only pip updates are available. {exc}"
            ).strip()
        managed = {canonicalize_name(row["name"]) for row in offers}
        versions = {
            row["name"]: row.get("latest_version")
            for row in packages
            if isinstance(row, dict) and row.get("name")
        }
        remaining = []
        for name, reason in excluded:
            key = canonicalize_name(name)
            if key in managed:
                continue
            if key in ownership["distributions"] and key not in CONDA_RUNTIME:
                reason = conda_reason
                if reason == "Conda kept" and key in ownership["records"]:
                    current = ownership["records"][key]["version"]
                    if key in progress.conda_changes:
                        reason = "Conda needs other changes"
                    name = f"{name} {current} (pip lists {versions.get(name, '?')})"
            remaining.append((name, reason))
        excluded = remaining
        eligible = _by_name(eligible + offers)
        progress.update(found=len(eligible))
        success = True
    finally:
        progress.finish(success)
    if progress.warning and progress.render:
        announce("!", progress.warning)
    if progress.conda_hold and progress.render:
        announce("INFO", "Conda found no joint update plan for this environment.")
    if report_exclusions and excluded:
        print_excluded_packages(excluded)
    return eligible


def print_excluded_packages(excluded):
    """Explain intentionally skipped packages without treating them as errors."""
    labels = (
        ("Conda scan failed", "Conda scan failed", "warn"),
        ("Conda kept", "Kept at the installed Conda version", "info"),
        (
            "Conda needs other changes",
            "Kept to avoid incompatible Conda changes",
            "info",
        ),
        ("owned by conda", "Managed by Conda", "info"),
        ("bootstrap tooling is protected", "Protected tools", "info"),
        ("held back by ", "Kept for compatibility", "info"),
        ("shares files with ", "Kept to protect shared files", "info"),
    )
    groups = {key: [] for key, _, _ in labels}
    other = []
    for name, reason in excluded:
        key = next((key for key in groups if reason.startswith(key)), None)
        if key is None:
            other.append((name, reason))
        else:
            groups[key].append((name, reason.removeprefix(key)))
    for key, label, role in labels:
        if not groups[key]:
            continue
        by_owner = {}
        for name, owner in sorted(groups[key]):
            by_owner.setdefault(owner, []).append(name)
        print_labeled(f"{label} ({len(groups[key])})", "", role=role)
        pad = min(22, max(map(len, by_owner)))
        for owner, names in sorted(by_owner.items()):
            if key == "shares files with ":
                print_labeled("  " + ", ".join(names), f"({owner})", role="strong")
            elif owner:
                print_labeled(
                    f"  With {owner:<{pad}}", "  " + ", ".join(names), role="strong"
                )
            else:
                print_labeled("", " " + ", ".join(names))
    for name, reason in sorted(other):
        if "is a different build than the installed" in reason:
            print_labeled(f"Kept {name}:", reason, role="info")
        else:
            print_labeled(f"{name}:", f"skipped for safety ({reason})")


def get_outdated_packages(env_key, prefix, *, refresh=False):
    """Get eligible outdated packages, using cache unless refresh=True."""
    if not refresh:
        cached = get_cached_packages(env_key)
        if cached is not None:
            return cached, True

    packages = scan_outdated_packages(prefix, report_exclusions=True)
    set_cached_packages(env_key, packages)
    return packages, False


def package_signature(packages):
    return sorted(
        (
            str(pkg.get("name", "")).lower(),
            str(pkg.get("version", "")),
            str(pkg.get("latest_version", "")),
        )
        for pkg in packages
        if isinstance(pkg, dict)
    )


def refresh_packages_background(env_key, prefix, package_state, progress):
    """Background refresh: rescan env, update cache, and mark if list changed."""
    try:
        fresh_packages = scan_outdated_packages(prefix, progress=progress)
        set_cached_packages(env_key, fresh_packages)
    # A thread boundary must publish every failure, or the selector would wait
    # on a scan that never reports back.
    except Exception as exc:  # noqa: BLE001  # pylint: disable=broad-exception-caught
        with package_state["lock"]:
            package_state["scan_in_progress"] = False
            package_state["scan_done"] = True
            package_state["scan_error"] = str(exc) or exc.__class__.__name__
        return

    with package_state["lock"]:
        old_signature = package_signature(package_state["packages"])
        new_signature = package_signature(fresh_packages)
        package_state["packages"] = fresh_packages
        package_state["scan_in_progress"] = False
        package_state["scan_done"] = True
        package_state["scan_error"] = None
        package_state["cache_mismatch"] = old_signature != new_signature


def wait_for_background_scan(thread, progress, stream=None):
    """Join a live refresh without ever leaving the terminal on a static line."""
    if thread is None or not thread.is_alive():
        return False
    stream = stream if stream is not None else sys.stdout
    progress.redirect(stream)
    print("\nFinishing the live package scan...", file=stream, flush=True)
    while thread.is_alive():
        progress.paint()
        thread.join(timeout=PackageScanProgress.REFRESH_INTERVAL)
    progress.end_display()
    return True


def _init_curses_colors():
    """Hide the cursor; return the hint and success color attributes.

    Both are 0 when the terminal has no colors.
    """
    with contextlib.suppress(curses.error):
        curses.curs_set(0)
    try:
        curses.use_default_colors()
        curses.init_pair(2, curses.COLOR_CYAN, -1)
        curses.init_pair(3, curses.COLOR_GREEN, -1)
        return curses.color_pair(2), curses.color_pair(3) | curses.A_BOLD
    except curses.error:
        return 0, 0


def _screen_text(window, row, column, text, width, attr=0):
    """Clip curses writes, including resizes between measuring and drawing."""
    height, columns = window.getmaxyx()
    if row < 0 or row >= height or column < 0 or column >= columns - 1:
        return
    with contextlib.suppress(curses.error):
        window.addnstr(row, column, text, min(width, columns - column - 1), attr)


class ListCursor:
    """Cursor row and scroll offset of a vertically scrolling curses list."""

    def __init__(self):
        self.cursor = 0
        self.scroll = 0

    def follow(self, visible):
        """Scroll just far enough that the cursor row is on screen."""
        if self.cursor < self.scroll:
            self.scroll = self.cursor
        elif self.cursor >= self.scroll + visible:
            self.scroll = self.cursor - visible + 1

    def navigate(self, key, total, visible):
        """Apply a movement key; return False for any other key."""
        if key in (curses.KEY_UP, ord("k")):
            self.cursor = max(0, self.cursor - 1)
        elif key in (curses.KEY_DOWN, ord("j")):
            self.cursor = min(total - 1, self.cursor + 1)
        elif key == curses.KEY_HOME:
            self.cursor = 0
        elif key == curses.KEY_END:
            self.cursor = total - 1
        elif key == curses.KEY_PPAGE:
            self.cursor = max(0, self.cursor - visible)
        elif key == curses.KEY_NPAGE:
            self.cursor = min(total - 1, self.cursor + visible)
        else:
            return False
        return True


def _read_selector_state(package_state):
    with package_state["lock"]:
        state = {
            key: package_state[key]
            for key in (
                "scan_in_progress",
                "scan_done",
                "scan_error",
                "cache_mismatch",
                "started_from_cache",
            )
        }
        state["packages"] = list(package_state["packages"])
        state["scan_progress"] = package_state.get("scan_progress")
    return state


def _scan_status(state, width):
    """Return the selector's one-line report on the live background scan."""
    from_cache_done = state["started_from_cache"] and state["scan_done"]
    if state["scan_error"]:
        return f" Live refresh failed: {state['scan_error']}"
    if state["scan_in_progress"] and state["scan_progress"] is not None:
        return state["scan_progress"].compact_status(width)
    if from_cache_done and state["cache_mismatch"]:
        return " Live scan updated this list (cache was stale)."
    if from_cache_done:
        return " Live scan confirmed cached results."
    return " "


def _all_selected(packages, selected):
    return bool(packages) and all(pkg["name"].lower() in selected for pkg in packages)


def _package_row(idx, packages, selected):
    """Render the update-all row, a package, or the Continue button."""
    if idx == 0:
        mark = "[x]" if _all_selected(packages, selected) else "[ ]"
        return f"  {mark}  ** UPDATE ALL **"
    if idx <= len(packages):
        pkg = packages[idx - 1]
        mark = "[x]" if pkg["name"].lower() in selected else "[ ]"
        return (
            f"  {mark}  {pkg['name']:<40} {pkg['version']:>12} "
            f"-> {pkg['latest_version']}"
            + ("  [Conda]" if pkg.get("conda") or pkg.get("managed") else "")
        )
    selected_count = sum(1 for pkg in packages if pkg["name"].lower() in selected)
    return f"  >>> CONTINUE ({selected_count} selected) <<<"


def _toggled(cursor, packages, selected):
    """Return the selection after toggling the row under the cursor."""
    if cursor == 0:
        if _all_selected(packages, selected):
            return set()
        return {pkg["name"].lower() for pkg in packages}
    if 1 <= cursor <= len(packages):
        return selected ^ {packages[cursor - 1]["name"].lower()}
    return selected


class _PackageSelector:
    """Curses package checklist whose list a background scan may replace."""

    LIST_TOP = 4

    def __init__(self, stdscr, package_state, allow_back):
        self.stdscr = stdscr
        self.package_state = package_state
        self.allow_back = allow_back
        self.hint_attr = _init_curses_colors()[0]
        self.selected = set()
        self.nav = ListCursor()

    def run(self):
        """
        Return chosen names, QUIT, or BACK_TO_ENV.

        Return [] when the user continues without selecting packages or a
        completed live scan leaves nothing to choose.
        """
        self.stdscr.timeout(150)
        while True:
            state, visible = self.draw()
            if state["scan_done"] and not state["packages"]:
                return []
            key = self.stdscr.getch()
            if key == -1:
                continue
            result = self.handle_key(key, state["packages"], visible)
            if result is not None:
                return result

    def draw(self):
        """Paint one frame; return the state drawn and the visible row count."""
        state = _read_selector_state(self.package_state)
        packages = state["packages"]
        self.selected &= {pkg["name"].lower() for pkg in packages}
        total = len(packages) + 2  # Update all and Continue bookend the packages.
        self.nav.cursor = min(self.nav.cursor, total - 1)

        # erase(), not clear(): clear() forces a full repaint on every refresh,
        # which flickers at this loop's 150 ms redraw rate.
        self.stdscr.erase()
        height, width = self.stdscr.getmaxyx()
        safe_w = max(1, width - 1)
        self._draw_header(len(packages), _scan_status(state, safe_w), safe_w)

        # Reserve space for a blank row and the Continue button.
        visible = max(height - self.LIST_TOP - 2, 1)
        self.nav.follow(visible)
        for offset in range(min(visible, total - self.nav.scroll)):
            idx = self.nav.scroll + offset
            line = _package_row(idx, packages, self.selected)
            attr = curses.A_REVERSE if idx == self.nav.cursor else 0
            _screen_text(
                self.stdscr, self.LIST_TOP + offset, 0, line.ljust(safe_w), safe_w, attr
            )
        self.stdscr.refresh()
        return state, visible

    def _draw_header(self, package_count, status, safe_w):
        _screen_text(
            self.stdscr,
            0,
            0,
            f" {count_label(package_count, 'package')} eligible for update",
            safe_w,
            curses.A_BOLD,
        )
        help_line = " [SPACE] Toggle  [a] All  [n] None  [ENTER] Continue"
        if self.allow_back:
            help_line += "  [b] Back"
        help_line += "  [q] Quit"
        _screen_text(self.stdscr, 1, 0, help_line, safe_w, self.hint_attr)
        _screen_text(self.stdscr, 2, 0, status.ljust(safe_w), safe_w, self.hint_attr)
        _screen_text(self.stdscr, 3, 0, "-" * safe_w, safe_w)

    def handle_key(self, key, packages, visible):
        """Apply one key; return the selector's result, or None to continue."""
        if key in (ord("q"), 27):
            return QUIT
        if self.allow_back and key == ord("b"):
            return BACK_TO_ENV
        if self.nav.navigate(key, len(packages) + 2, visible):
            return None
        enter = key in (10, 13, curses.KEY_ENTER)
        if enter and self.nav.cursor == len(packages) + 1:
            return [
                pkg["name"] for pkg in packages if pkg["name"].lower() in self.selected
            ]
        if enter or key == ord(" "):
            self.selected = _toggled(self.nav.cursor, packages, self.selected)
        elif key == ord("a"):
            self.selected = {pkg["name"].lower() for pkg in packages}
        elif key == ord("n"):
            self.selected = set()
        return None


def interactive_select(stdscr, package_state, allow_back=False):
    return _PackageSelector(stdscr, package_state, allow_back).run()


def interactive_select_env(stdscr, env_names, up_to_date=frozenset()):
    """Curses-based selector for conda environment names.

    Environments in ``up_to_date`` were left with no offered update waiting
    earlier in this run, and are shown in green with an [ok] label.
    """
    colors = _init_curses_colors()
    nav = ListCursor()
    list_top = 3
    while True:
        stdscr.erase()
        height, safe_w = stdscr.getmaxyx()
        safe_w = max(1, safe_w - 1)
        _screen_text(stdscr, 0, 0, " Select a conda environment", safe_w, curses.A_BOLD)
        _screen_text(
            stdscr, 1, 0, " [UP/DOWN] Move  [ENTER] Select  [q] Quit", safe_w, colors[0]
        )
        _screen_text(stdscr, 2, 0, "-" * safe_w, safe_w)
        visible = max(height - list_top, 1)
        nav.follow(visible)
        for offset, name in enumerate(env_names[nav.scroll : nav.scroll + visible]):
            attr = curses.A_REVERSE if nav.scroll + offset == nav.cursor else 0
            line = f"  {name}"
            if name in up_to_date:
                line += " [ok]"
                attr |= colors[1]
            _screen_text(stdscr, list_top + offset, 0, line.ljust(safe_w), safe_w, attr)
        stdscr.refresh()
        key = stdscr.getch()
        if key in (ord("q"), 27):
            return None
        if key in (10, 13, curses.KEY_ENTER):
            return env_names[nav.cursor]
        nav.navigate(key, len(env_names), visible)


def environment_labels(env_paths, root_prefix):
    """Map each selectable name to an environment prefix.

    "base" is reserved for Conda's root prefix, and a basename shared by
    several registered environments is ambiguous.  In both cases the short
    name is withheld so selection can only happen through the exact prefix;
    giving it to whichever environment Conda happened to list first would
    silently pick one of them.
    """
    resolved = []
    for raw_path in env_paths:
        if not raw_path:
            continue
        prefix = str(Path(raw_path).resolve())
        if prefix not in resolved:
            resolved.append(prefix)
    others = [prefix for prefix in resolved if prefix != root_prefix]
    basename_counts = {}
    for prefix in others:
        name = Path(prefix).name
        basename_counts[name] = basename_counts.get(name, 0) + 1

    labels = {"base": root_prefix}
    for prefix in others:
        name = Path(prefix).name
        if name == "base" or basename_counts[name] > 1:
            labels[prefix] = prefix
        else:
            labels[name] = prefix
    return labels


def get_known_environments():
    """Return display-name-to-prefix mapping and Conda's root prefix."""
    conda = conda_executable()
    info = json_command([conda, "info", "--json"], "Reading conda information")
    raw_root_prefix = info.get("root_prefix") or info.get("default_prefix")
    if not raw_root_prefix:
        raise UpdaterError("Conda did not report a root prefix.")
    root_prefix = str(Path(raw_root_prefix).resolve())
    env_paths = json_command(
        [conda, "env", "list", "--json"], "Listing conda environments"
    ).get("envs", [])
    return environment_labels(env_paths, root_prefix), root_prefix


def activate_environment(prefix, root_prefix):
    """Activate a target through Conda's hook and adopt its environment.

    Activation normally changes the calling shell, which a child Python process
    cannot do. A clean Bash child instead sources Conda's own hook, activates the
    exact prefix, and returns the resulting environment, which this process and
    its children then adopt without touching the user's shell.
    """
    prefix = str(Path(prefix).resolve())
    root = Path(root_prefix).resolve()
    conda_hook = root / "etc" / "profile.d" / "conda.sh"
    if not conda_hook.is_file() or not _is_within(conda_hook, root):
        raise UpdaterError(f"Conda activation hook was not found at {conda_hook}.")

    startup_path = PROCESS_START_ENVIRONMENT.get("PATH", os.defpath)
    bash = shutil.which("bash", path=startup_path)
    if not bash:
        raise UpdaterError(
            "Bash is required to activate the selected Conda environment."
        )

    target_python = environment_python(prefix)
    environment_helper = (
        "import json,os; "
        "print(json.dumps(dict(os.environ),ensure_ascii=True,separators=(',',':')))"
    )
    activation_script = 'source "$1" && conda activate "$2" && exec "$3" -I -c "$4"'
    result = run_checked(
        [
            bash,
            "-c",
            activation_script,
            "pip-updater-activation",
            str(conda_hook),
            prefix,
            target_python,
            environment_helper,
        ],
        f"Activating Conda environment {prefix}",
        timeout=60,
        env={
            **PROCESS_START_ENVIRONMENT,
            "CONDA_PREFIX_DATA_INTEROPERABILITY": "false",
        },
    )
    activated = parse_json_output(
        result.stdout, f"activating Conda environment {prefix}"
    )
    if not isinstance(activated, dict) or not all(
        isinstance(key, str) and isinstance(value, str)
        for key, value in activated.items()
    ):
        raise UpdaterError(
            f"Conda activation for {prefix} returned an invalid environment."
        )

    activated_prefix = activated.get("CONDA_PREFIX")
    if not activated_prefix or str(Path(activated_prefix).resolve()) != prefix:
        raise UpdaterError(
            f"Conda activated {activated_prefix or '<nothing>'} instead of {prefix}."
        )
    activated_python = shutil.which("python", path=activated.get("PATH", ""))
    if (
        not activated_python
        or Path(activated_python).resolve() != Path(target_python).resolve()
    ):
        raise UpdaterError(
            f"Conda activation for {prefix} did not select its Python interpreter."
        )

    os.environ.clear()
    os.environ.update(activated)


def resolve_environment(requested, environments):
    """Resolve an environment name or exact prefix without basename ambiguity."""
    if requested in environments:
        return requested, environments[requested]
    if requested:
        resolved = str(Path(requested).expanduser().resolve())
        matches = [
            (name, prefix)
            for name, prefix in environments.items()
            if prefix == resolved
        ]
        if len(matches) == 1:
            return matches[0]
    available = ", ".join(sorted(environments))
    raise UpdaterError(
        f"Conda environment '{requested}' was not found. Available: {available}"
    )


def conda_doctor(prefix, checks, action):
    command = [conda_executable(), "doctor", "-p", str(prefix), *checks]
    return run_checked(command, action, timeout=300).stdout


def doctor_snapshot(prefix):
    """Return a normalized Conda health report for mutation-sensitive checks."""
    report = conda_doctor(
        prefix,
        ["altered-files", "missing-files", "consistency"],
        f"Running conda doctor for {prefix}",
    )
    lines = []
    for line in report.splitlines():
        if line.startswith("Environment Health Report for:"):
            lines.append("Environment Health Report")
        else:
            lines.append(line.rstrip())
    return "\n".join(lines).strip()


PIP_CONFLICT_PATTERN = re.compile(
    r"^(?P<holder>\S+) (?P<holder_version>\S+) has requirement (?P<requirement>\S+), "
    # The version is non-greedy so the sentence-ending period is not absorbed.
    r"but you have (?P<installed>\S+) (?P<installed_version>\S+?)\.?$"
)


def pip_check_report(prefix):
    """Return the set of currently broken pip requirements.

    This reports instead of raising.  A pre-existing version conflict between
    two pip packages is exactly the problem this updater exists to repair, so
    refusing to start on one would make the tool useless precisely when it is
    needed.  Callers compare against a recorded baseline so the updater can
    still guarantee it never makes dependency health worse.
    """
    result = run_command(
        pip_command(prefix) + ["check", "--disable-pip-version-check"],
        capture_output=True,
        timeout=300,
    )
    if result.returncode == 0:
        return set()
    if result.returncode != 1:
        raise command_failure(f"Checking installed packages in {prefix}", result)
    conflicts = {
        line.strip()
        for line in (result.stdout or "").splitlines()
        if line.strip() and not line.strip().lower().startswith("no broken")
    }
    if not conflicts:
        # A non-zero exit with nothing parseable is a real tool failure.
        raise command_failure(f"Checking installed packages in {prefix}", result)
    return conflicts


def describe_pip_conflict(line):
    """Rewrite one raw `pip check` line into plain language."""
    match = PIP_CONFLICT_PATTERN.match(line.strip())
    if not match:
        return line.strip()
    return (
        f"{match['holder']} {match['holder_version']} needs "
        f"{match['requirement']}, but {match['installed']} "
        f"{match['installed_version']} is installed"
    )


def print_existing_conflicts(conflicts):
    """Explain pre-existing dependency conflicts without blocking the run."""
    print()
    announce(
        "!",
        f"{count_label(len(conflicts), 'package conflict')} already existed "
        "here before the updater started:",
    )
    for line in sorted(conflicts):
        print(f"      {describe_pip_conflict(line)}")
    print(
        "\n    The plan may include upgrades, downgrades or removal of unused packages."
    )


def print_user_site_shadowing(prefix, inventory):
    """Name the environment packages a user-site copy hides at import time."""
    _foreign, shadowed = user_site_holders(prefix, inventory)
    if shadowed:
        announce(
            "!",
            "User-site copies hide this environment's own "
            + ", ".join(shadowed)
            + " at import time (Python loads ~/.local first); the updater "
            "leaves the user site alone.",
        )


def print_conda_inconsistencies(issues):
    """Report Conda's dependency complaints without stopping the run."""
    if not issues:
        return
    total = sum(len(found) for found in issues.values())
    print()
    announce(
        "!",
        "Conda reports "
        f"{count_label(total, 'dependency mismatch', 'dependency mismatches')} "
        "in this environment:",
    )
    for package in sorted(issues):
        for sentence in issues[package]:
            print(
                textwrap.fill(
                    sentence,
                    width=74,
                    initial_indent="      ",
                    subsequent_indent="        ",
                    break_on_hyphens=False,
                    break_long_words=False,
                )
            )
    print("\n    The updater checks for new conflicts after each change.")


# Every check `conda doctor` runs prints one headline containing its own
# subject word, so the word identifies which check spoke.
DOCTOR_CHECK_KEYWORDS = (
    ("altered", "altered-files"),
    ("missing", "missing-files"),
    ("consistent", "consistency"),
)
DOCTOR_PASS = "\u2705"
DOCTOR_FAIL = "\u274c"


def doctor_sections(snapshot):
    """Split a `conda doctor` report into one entry per check it ran.

    Which check failed decides everything that follows, and the checks are not
    interchangeable: altered or missing files mean Conda's own files are
    already damaged and only Conda can put them back, while an inconsistency is
    a statement about dependency metadata with no damaged file anywhere.
    """
    sections = []
    for raw_line in snapshot.splitlines():
        line = raw_line.strip()
        if line.startswith((DOCTOR_PASS, DOCTOR_FAIL)):
            kind = next(
                (k for word, k in DOCTOR_CHECK_KEYWORDS if word in line.lower()), None
            )
            sections.append(
                {"failed": line.startswith(DOCTOR_FAIL), "kind": kind, "detail": []}
            )
        elif sections and line:
            sections[-1]["detail"].append(line)
    return sections


def parse_consistency_detail(text):
    """Read the verbose consistency report into per-package complaints.

    The report is a small two-level listing: a package name, then the
    requirements it is missing or that are met by the wrong version.  Anything
    outside that shape is skipped rather than guessed at, so an unfamiliar
    report yields nothing and the caller falls back to Conda's own words.
    """
    issues = {}
    package = None
    bucket = None
    expected = None
    for raw_line in text.splitlines():
        body = raw_line.strip()
        if not body or body.startswith(
            (DOCTOR_PASS, DOCTOR_FAIL, "Environment Health")
        ):
            continue
        indent = len(raw_line) - len(raw_line.lstrip())
        if indent == 0:
            package = body[:-1] if body.endswith(":") else None
            bucket = None
            if package:
                issues.setdefault(package, [])
        elif package is None:
            continue
        elif body.endswith(":") and not body.startswith("- "):
            bucket = body[:-1]
        elif body.startswith("- ") and bucket == "missing":
            issues[package].append({"kind": "missing", "spec": body[2:]})
        elif body.startswith("- expected:"):
            expected = body.split(":", 1)[1].strip()
        elif body.startswith("installed:") and expected:
            issues[package].append(
                {
                    "kind": "inconsistent",
                    "spec": expected,
                    "installed": body.split(":", 1)[1].strip(),
                }
            )
            expected = None
    return {name: found for name, found in issues.items() if found}


def describe_consistency_issue(package, issue, installed):
    """Turn one Conda dependency complaint into a sentence."""
    if issue["kind"] == "inconsistent":
        return f"{package} needs {issue['spec']}, but {issue['installed']} is installed"
    name = canonicalize_name(requirement_name(issue["spec"]))
    version = installed.get(name)
    if version:
        # Conda only sees what Conda installed, so a requirement satisfied by
        # pip reads to it as absent.  Saying so is the difference between a
        # description of a normal environment and a false alarm.
        return (
            f"{package} needs {issue['spec']}, which Conda did not install "
            f"({name} {version} is here, installed by pip itself)"
        )
    return f"{package} needs {issue['spec']}, which is not installed at all"


def conda_consistency_issues(prefix):
    """Name the packages behind a bare "the environment is not consistent".

    The summary report states only that it is inconsistent, which names nobody
    and leaves nothing to act on.  The verbose form lists every package and
    what it wants, and costs well under a second because it reads metadata and
    hashes no files.
    """
    issues = parse_consistency_detail(
        conda_doctor(
            prefix,
            ["consistency", "--verbose"],
            f"Reading dependency details for {prefix}",
        )
    )
    if not issues:
        return {}
    installed = {}
    with contextlib.suppress(UpdaterError, OSError):
        installed = {
            canonicalize_name(row["name"]): row["version"]
            for row in get_environment_inventory(prefix)
            if row.get("name")
        }
    return {
        package: [
            describe_consistency_issue(package, issue, installed) for issue in found
        ]
        for package, found in issues.items()
    }


CONDA_DIST_PATTERN = re.compile(
    r"[A-Za-z0-9_][A-Za-z0-9_.+!]*(?:-[A-Za-z0-9_.+!]+){2,}"
)


def damaged_conda_dists(lines):
    """Extract Conda record names ("name-version-build") from doctor output.

    Handles both the summary form ("setuptools-83.0.0-py313_0: 61") and the
    --verbose form, where the record name ends in a colon and the damaged
    paths follow on indented lines.
    """
    dists = []
    for raw_line in lines:
        head, separator, count = raw_line.strip().rpartition(":")
        head = head.strip()
        if not separator or (count.strip() and not count.strip().isdigit()):
            continue
        if CONDA_DIST_PATTERN.fullmatch(head) and head not in dists:
            dists.append(head)
    return dists


def _conda_record(prefix, dist):
    path = Path(prefix) / "conda-meta" / f"{dist}.json"
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise UpdaterError(
            f"Conda reports damage in {dist}, but its record {path} is unreadable."
        ) from exc
    fields = [
        record.get(key) if isinstance(record, dict) else None
        for key in ("name", "version", "build")
    ]
    if not all(isinstance(value, str) and value for value in fields):
        raise UpdaterError(f"Conda's record {path} lacks a name, version or build.")
    name, version, build = fields
    # `dist` already matched CONDA_DIST_PATTERN, so an identity that rebuilds it
    # exactly cannot smuggle spec syntax or options into a printed command.
    if f"{name}-{version}-{build}" != dist:
        raise UpdaterError(f"Conda's record {path} does not describe {dist}.")
    # load_conda_ownership validates every record's files strictly before any
    # command is printed; this only collects the names.
    files = record.get("files")
    distributions = {
        canonicalize_name(_metadata_directory_name(PurePosixPath(raw_path)))
        for raw_path in (files if isinstance(files, list) else [])
        if isinstance(raw_path, str)
        and is_distribution_metadata(PurePosixPath(raw_path))
    }
    return {
        "dist": dist,
        "name": name,
        "version": version,
        "build": build,
        "distributions": distributions,
        "channel": record.get("channel"),
    }


def damaged_conda_records(prefix, sections):
    """Return the Conda records of every package the doctor report names.

    Every failing check must identify its packages before a repair is suggested.
    """
    by_check = {
        section["kind"]: damaged_conda_dists(section["detail"]) for section in sections
    }
    # Every summary line is "name-version-build: count"; one that is not means
    # the format changed and the names read so far may be incomplete.
    unresolved = [
        section["kind"]
        for section in sections
        if not by_check[section["kind"]]
        or len(by_check[section["kind"]]) != len(section["detail"])
    ]
    if unresolved:
        report = conda_doctor(
            prefix,
            [*unresolved, "--verbose"],
            f"Running conda doctor --verbose for {prefix}",
        )
        for section in doctor_sections(report):
            if section["kind"] in unresolved:
                by_check[section["kind"]] = damaged_conda_dists(section["detail"])
    if any(not dists for dists in by_check.values()):
        raise UpdaterError("Conda did not identify every package with file damage.")
    dists = dict.fromkeys(dist for found in by_check.values() for dist in found)
    return [_conda_record(prefix, dist) for dist in dists]


def foreign_distribution_metadata(prefix, records, inventory):
    """Return inventory rows of damaged distributions that Conda does not own.

    The installer label is not trusted here: any metadata outside Conda's
    recorded paths is a copy that a Conda reinstall would leave beside its own.
    """
    damaged = set().union(*(record["distributions"] for record in records))
    owned_metadata_dirs = {
        PurePosixPath(path).parent.as_posix()
        for path in load_conda_ownership(prefix)["paths"]
        if is_distribution_metadata(PurePosixPath(path))
    }
    prefix_path = Path(prefix).resolve(strict=False)
    copies = []
    for row in inventory:
        if canonicalize_name(row["name"]) not in damaged:
            continue
        try:
            relative = (
                Path(row["metadata_path"])
                .resolve(strict=False)
                .relative_to(prefix_path)
            )
        except (OSError, ValueError, RuntimeError):
            copies.append(row)
            continue
        if relative.as_posix() not in owned_metadata_dirs:
            copies.append(row)
    return copies


def _uninstallable_by_name(row, inventory, prefix):
    """Whether the isolated `pip uninstall <name>` can only remove this copy.

    The inventory is read with the same isolated interpreter, so a name it
    lists once is the copy pip will pick; with two copies pip may pick either.
    """
    name = canonicalize_name(row["name"])
    return (
        row["installer"] in UPDATABLE_INSTALLERS
        and SAFE_PROJECT_NAME.fullmatch(row["name"]) is not None
        and _is_within(row["metadata_path"], prefix)
        and sum(canonicalize_name(other["name"]) == name for other in inventory) == 1
    )


# Conda stores a record's channel as str(Channel), which drops tokens and
# user:password, so a plain URL is safe to print.  Anything else, such as
# "<unknown>" or a hand-edited value, falls back to the configured channels.
CONDA_CHANNEL_URL = re.compile(r"(?:https?|file)://[A-Za-z0-9._~/+-]+")


def _conda_spec(record):
    """Return the record's exact build, pinned to its channel when that is a plain URL."""
    spec = f"{record['name']}={record['version']}={record['build']}"
    channel = record["channel"]
    if (
        isinstance(channel, str)
        and CONDA_CHANNEL_URL.fullmatch(channel)
        and "/t/" not in channel
    ):
        return f"{channel}::{spec}"
    return spec


def conda_repair_plan(prefix, records):
    """Return ``(lines, steps, manual)``: how to restore the records' builds.

    ``lines`` describe the copies installed over Conda's packages, ``steps``
    are ``(kind, what, argv)`` in the order they must run, and ``manual``
    the copies no uninstall by name is certain to reach.  Copies installed
    over Conda's packages must go first, or the reinstall leaves two copies
    of each.  Their uninstall also deletes files the two share, so the
    builds are downloaded before anything is removed, and reinstalled
    offline after it.  No command passes -y: when printed for the user,
    Conda shows its plan and pip lists the files it will remove before
    either changes anything. Automatic repairs pass it to both tools.
    """
    inventory = get_environment_inventory(prefix)
    copies = foreign_distribution_metadata(prefix, records, inventory)
    removable = [
        row for row in copies if _uninstallable_by_name(row, inventory, prefix)
    ]
    manual = [row for row in copies if row not in removable]
    conda = conda_executable()
    specs = [_conda_spec(record) for record in records]
    # Exact builds, because `conda doctor --fix` cannot reinstall them on
    # Conda < 26.9 (conda/conda#16591).  --no-deps keeps Conda's
    # aggressive_update_packages (openssl, certificates) out of the repair.
    reinstall = [conda, "install", "-p", str(prefix), "--force-reinstall", "--no-deps"]
    lines = []
    if copies:
        lines.append(
            "Installed over Conda's packages: "
            + ", ".join(
                f"{row['name']} {row['version']} ({row['installer'] or 'unknown installer'})"
                for row in copies
            )
            + "."
        )
    if manual:
        lines.append(
            "Remove these copies by hand before reinstalling; no uninstall by name "
            "is certain to reach them:"
        )
        lines += [f"  {row['metadata_path'] or row['name']}" for row in manual]
    steps = []
    if copies:
        steps.append(
            (
                "conda",
                "Download the recorded builds and review the plan; nothing changes yet:",
                [*reinstall, "--download-only", *specs],
            )
        )
    if removable:
        steps.append(
            (
                "pip",
                "Uninstall the copies installed over them:",
                [environment_python(prefix), "-I", "-m", "pip", "uninstall"]
                + [row["name"] for row in removable],
            )
        )
    steps.append(
        (
            "conda",
            "Reinstall the recorded builds"
            + (" from the downloaded packages:" if copies else ":"),
            [*reinstall, *(["--offline"] if copies else []), *specs],
        )
    )
    steps.append(
        (
            "doctor",
            "Check that Conda's files are intact, then rerun the updater:",
            [conda, "doctor", "-p", str(prefix)]
            + ["altered-files", "missing-files", "consistency"],
        )
    )
    return lines, steps, manual


def _numbered_steps(steps, start=1):
    """Render repair steps as the numbered commands a user runs in order."""
    lines = []
    for number, (_kind, what, command) in enumerate(steps, start):
        lines += [f"  {number}. {what}", f"     {shlex.join(command)}"]
    return lines


def conda_repair_steps(prefix, records):
    """Return the text that tells the user how to restore the damaged records."""
    lines, steps, _ = conda_repair_plan(prefix, records)
    lines += ["", "To restore Conda's recorded builds, run these commands in order:"]
    lines += _numbered_steps(steps)
    lines.append(
        "--no-deps restores only these packages' files; it neither changes nor "
        "checks their dependencies."
    )
    return lines


def explain_conda_damage(prefix, sections, snapshot, *, preview=False):
    """Explain file damage, printing repair commands only once each is verified.

    ``preview`` is a dry run: a real run repairs the damage itself (see
    repair_conda_damage), which the text says instead of "not attempted".
    """
    try:
        records = damaged_conda_records(prefix, sections)
        steps = conda_repair_steps(prefix, records)
    except (UpdaterError, OSError) as exc:
        lines = [
            "Conda reports damaged files. No automatic repair was attempted.",
            (
                "No repair commands are shown because the damage could not be "
                f"fully inspected: {exc}"
            ),
        ]
    else:
        names = ", ".join(record["name"] for record in records)
        status = (
            "A real run repairs this automatically. Use --confirm to review "
            "the repair before it runs."
            if preview
            and not any(record["name"] in CONDA_RUNTIME for record in records)
            else "No automatic repair was attempted."
        )
        lines = [f"Conda reports damaged files in {names}. {status}", *steps]
    return "\n".join(lines) + "\n\nConda's full report:\n" + snapshot


def _unattended(kind, command):
    """Add the flags that let a repair command run without prompting."""
    if kind == "conda":
        return [*command, "--yes"]
    if kind == "pip":
        return [*command, "--yes", "--no-input", "--disable-pip-version-check"]
    return list(command)


def repair_conda_damage(target, prefix, sections, snapshot):
    """
    Restore the damaged records' exact builds in the order conda_repair_plan
    prints them. The caller reruns the final doctor check when it rereads
    health. If uninstalling by name cannot reach a copy, stop with manual
    instructions. A failed step leaves the remaining commands for the user.
    Downloading builds before removal allows another offline reinstall.
    """
    try:
        records = damaged_conda_records(prefix, sections)
        lines, steps, manual = conda_repair_plan(prefix, records)
    except (UpdaterError, OSError):
        raise UpdaterError(explain_conda_damage(prefix, sections, snapshot)) from None
    if manual or any(record["name"] in CONDA_RUNTIME for record in records):
        raise UpdaterError(explain_conda_damage(prefix, sections, snapshot))
    names = ", ".join(record["name"] for record in records)
    announce(
        "!",
        f"Conda reports damaged files in {names}; its recorded builds can be restored.",
    )
    for line in lines:
        print(f"  {line}", flush=True)
    print("  The updater runs these commands in order:", flush=True)
    print("\n".join(_numbered_steps(steps)), flush=True)
    if not _confirmed(target):
        raise UpdaterError("Cancelled. Conda's files were not changed.")
    to_run = [step for step in steps if step[0] != "doctor"]
    for number, (kind, what, command) in enumerate(to_run, 1):
        announce("INFO", f"[{number}/{len(to_run)}] {what}")
        result = run_command(
            _unattended(kind, command), capture_output=True, timeout=1800
        )
        if result.returncode != 0:
            failure = command_failure(f"Conda repair step {number}", result)
            remaining = "\n".join(_numbered_steps(steps[number - 1 :], number))
            raise UpdaterError(
                f"{failure}\n\nRun the remaining steps by hand, in order:\n{remaining}"
            ) from failure
    target.result = "Repaired"


def explain_unknown_doctor_report(snapshot):
    """Fail closed without inventing a diagnosis for unfamiliar Conda output."""
    return (
        "Conda returned a health report this updater could not interpret safely.\n\n"
        "No package names or repair commands are shown because the report does\n"
        "not provide enough verified information to identify the problem. Update\n"
        "Conda or inspect the full report below, then run this command again.\n\n"
        "Conda's full report:\n" + snapshot
    )


def _checked_doctor_sections(snapshot):
    """Split a doctor report, failing closed on one this updater cannot read."""
    sections = doctor_sections(snapshot)
    reported_checks = {section["kind"] for section in sections}
    if len(sections) != 3 or reported_checks != {
        "altered-files",
        "missing-files",
        "consistency",
    }:
        raise UpdaterError(explain_unknown_doctor_report(snapshot))
    return sections


def _verified_alterations(prefix, summary):
    """
    Conda compares a shared path with each owner's hash independently. Accept
    the on-disk copy only when another owner records its exact installed hash.
    A generated loader cache must also match fresh output from the same build.
    """
    expected = {}
    for line in summary:
        dist, _, count = line.partition(":")
        if not CONDA_DIST_PATTERN.fullmatch(dist) or not count.strip().isdigit():
            return False
        expected[dist] = int(count)
    if not expected or len(expected) != len(summary):
        return False
    report = conda_doctor(
        prefix, ["altered-files", "--verbose"], "Checking changed files"
    )
    sections = doctor_sections(report)
    if len(sections) != 1 or sections[0]["kind"] != "altered-files":
        raise UpdaterError("Conda could not identify the altered files.")
    paths = {}
    dist = None
    for line in sections[0]["detail"]:
        if line.endswith(":") and line[:-1] in expected:
            dist = line[:-1]
            paths[dist] = []
        elif dist and line:
            paths[dist].append(line)
        else:
            raise UpdaterError("Unexpected altered-file report from Conda.")
    if {key: len(value) for key, value in paths.items()} != expected:
        raise UpdaterError("Conda's list of altered files changed during verification.")

    root = Path(prefix)
    query = "bin/gdk-pixbuf-query-loaders"
    owners = {path: {} for files in paths.values() for path in files}
    owners[query] = {}
    for record in (root / "conda-meta").glob("*.json"):
        if record.is_symlink():
            raise UpdaterError(f"Unsafe Conda record {record}.")
        data = parse_json_output(
            record.read_text(encoding="utf-8"), "reading Conda records"
        )
        if not isinstance(data, dict) or not isinstance(data.get("files"), list):
            raise UpdaterError(f"Invalid Conda record {record}.")
        details = data.get("paths_data") or {}
        if not isinstance(details, dict) or not isinstance(
            details.get("paths", []), list
        ):
            raise UpdaterError(f"Invalid Conda paths in {record}.")
        for entry in details.get("paths", []):
            if not isinstance(entry, dict) or not isinstance(entry.get("_path"), str):
                raise UpdaterError(f"Invalid Conda file entry in {record}.")
            path = entry["_path"]
            if (
                path in owners
                and entry.get("path_type") == "hardlink"
                and path in data["files"]
            ):
                owners[path][record.stem] = entry.get("sha256_in_prefix")

    def digest(path):
        target = root / path
        if target.is_symlink() or not _is_within(target, root) or not target.is_file():
            raise UpdaterError(f"Cannot verify altered file {path}.")
        return file_sha256(target).hexdigest()

    verified = []
    for dist, files in paths.items():
        for path in files:
            if dist not in owners[path]:
                continue
            actual = digest(path)
            if any(
                other != dist and value == actual
                for other, value in owners[path].items()
            ):
                verified.append(path)
            elif (
                dist.startswith("gdk-pixbuf-")
                and path == "lib/gdk-pixbuf-2.0/2.10.0/loaders.cache"
                and owners[query].get(dist) == digest(query)
            ):
                result = run_checked(
                    [str(root / query)],
                    "Checking the generated GdkPixbuf cache",
                    timeout=15,
                    env={
                        **os.environ,
                        "GDK_PIXBUF_MODULEDIR": str((root / path).with_name("loaders")),
                    },
                )
                if (
                    result.stdout
                    and hashlib.sha256(result.stdout.encode()).hexdigest() == actual
                ):
                    verified.append(path)
    if verified and len(verified) != sum(expected.values()):
        raise UpdaterError(
            "Conda found additional changes alongside shared or generated files. Automatic reinstall would overwrite verified files."
        )
    return bool(verified)


def _file_damage(sections, prefix):
    return [
        section
        for section in sections
        if section["failed"]
        and (
            section["kind"] == "missing-files"
            or (
                section["kind"] == "altered-files"
                and not _verified_alterations(prefix, section["detail"])
            )
        )
    ]


def preflight_health(prefix, *, dry_run=False, repair=None, allow_missing_pip=False):
    """Read health; repair damaged Conda files only through ``repair``.

    Restoring a Conda package can change builds, erase a pip overwrite, or
    fail after uninstalling it, so it never happens as a side effect of a
    health read (a transaction's baseline check, a preview, a repair round).
    The environment check at the start of a real run passes ``repair`` (see
    repair_conda_damage), which shows and confirms the Conda commands before
    running them; health is then read again and must be clean.
    """
    snapshot = doctor_snapshot(prefix)
    sections = _checked_doctor_sections(snapshot)
    blocking = _file_damage(sections, prefix)
    if blocking and repair is not None:
        repair(prefix, blocking, snapshot)
        snapshot = doctor_snapshot(prefix)
        sections = _checked_doctor_sections(snapshot)
        blocking = _file_damage(sections, prefix)
        if blocking:
            raise UpdaterError(
                "The automatic repair did not restore Conda's files.\n"
                + explain_conda_damage(prefix, blocking, snapshot)
            )
        announce("OK", "Restored Conda's recorded builds; Conda's files are intact.")
    if blocking:
        raise UpdaterError(
            explain_conda_damage(prefix, blocking, snapshot, preview=dry_run)
        )
    ownership = load_conda_ownership(prefix)
    inconsistent = any(
        section["failed"] and section["kind"] == "consistency" for section in sections
    )
    missing = (
        allow_missing_pip
        and "pip" not in ownership["distributions"]
        and json_command(
            [
                environment_python(prefix),
                "-I",
                "-B",
                "-c",
                "import importlib.util,json; print(json.dumps(importlib.util.find_spec('pip') is None))",
            ],
            "Checking for pip in the target environment",
        )
        is True
    )
    return {
        "doctor": snapshot,
        "conda_records_digest": ownership["records_digest"],
        "repair_pending": False,
        "conda_issues": conda_consistency_issues(prefix) if inconsistent else {},
        "pip_broken": [] if missing else sorted(pip_check_report(prefix)),
        **({"missing_pip": True} if missing else {}),
    }


def plan_signature(plan):
    return sorted(
        (
            canonicalize_name(item["name"]),
            item.get("current_version"),
            item["version"],
            item["sha256"],
            bool(item["requested"]),
            item.get("conda", ""),
        )
        for item in plan
    )


def retained_environment_pins(inventory, targets):
    """Pin every installed package outside the selection at its exact version.

    The solve passes these to pip as constraints, which bind only the packages
    it actually reaches: a selection's dependencies stay as installed, so the
    plan never moves a package the user did not select, and conflicts among
    packages the selections never reach stay out of the solve.
    """
    pins = []
    for normalized in sorted(set(inventory) - set(targets)):
        row = inventory[normalized]
        name = str(row.get("name") or "")
        version = str(row.get("version") or "")
        if not SAFE_PROJECT_NAME.fullmatch(name) or not SAFE_VERSION.fullmatch(version):
            raise UpdaterError(f"Cannot safely pin installed package {name!r}.")
        pins.append(f"{name}=={version}")
    return pins


def marker_environment(prefix):
    """Return the target interpreter's PEP 508 marker values, or None.

    Requirement markers must be judged against the environment being updated,
    not the updater's own interpreter, which can be a different Python version.
    """
    helper = r"""
import json, os, platform, sys
impl = sys.implementation
version = f"{impl.version.major}.{impl.version.minor}.{impl.version.micro}"
if impl.version.releaselevel != "final":
    version += impl.version.releaselevel[0] + str(impl.version.serial)
print(json.dumps({
    "implementation_name": impl.name,
    "implementation_version": version,
    "os_name": os.name,
    "platform_machine": platform.machine(),
    "platform_python_implementation": platform.python_implementation(),
    "platform_release": platform.release(),
    "platform_system": platform.system(),
    "platform_version": platform.version(),
    "python_full_version": platform.python_version(),
    "python_version": ".".join(platform.python_version_tuple()[:2]),
    "sys_platform": sys.platform,
}))
"""
    try:
        result = run_command(
            [environment_python(prefix), "-I", "-c", helper],
            capture_output=True,
            timeout=60,
        )
        if result.returncode != 0:
            return None
        values = json.loads(result.stdout)
    except (UpdaterError, OSError, ValueError):
        return None
    if not isinstance(values, dict) or not all(
        isinstance(value, str) for value in values.values()
    ):
        return None
    return values


def inventory_fingerprint(versions):
    """Digest an exact name-to-version map of every installed distribution."""
    digest = hashlib.sha256()
    for name, version in sorted(versions.items()):
        digest.update(f"{name}=={version}\n".encode())
    return digest.hexdigest()


def _requirement_sources(inventory, plan):
    """Return ``(name, version, requires)`` for every package after the plan."""
    planned = {canonicalize_name(item["name"]): item for item in plan}
    sources = []
    for normalized, row in inventory.items():
        chosen = planned.get(normalized, row)
        sources.append(
            (chosen.get("name"), chosen.get("version"), chosen.get("requires") or [])
        )
    for normalized, item in planned.items():
        if normalized not in inventory:
            sources.append((item["name"], item["version"], item.get("requires") or []))
    return sources


def _parsed_requirement_sources(inventory, plan):
    """Return ``(name, version, [Requirement])`` for every post-plan package.

    Each installed package contributes its planned version's requirements if
    the plan moves it; packages the plan introduces are added.  Returns None
    when the ``packaging`` library is unavailable.
    """
    # Imported here so a missing `packaging` only drops the explanation.
    try:
        # pylint: disable=import-outside-toplevel
        from packaging.requirements import InvalidRequirement, Requirement
    except ImportError:
        return None
    parsed = []
    for name, version, requires in _requirement_sources(inventory, plan):
        requirements = []
        for raw in requires:
            try:
                requirements.append(Requirement(str(raw)))
            except InvalidRequirement as exc:
                raise UpdaterError(
                    f"Cannot interpret a requirement declared by {name}; no safe plan can be built."
                ) from exc
        parsed.append((name, version, requirements))
    return parsed


def _marker_applies(requirement, extras, marker_env):
    """Whether ``requirement`` applies without an extra or with one of ``extras``."""
    if requirement.marker is None:
        return True
    for extra in ("", *sorted(extras)):
        environment = dict(marker_env or {})
        environment["extra"] = extra
        try:
            if requirement.marker.evaluate(environment):
                return True
        except (ValueError, KeyError) as exc:
            raise UpdaterError(
                f"Cannot evaluate the environment marker for {requirement.name}."
            ) from exc
    return False


def _active_extras(parsed, marker_env):
    """Return the extras some installed package requests, per package name.

    An extra-gated requirement constrains the install only when some package
    asks for that extra.  torch requires `cuda-toolkit[cublas,...]`, and the
    extras are what pin every nvidia-* library, so without them most
    CUDA holds go unexplained.  Extras can enable further extras; iterate.
    """
    active = {}
    changed = True
    while changed:
        changed = False
        for capper_name, _, requirements in parsed:
            own = active.get(canonicalize_name(str(capper_name)), set())
            for requirement in requirements:
                if not requirement.extras or not _marker_applies(
                    requirement, own, marker_env
                ):
                    continue
                known = active.setdefault(canonicalize_name(requirement.name), set())
                if not requirement.extras <= known:
                    known |= requirement.extras
                    changed = True
    return active


def cap_cause(capper, capper_version, text):
    """Return a hold cause: the package and version whose requirement caps."""
    return {"capper": str(capper), "capper_version": str(capper_version), "text": text}


def _requirement_text(owner, version, requirement):
    return f"{owner} {version} requires {requirement.name}{requirement.specifier}"


def _caps_rejecting(normalized, latest_version, parsed, active_extras, marker_env):
    """Return a cause for each applicable requirement that rejects the version."""
    causes = []
    for capper_name, capper_version, requirements in parsed:
        extras = active_extras.get(canonicalize_name(str(capper_name)), set())
        for requirement in requirements:
            if (
                canonicalize_name(requirement.name) == normalized
                and _marker_applies(requirement, extras, marker_env)
                and requirement.specifier
                and latest_version not in requirement.specifier
            ):
                text = _requirement_text(capper_name, capper_version, requirement)
                causes.append(cap_cause(capper_name, capper_version, text))
    return causes


def broken_installed_requirements(inventory, marker_env, parsed=None):
    """Find installed versions that an installed package's requirement rejects.

    `pip check` misses these when the requirement sits behind an extra that
    another package asks for (discord-ext-voice-recv -> discord.py[voice] ->
    PyNaCl<1.6), yet pip's resolver enforces them.  ``parsed`` supplies the
    requirement sources when the caller already read them (user-site holders
    included); only packages in ``inventory`` can be the rejected side.
    Returns {normalized name: [cause]} in the holdback_reasons cause format.
    """
    if parsed is None:
        parsed = _parsed_requirement_sources(inventory, [])
    if parsed is None:
        return {}
    # packaging is importable: _parsed_requirement_sources just imported it.
    from packaging.version import (  # pylint: disable=import-outside-toplevel
        InvalidVersion,
        Version,
    )

    active_extras = _active_extras(parsed, marker_env)
    broken = {}
    for capper_name, capper_version, requirements in parsed:
        extras = active_extras.get(canonicalize_name(str(capper_name)), set())
        for requirement in requirements:
            normalized = canonicalize_name(requirement.name)
            row = inventory.get(normalized)
            if row is None or not requirement.specifier:
                continue
            try:
                installed = Version(str(row.get("version") or ""))
            except InvalidVersion:
                continue
            if installed in requirement.specifier or not _marker_applies(
                requirement, extras, marker_env
            ):
                continue
            broken.setdefault(normalized, []).append(
                {
                    **cap_cause(
                        capper_name,
                        capper_version,
                        _requirement_text(capper_name, capper_version, requirement),
                    ),
                    "specifier": str(requirement.specifier),
                }
            )
    return broken


@dataclasses.dataclass(frozen=True)
class PlannedVersion:
    """A package's version once the plan is applied."""

    name: str
    text: str  # as installed; recorded holds compare this text verbatim
    version: object  # packaging.version.Version
    moved: bool


def _planned_versions(parsed, plan):
    """Map each post-plan package to its PlannedVersion, skipping bad versions."""
    # packaging is importable: holdback_reasons calls this only after using it.
    from packaging.version import Version  # pylint: disable=import-outside-toplevel

    moved = {canonicalize_name(item["name"]) for item in plan}
    planned = {}
    for name, text, _ in parsed:
        normalized = canonicalize_name(str(name))
        try:
            version = Version(str(text))
        except ValueError:  # packaging's InvalidVersion is a ValueError
            continue
        planned[normalized] = PlannedVersion(
            str(name), str(text), version, normalized in moved
        )
    return planned


def _unmet_newest_requirements(label, requires, planned, extras, marker_env):
    """Return a cause for each requirement of a newest release the plan leaves unmet.

    ``label`` is the newest release as "name version".  The cause names the
    dependency as the capper: the hold stands exactly as long as that
    dependency's version does.
    """
    # packaging is importable: holdback_reasons calls this only after using it.
    from packaging.requirements import (  # pylint: disable=import-outside-toplevel
        InvalidRequirement,
        Requirement,
    )

    causes = []
    for raw in requires:
        try:
            requirement = Requirement(str(raw))
        except InvalidRequirement:
            continue
        dependency = planned.get(canonicalize_name(requirement.name))
        if (
            dependency is None
            or not requirement.specifier
            or not _marker_applies(requirement, extras, marker_env)
            or requirement.specifier.contains(dependency.version, prereleases=True)
        ):
            continue
        movement = "moves only to" if dependency.moved else "stays at"
        text = (
            f"{label} requires {requirement.name}{requirement.specifier}, "
            f"and {dependency.name} {movement} {dependency.text}"
        )
        causes.append(cap_cause(dependency.name, dependency.text, text))
    return causes


def holdback_reasons(held, inventory, plan, marker_env=None, newest_requires=None):
    """Name the requirements that keep each held package from its newest release.

    A newest release is kept out either by an installed package's cap on it,
    or by its own requirement on a package whose version the plan keeps out
    of range (``newest_requires`` gives each newest release's requirements).
    The hold itself is already a fact established by the resolver; this only
    explains it.  When the `packaging` library is unavailable the holds are
    reported without naming the cap rather than re-implementing PEP 440.
    """
    parsed = _parsed_requirement_sources(inventory, plan)
    if parsed is None:
        return {}
    # packaging is importable: _parsed_requirement_sources just imported it.
    from packaging.version import Version  # pylint: disable=import-outside-toplevel

    active_extras = _active_extras(parsed, marker_env)
    planned = _planned_versions(parsed, plan)
    reasons = {}
    for normalized, (name, latest) in held.items():
        try:
            latest_version = Version(latest)
        except ValueError:  # packaging's InvalidVersion is a ValueError
            continue
        causes = _caps_rejecting(
            normalized, latest_version, parsed, active_extras, marker_env
        ) + _unmet_newest_requirements(
            f"{name} {latest}",
            (newest_requires or {}).get(normalized, ()),
            planned,
            active_extras.get(normalized, set()),
            marker_env,
        )
        if causes:
            reasons[normalized] = causes
    return reasons


def print_held_back(held, inventory, reasons):
    """Explain selected updates the resolver kept at their installed versions.

    A hold is not an error: another package's requirement (installed or in
    this plan) rejects the newest release, or that release needs a version
    the plan cannot reach.  The cap is named so the user knows which package
    must move before the hold can lift.
    """
    announce(
        "INFO",
        f"Keeping {count_label(len(held), 'selected package')} at the current "
        "version for compatibility.",
    )
    for normalized, (name, latest) in sorted(held.items()):
        installed = str((inventory.get(normalized) or {}).get("version") or "")
        line = (
            f"  {paint(name, 'strong')} stays at "
            f"{installed or 'its current version'} instead of {latest}"
        )
        print(line + _cause_suffix(reasons.get(normalized, ())), flush=True)


def print_capped(capped, plan, reasons):
    """Explain selected updates the resolver moves, but not to the newest release.

    pip keeps listing such a package as outdated afterward, so without this the
    summary reads as a full update and the next scan looks like it failed.
    """
    versions = {canonicalize_name(item["name"]): item["version"] for item in plan}
    announce(
        "INFO",
        f"{count_label(len(capped), 'selected package')} can only update "
        "as far as compatibility checks allow:",
    )
    for normalized, (name, latest) in sorted(capped.items()):
        line = (
            f"  {paint(name, 'strong')} goes to "
            f"{paint(str(versions.get(normalized)), 'new')} instead of {latest}"
        )
        print(line + _cause_suffix(reasons.get(normalized, ())), flush=True)


def _cause_suffix(causes):
    texts = list(dict.fromkeys(cause["text"] for cause in causes))[:3]
    return " " + paint("(" + "; ".join(texts) + ")", "muted") if texts else ""


def _ownership_refusal(name, inventory, ownership, prefix):
    """Return why the updater must not or cannot replace ``name``, or None."""
    installed = inventory.get(canonicalize_name(name))
    reason = ownership_problem(canonicalize_name(name), installed, ownership, prefix)
    if installed is None and reason is None:
        reason = "it is not installed"
    return f"Refusing to update {name}: {reason}." if reason else None


def _check_selected_ownership(names, inventory, ownership, prefix):
    """Refuse selections the updater must not or cannot reproducibly replace."""
    for name in names:
        refusal = _ownership_refusal(name, inventory, ownership, prefix)
        if refusal:
            raise UpdaterError(refusal)


def _compatible_wheel_targets(prefix, names, hooks, *, constraints=()):
    """Ask pip for each selection's newest compatible wheel, ignoring deps.

    Returns ``(targets, newest_requires)``: ``targets`` maps each selection
    that has a newer wheel to ``(name, version)``, and ``newest_requires``
    maps it to that wheel's requirements.
    """
    report = pip_install_report(
        prefix,
        [
            "--upgrade",
            "--no-deps",
            "--only-binary=:all:",
            "--disable-pip-version-check",
            *names,
        ],
        action=f"Finding compatible wheels for {prefix}",
        constraints=constraints,
        report_name="candidate",
        timeout=300,
        hooks=hooks,
    )
    items = report_install_items(
        report, "pip's candidate report did not contain an install list."
    )
    selected_names = {canonicalize_name(name) for name in names}
    targets = {}
    newest_requires = {}
    for item in items:
        metadata = item.get("metadata") or {}
        name = str(metadata.get("name") or "")
        version = str(metadata.get("version") or "")
        normalized = canonicalize_name(name)
        if (
            normalized not in selected_names
            or normalized in targets
            or not SAFE_PROJECT_NAME.fullmatch(name)
            or not version
        ):
            raise UpdaterError(
                "pip returned an invalid or unexpected compatible-wheel candidate."
            )
        targets[normalized] = (name, version)
        newest_requires[normalized] = list(metadata.get("requires_dist") or [])
    return targets, newest_requires


def _dependency_closure(start, graph):
    """Return ``start`` and every package its requirements reach in ``graph``."""
    reached = {start}
    pending = [start]
    while pending:
        for dependency in graph.get(pending.pop(), ()):
            if dependency not in reached:
                reached.add(dependency)
                pending.append(dependency)
    return reached


def _selection_spec(name, installed, newest, extras):
    """Return ``name[extras]>=installed,<=newest``, leaving out unusable bounds.

    PEP 440 forbids local labels (``+cu130``) in range bounds, so each bound
    uses the public version, which still admits every local build of it.
    """
    requested = [extra for extra in extras if SAFE_PROJECT_NAME.fullmatch(extra)]
    spec = name + (f"[{','.join(requested)}]" if requested else "")
    bounds = []
    if SAFE_VERSION.fullmatch(installed):
        bounds.append(">=" + installed.split("+", 1)[0])
    if SAFE_VERSION.fullmatch(newest):
        bounds.append("<=" + newest.split("+", 1)[0])
    return spec + ",".join(bounds)


@dataclasses.dataclass(frozen=True)
class RepairOption:
    """One way to repair an existing conflict.

    ``packages`` are installed packages to update, ``specs`` extra requirement
    lines the solve must satisfy (a missing requirement to install, or the
    range a downgrade must land in), ``fixed`` the names those specs pin, and
    ``tags`` names the conflict each package the option moves repairs.  A
    ``grouped`` option also lets every package tied to the moved ones move
    up; a ``relaxed`` one lets them move down as well, as a last resort (see
    _grow_plan), and ``downgraded`` then records which ones did.
    """

    packages: tuple
    specs: tuple
    tags: dict
    fixed: frozenset = frozenset()
    grouped: bool = False
    relaxed: bool = False
    downgraded: frozenset = frozenset()


@dataclasses.dataclass(frozen=True)
class RepairUnit:
    """One existing conflict and the ways to repair it.

    ``holder`` is the package whose requirement is unmet, ``package`` the
    installed package that requirement rejects (None when the requirement is
    not installed at all) and ``specifier`` the unmet requirement's range.
    """

    reason: str
    holder: str
    package: object
    specifier: str
    options: tuple


@dataclasses.dataclass(frozen=True)
class ConflictTriage:
    """Which version conflicts no upgrade can repair, and what that pins.

    ``unrepairable`` lists ``(holder, package, cause)`` for each conflict
    neither side can escape by moving up; ``pinned`` names every package a
    group solve keeps as installed (those packages, plus the ones the updater
    may not move) and ``dropped_caps`` the ``(holder, package)`` requirements
    that stay broken and so are not enforced on a group solve.
    """

    unrepairable: tuple
    pinned: frozenset
    dropped_caps: frozenset


def _conflict_text(inventory, package, cause):
    """Word one broken requirement with the installed version it rejects."""
    row = inventory[package]
    return f"{cause['text']}, which installed {row['name']} {row['version']} fails"


@dataclasses.dataclass(frozen=True)
class InstalledRequirements:
    """What the installed environment requires, as the update solve sees it.

    ``edges`` pairs each package with every requirement it makes that applies
    here (markers judged for the target interpreter, extras only when some
    package requests them); ``broken`` holds installed versions a requirement
    already rejects, in the holdback_reasons cause format.  ``foreign`` holds
    the user-site packages the interpreter also imports: their requirements
    count, but they are never moved, pinned, or removed.
    """

    inventory: dict
    marker_env: object
    edges: list
    extras: dict
    broken: dict
    foreign: dict = dataclasses.field(default_factory=dict)
    refused: dict = dataclasses.field(default_factory=dict)

    @classmethod
    def load(cls, inventory, marker_env, foreign=None, refused=None):
        """Read applicable requirements and retain version-specific file exclusions."""
        if marker_env is None:
            raise UpdaterError(
                "Cannot read the target Python's requirement markers; no update was planned."
            )
        foreign = dict(foreign or {})
        parsed = _parsed_requirement_sources(inventory, [])
        if parsed is None:
            raise UpdaterError(
                "Planning an update needs the Python 'packaging' library."
            )
        parsed.extend(_parsed_requirement_sources(foreign, []) or [])
        extras = _active_extras(parsed, marker_env)
        edges = []
        for name, _, requirements in parsed:
            owner = canonicalize_name(str(name))
            edges.extend(
                (owner, requirement)
                for requirement in requirements
                if _marker_applies(requirement, extras.get(owner, set()), marker_env)
            )
        broken = broken_installed_requirements(inventory, marker_env, parsed)
        return cls(inventory, marker_env, edges, extras, broken, foreign, refused or {})

    def without(self, names):
        """Return the requirements as they stand once ``names`` are removed."""
        inventory = {
            normalized: row
            for normalized, row in self.inventory.items()
            if normalized not in names
        }
        return self.load(inventory, self.marker_env, self.foreign, self.refused)

    def row(self, normalized):
        """Return the inventory or user-site row of ``normalized``."""
        return self.inventory.get(normalized) or self.foreign[normalized]

    def specs(self, targets, floors=(), free=()):
        """Let each selection settle from its installed version to its newest.

        The newest wheel was found ignoring dependencies, so it can need a
        version of another package the environment keeps (sentence-transformers
        6.1.0 needs transformers>=5 while vllm holds transformers<5); pinned to
        it, the whole solve is impossible, while a range lets pip hold that
        selection back or stop at an older release.  The floor stops the plan
        from downgrading a selection.  Extras another package requests stay
        installed.  Each package in ``floors`` gets only its floor, so a group
        repair may move it, but only as far as the solve needs; each package
        in ``free`` gets no bound at all, so it may also move down when a cap
        leaves no other way.
        """
        lines = [
            _selection_spec(
                name,
                str((self.inventory.get(normalized) or {}).get("version") or ""),
                newest,
                sorted(self.extras.get(normalized, ())),
            )
            for normalized, (name, newest) in targets.items()
        ]
        for normalized in sorted(floors):
            row = self.inventory[normalized]
            lines.append(
                _selection_spec(
                    str(row["name"]),
                    str(row.get("version") or ""),
                    "",
                    sorted(self.extras.get(normalized, ())),
                )
            )
        for normalized in sorted(free):
            row = self.inventory[normalized]
            lines.append(
                _selection_spec(
                    str(row["name"]), "", "", sorted(self.extras.get(normalized, ()))
                )
            )
        return lines

    def constraints(self, targets, fixed=(), dropped_caps=()):
        """Pin every other package, and keep each cap it places on the solve.

        pip checks only the requirements of packages its solve reaches, so a
        package that depends on a selection would otherwise never be asked:
        its cap on that selection, or on a package the plan might add, is
        passed explicitly.  Its requirements on other pinned packages cannot
        change and are left out.  A cap the installed version already breaks
        is kept too, so a selection moves only to repair that conflict, except
        the ``dropped_caps`` a group repair has proven no upgrade can satisfy.
        ``fixed`` names packages the request itself places (pinned by a spec,
        or floored so the solve may move them). A shared-file conflict
        keeps the selected package installed. New dependencies can still
        resolve to another version.
        """
        moving = set(targets) | set(fixed)
        for owner, requirement in self.edges:
            if (
                owner not in moving
                and requirement.url
                and canonicalize_name(requirement.name) in moving
            ):
                raise UpdaterError(
                    f"{owner} requires a direct-URL copy of {requirement.name}; an index update cannot preserve that source."
                )
        caps = {
            f"{requirement.name}{requirement.specifier}"
            for owner, requirement in self.edges
            if owner not in moving
            and requirement.specifier
            and (owner, canonicalize_name(requirement.name)) not in dropped_caps
            and (
                canonicalize_name(requirement.name) in moving
                or canonicalize_name(requirement.name) not in self.inventory
            )
        }
        for (name, version), (owners, _) in self.refused.items():
            if owners and name in targets and name in self.inventory:
                # Walking every older release repeats the whole solve and
                # download for a file already provided by a different owner.
                current = self.inventory[name]["version"]
                if not SAFE_VERSION.fullmatch(current):
                    raise UpdaterError(
                        f"Cannot safely pin {name} at its installed version."
                    )
                caps.add(f"{name}=={current}")
            else:
                caps.add(f"{name}!={version}")
        return retained_environment_pins(self.inventory, moving) + sorted(caps)

    def exposure(self, targets):
        """Return the conflicts each selection that touches one cannot escape.

        pip rechecks every requirement in the dependency graph it walks.  A
        selection whose installed version a requirement already rejects, or
        whose installed dependencies (itself included) reach a package with
        an unmet or missing requirement, therefore has no answer that leaves
        it as it is: the solve repairs that conflict or fails.  Any other
        selection can always stay installed.  Each conflict is named twice,
        once per side, so a recorded hold lifts when either side moves.
        """
        graph = {}
        for owner, requirement in self.edges:
            graph.setdefault(owner, set()).add(canonicalize_name(requirement.name))
        unmet = {}
        for package, causes in self.broken.items():
            for cause in causes:
                holder = canonicalize_name(cause["capper"])
                unmet.setdefault(holder, []).append((package, cause))
        missing = {}
        present = set(self.inventory) | set(self.foreign)
        for owner, requirement in self.edges:
            dependency = canonicalize_name(requirement.name)
            if dependency not in present:
                row = self.row(owner)
                text = (
                    f"{row['name']} {row['version']} requires "
                    f"{requirement.name}{requirement.specifier}, which is not installed"
                )
                # The hold lapses once either side changes: the holder, or the
                # missing package once something installs it.
                missing.setdefault(owner, []).extend(
                    (
                        cap_cause(row["name"], row["version"], text),
                        cap_cause(requirement.name, "", text),
                    )
                )
        exposure = {}
        for normalized, (name, _) in targets.items():
            reached = _dependency_closure(normalized, graph)
            touched = [(normalized, cause) for cause in self.broken.get(normalized, ())]
            for holder in sorted(reached & set(unmet)):
                touched.extend(unmet[holder])
            causes = [
                cause
                for holder in sorted(reached & set(missing))
                for cause in missing[holder]
            ]
            if touched or causes:
                exposure[normalized] = [
                    conflict_cause
                    for package, cause in touched
                    for conflict_cause in self._conflict_causes(
                        (normalized, name), package, cause
                    )
                ] + causes
        return exposure

    def repair_units(self, updatable, blocked):
        """List each existing conflict with the ways to repair it by moving up.

        A missing requirement is repaired by installing it.  A version conflict
        is repaired by updating the package whose requirement is unmet, or else
        the package that requirement rejects; each update has a floor, so
        neither moves down.  Returns ``(units, unrepairable)``: the RepairUnits
        (a version conflict with no updatable side has no options; the triage
        decides what else can be done) and ``(holder, reason)`` pairs for
        missing requirements the updater may not install (``blocked`` names
        may not be installed; only ``updatable`` ones may move).
        """
        units, unrepairable = self._missing_units(blocked)
        for (holder, package), (reason, specifier) in sorted(self._conflicts().items()):
            options = tuple(
                RepairOption((name,), (), {name: reason})
                for name in (holder, package)
                if name in updatable
            )
            units.append(RepairUnit(reason, holder, package, specifier, options))
        return units, unrepairable

    def classify(self, updatable, newest, newest_requires, candidate):
        """Decide which version conflicts no upgrade can repair.

        ``newest`` maps each package with a newer same-build wheel to
        ``(name, version)`` and ``newest_requires`` to that wheel's
        requirements; ``candidate(spec, installed)`` returns the newest
        version of the installed build the index offers for one requirement
        string, or None.  A conflict is repairable when the rejected package
        can move up into the requirement, or the holder's newest release
        accepts the rejected package as installed or moved up.  Every check
        honors the caps of the pinned packages (those the updater may not
        move, and both sides of every conflict already found unrepairable),
        so the decision is repeated until it settles.  The verdict only
        decides what is pinned while other conflicts are repaired: the unit
        built for an unrepairable conflict still tries the holder's older
        releases before any downgrade (see _downgrade_units).
        """
        pinned = {name for name in self.inventory if name not in updatable}
        pinned.update(self.foreign)
        dropped = set()
        unrepairable = []
        settled = False
        while not settled:
            settled = True
            for package, causes in sorted(self.broken.items()):
                for cause in causes:
                    holder = canonicalize_name(cause["capper"])
                    if (holder, package) in dropped or self._upgrade_repairs(
                        (holder, package, cause),
                        (pinned, dropped),
                        (newest, newest_requires, candidate),
                    ):
                        continue
                    unrepairable.append((holder, package, cause))
                    pinned.update((holder, package))
                    dropped.add((holder, package))
                    settled = False
        return ConflictTriage(
            tuple(unrepairable), frozenset(pinned), frozenset(dropped)
        )

    def _upgrade_repairs(self, conflict, kept, offered):
        """True when moving a side of ``conflict`` up can satisfy it.

        The rejected package is searched inside every cap the pinned packages
        place on it, so a newest release those caps reject does not hide an
        older one they admit.
        """
        holder, package, cause = conflict
        pinned, dropped = kept
        newest, newest_requires, candidate = offered
        row = self.inventory[package]
        installed = str(row.get("version") or "")
        public = installed.split("+", 1)[0]

        def package_moves_into(specifier):
            if package in pinned or package not in newest:
                return False
            bounds = [f">={public}", str(specifier)]
            bounds.extend(
                str(cap) for cap in self._enforced_caps(package, pinned, dropped)
            )
            spec = row["name"] + ",".join(
                dict.fromkeys(bound for bound in bounds if bound)
            )
            version = candidate(spec, installed)
            return version is not None and self._admitted(
                package, version, pinned, dropped
            )

        if package_moves_into(cause.get("specifier", "")):
            return True
        if holder in pinned or holder not in newest:
            return False
        if not self._admitted(holder, newest[holder][1], pinned, dropped):
            return False
        requirement = self._newest_requirement(holder, package, newest_requires)
        if requirement is None or not requirement.specifier:
            return True
        return requirement.specifier.contains(
            installed, prereleases=True
        ) or package_moves_into(requirement.specifier)

    def _admitted(self, normalized, version, pinned, dropped):
        """True when every enforced cap of a pinned package admits ``version``."""
        # packaging is importable: load() parsed every requirement with it.
        from packaging.version import (  # pylint: disable=import-outside-toplevel
            InvalidVersion,
            Version,
        )

        try:
            candidate = Version(version)
        except InvalidVersion:
            return False
        return all(
            cap.contains(candidate, prereleases=True)
            for cap in self._enforced_caps(normalized, pinned, dropped)
        )

    def _enforced_caps(self, normalized, pinned, dropped):
        """Return each specifier a pinned package places on ``normalized``."""
        return [
            requirement.specifier
            for owner, requirement in self.edges
            if owner in pinned
            and canonicalize_name(requirement.name) == normalized
            and (owner, normalized) not in dropped
            and requirement.specifier
        ]

    def _newest_requirement(self, holder, package, newest_requires):
        """Return newest ``holder``'s applicable requirement on ``package``."""
        # packaging is importable: load() parsed every requirement with it.
        from packaging.requirements import (  # pylint: disable=import-outside-toplevel
            InvalidRequirement,
            Requirement,
        )

        for raw in newest_requires.get(holder, ()):
            try:
                requirement = Requirement(str(raw))
            except InvalidRequirement:
                continue
            if canonicalize_name(requirement.name) == package and _marker_applies(
                requirement, self.extras.get(holder, set()), self.marker_env
            ):
                return requirement
        return None

    def _missing_units(self, blocked):
        """Return one unit per package with missing requirements to install."""
        unrepairable = []
        missing = {}
        for owner, requirement in self.edges:
            dependency = canonicalize_name(requirement.name)
            if dependency in self.inventory or dependency in self.foreign:
                continue
            row = self.row(owner)
            text = (
                f"{row['name']} {row['version']} requires "
                f"{requirement.name}{requirement.specifier}, which is not installed"
            )
            if requirement.url:
                unrepairable.append(
                    (
                        owner,
                        f"{owner} requires a direct-URL copy of {requirement.name}; repair it separately",
                    )
                )
                continue
            if dependency in blocked:
                unrepairable.append((owner, text))
                continue
            extras = ",".join(sorted(requirement.extras))
            spec = requirement.name + (f"[{extras}]" if extras else "")
            missing.setdefault(owner, {})[dependency] = (
                spec + str(requirement.specifier),
                text,
            )
        units = [
            RepairUnit(
                "; ".join(text for _, text in entries.values()),
                owner,
                None,
                "",
                (
                    RepairOption(
                        (),
                        tuple(spec for spec, _ in entries.values()),
                        {name: text for name, (_, text) in entries.items()},
                    ),
                ),
            )
            for owner, entries in sorted(missing.items())
        ]
        return units, unrepairable

    def _conflicts(self):
        """Map each version conflict to its reason and the unmet specifier."""
        conflicts = {}
        for package, causes in self.broken.items():
            for cause in causes:
                holder = canonicalize_name(cause["capper"])
                conflicts[(holder, package)] = (
                    _conflict_text(self.inventory, package, cause),
                    cause.get("specifier", ""),
                )
        return conflicts

    def _conflict_causes(self, selection, package, cause):
        """Name both sides of the conflict ``cause`` describes on ``package``."""
        normalized, name = selection
        row = self.inventory[package]
        text = _conflict_text(self.inventory, package, cause)
        if normalized not in (package, canonicalize_name(cause["capper"])):
            text = f"{name} needs {cause['capper']}; {text}"
        return [{**cause, "text": text}, cap_cause(row["name"], row["version"], text)]


def _plan_item(raw_item, inventory, ownership, prefix, downgrades=frozenset()):
    """Validate one item of pip's resolver report and return its plan entry.

    ``downgrades`` names the packages a planned conflict repair moves down;
    any other package must not move below its installed version.
    """
    metadata = raw_item.get("metadata") or {}
    name = str(metadata.get("name") or "")
    version = str(metadata.get("version") or "")
    installed = inventory.get(canonicalize_name(name))
    problem = ownership_problem(canonicalize_name(name), installed, ownership, prefix)
    if problem:
        raise UpdaterError(f"The update would replace {name} {version}: {problem}.")
    from packaging.version import InvalidVersion, Version

    try:
        proposed = Version(version)
        if (
            installed
            and proposed < Version(installed["version"])
            and canonicalize_name(name) not in downgrades
        ):
            raise UpdaterError(
                f"Refusing to downgrade {name} from {installed['version']} to {version}."
            )
    except InvalidVersion as exc:
        raise UpdaterError(f"Invalid version for {name} in the update plan.") from exc
    if installed and build_change(installed["version"], version):
        raise UpdaterError(f"Refusing to replace the installed build of {name}.")

    url, sha256 = report_download(raw_item)
    if not is_index_artifact(raw_item):
        raise UpdaterError(f"The update plan contains non-reproducible source {name}.")
    if raw_item.get("is_yanked"):
        raise UpdaterError(f"The update plan contains yanked release {name} {version}.")
    if not sha256:
        raise UpdaterError(f"The update artifact for {name} lacks a SHA-256 digest.")
    return {
        "name": name,
        "current_version": installed.get("version") if installed else None,
        "version": version,
        "sha256": sha256,
        # Kept only in memory. Transaction journals store versions and
        # hashes, never private-index URLs that may contain credentials.
        "url": url,
        "filename": wheel_filename_from_url(url),
        "requested": bool(raw_item.get("requested")),
        "requires": list(metadata.get("requires_dist") or []),
    }


def _plan_from_report(raw_plan, inventory, ownership, prefix, downgrades=frozenset()):
    """Validate pip's whole resolver report into the ordered update plan."""
    plan = []
    seen = set()
    for raw_item in raw_plan:
        metadata = raw_item.get("metadata") or {}
        name = str(metadata.get("name") or "")
        version = str(metadata.get("version") or "")
        if (
            not name
            or not SAFE_VERSION.fullmatch(version)
            or not SAFE_PROJECT_NAME.fullmatch(name)
        ):
            raise UpdaterError(
                "pip proposed an item with invalid name/version metadata."
            )
        normalized = canonicalize_name(name)
        if normalized in seen:
            raise UpdaterError(f"pip proposed {name} more than once.")
        seen.add(normalized)
        plan.append(_plan_item(raw_item, inventory, ownership, prefix, downgrades))
    return plan


def _limited_selections(targets, plan):
    """Split selections the plan does not take to their newest wheel.

    Returns ``(held, capped)``: held selections stay installed as they are;
    capped ones move, but not to the newest compatible wheel, and pip will
    still list them as outdated after a successful update (CUDA wheels
    pinned by torch through cuda-toolkit are the common case).  Each capped
    plan item gains a ``newest`` key.
    """
    planned = {canonicalize_name(item["name"]) for item in plan}
    held = {
        normalized: candidate
        for normalized, candidate in targets.items()
        if normalized not in planned
    }
    capped = {}
    for item in plan:
        normalized = canonicalize_name(item["name"])
        if normalized in targets and item["version"] != targets[normalized][1]:
            capped[normalized] = targets[normalized]
            item["newest"] = targets[normalized][1]
    return held, capped


def _hold_records(limited, reasons, installed, plan, tried):
    """Describe each limited selection so a later scan can trust the hold.

    ``tried`` names every selection of the solve, so a later scan knows which
    cappers were already tried together with the held package.
    """
    after_plan = imported_versions(installed.inventory, installed.foreign)
    after_plan.update(
        {canonicalize_name(item["name"]): item["version"] for item in plan}
    )
    records = {}
    for normalized, (name, latest) in limited.items():
        cappers = {
            cause["capper"]: cause["capper_version"]
            for cause in reasons.get(normalized, ())
        }
        records[normalized] = {
            "name": name,
            "installed": after_plan.get(normalized, ""),
            "latest": latest,
            "tried": sorted(tried),
        }
        if cappers:
            records[normalized]["cappers"] = cappers
        else:
            # pip saw a cap this explanation cannot name.  Every other package
            # is pinned at its installed version during the solve, so the same
            # installed set gives the same answer; trust the hold only while
            # the environment is exactly the one this plan produces.
            records[normalized]["environment"] = inventory_fingerprint(after_plan)
    return records


def _limitation_reasons(limited, outcome, plan, installed):
    """Name what keeps each limited selection from its newest release."""
    reasons = holdback_reasons(
        limited,
        {**installed.foreign, **installed.inventory},
        plan,
        installed.marker_env,
        outcome.newest_requires,
    )
    for normalized, causes in outcome.set_aside.items():
        # A cap the installed version already breaks is named once, in the
        # set-aside cause that says so.
        conflicts = {cause["text"] for cause in causes}
        reasons[normalized] = [
            cause
            for cause in reasons.get(normalized, [])
            if not any(text.startswith(cause["text"] + ",") for text in conflicts)
        ] + causes
    return reasons


def _report_holds(prefix, outcome, plan, installed, *, explain=True):
    """Explain new holds and caps, and remember them for the next scan.

    ``outcome`` is the ResolverOutcome, ``plan`` what pip actually chose.
    """
    held, capped = _limited_selections(outcome.targets, plan)
    limited = {**held, **capped}
    reasons = _limitation_reasons(limited, outcome, plan, installed) if limited else {}
    records = _hold_records(limited, reasons, installed, plan, outcome.targets)
    planned = {canonicalize_name(item["name"]): item["version"] for item in plan}
    for (wheel, version), (owners, parents) in installed.refused.items():
        # A new dependency can itself become an installed, capped package.
        # Keep its file refusal separate from unrelated selections.
        if wheel in planned and wheel not in outcome.targets and planned[wheel]:
            records.setdefault(
                wheel,
                {
                    "name": wheel,
                    "installed": planned[wheel],
                    "latest": version,
                    "tried": sorted(outcome.targets),
                },
            )
        for name in ({wheel} | parents) & records.keys():
            record = records[name]
            record["files"] = True
            record.setdefault("refused", []).append([wheel, version])
            for owner in owners:
                row = installed.inventory.get(owner)
                if row:
                    record.setdefault("cappers", {})[owner] = row["version"]
    cached_holds = get_cached_holds(prefix)
    # Explain every result, not only holds that are new since the last scan.
    if explain and held:
        print_held_back(held, installed.inventory, reasons)
    if explain and capped:
        print_capped(capped, plan, reasons)
    merged = {
        normalized: record
        for normalized, record in cached_holds.items()
        if normalized not in outcome.targets and isinstance(record, dict)
    }
    merged.update(records)
    if merged != cached_holds:
        set_cached_holds(prefix, merged)


def _announce_conflict_repairs(plan, broken):
    """Say which selected updates also satisfy a requirement they already broke."""
    for item in plan:
        causes = broken.get(canonicalize_name(item["name"]))
        if causes and item["requested"]:
            reasons = "; ".join(dict.fromkeys(cause["text"] for cause in causes))
            announce(
                "INFO",
                "Also repairs an existing conflict: "
                f"{item['name']} {item['current_version']} -> {item['version']} "
                f"({reasons})",
            )


def _announce_missing_wheels(names, outcome):
    """Name selections pip found no newer installable wheel for."""
    no_wheel = sorted(
        name
        for name in names
        if canonicalize_name(name) not in outcome.targets
        and canonicalize_name(name) not in outcome.rebuilt
    )
    if no_wheel:
        announce(
            "INFO",
            "No newer wheel is available for this environment: "
            + ", ".join(no_wheel)
            + " (a newer source-only release needs a manual build)",
        )


@dataclasses.dataclass(frozen=True)
class ResolverOutcome:
    """What the solve found: each selection's newest wheel and pip's plan.

    ``newest_requires`` holds each newest wheel's requirements;
    ``set_aside`` maps each selection left out of the plan because it touches
    an existing conflict to that conflict's causes; ``rebuilt`` holds the
    selections whose newest wheel is a different build, as
    ``(name, installed, newest)``; ``repairs`` names the conflict each
    repaired package fixes and ``downgrades`` the repaired packages that move
    down to fix it; ``unrepairable`` lists the conflicts left as they are,
    and ``unfixable`` maps each package whose requirements no version choice
    can satisfy to those conflicts; ``conda_capped`` maps each holder whose
    requirements only a Conda-owned package fails, with no pip-side repair,
    to its caps on that package (``{package: specifier}``).
    """

    targets: dict
    newest_requires: dict
    report: dict
    set_aside: dict
    rebuilt: dict
    repairs: dict
    downgrades: dict
    unrepairable: list
    unfixable: dict
    conda_capped: dict = dataclasses.field(default_factory=dict)


# pip settings that change where packages come from; uv cannot see them.
PIP_INDEX_SETTINGS = ("index-url", "extra-index-url", "find-links", "no-index")

# One line of uv's dry-run plan: " + name==version".
UV_PLANNED_LINE = re.compile(r"^ \+ ([A-Za-z0-9][A-Za-z0-9._-]*)==(\S+)$")


def uv_resolver(prefix):
    """Return uv's path when it can choose versions from pip's own index.

    pip's resolver backtracks through version combinations one at a time and,
    on a large environment (vllm's, with 85 selections), gives up after
    minutes with ResolutionTooDeep; uv solves the same request in seconds.
    uv is only used when pip is configured with no index of its own, since
    uv reads neither pip.conf nor PIP_* variables.
    """
    uv = shutil.which("uv")
    if uv is None or any(key.startswith("UV_") for key in os.environ):
        return None
    result = run_command(
        [*pip_command(prefix), "config", "list"], capture_output=True, timeout=60
    )
    if result.returncode != 0 or any(
        setting in result.stdout for setting in PIP_INDEX_SETTINGS
    ):
        return None
    return uv


def _uv_plan(output):
    """Read uv's dry-run plan as ``{normalized: (name, version)}``.

    Returns None when a planned package is not an exact version (a direct
    URL), since pip could not be pinned to it.
    """
    planned = {}
    for line in output.splitlines():
        if line.startswith(" + "):
            match = UV_PLANNED_LINE.match(line)
            if not match:
                return None
            planned[canonicalize_name(match.group(1))] = match.groups()
    return planned


def _uv_versions(uv, prefix, request, hooks):
    """Ask uv which version each package of ``request`` should end at.

    ``request`` is ``(requirements, constraints, upgradable)``.  Returns
    ``{normalized: (name, version)}`` for every package uv would install, or
    None when uv's plan cannot be read as exact versions.  Raises
    UnsolvableError when uv proves the request impossible.
    """
    requirements, constraints, upgradable = request
    with tempfile.TemporaryDirectory(prefix="pip-updater-uv-") as tmp:
        requirements_path = Path(tmp) / "requirements.txt"
        requirements_path.write_text("\n".join(requirements) + "\n", encoding="utf-8")
        constraints_path = Path(tmp) / "constraints.txt"
        constraints_path.write_text("\n".join(constraints) + "\n", encoding="utf-8")
        returncode, output = _uv_dry_run(
            uv,
            prefix,
            [
                *(f"--upgrade-package={name}" for name in sorted(upgradable)),
                "-c",
                str(constraints_path),
                "-r",
                str(requirements_path),
            ],
            hooks,
        )
    if returncode == 0:
        return _uv_plan(output)
    if "No solution found" in output:
        raise UnsolvableError(output.strip())
    return None


def _uv_dry_run(uv, prefix, arguments, hooks):
    """Run uv's dry-run install with ``arguments``; return ``(returncode, output)``."""
    result = stream_command(
        [
            uv,
            "pip",
            "install",
            "--dry-run",
            "--no-config",
            "--color=never",
            f"--python={environment_python(prefix)}",
            "--only-binary=:all:",
            *arguments,
        ],
        timeout=600,
        hooks=hooks,
    )
    return result.returncode, f"{result.stdout}\n{result.stderr}"


def _uv_candidate(uv, prefix, spec, installed, hooks):
    """Return the newest same-build version uv offers for ``spec``, or None.

    None means uv proved that no version satisfies the requirement, or that
    the only ones that do are a different build than ``installed``.  Any
    other uv failure stops the planning: a transient index error must not be
    mistaken for a conflict no version can repair.
    """
    name = requirement_name(spec)
    returncode, output = _uv_dry_run(
        uv, prefix, ["--no-deps", f"--upgrade-package={name}", spec], hooks
    )
    if returncode != 0:
        if "No solution found" in output:
            return None
        raise UpdaterError(
            f"uv could not look up {spec}; no update was planned.\n{output.strip()}"
        )
    planned = _uv_plan(output) or {}
    entry = planned.get(canonicalize_name(name))
    if entry is None or build_change(installed, entry[1]):
        return None
    return entry[1]


def _pinned_choice(targets, installed, planned):
    """Pin every target and every package uv plans at uv's chosen version.

    A target uv leaves alone is pinned at its installed version, so pip
    checks one exact assignment instead of searching the ranges again.
    """
    pins = []
    for normalized, (name, _newest) in targets.items():
        extras = sorted(
            extra
            for extra in installed.extras.get(normalized, ())
            if SAFE_PROJECT_NAME.fullmatch(extra)
        )
        version = planned.pop(normalized, (name, ""))[1] or str(
            (installed.inventory.get(normalized) or {}).get("version") or ""
        )
        spec = name + (f"[{','.join(extras)}]" if extras else "")
        pins.append(f"{spec}=={version}" if SAFE_VERSION.fullmatch(version) else spec)
    pins.extend(f"{name}=={version}" for name, version in planned.values())
    return pins


def _pip_solve(prefix, requirements, constraints, hooks):
    return pip_install_report(
        prefix,
        [
            "--upgrade",
            "--upgrade-strategy",
            "only-if-needed",
            "--only-binary=:all:",
            "--disable-pip-version-check",
            *requirements,
        ],
        constraints=constraints,
        action=f"Resolving updates for {prefix}",
        report_name="resolver",
        timeout=600,
        hooks=hooks,
    )


def _report_versions(report):
    """Validate each resolver candidate before using it in another constraint."""
    from packaging.version import InvalidVersion, Version

    for item in report_install_items(report, "Invalid resolver report."):
        metadata = item.get("metadata")
        if not isinstance(metadata, dict):
            raise UpdaterError("Missing package metadata in resolver report.")
        name = str(metadata.get("name") or "")
        version = str(metadata.get("version") or "")
        if not SAFE_PROJECT_NAME.fullmatch(name) or not SAFE_VERSION.fullmatch(version):
            raise UpdaterError("Invalid package name or version in resolver report.")
        try:
            Version(version)
        except InvalidVersion as exc:
            raise UpdaterError(
                f"Invalid version for {name} in resolver report."
            ) from exc
        yield canonicalize_name(name), version


def _solve(prefix, request, installed, hooks, uv):
    """
    Pip's version ranges compare public versions. If backtracking picks
    another build, reject that version and let both solvers search again.
    """
    while True:
        report = _solve_once(prefix, request, installed, hooks, uv)
        incompatible = {}
        for name, version in _report_versions(report):
            row = installed.inventory.get(name)
            if row and build_change(row["version"], version):
                if (name, version) in installed.refused:
                    raise UpdaterError(f"Cannot resolve a matching build for {name}.")
                incompatible[name, version] = ((), set())
        if not incompatible:
            return report
        installed = dataclasses.replace(
            installed, refused=installed.refused | incompatible
        )


def _solve_once(prefix, request, installed, hooks, uv):
    """Ask for the joint plan that moves only what ``request`` names.

    ``request`` is ``(targets, specs, fixed, floors, dropped_caps, free)``:
    packages that may move within their range, extra requirement specs, the
    names ``specs`` pin, the packages a group repair may move up as far as
    the solve needs, the broken caps the solve leaves unenforced, and the
    packages a last-resort repair may also move down.  With ``uv``, uv
    chooses the versions (keeping every floor and free package it can) and
    pip checks exactly those and writes the report; pip searches the ranges
    itself only when uv is unavailable or pip rejects uv's choice.  pip's
    ``--upgrade`` moves every named package to its newest release, so floors
    and free packages are never named to pip: the ones uv moved reach it as
    exact pins, the rest as constraints, and a request with free packages
    has no pip-only answer at all.
    """
    targets, specs, fixed, floors, dropped, free = request
    requirements = [*installed.specs(targets), *specs]
    loose = set(floors) | set(free)
    if uv is not None:
        try:
            planned = _uv_versions(
                uv,
                prefix,
                (
                    [*installed.specs(targets, floors, free), *specs],
                    installed.constraints(targets, set(fixed) | loose, dropped),
                    targets,
                ),
                hooks,
            )
        except UnsolvableError:
            planned = None  # pip is authoritative, including for private indexes.
        if planned is not None:
            moved = {name for name in planned if name in loose}
            try:
                return _pip_solve(
                    prefix,
                    [*requirements, *_pinned_choice(targets, installed, planned)],
                    installed.constraints(targets, set(fixed) | moved, dropped),
                    hooks,
                )
            except UnsolvableError:
                pass
    if free:
        raise UnsolvableError("pip cannot search for a plan that moves packages down.")
    return _pip_solve(
        prefix, requirements, installed.constraints(targets, fixed, dropped), hooks
    )


def _split_rebuilt(found, inventory):
    """Split newest wheels into targets and swaps of the installed build."""
    targets = {}
    rebuilt = {}
    for normalized, (name, newest) in found.items():
        installed_version = str(inventory[normalized].get("version"))
        if build_change(installed_version, newest):
            rebuilt[normalized] = (name, installed_version, newest)
        else:
            targets[normalized] = (name, newest)
    return targets, rebuilt


def _plan_pins(report):
    """Pin every package a pip report plans at its planned version."""
    items = [
        item.get("metadata") or {}
        for item in report_install_items(
            report, "pip's resolver report did not contain an install list."
        )
    ]
    return (
        [f"{item.get('name')}=={item.get('version')}" for item in items],
        {canonicalize_name(str(item.get("name"))) for item in items},
    )


def _repair_side(option, options):
    """Name what one of several repair options updates, for its step label.

    A version conflict can be repaired from either side, and a group solve
    is retried alone; without this the solves log identical lines.
    """
    if len(options) < 2:
        return ""
    moves = ", ".join(f"{name} to {version}" for _, (name, version) in option.packages)
    label = f" · update {moves}" if moves else ""
    if option.fixed and not option.packages:
        names = ", ".join(requirement_name(spec) or spec for spec in option.specs)
        label = f" · moving {names} down"
    if option.relaxed:
        label += " · allowing downgrades"
    elif moves and not option.grouped and any(other.grouped for other in options):
        label += " · alone"
    return label


def _moved_between(before, after):
    """Name the packages whose planned version differs between two reports."""
    previous = {
        canonicalize_name(str((item.get("metadata") or {}).get("name"))): str(
            (item.get("metadata") or {}).get("version")
        )
        for item in before.get("install") or []
    }
    moved = set()
    for item in after.get("install") or []:
        metadata = item.get("metadata") or {}
        normalized = canonicalize_name(str(metadata.get("name")))
        if previous.get(normalized) != str(metadata.get("version")):
            moved.add(normalized)
    return moved


def _moved_down(report, inventory, names):
    """Name the packages among ``names`` the report plans below installed."""
    # packaging is importable: planning already parsed every requirement.
    from packaging.version import (  # pylint: disable=import-outside-toplevel
        InvalidVersion,
        Version,
    )

    down = set()
    for item in report.get("install") or []:
        metadata = item.get("metadata") or {}
        normalized = canonicalize_name(str(metadata.get("name")))
        if normalized not in names:
            continue
        try:
            planned = Version(str(metadata.get("version")))
            installed = Version(str(inventory[normalized].get("version") or ""))
        except (InvalidVersion, KeyError):
            continue
        if planned < installed:
            down.add(normalized)
    return down


def _grow_plan(
    solve,
    base,
    units,
    group=frozenset(),
    dropped=frozenset(),
    inventory=None,
    keep_up=frozenset(),
):
    """Solve the selections, then add each unit that fits around that plan.

    ``solve(request, label)`` returns pip's report for a ``(targets, specs,
    fixed, floors, dropped_caps, free)`` request.  ``base`` holds the
    selections that can always stay as installed.  Each unit ``(key, label,
    [RepairOption])`` is then tried with everything planned so far pinned,
    so the solve searches only that unit's own versions and rejects an
    impossible one quickly; a grouped option also floors every package in
    ``group`` that the plan has not pinned, so packages tied to the repaired
    one (an exporter pinned to its SDK's minor version) move with it, with
    ``dropped`` caps left unenforced; a relaxed option frees those packages
    to move down too, except the ``keep_up`` selections, and records in the
    kept option which ones did (judged against ``inventory``).  A unit that
    did not fit is tried again after a later unit changed the plan
    (fastapi-cli fits only once typer has moved).  Returns ``(report, kept
    options, keys of units that did not fit)``; a kept option tags every
    package its solve moved with its reason.
    """
    report = {"install": []}
    if base:
        report = solve(
            (base, [], (), frozenset(), frozenset(), frozenset()),
            f"Solving {count_label(len(base), 'selected package')}",
        )
    kept = []
    pending = list(enumerate(units, 1))
    retry = ""
    while pending:
        failed = []
        for position, (key, label, options) in pending:
            for option in options:
                request = _unit_request(option, report, group, dropped, keep_up)
                free = request[5]
                try:
                    grown = solve(
                        request,
                        f"[{position}/{len(units)}] {label}"
                        f"{_repair_side(option, options)}{retry}",
                    )
                except UnsolvableError:
                    continue
                reason = key[2]
                tags = dict(option.tags)
                moved = _moved_between(report, grown)
                if reason is not None:
                    for name in moved - set(tags):
                        tags[name] = reason
                downgraded = frozenset()
                if option.relaxed:
                    downgraded = frozenset(
                        _moved_down(grown, inventory or {}, moved & free)
                    )
                    for name in downgraded:
                        tags[name] = f"{tags[name]}; moved down to fit"
                kept.append(
                    dataclasses.replace(option, tags=tags, downgraded=downgraded)
                )
                report = grown
                break
            else:
                failed.append((position, (key, label, options)))
        if len(failed) == len(pending):
            break
        pending = failed
        retry = " (retry after the plan changed)"
    return report, kept, [key for _, (key, *_rest) in pending]


def _unit_request(option, report, group, dropped, keep_up):
    """Build the solve request for ``option`` around the plan in ``report``.

    Everything the report plans is pinned at its planned version; a grouped
    option floors the rest of ``group``, and a relaxed one frees those (not
    the ``keep_up`` selections) to move down as well.
    """
    pins, fixed = _plan_pins(report)
    targets = dict(option.packages)
    floors = free = frozenset()
    if option.grouped:
        floors = group - set(targets) - fixed - option.fixed
    if option.relaxed:
        floors, free = floors & keep_up, floors - keep_up
    return (
        targets,
        [*pins, *option.specs],
        fixed | option.fixed,
        floors,
        dropped if option.grouped else frozenset(),
        free,
    )


def _removal_proofs(solve, units, failed, group, dropped, keep_up):
    """Solve each failed last-resort unit once more without the plan's pins.

    A unit fails under the exact pins of everything planned before it, which
    proves nothing about its holder.  Its relaxed option solved against an
    empty plan is the freest request this planning allows: every updatable
    package may move either way (selections only up), the holder's own caps
    are dropped, everything else stays pinned.  Returns ``{holder: [moved
    package names]}`` for the holders that solve this way; they are not
    removed but repaired in a later round, once the other changes are
    applied.  A holder whose freest request fails has no version choice the
    updater may make, which is what a removal requires.
    """
    by_key = {key: (label, options) for key, label, options in units}
    proofs = {}
    for key in failed:
        label, options = by_key[key]
        if key[0] != "downgrade" or not options:
            continue
        request = _unit_request(options[-1], {"install": []}, group, dropped, keep_up)
        try:
            report = solve(request, f"{label} · without the other planned changes")
        except UnsolvableError:
            continue
        proofs[key[1]] = sorted(
            str((item.get("metadata") or {}).get("name"))
            for item in report.get("install") or []
        )
    return proofs


def _downgrade_problem(package, inventory, updatable):
    """Return why ``package`` cannot be moved down to repair a conflict."""
    if package not in updatable:
        return "the updater may not replace it"
    if "+" in str(inventory[package].get("version") or ""):
        return "its installed build is not on the index"
    return None


def _downgrade_units(
    installed,
    found,
    triage,
    updatable,
    selected,
    unfixable,
    owned=frozenset(),
    capped=None,
):
    """Build one last-resort unit per holder the triage found no upgrade for.

    The triage judged the holder by its newest release only, so the unit
    first moves the holder itself up, with its tied packages free to move up
    and then alone: pip may stop at an older release that accepts the
    packages the newest one rejects.  Failing that, it moves every package
    the holder's unrepairable requirements reject into the required range
    at once, with everything else pinned, so the holder ends up whole.  A
    ``selected`` package never moves down for this: such a unit keeps only
    the holder's upgrades and its failure is reported, not taken as proof.
    The last option is the same request relaxed: every other updatable
    package may move either way (see _grow_plan), and it doubles as the
    removal proof (_removal_proofs).  A holder with a requirement that
    cannot be met even by a downgrade (a differently built package, or a
    missing requirement the updater may not install) is recorded in
    ``unfixable`` with every reason unless its own upgrade can still be
    tried.  A package in ``owned`` (Conda's) is never replaced by pip and
    never grounds for removing its holder: the holder's caps on it are
    recorded in ``capped`` instead, for Conda to move it (see _conda_moves).
    """
    capped = {} if capped is None else capped
    by_holder = {}
    for holder, package, cause in triage.unrepairable:
        by_holder.setdefault(holder, []).append((package, cause))
    units = []
    for holder, conflicts in sorted(by_holder.items()):
        reasons = [
            _conflict_text(installed.inventory, package, cause)
            for package, cause in conflicts
        ]
        if holder in unfixable:
            unfixable[holder].extend(reasons)
            continue
        blockers = []
        specs, fixed, tags = [], set(), {}
        conda_caps = {}
        for (package, cause), reason in zip(conflicts, reasons):
            if package in owned:
                blockers.append(f"{reason} (Conda owns it)")
                conda_caps[package] = str(cause.get("specifier", ""))
                continue
            problem = _downgrade_problem(package, installed.inventory, updatable)
            if problem:
                blockers.append(f"{reason} ({problem})")
                continue
            row = installed.inventory[package]
            specs.append(f"{row['name']}{cause.get('specifier', '')}")
            fixed.add(package)
            tags[package] = f"{reason}; moved down to fit"
        reason = "; ".join(blockers or reasons)
        up = ()
        if holder in found and holder in updatable:
            up = ((holder, found[holder]),)
        options = [
            RepairOption(up, (), {holder: reason}, grouped=grouped)
            for grouped in (True, False)
            if up
        ]
        kind = "downgrade"
        protected = sorted(
            installed.inventory[package]["name"] for package in fixed & selected
        )
        if protected and not blockers:
            kind = "repair"
            reason += (
                " (selected packages cannot move below their installed versions: "
                + ", ".join(protected)
                + ")"
            )
        elif not blockers:
            options.append(RepairOption((), tuple(specs), tags, frozenset(fixed)))
        if kind == "downgrade" and options:
            # The freest request: the holder up (if it can move), the rejected
            # packages into range (unless one may not move at all), and every
            # other updatable package free to move either way.
            down = not blockers
            options.append(
                RepairOption(
                    up,
                    tuple(specs) if down else (),
                    {holder: reason, **(tags if down else {})},
                    frozenset(fixed) if down else frozenset(),
                    True,
                    True,
                )
            )
        if conda_caps and len(conda_caps) == len(blockers):
            capped[holder] = conda_caps
        if not options and kind == "downgrade":
            if holder not in capped:
                unfixable.setdefault(holder, []).extend(blockers or reasons)
            continue
        if options and not options[0].packages:
            names = ", ".join(
                installed.inventory[package]["name"] for package in sorted(fixed)
            )
            label = f"downgrade {names} to repair: {reason}"
        else:
            label = f"repair: {reason}"
        units.append(((kind, holder, reason), label, options))
    return units


def _resolver_units(
    installed,
    found,
    selected,
    repairable,
    triage,
    updatable,
    grouping=True,
    owned=frozenset(),
):
    """Build the units the plan grows by: repairs, downgrades, then selections.

    ``repairable`` is ``(repair units, blocked)`` from repair_units;
    ``found`` maps every candidate to its newest wheel.  A repair option is
    usable only when each package it moves has a newer wheel of the same
    build and the triage did not pin it (a party to a conflict no upgrade
    repairs stays where it is while the other conflicts are repaired); with
    ``grouping`` each is tried with its tied packages free to move up first,
    then alone, then with them free to move down as a last resort.  A
    missing requirement may still fit an older wheel. Returns ``(base targets,
    units, exposure, unfixable, parties, capped)``, where ``unfixable`` maps each holder with a
    requirement no upgrade or downgrade can satisfy to the reasons,
    ``parties`` each package of a repairable conflict to that conflict, and
    ``capped`` each holder whose only blockers are Conda-``owned`` packages
    to its caps on them (``{package: specifier}``).
    """
    repair_units, blocked = repairable
    unfixable = {}
    for holder, reason in blocked:
        unfixable.setdefault(holder, []).append(reason)
    unrepairable = {(holder, package) for holder, package, _ in triage.unrepairable}
    grown = []
    parties = {}
    for unit in repair_units:
        if (unit.holder, unit.package) in unrepairable:
            continue  # the triage found no upgrade; a downgrade unit follows
        usable = [
            RepairOption(
                tuple((name, found[name]) for name in option.packages),
                option.specs,
                option.tags,
                option.fixed,
                grouped,
                relaxed,
            )
            for option in unit.options
            if all(
                name in found and name not in triage.pinned for name in option.packages
            )
            for grouped, relaxed in (
                ((True, False), (False, False), (True, True))
                if grouping
                else ((False, False),)
            )
        ]
        kind = "missing" if unit.package is None else "repair"
        if usable:
            grown.append(
                ((kind, unit.holder, unit.reason), f"repair: {unit.reason}", usable)
            )
            for name in (unit.holder, unit.package):
                if name is not None:
                    parties.setdefault(name, unit.reason)
        else:
            # Nothing to solve with: reported, never taken as proof of anything.
            grown.append(
                (("repair", unit.holder, unit.reason), f"repair: {unit.reason}", [])
            )
    capped = {}
    grown.extend(
        _downgrade_units(
            installed, found, triage, updatable, set(selected), unfixable, owned, capped
        )
    )
    exposure = installed.exposure(selected)
    grown.extend(
        (
            ("selection", normalized, None),
            (
                f"{selected[normalized][0]} -> {selected[normalized][1]}, "
                "which touches an existing conflict"
            ),
            [RepairOption(((normalized, selected[normalized]),), (), {})],
        )
        for normalized in sorted(exposure)
    )
    base = {name: target for name, target in selected.items() if name not in exposure}
    return base, grown, exposure, unfixable, parties, capped


def _repair_candidates(repairable, inventory, wanted):
    """Return the display names of packages a repair may update."""
    return [
        inventory[normalized]["name"]
        for normalized in sorted(
            {
                package
                for unit in repairable[0]
                for option in unit.options
                for package in option.packages
            }
            - wanted
        )
    ]


def _planned_edges(report, installed):
    """Pair each planned package with the names its planned version requires.

    Only applicable requirements count, as for the installed edges: a marker
    is evaluated for this environment, and an extra-gated requirement only
    when some package, installed or planned, requests that extra.
    """
    rows = [
        {
            "name": str(metadata.get("name")),
            "version": str(metadata.get("version")),
            "requires": list(metadata.get("requires_dist") or []),
        }
        for item in report.get("install") or []
        for metadata in ((item.get("metadata") or {}),)
    ]
    try:
        parsed = _parsed_requirement_sources(
            {**installed.foreign, **installed.inventory}, rows
        )
    except UpdaterError:
        # A planned requirement that cannot be read only loses its edges: the
        # packages it brings along keep their option's tag.  The plan itself
        # was already verified by pip.
        return []
    if parsed is None:
        return []
    extras = _active_extras(parsed, installed.marker_env)
    planned = {canonicalize_name(row["name"]) for row in rows}
    return [
        (owner, canonicalize_name(requirement.name))
        for name, _version, requirements in parsed
        for owner in (canonicalize_name(str(name)),)
        if owner in planned
        for requirement in requirements
        if _marker_applies(requirement, extras.get(owner, set()), installed.marker_env)
    ]


def _attributed(installed, kept, parties, report):
    """Explain each package a solve moved by the package or conflict behind it.

    The first group solve moves every package whose installed requirements
    the floors no longer allow, whatever conflict that solve was labeled
    with, and a missing requirement's install brings its own dependencies
    along.  Packages an option moves on purpose (its targets, downgrades,
    and the requirements it installs) keep their own tags; a moved package
    that is a party to a repairable conflict is explained by that conflict;
    every other moved package by the nearest of those it is tied to through
    an applicable requirement, in the installed or the planned versions (an
    exporter pinned to its SDK, the transport that exporter's new release
    adds, the certifi that requests brings).
    """
    repairs = {}
    own = set()
    for option in kept:
        repairs.update(option.tags)
        own.update(dict(option.packages))
        own.update(option.fixed)
        own.update(option.downgraded)
        own.update(canonicalize_name(requirement_name(spec)) for spec in option.specs)
    if not repairs:
        return {}
    moved = set(repairs)
    names = {
        canonicalize_name(str(metadata.get("name"))): str(metadata.get("name"))
        for item in report.get("install") or []
        for metadata in ((item.get("metadata") or {}),)
    }
    neighbors = {}
    for owner, dependency in [
        *(
            (owner, canonicalize_name(requirement.name))
            for owner, requirement in installed.edges
        ),
        *_planned_edges(report, installed),
    ]:
        if owner in moved and dependency in moved:
            neighbors.setdefault(owner, set()).add(dependency)
            neighbors.setdefault(dependency, set()).add(owner)
    seeds = moved & (own | set(parties))
    explained = {name: parties[name] for name in seeds - own}
    pending = sorted(seeds)
    while pending:
        name = pending.pop(0)
        for neighbor in sorted(neighbors.get(name, ())):
            if neighbor in explained or neighbor in own:
                continue
            if name in seeds:
                display = names.get(name) or installed.row(name)["name"]
                explained[neighbor] = (
                    f"moves with {display}: {parties.get(name) or repairs[name]}"
                )
            else:
                explained[neighbor] = explained[name]
            pending.append(neighbor)
    repairs.update(explained)
    return repairs


def _outcome(
    found, selected, grown, exposure, unfixable, repairs, proofs=None, capped=None
):
    """Assemble the ResolverOutcome from what the plan kept and dropped.

    ``found`` is ``(newest_requires, rebuilt selections)`` from the wheel
    search; ``grown`` is ``(report, kept options, failed unit keys)`` and
    ``repairs`` the attributed reason for every package they move.  A failed
    missing-requirement or last-resort unit proves its holder cannot be made
    whole, so the holder joins ``unfixable``, unless ``proofs`` (see
    _removal_proofs) shows a free solve that does make it whole: then it is
    only reported, like a failed upgrade repair, since nothing proves a
    later release cannot fit.  ``capped`` holds the holders only a
    Conda-owned package fails (see _run_resolver); their units' failures
    are neither reported here nor taken as proof: Conda is asked to move
    the package instead.
    """
    newest_requires, rebuilt = found
    capped = capped or {}
    report, kept, failed = grown
    downgrades = {}
    for option in kept:
        downgrades.update(
            {name: option.tags[name] for name in option.fixed | option.downgraded}
        )
    unrepairable = []
    remaining = {holder: list(reasons) for holder, reasons in unfixable.items()}
    for kind, ident, reason in failed:
        if kind == "repair":
            unrepairable.append(reason)
        elif kind == "downgrade" and ident in capped:
            continue
        elif kind == "downgrade" and ident in (proofs or {}):
            unrepairable.append(
                f"{reason} (a repair exists by moving "
                + ", ".join(proofs[ident])
                + "; it does not fit with the other planned changes and is tried "
                "again after this update)"
            )
        elif kind in {"missing", "downgrade"}:
            remaining.setdefault(ident, []).append(reason)
    return ResolverOutcome(
        targets=selected,
        newest_requires=newest_requires,
        report=report,
        set_aside={
            ident: exposure[ident] for kind, ident, _ in failed if kind == "selection"
        },
        rebuilt=rebuilt,
        repairs=repairs,
        downgrades=downgrades,
        unrepairable=unrepairable,
        unfixable=remaining,
        conda_capped=capped,
    )


def _newest_wheels(prefix, names, inventory, repairable, hooks):
    """Find the newest same-build wheel of every selection and repair candidate.

    Returns ``(found, (newest_requires, rebuilt selections), selected)``:
    every candidate's target, the requirements of each newest wheel with the
    selections whose newest wheel is a different build, and the selections'
    targets.
    """
    wanted = {canonicalize_name(name) for name in names}
    candidates = [*names, *_repair_candidates(repairable, inventory, wanted)]
    if not candidates:
        return {}, ({}, {}), {}
    constraints = []
    for name in names:
        version = inventory[canonicalize_name(name)]["version"]
        if _on_prerelease(version):
            candidate = _same_build_update(prefix, name, version, preview=True)
            if candidate:
                constraints.append(f"{name}=={candidate}")
    found, newest_requires = _compatible_wheel_targets(
        prefix, candidates, hooks, constraints=constraints
    )
    found, rebuilt = _split_rebuilt(found, inventory)
    matching = {}
    for key, (name, current, _) in rebuilt.items():
        version = _same_build_update(prefix, name, current)
        if version:
            matching[name] = version
    if matching:
        alternatives, requirements = _compatible_wheel_targets(
            prefix,
            list(matching),
            hooks,
            constraints=[f"{name}=={version}" for name, version in matching.items()],
        )
        for key, candidate in alternatives.items():
            if not build_change(inventory[key]["version"], candidate[1]):
                found[key] = candidate
                newest_requires[key] = requirements[key]
                rebuilt.pop(key)
    return (
        found,
        (
            newest_requires,
            {name: value for name, value in rebuilt.items() if name in wanted},
        ),
        {name: target for name, target in found.items() if name in wanted},
    )


def _logged_solve(progress, label, solve):
    """Run one solve as a named step, logging whether it found a plan."""
    progress.begin_step(label)
    try:
        report = solve()
    except UnsolvableError:
        # Not "left out": another repair option or a retry may still fit, and
        # the units that never fit are reported once resolution ends.
        progress.end_step("no solution")
        raise
    progress.end_step("solved")
    return report


def _triage(prefix, installed, found, newest_requires, updatable, uv, progress):
    """Classify the existing conflicts, logging the step on the dashboard.

    Without uv there is no quick way to ask the index which versions fit, so
    every conflict counts as repairable and the plan grows one package at a
    time; resolve_update_plan announces that limitation.
    """
    if uv is None or not installed.broken:
        return ConflictTriage(
            (), frozenset(installed.inventory) - updatable, frozenset()
        )
    hooks = StreamHooks(progress.watch, progress.note, progress.tick)
    conflicts = sum(len(causes) for causes in installed.broken.values())
    progress.begin_step(
        f"Checking which of {count_label(conflicts, 'conflict')} an update can repair"
    )
    triage = installed.classify(
        updatable,
        found,
        newest_requires,
        lambda spec, version: _uv_candidate(uv, prefix, spec, version, hooks),
    )
    progress.end_step(
        f"{count_label(len(triage.unrepairable), 'conflict')} beyond any update"
    )
    return triage


def _run_resolver(
    prefix, names, installed, repairable, updatable, owned=frozenset(), *, uv
):
    """Find each candidate's newest wheel, then grow the joint plan with pip.

    The plan starts from the selections that can always stay as installed.
    Repairs of existing conflicts (``repairable``, from repair_units), the
    downgrades left for conflicts no upgrade repairs, and then the selections
    that touch an existing conflict are tried one at a time around that plan,
    each kept only if pip can solve it with everything kept before it.  Every
    solve is logged as a step, so a long one stays visible.  A holder only a
    Conda-``owned`` package fails, with no pip-side repair left (its own
    upgrade failed, or it has none), is handed back as ``conda_capped``.
    """
    progress = ResolverProgress(names)
    progress.phase = "Discovering compatible wheels"
    progress.tick()
    hooks = StreamHooks(progress.watch, progress.note, progress.tick)
    try:
        found, searched, selected = _newest_wheels(
            prefix, names, installed.inventory, repairable, hooks
        )
        triage = _triage(prefix, installed, found, searched[0], updatable, uv, progress)
        base, units, exposure, unfixable, parties, capped = _resolver_units(
            installed,
            found,
            selected,
            repairable,
            triage,
            updatable,
            uv is not None,
            owned,
        )
        grown = ({"install": []}, [], [])
        proofs = {}
        if base or units:
            progress.phase = "Resolving dependencies"

            def solve(request, label):
                return _logged_solve(
                    progress,
                    label,
                    lambda: _solve(prefix, request, installed, hooks, uv),
                )

            group = (
                frozenset(installed.inventory) - triage.pinned if uv else frozenset()
            )
            keep_up = frozenset(selected)
            grown = _grow_plan(
                solve,
                base,
                units,
                group,
                triage.dropped_caps,
                installed.inventory,
                keep_up,
            )
            proofs = _removal_proofs(
                solve, units, grown[2], group, triage.dropped_caps, keep_up
            )
    except BaseException:
        progress.finish(False)
        raise
    progress.finish(True)
    # A capped holder whose own upgrade fit (its unit was kept) is repaired by
    # pip; one with a free solve ahead (proofs) waits for the next round.
    tried = {key[1] for key, _, _ in units if key[0] == "downgrade"}
    failed = {key[1] for key in grown[2] if key[0] == "downgrade"}
    pending = {
        holder: caps
        for holder, caps in capped.items()
        if (holder not in tried or holder in failed) and holder not in proofs
    }
    return _outcome(
        searched,
        selected,
        grown,
        exposure,
        unfixable,
        _attributed(installed, grown[1], parties, grown[0]),
        proofs,
        pending,
    )


def _announce_unrepairable(outcome):
    """Name the existing conflicts this plan leaves as they are."""
    if outcome.unrepairable:
        announce(
            "INFO",
            "These conflicts already existed, and no update of the packages "
            "involved repairs them:",
        )
        for reason in sorted(set(outcome.unrepairable)):
            print(f"      {reason}", flush=True)


def _announce_removals(plan):
    """Say which packages the plan removes, and why nothing else fits."""
    for item in _by_name(plan):
        if item.get("remove"):
            announce(
                "INFO",
                f"Removing {item['name']} {item['current_version']}: no version "
                f"choice satisfies its requirements ({item['remove']})",
            )


def removal_problem(normalized, inventory, ownership, prefix, dependents, shared):
    """Return why ``normalized`` must not be uninstalled, or None.

    pip uninstalls by RECORD, so the same metadata contract as a replacement
    is required, except that a direct-URL install is removable: nothing has
    to be reproduced.  A package another installed package requires, or one
    whose RECORD claims a file a staying package also claims, stays.
    """
    installed = inventory.get(normalized)
    if installed is None:
        return "it is not installed"
    if normalized in PROTECTED_BOOTSTRAP_PACKAGES or normalized in CONDA_RUNTIME:
        return "bootstrap tooling is protected"
    if normalized in ownership["distributions"]:
        return "owned by conda"
    if installed.get("installer") not in UPDATABLE_INSTALLERS:
        return f"installer is {installed.get('installer') or 'unknown'}"
    metadata_path = Path(installed.get("metadata_path", ""))
    if not _is_within(metadata_path, prefix):
        return "outside the selected environment"
    if not str(metadata_path).endswith(".dist-info"):
        return "legacy package metadata has no supported wheel uninstall contract"
    legacy_scripts = metadata_path / "scripts"
    if legacy_scripts.is_dir() or legacy_scripts.is_symlink():
        return "legacy script metadata can remove files outside its RECORD"
    if not (metadata_path / "RECORD").is_file():
        return "installed RECORD is missing"
    needed_by = sorted(dependents.get(normalized, ()))
    if needed_by:
        return f"{', '.join(needed_by)} still require it"
    sharers = sorted(
        {
            claimant
            for claimants in shared.values()
            if normalized in claimants
            for claimant in claimants
        }
        - {normalized}
    )
    if sharers:
        return f"it shares installed files with {', '.join(sharers)}"
    return None


def _removable(prefix, installed, ownership, unfixable):
    """Split packages no version choice can satisfy into removals and keeps.

    Returns ``({normalized: reason}, [explanations])``: the packages the plan
    removes with every unmet requirement as the reason, and one line per
    package that stays, saying why it cannot be removed.  A package is still
    required when any applicable requirement names it (``installed.edges``:
    an activated extra and a user-site package count), and a user-site holder
    always stays: the updater never
    modifies the user site.
    """
    if not unfixable:
        return {}, []
    inventory = installed.inventory
    dependents = {}
    for owner, requirement in installed.edges:
        dependents.setdefault(canonicalize_name(requirement.name), set()).add(owner)
    _, _, shared = installed_file_owners(prefix, inventory)
    removals, kept = {}, []
    for normalized, reasons in sorted(unfixable.items()):
        reason = "; ".join(dict.fromkeys(reasons))
        if normalized in installed.foreign:
            name = installed.foreign[normalized]["name"]
            kept.append(
                f"{reason} ({name} lives in the user site, which the updater "
                "never modifies)"
            )
            continue
        problem = removal_problem(
            normalized, inventory, ownership, prefix, dependents, shared
        )
        if problem:
            name = inventory[normalized]["name"]
            kept.append(f"{reason} ({name} cannot be removed: {problem})")
        else:
            removals[normalized] = reason
    return removals, kept


def _removal_item(row, reason):
    """Return the plan entry that uninstalls ``row``."""
    return {
        "name": str(row["name"]),
        "current_version": str(row.get("version") or ""),
        "version": None,
        "sha256": None,
        "url": None,
        "filename": None,
        "requested": False,
        "requires": [],
        "remove": reason,
    }


def _announce_rebuilt(outcome):
    """Name selections whose newest wheel would swap their installed build."""
    for name, installed, newest in sorted(outcome.rebuilt.values()):
        announce(
            "INFO",
            f"{name} stays at {installed}: the newest wheel pip finds, {newest}, "
            "is a different build",
        )


def _announce_set_aside(outcome):
    """Say which selections were left out because of an existing conflict."""
    if outcome.set_aside:
        names = sorted(
            outcome.targets[normalized][0] for normalized in outcome.set_aside
        )
        announce(
            "INFO",
            ", ".join(names)
            + " could not be planned with the rest: each touches a dependency "
            "conflict this environment already has, so they stay as they are.",
        )


# A conflict repair must never replace the interpreter or its installer.
CONDA_NEVER_MOVED = CONDA_RUNTIME | {"pip"}
MAX_CONDA_CANDIDATES = 5


def _conda_channel_base(record):
    """Return the record's channel without its subdir, when it is a plain URL."""
    channel = record.get("channel")
    if (
        not isinstance(channel, str)
        or not CONDA_CHANNEL_URL.fullmatch(channel)
        or "/t/" in channel
    ):
        return None
    subdir = record.get("subdir")
    if isinstance(subdir, str) and subdir and channel.endswith("/" + subdir):
        channel = channel[: -len(subdir) - 1]
    return channel


def _conda_candidates(record, specifier):
    """Return the versions Conda offers for ``record`` inside ``specifier``.

    Newest first, the installed version left out.  The record's own channel
    is searched when it is a plain URL, otherwise the configured channels.
    """
    # packaging is importable: the caller parsed every requirement with it.
    from packaging.version import (  # pylint: disable=import-outside-toplevel
        InvalidVersion,
        Version,
    )

    command = [conda_executable(), "search", "--json"]
    base = _conda_channel_base(record)
    if base:
        command += ["--override-channels", "-c", base]
    result = run_command([*command, record["name"]], capture_output=True, timeout=300)
    if result.returncode != 0:
        raise command_failure("Searching Conda", result, max_lines=8)
    found = parse_json_output(result.stdout, f"searching Conda for {record['name']}")
    entries = found.get(record["name"]) if isinstance(found, dict) else None
    versions = {}
    for entry in entries if isinstance(entries, list) else ():
        raw = entry.get("version") if isinstance(entry, dict) else None
        if not isinstance(raw, str) or raw == record["version"]:
            continue
        try:
            parsed = Version(raw)
        except InvalidVersion:
            continue
        if specifier.contains(parsed, prereleases=False):
            versions[raw] = parsed
    return sorted(versions, key=versions.get, reverse=True)


def _conda_actions(prefix, specs, mode, progress=None):
    """Read exact before/after builds. Never treat a solver error as no updates."""
    hooks = (
        StreamHooks(on_start=progress.watch, on_tick=progress.tick)
        if progress
        else None
    )
    result = stream_command(
        [
            conda_executable(),
            "install",
            "-p",
            str(prefix),
            "--dry-run",
            "--json",
            mode,
            *specs,
        ],
        timeout=600,
        merge_stderr=False,
        hooks=hooks,
    )
    if result.returncode:
        with contextlib.suppress(ValueError):
            error = json.loads(result.stdout)
            if isinstance(error, dict) and error.get("exception_name") in {
                "UnsatisfiableError",
                "LibMambaUnsatisfiableError",
                "PackagesNotFoundError",
                "PackagesNotFoundInChannelsError",
            }:
                raise UnsolvableError(
                    str(error.get("message") or "No compatible Conda plan.")
                )
        raise command_failure("Checking Conda updates", result, max_lines=8)
    report = parse_json_output(result.stdout, "reading Conda's dry run")
    if not isinstance(report, dict) or report.get("success") is not True:
        raise UpdaterError("Conda did not confirm a successful solve.")
    actions = report.get("actions", {})
    if not isinstance(actions, dict) or (
        actions and actions.get("PREFIX") != str(prefix)
    ):
        raise UpdaterError("Conda returned an invalid plan or a different environment.")
    changes = {}
    for key in ("UNLINK", "LINK"):
        entries = actions.get(key, [])
        if not isinstance(entries, list):
            raise UpdaterError(f"Invalid Conda {key} plan.")
        builds = {}
        for entry in entries:
            if not isinstance(entry, dict):
                raise UpdaterError(f"Invalid Conda {key} record.")
            name, version, build, channel = (
                entry.get(field)
                for field in ("name", "version", "build_string", "base_url")
            )
            if (
                not all(
                    isinstance(value, str) and value
                    for value in (name, version, build, channel)
                )
                or not SAFE_PROJECT_NAME.fullmatch(name)
                or not SAFE_VERSION.fullmatch(version)
                or not SAFE_VERSION.fullmatch(build)
                or name in builds
            ):
                raise UpdaterError(f"Invalid or duplicate Conda {key} package.")
            builds[name] = (version, build, channel.rstrip("/"))
        changes[key] = builds
    return changes["UNLINK"], changes["LINK"]


def _conda_offers(prefix, inventory, ownership, progress):
    """Ask the owning channel about Python distributions independently of PyPI."""
    from packaging.version import InvalidVersion, Version

    records = {}
    specs = set()
    for key, record in ownership["records"].items():
        name, version = record["name"], record["version"]
        channel = _conda_channel_base(record)
        if (
            key not in inventory
            or not channel
            or name in CONDA_RUNTIME
            or not isinstance(name, str)
            or not SAFE_PROJECT_NAME.fullmatch(name)
            or not isinstance(version, str)
            or not SAFE_VERSION.fullmatch(version)
            or inventory[key]["version"] != version
            or inventory[key]["metadata_path"] != record["metadata_path"]
        ):
            continue
        records[name] = (key, record)
        specs.add(f"{channel}::{name}>={version}")
    if not specs:
        return []
    try:
        before, after = _conda_actions(
            prefix, sorted(specs), "--freeze-installed", progress
        )
    except UnsolvableError:
        if progress is None:
            raise
        progress.conda_hold = True
        return []
    if progress is not None:
        progress.conda_changes = {records[name][0] for name in after if name in records}
    if not after:
        return []
    foreign, _ = user_site_holders(prefix, inventory)
    installed = InstalledRequirements.load(
        inventory, marker_environment(prefix), foreign
    )
    offers = []
    for name, (version, build, channel) in after.items():
        if name not in records:
            continue
        key, record = records[name]
        old = record["version"]
        if channel != _conda_channel_base(record) or before.get(name) != (
            old,
            record["build"],
            channel,
        ):
            continue
        try:
            if Version(version) <= Version(old):
                continue
        except InvalidVersion:
            continue
        if any(
            canonicalize_name(req.name) == key
            and (req.url or (req.specifier and version not in req.specifier))
            for _, req in installed.edges
        ):
            continue
        offers.append(
            {
                "name": inventory[key]["name"],
                "version": old,
                "latest_version": version,
                "conda": f"{channel}::{name}=={version}={build}",
                "conda_name": name,
                "before": before[name],
                "after": after[name],
            }
        )
    # Filtering a joint solve can remove a dependency of another offer.
    # Recheck that subset before exposing it to the menu or --all.
    offered = {item["conda_name"] for item in offers}
    if (
        offers
        and not (before.keys() == after.keys() == offered)
        and not _conda_selection_matches(prefix, offers, progress)
    ):
        compatible = []
        for item in offers:
            if _conda_selection_matches(prefix, [*compatible, item], progress):
                compatible.append(item)
        return compatible
    return offers


def _conda_selection_matches(prefix, items, progress=None):
    """Prove the selected builds solve together and apply without side effects."""
    specs = [item["conda"] for item in items]
    expected = tuple(
        {item["conda_name"]: item[key] for item in items if item[key] is not None}
        for key in ("before", "after")
    )
    try:
        for mode in ("--freeze-installed", "--no-deps"):
            actions = _conda_actions(prefix, specs, mode, progress)
            # Mixed channels can move the CA bundle even with aggressive
            # updates disabled. Require a solution with its current build.
            if mode == "--freeze-installed" and "ca-certificates" in actions[0]:
                version, build, channel = actions[0]["ca-certificates"]
                if CONDA_CHANNEL_URL.fullmatch(channel) and "/t/" not in channel:
                    pin = f"{channel}::ca-certificates=={version}={build}"
                    actions = _conda_actions(prefix, [*specs, pin], mode, progress)
            if actions != expected:
                return False
    except UnsolvableError:
        return False
    return True


def _check_conda_selection(prefix, items):
    with _FileProgress().track("Checking Conda plan"):
        if not _conda_selection_matches(prefix, items):
            raise UpdaterError(
                "Conda cannot install the selected builds alone. Nothing was installed."
            )


def _conda_moves(prefix, installed, capped):
    """Plan Conda moves for the Conda-owned packages pip packages cap.

    ``capped`` is ResolverOutcome.conda_capped.  For each capped package the
    newest Conda release inside every applicable installed requirement on it
    that can move alone becomes a plan item (``conda`` is the
    spec Conda installs).  Returns ``(items, kept)``, ``kept`` explaining
    each package Conda cannot move; its holders stay as they are, never
    removed: the cap is Conda's, not theirs.
    """
    # packaging is importable: load() parsed every requirement with it.
    from packaging.specifiers import (  # pylint: disable=import-outside-toplevel
        SpecifierSet,
    )

    by_package = {}
    for holder, caps in capped.items():
        for package in caps:
            by_package.setdefault(package, []).append(holder)
    items, kept = [], []
    records = load_conda_ownership(prefix)["records"] if by_package else {}
    for package, holders in sorted(by_package.items()):
        row = installed.inventory[package]
        reason = "; ".join(
            f"{installed.row(holder)['name']} {installed.row(holder)['version']} "
            f"requires {row['name']}{capped[holder][package]}"
            for holder in sorted(holders)
        )
        if package in CONDA_NEVER_MOVED:
            kept.append(
                f"{reason} (Conda owns {row['name']}; the updater never moves it)"
            )
            continue
        record = records.get(package)
        if (
            not record
            or record["version"] != row["version"]
            or record["metadata_path"] != row["metadata_path"]
            or not isinstance(record["name"], str)
            or not SAFE_PROJECT_NAME.fullmatch(record["name"])
        ):
            kept.append(f"{reason} (Conda owns {row['name']}, but no record names it)")
            continue
        specifier = SpecifierSet(
            ",".join(
                str(requirement.specifier)
                for _, requirement in installed.edges
                if canonicalize_name(requirement.name) == package
                and requirement.specifier
            )
        )
        tried = []
        chosen = None
        for version in _conda_candidates(record, specifier)[:MAX_CONDA_CANDIDATES]:
            tried.append(version)
            name = record["name"]
            channel = _conda_channel_base(record)
            if not channel or name in CONDA_RUNTIME:
                break
            try:
                before, after = _conda_actions(
                    prefix, [f"{channel}::{name}=={version}"], "--freeze-installed"
                )
            except UnsolvableError:
                continue
            if (
                set(before) == set(after) == {name}
                and after[name][0] == version
                and after[name][2] == channel
            ):
                chosen = version
                break
        if chosen is None:
            kept.append(
                f"{reason} (Conda owns {row['name']} and offers no release "
                f"satisfying {specifier}"
                + (f" that moves alone; tried {', '.join(tried)}" if tried else "")
                + ")"
            )
            continue
        items.append(
            {
                "name": str(row["name"]),
                "current_version": str(row.get("version") or ""),
                "version": chosen,
                "sha256": None,
                "url": None,
                "filename": None,
                "requested": False,
                "requires": [],
                "repair": f"{reason}; Conda owns {row['name']}",
                "conda": f"{channel}::{name}=={chosen}={after[name][1]}",
                "conda_name": name,
                "before": before[name],
                "after": after[name],
            }
        )
    return items, kept


def _announce_conda_moves(items):
    """Say which Conda-owned packages Conda moves before pip is planned."""
    for item in items:
        announce(
            "INFO",
            f"Conda owns {item['name']}; Conda moves it {item['current_version']} -> "
            f"{item['version']} first ({item['repair']}), then the rest is planned "
            "again.",
        )


def _conda_revision(prefix):
    revisions = json_command(
        [conda_executable(), "list", "-p", str(prefix), "--revisions", "--json"],
        f"Reading Conda revisions of {prefix}",
        timeout=300,
    )
    numbers = [
        entry.get("rev")
        for entry in (revisions if isinstance(revisions, list) else [])
        if isinstance(entry, dict) and isinstance(entry.get("rev"), int)
    ]
    if not numbers:
        raise UpdaterError(f"Conda listed no revisions for {prefix}.")
    return max(numbers)


def _conda_state(prefix):
    """Compare builds rather than record bytes, which change on reinstall."""
    state = {}
    for path in (Path(prefix) / "conda-meta").glob("*.json"):
        record = parse_json_output(
            path.read_text(encoding="utf-8"), "reading Conda records"
        )
        if (
            not isinstance(record, dict)
            or not record.get("name")
            or record["name"] in state
        ):
            raise UpdaterError(f"Invalid or duplicate Conda record: {path}")
        state[record["name"]] = (
            record.get("version"),
            record.get("build"),
            _conda_channel_base(record),
        )
    return state


def _verify_conda_health(prefix, baseline, *, restoring=False):
    health = preflight_health(
        prefix, allow_missing_pip=restoring and baseline.get("missing_pip", False)
    )
    problems = sorted(set(health["pip_broken"]) - set(baseline["pip_broken"]))
    for name, issues in health.get("conda_issues", {}).items():
        if any(
            issue not in baseline.get("conda_issues", {}).get(name, [])
            for issue in issues
        ):
            problems.append(f"new Conda conflict for {name}")
    if problems:
        raise UpdaterError("New dependency conflicts: " + "; ".join(problems))


def apply_conda_moves(prefix, env_label, items):
    """
    Recheck the whole selection under lock. Only the approved builds may change.
    Defer termination while linking so verification or rollback can finish.
    """
    with environment_lock(prefix):
        recover_incomplete_transactions(prefix)
        adding_pip = any(
            item["conda_name"] == "pip" and item["before"] is None for item in items
        )
        baseline = preflight_health(prefix, allow_missing_pip=adding_pip)
        if adding_pip:
            inventory = index_inventory(get_environment_inventory(prefix), prefix)
            if not baseline.get("missing_pip") or any(
                item["conda_name"] in inventory for item in items
            ):
                raise UpdaterError(
                    "The missing pip installation would replace existing packages."
                )
        original = _conda_state(prefix)
        _check_conda_selection(prefix, items)
        expected = original.copy()
        for item in items:
            name = item["conda_name"]
            if original.get(name) != item["before"] or name in CONDA_RUNTIME:
                raise UpdaterError(
                    f"Unexpected Conda record for {name}. Nothing was installed."
                )
            expected[name] = item["after"]
        revision = _conda_revision(prefix)
        command = [conda_executable(), "install", "-p", str(prefix), "--yes", "--json"]
        specs = [item["conda"] for item in items]
        with _FileProgress().track("Downloading Conda packages"):
            run_checked(
                [*command, "--no-deps", "--download-only", *specs],
                "Downloading Conda packages",
                timeout=1800,
            )
        with (
            _defer_termination(),
            _FileProgress().track("Installing Conda packages") as progress,
        ):
            try:
                run_checked(
                    [*command, "--offline", "--no-deps", *specs],
                    f"Installing Conda packages in {env_label}",
                    timeout=1800,
                )
                progress.current = "Verifying installed packages"
                if _conda_state(prefix) != expected:
                    raise UpdaterError(
                        "Installed Conda builds differ from the approved plan."
                    )
                inventory = index_inventory(get_environment_inventory(prefix), prefix)
                for item in items:
                    row = inventory.get(canonicalize_name(item["name"]))
                    if not row or row["version"] != item["version"]:
                        raise UpdaterError(
                            f"Unexpected Python metadata for {item['name']}."
                        )
                _verify_conda_health(prefix, baseline)
            except BaseException as exc:
                progress.current = f"Restoring Conda revision {revision}"
                try:
                    run_checked(
                        [*command, "--revision", str(revision)],
                        "Restoring Conda revision",
                        timeout=1800,
                    )
                    if _conda_state(prefix) != original:
                        raise UpdaterError(
                            "Restored builds differ from the original environment."
                        )
                    _verify_conda_health(prefix, baseline, restoring=True)
                except (UpdaterError, OSError) as recovery:
                    raise UpdaterError(
                        f"Conda update failed ({exc}). Could not verify recovery to revision {revision}: {recovery}"
                    ) from recovery
                if not isinstance(exc, Exception):
                    raise
                raise UpdaterError(
                    f"Conda update failed ({exc}). Restored revision {revision}."
                ) from exc


MAX_REMOVAL_PASSES = 3


def resolve_update_plan(prefix, names, *, explain=True, refused=None):
    """Resolve an update without mutation and enforce package ownership.

    ``refused`` identifies exact wheel versions rejected before installation.

    Existing conflicts are repaired along with the selection: by updates
    where a release fits, by downgrades where only an older release does,
    and by removing a package nothing depends on whose requirements no
    version choice can satisfy.  A removal lifts the caps that package held,
    so the plan is resolved again without it until the removals settle.  A
    requirement only a Conda-owned package fails is handed to Conda: the
    plan then holds just that move (see _conda_moves), and the caller plans
    pip again once Conda has made it.  ``explain=False`` re-verifies a plan
    the user already saw explained, so its holds, caps, and repairs are not
    printed a second time.
    """
    for name in names:
        if not SAFE_PROJECT_NAME.fullmatch(name):
            raise UpdaterError(f"Unsafe project name in selection: {name!r}")

    inventory = index_inventory(get_environment_inventory(prefix), prefix)
    ownership = load_conda_ownership(prefix)
    _check_selected_ownership(names, inventory, ownership, prefix)
    foreign, _shadowed = user_site_holders(prefix, inventory)
    installed = InstalledRequirements.load(
        inventory,
        marker_environment(prefix),
        foreign,
        refused,
    )
    updatable = {
        normalized
        for normalized, row in inventory.items()
        if not _ownership_refusal(str(row.get("name")), inventory, ownership, prefix)
    }
    blocked = PROTECTED_BOOTSTRAP_PACKAGES | set(ownership["distributions"])
    removals = {}
    for passes_left in reversed(range(MAX_REMOVAL_PASSES)):
        current = installed.without(removals) if removals else installed
        repairable = current.repair_units(updatable - set(removals), blocked)
        if not names and not removals and not repairable[0] and not repairable[1]:
            return []
        from_user_site = sorted(
            {
                current.foreign[unit.holder]["name"]
                for unit in repairable[0]
                if unit.holder in current.foreign
            }
        )
        if explain and from_user_site and not removals:
            announce(
                "INFO",
                "User-site packages outside this environment have unmet "
                f"requirements ({', '.join(from_user_site)}); the missing ones "
                "are installed here, since the user site is never modified.",
            )
        uv = uv_resolver(prefix)
        if explain and repairable[0] and uv is None:
            announce(
                "INFO",
                "uv is unavailable for this index, so conflicts that need several packages "
                "to move together, or a downgrade, are not repaired.",
            )
        active = _unheld(names, removals)
        outcome = _run_resolver(
            prefix,
            active,
            current,
            repairable,
            updatable - set(removals),
            ownership["distributions"],
            uv=uv,
        )
        # A wheel refusal is not proof that a package must be removed or
        # that Conda must move. Only the original solve can establish that.
        if refused:
            kept = [
                f"{current.row(name)['name']} stays installed after a file conflict"
                for name in sorted(
                    outcome.unfixable.keys() | outcome.conda_capped.keys()
                )
            ]
            outcome = dataclasses.replace(
                outcome, unrepairable=[*outcome.unrepairable, *kept]
            )
            break
        moves, kept = _conda_moves(prefix, current, outcome.conda_capped)
        if moves:
            if explain:
                _announce_conda_moves(moves)
            return moves
        found, more = _removable(prefix, current, ownership, outcome.unfixable)
        kept.extend(more)
        new = {name: reason for name, reason in found.items() if name not in removals}
        if new and not passes_left:
            kept.extend(
                f"{reason} ({current.inventory[name]['name']} was not removed: "
                "the plan was resolved the most times it may be)"
                for name, reason in sorted(new.items())
            )
        outcome = dataclasses.replace(
            outcome, unrepairable=[*outcome.unrepairable, *kept]
        )
        if not new or not passes_left:
            break
        removals.update(new)
    raw_plan = report_install_items(
        outcome.report, "pip's install report did not contain an install list."
    )
    if explain:
        _announce_missing_wheels(active, outcome)
        _announce_rebuilt(outcome)
        _announce_set_aside(outcome)
    plan = _plan_from_report(
        raw_plan, current.inventory, ownership, prefix, set(outcome.downgrades)
    )
    for item in plan:
        normalized = canonicalize_name(item["name"])
        if (
            item["current_version"] is not None
            and normalized not in outcome.targets
            and normalized not in outcome.repairs
        ):
            raise UpdaterError(
                f"The resolver changed unselected package {item['name']} without a planned repair."
            )
        item["requested"] = normalized in outcome.targets
        if normalized in outcome.repairs:
            item["repair"] = outcome.repairs[normalized]
        if normalized in outcome.downgrades:
            item["downgrade"] = True
    plan.extend(
        _removal_item(inventory[normalized], reason)
        for normalized, reason in sorted(removals.items())
    )
    if explain:
        _announce_conflict_repairs(plan, installed.broken)
        _announce_removals(plan)
        _announce_unrepairable(outcome)
    if len(plan) > 1 and outcome.targets:
        # Only active extras link a wheel refusal to a selected parent.
        items = {canonicalize_name(item["name"]): item for item in plan}
        for parent, dependency in _planned_edges(outcome.report, current):
            if dependency in items:
                items[dependency].setdefault("parents", set()).add(parent)
    _report_holds(prefix, outcome, plan, current, explain=explain)
    return plan


def environment_layout(prefix):
    """Return target installation scheme paths for wheel collision checks."""
    helper = (
        "import json,os; from pip._internal.locations import get_scheme; "
        "s=get_scheme('_pip_updater_scheme_probe', isolated=True); "
        "p={k:getattr(s,k) for k in ('purelib','platlib','scripts','data')}; "
        "p['include']=os.path.dirname(s.headers); print(json.dumps(p))"
    )
    layout = json_command(
        [environment_python(prefix), "-I", "-c", helper],
        f"Reading Python installation paths in {prefix}",
    )
    if not isinstance(layout, dict) or set(layout) != {
        "purelib",
        "platlib",
        "scripts",
        "data",
        "include",
    }:
        raise UpdaterError("pip returned an invalid installation scheme.")
    for key, value in layout.items():
        if not isinstance(value, str) or not _is_within(value, prefix):
            raise UpdaterError(
                f"Python's {key} path escapes the selected prefix: {value}"
            )
    return layout


def _safe_relative_target(prefix, base, relative):
    """Map an archive-relative path to a safe prefix-relative target."""
    relative_path = PurePosixPath(relative)
    if (
        not relative
        or relative_path.is_absolute()
        or any(part in {"..", ".", ""} for part in relative.split("/"))
        or "\\" in relative
        or any(ord(c) < 32 or ord(c) == 127 for c in relative)
    ):
        raise UpdaterError(f"Wheel contains unsafe path: {relative}")
    target = Path(base, *relative_path.parts)
    # Resolving a symlink would model its destination while pip may unlink the
    # link or traverse its parent. Refuse this ambiguity before either happens.
    if any(path.is_symlink() for path in (target, *target.parents)):
        raise UpdaterError(f"Wheel target uses a symbolic link: {relative}")
    target = target.resolve(strict=False)
    try:
        return target.relative_to(Path(prefix).resolve(strict=False)).as_posix()
    except ValueError as exc:
        raise UpdaterError(
            f"Wheel target escapes the selected environment: {relative}"
        ) from exc


def generated_script_names(entry_points_text, *, protect_bootstrap=True):
    """Return the script names pip generates from wheel entry point metadata.

    pip writes one launcher per ``console_scripts``/``gui_scripts`` entry into
    the environment's scripts directory and adds it to the installed RECORD.
    These files exist in no wheel archive, so ownership analysis that reads
    only the archive would believe an update deletes every generated script
    and never puts one back.
    """
    parser = configparser.RawConfigParser(strict=False, delimiters=("=",))
    parser.optionxform = str
    try:
        parser.read_string(entry_points_text)
    except configparser.Error as exc:
        raise UpdaterError("Invalid wheel entry-point metadata.") from exc
    scripts = []
    for section in ("console_scripts", "gui_scripts"):
        if parser.has_section(section):
            scripts.extend(
                name.strip() for name in parser.options(section) if name.strip()
            )
    if any(not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.+-]*", name) for name in scripts):
        raise UpdaterError("Wheel entry point contains an unsafe script name.")
    if protect_bootstrap and any(
        re.fullmatch(r"(?:pip|easy_install)(?:[-0-9.]*)", name) for name in scripts
    ):
        raise UpdaterError(
            "Wheel attempts to replace a protected package-manager launcher."
        )
    return scripts


def _wheel_identity(archive, names, wheel_name):
    """Return ``(dist_info, name, version)`` from a wheel's own METADATA."""
    # Anchor to the archive root: a wheel may legitimately ship a vendored
    # ``foo/bar.dist-info/METADATA`` as package data, which must not be
    # mistaken for the wheel's own identity.
    metadata_names = [
        name
        for name in names
        if name.lower().endswith(".dist-info/metadata") and name.count("/") == 1
    ]
    if len(metadata_names) != 1:
        raise UpdaterError(f"Wheel {wheel_name} has ambiguous METADATA.")
    if archive.getinfo(metadata_names[0]).file_size > 4 * 1024 * 1024:
        raise UpdaterError(f"Wheel {wheel_name} has excessively large METADATA.")
    metadata = Parser().parsestr(archive.read(metadata_names[0]).decode("utf-8"))
    if (
        len(metadata.get_all("Name", [])) != 1
        or len(metadata.get_all("Version", [])) != 1
    ):
        raise UpdaterError(f"Wheel {wheel_name} has ambiguous identity headers.")
    project_name = metadata["Name"].strip()
    version = metadata["Version"].strip()
    if not project_name or not version:
        raise UpdaterError(f"Wheel {wheel_name} lacks Name/Version metadata.")
    return PurePosixPath(metadata_names[0]).parent.as_posix(), project_name, version


def _wheel_member_target(info, wheel_name, prefix, bases):
    """Map one archive member to its prefix-relative install target.

    ``bases`` maps "root" and each supported ``.data`` category to its
    installation directory.
    """
    file_type = (info.external_attr >> 16) & 0o170000
    if file_type not in (0, stat.S_IFREG):
        raise UpdaterError(f"Wheel {wheel_name} contains a non-regular file.")
    member = PurePosixPath(info.filename)
    if member.is_absolute() or ".." in member.parts:
        raise UpdaterError(f"Wheel {wheel_name} contains unsafe path {info.filename}.")
    parts = member.parts
    if not (parts and parts[0].endswith(".data")):
        return _safe_relative_target(prefix, bases["root"], member.as_posix())
    if len(parts) < 3:
        raise UpdaterError(f"Wheel {wheel_name} has malformed .data path.")
    category = parts[1]
    if category == "root" or category not in bases:
        raise UpdaterError(
            f"Wheel {wheel_name} uses unsupported .data category {category}."
        )
    rest = PurePosixPath(*parts[2:]).as_posix()
    return _safe_relative_target(prefix, bases[category], rest)


def _wheel_root_is_purelib(archive, names, dist_info, wheel_name):
    wheel_metadata = f"{dist_info}/WHEEL"
    if wheel_metadata not in names:
        raise UpdaterError(f"Wheel {wheel_name} lacks WHEEL metadata.")
    metadata = Parser().parsestr(archive.read(wheel_metadata).decode("utf-8"))
    if metadata.get("Wheel-Version") != "1.0" or metadata.get(
        "Root-Is-Purelib", ""
    ).lower() not in {"true", "false"}:
        raise UpdaterError(f"Wheel {wheel_name} has unsupported WHEEL metadata.")
    return metadata["Root-Is-Purelib"].lower() == "true"


def _entry_point_script_targets(archive, names, dist_info, prefix, scripts_dir):
    """Return ``(entry_points_name, targets)`` of scripts pip will generate."""
    entry_points_name = f"{dist_info}/entry_points.txt"
    if entry_points_name not in names:
        return entry_points_name, []
    entry_points_text = archive.read(entry_points_name).decode(
        "utf-8", errors="replace"
    )
    return entry_points_name, [
        _safe_relative_target(prefix, scripts_dir, script)
        for script in generated_script_names(entry_points_text)
    ]


def _install_bases(layout, *, pure, project_name):
    """Map "root" and each supported ``.data`` category to its install dir."""
    return {
        "root": layout["purelib" if pure else "platlib"],
        "purelib": layout["purelib"],
        "platlib": layout["platlib"],
        "scripts": layout["scripts"],
        "data": layout["data"],
        "headers": str(Path(layout["include"]) / canonicalize_name(project_name)),
    }


def _member_targets(archive, wheel_name, prefix, bases):
    """Map each file member's install target to its archive name."""
    target_sources = {}
    for info in archive.infolist():
        if info.is_dir():
            continue
        target = _wheel_member_target(info, wheel_name, prefix, bases)
        if target in target_sources:
            raise UpdaterError(f"Wheel {wheel_name} maps multiple members to {target}.")
        target_sources[target] = info.filename
    return target_sources


def _validated_wheel_hashes(archive, dist_info):
    """Validate RECORD against actual members; reject phantom uninstall paths."""
    record_name = f"{dist_info}/RECORD"
    files = {info.filename: info for info in archive.infolist() if not info.is_dir()}
    if (
        len(archive.namelist()) != len(set(archive.namelist()))
        or record_name not in files
    ):
        raise UpdaterError("Wheel has duplicate archive members or no RECORD.")
    if files[record_name].file_size > 32 * 1024 * 1024:
        raise UpdaterError("Wheel RECORD exceeds the supported 32 MiB limit.")
    rows = csv.reader(io.StringIO(archive.read(record_name).decode("utf-8")))
    seen, hashes = set(), {}
    for row in rows:
        if len(row) != 3 or row[0] not in files or row[0] in seen:
            raise UpdaterError(
                "Wheel RECORD contains a missing, duplicate, or invalid member."
            )
        name, field, size = row
        seen.add(name)
        if name == record_name:
            if field or size:
                raise UpdaterError("Wheel RECORD must not hash itself.")
            continue
        algorithm, separator, encoded = field.partition("=")
        if not separator or algorithm not in {"sha256", "sha384", "sha512"}:
            raise UpdaterError(f"Wheel RECORD lacks a strong hash for {name}.")
        if not size.isdecimal() or int(size) != files[name].file_size:
            raise UpdaterError(f"Wheel RECORD size mismatch for {name}.")
        digest, sha256 = hashlib.new(algorithm), hashlib.sha256()
        with archive.open(name) as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
                sha256.update(chunk)
        actual = base64.urlsafe_b64encode(digest.digest()).rstrip(b"=").decode("ascii")
        if actual != encoded:
            raise UpdaterError(f"Wheel RECORD hash mismatch for {name}.")
        hashes[name] = sha256.hexdigest()
    unsigned = set(files) - seen - {record_name + ".jws", record_name + ".p7s"}
    if unsigned:
        raise UpdaterError(
            "Wheel members are missing from RECORD: " + ", ".join(sorted(unsigned)[:5])
        )
    return hashes


def inspect_wheel(wheel_path, prefix, layout):
    """Read wheel identity, hash, and exact installation targets."""
    digest = file_sha256(wheel_path)

    try:
        archive = zipfile.ZipFile(wheel_path)
    except (OSError, zipfile.BadZipFile) as exc:
        raise UpdaterError(f"Invalid wheel {wheel_path}: {exc}") from exc
    with archive:
        names = archive.namelist()
        dist_info, project_name, version = _wheel_identity(
            archive, names, wheel_path.name
        )
        if any(name.startswith(dist_info + "/scripts/") for name in names):
            raise UpdaterError(
                "Wheel contains legacy script metadata that gives pip unrecorded uninstall targets."
            )
        from packaging.utils import InvalidWheelFilename, parse_wheel_filename
        from packaging.version import InvalidVersion, Version

        try:
            filename_name, filename_version, _, _ = parse_wheel_filename(
                wheel_path.name
            )
            metadata_name, separator, metadata_version = dist_info[:-10].rpartition("-")
            if (
                not SAFE_PROJECT_NAME.fullmatch(project_name)
                or not separator
                or canonicalize_name(project_name) != filename_name
                or canonicalize_name(metadata_name) != filename_name
                or Version(version) != filename_version
                or Version(metadata_version) != filename_version
            ):
                raise UpdaterError(
                    f"Wheel {wheel_path.name} has conflicting identity metadata."
                )
        except (InvalidVersion, InvalidWheelFilename) as exc:
            raise UpdaterError(
                f"Wheel {wheel_path.name} has invalid identity metadata."
            ) from exc
        member_hashes = _validated_wheel_hashes(archive, dist_info)
        pure = _wheel_root_is_purelib(archive, names, dist_info, wheel_path.name)
        bases = _install_bases(layout, pure=pure, project_name=project_name)
        target_sources = _member_targets(archive, wheel_path.name, prefix, bases)
        entry_points_name, scripts = _entry_point_script_targets(
            archive, names, dist_info, prefix, layout["scripts"]
        )
        for target in scripts:
            # setdefault, not _member_targets' duplicate check: a generated
            # script may legitimately coincide with a packaged script of the
            # same name, and pip still writes exactly one file.
            target_sources.setdefault(target, entry_points_name)
        target_hashes = {
            target: member_hashes.get(source)
            for target, source in target_sources.items()
        }
        # pip synthesizes these even when the archive contains none of them.
        # They must participate in both collision checks and crash recovery.
        for name in ("INSTALLER", "REQUESTED", "direct_url.json", "RECORD"):
            target = _safe_relative_target(prefix, bases["root"], f"{dist_info}/{name}")
            target_sources.setdefault(target, name)
            target_hashes[target] = None
        for target in scripts:
            target_hashes[target] = None  # pip rewrites the launcher/shebang.
        for target, source in target_sources.items():
            if ".data/scripts/" in source:
                target_hashes[target] = None
    return {
        "name": project_name,
        "version": version,
        "sha256": digest.hexdigest(),
        "path": str(wheel_path),
        "targets": set(target_sources),
        "target_hashes": target_hashes,
    }


def inspect_wheelhouse(directory, prefix):
    """Index all downloaded wheels and reject unexpected artifacts."""
    layout = environment_layout(prefix)
    wheels = {}
    files = list(Path(directory).iterdir())
    unexpected = [
        path.name
        for path in files
        if not path.name.endswith(".whl") or path.is_symlink() or not path.is_file()
    ]
    if unexpected:
        raise UpdaterError(
            "Only binary wheels are allowed; found: " + ", ".join(unexpected)
        )
    with _FileProgress().track("Wheel inspection") as progress:
        for index, path in enumerate(files, 1):
            progress.current = f"{index}/{len(files)}  {path.name.partition('-')[0]}"
            wheel = inspect_wheel(path, prefix, layout)
            normalized = canonicalize_name(wheel["name"])
            if normalized in wheels:
                raise UpdaterError(
                    f"Wheelhouse contains multiple artifacts for {wheel['name']}."
                )
            wheels[normalized] = wheel
    return wheels


def _record_claims(metadata_path, prefix_path, prefix):
    """Return the prefix-relative paths one RECORD claims, in RECORD order."""
    try:
        rows = read_record(metadata_path)
    except OSError as exc:
        raise UpdaterError(f"Could not read {metadata_path / 'RECORD'}: {exc}") from exc
    claims = []
    for row in rows:
        if (
            len(row) != 3
            or not row[0]
            or any(ord(c) < 32 or ord(c) == 127 for c in row[0])
        ):
            raise UpdaterError(f"Malformed installed RECORD in {metadata_path}.")
        target = Path(os.path.abspath(metadata_path.parent / row[0]))
        try:
            relative = target.relative_to(prefix_path).as_posix()
        except ValueError as exc:
            raise UpdaterError(
                f"Installed RECORD path escapes {prefix}: {row[0]}"
            ) from exc
        _safe_relative_target(prefix, prefix_path, relative)
        if target.exists() and not target.is_file():
            raise UpdaterError(
                f"Installed RECORD names a directory or special file: {target}."
            )
        claims.append(relative)
        if target.suffix == ".py":
            # pip also removes bytecode omitted from RECORD. Include every
            # existing cache variant conservatively, across target Python tags.
            for cache in _bytecode_paths(target):
                if os.path.lexists(cache):
                    claims.append(
                        _safe_relative_target(
                            prefix,
                            prefix_path,
                            cache.relative_to(prefix_path).as_posix(),
                        )
                    )
    scripts = metadata_path / "entry_points.txt"
    if scripts.is_file():
        for name in generated_script_names(
            scripts.read_text(encoding="utf-8"), protect_bootstrap=False
        ):
            claims.append(_safe_relative_target(prefix, prefix_path / "bin", name))
    return claims


def _bytecode_paths(source):
    return [
        source.with_suffix(".pyc"),
        source.with_suffix(".pyo"),
        *list((source.parent / "__pycache__").glob(source.stem + ".*.pyc")),
    ]


def installed_file_owners(prefix, inventory):
    """Map installed RECORD paths to owning Python distributions.

    Returns the first claimant of each path, the distributions that have a
    readable RECORD, and every path claimed by more than one distribution.
    Shared claims are reported rather than raised: legacy namespace packages
    legitimately overlap (every ``nvidia-*`` wheel ships ``nvidia/__init__.py``),
    so a pre-existing overlap must not make an unrelated package un-updatable.
    Whether an overlap is fatal is decided per transaction by the caller.
    """
    prefix_path = Path(prefix).resolve(strict=False)
    owners = {}
    shared_claims = {}
    distributions_with_records = set()
    for name, item in inventory.items():
        metadata_path = Path(item.get("metadata_path") or "")
        record_path = metadata_path / "RECORD"
        if not record_path.is_file() or not _is_within(record_path, prefix_path):
            continue
        distributions_with_records.add(name)
        for relative in _record_claims(metadata_path, prefix_path, prefix):
            previous = owners.get(relative)
            if previous and previous != name:
                shared_claims.setdefault(relative, {previous}).add(name)
                continue
            owners[relative] = name
    return owners, distributions_with_records, shared_claims


def current_copy_owners(prefix, inventory, claimants, paths):
    """Return the sharers whose recorded hashes match every shared file on disk.

    Each sharer is judged by its installer's own ledger (see InstallLedgers).
    A sharer counts only if it hashes at least one of the files.  Both match
    when their copies are identical; neither matches when the files differ
    from every recorded copy, or when one package's copy was only partly
    overwritten.
    """
    ledgers = InstallLedgers(prefix)
    prefix_path = ledgers.prefix_path
    hashes = {name: ledgers.hashes(inventory[name])[1] for name in claimants}
    checked = dict.fromkeys(claimants, 0)
    matching = set(claimants)
    for relative in paths:
        actual = _file_hash_field(prefix_path / relative)
        for name in claimants:
            expected = hashes[name].get(relative)
            if expected is None:
                continue
            checked[name] += 1
            if expected != actual:
                matching.discard(name)
    return {name for name in matching if checked[name]}


def declared_dependents(rows):
    """Map each distribution to the installed ones whose requirements name it.

    Requirements that apply only with an extra are left out: installing the
    requiring package does not by itself pull them in.
    """
    dependents = {}
    for row in rows:
        holder = canonicalize_name(str(row.get("name") or ""))
        for requirement in row.get("requires") or []:
            text = str(requirement)
            if re.search(r"\bextra\s*==", text):
                continue
            name = requirement_name(text)
            if name and holder:
                dependents.setdefault(canonicalize_name(name), set()).add(holder)
    return dependents


def shared_file_report(prefix, plan):
    """Describe files a planned package shares with a package staying as it is.

    The overlap is a property of the installed environment, not of the update,
    so it is surfaced while the user can still decline rather than raised as an
    error once the downloads have already run.  Each group records whose copy
    is on disk now (by installer file hash) and which installed packages declare each
    sharer as a requirement.  Neither is used to recommend a removal: absence
    from requirement metadata does not prove that nothing loads a package's
    files directly.
    """
    planned = {canonicalize_name(item["name"]) for item in plan}
    rows = get_environment_inventory(prefix)
    inventory = index_inventory(rows, prefix)
    _, _, shared_claims = installed_file_owners(prefix, inventory)
    paths_by_group = {}
    for relative, claimants in shared_claims.items():
        if not claimants & planned or claimants <= planned:
            continue
        paths_by_group.setdefault(frozenset(claimants), []).append(relative)
    dependents = declared_dependents(rows)
    details = {
        key: {
            "on_disk": current_copy_owners(prefix, inventory, key, paths),
            "required_by": {name: dependents.get(name, set()) for name in key},
        }
        for key, paths in paths_by_group.items()
    }
    return {
        "groups": {key: len(paths) for key, paths in paths_by_group.items()},
        "details": details,
        "versions": {
            name: str((inventory.get(name) or {}).get("version") or "")
            for key in paths_by_group
            for name in key
        },
    }


def _sharer_line(name, required_by):
    """One sharer and the installed packages that declare it, for the warning."""
    if required_by:
        shown = sorted(required_by)
        listed = ", ".join(shown[:3])
        if len(shown) > 3:
            listed += f" and {len(shown) - 3} more"
        need = f"required by {listed}"
    else:
        need = paint("no installed package declares it as a requirement", "muted")
    return f"      {paint(name, 'strong')}: {need}"


def _on_disk_line(claimants, owners):
    if len(owners) == 1:
        (owner,) = owners
        return f"      Files on disk now: {paint(owner, 'strong')}'s copy"
    if owners and owners == claimants:
        return "      Files on disk now: identical in every package"
    return "      Files on disk now: " + paint(
        "a mix that matches no single package's copy", "note"
    )


def print_shared_file_warning(report):
    """Explain pre-existing file overlap in terms a non-expert can act on."""
    groups = report["groups"]
    if not groups:
        return
    details = report.get("details") or {}
    total = sum(groups.values())
    print_section(f"SHARED FILES ({count_label(total, 'file')})")
    wrap = functools.partial(
        textwrap.fill, width=76, initial_indent="  ", subsequent_indent="  "
    )
    print(
        wrap(
            "Some files are installed by more than one package. Only one copy of "
            "each can exist on disk, so whichever package was installed last "
            "provides them. This was already the case before this update."
        )
    )
    for claimants, count in sorted(
        groups.items(), key=lambda entry: (-entry[1], sorted(entry[0]))
    ):
        print(
            f"\n    {paint(count_label(count, 'file'), 'strong')} shared by "
            + " and ".join(sorted(claimants))
        )
        group = details.get(claimants)
        if group:
            print(_on_disk_line(claimants, group["on_disk"]))
            for name in sorted(claimants):
                print(_sharer_line(name, group["required_by"].get(name)))
    print()
    print(
        wrap(
            "Before installation, the updater inspects the new wheels and "
            "stops if an update would leave a shared "
            "file missing or replaced by the wrong copy."
        )
    )
    print(
        wrap(
            "This warning does not prove either package is unused: programs can "
            "load a package's files without declaring it (bitsandbytes, for "
            "example, loads CUDA 12 libraries directly), so the updater never "
            "removes either one. Do not uninstall either package solely because "
            "it appears in this list."
        )
    )


def pip_cache_root(prefix):
    """Return pip's configured cache directory, or None when unavailable."""
    result = run_command(
        pip_command(prefix) + ["cache", "dir"],
        capture_output=True,
        timeout=30,
    )
    if result.returncode != 0:
        return None
    path = Path(result.stdout.strip())
    return path if path.is_dir() else None


def pip_install_report(
    prefix, arguments, *, action, report_name, constraints=(), **stream_options
):
    """Run ``pip install --dry-run --report`` and return pip's parsed report.

    Nothing is installed.  ``constraints`` lines reach pip as a constraints
    file.  ``action`` names the step in errors ("Resolving updates for /env");
    ``report_name`` names the report pip failed to write.  Raises
    UnsolvableError when pip proves the requirements impossible.
    """
    with tempfile.TemporaryDirectory(prefix="pip-updater-report-") as tmp:
        report_path = Path(tmp) / "report.json"
        options = ["--report", str(report_path)]
        if constraints:
            constraints_path = Path(tmp) / "constraints.txt"
            constraints_path.write_text("\n".join(constraints) + "\n", encoding="utf-8")
            options += ["-c", str(constraints_path)]
        result = stream_command(
            pip_command(prefix) + ["install", "--dry-run", *options] + list(arguments),
            **stream_options,
        )
        if result.returncode != 0:
            failure = command_failure(action, result, max_lines=60)
            output = f"{result.stdout}{result.stderr}"
            if "ResolutionImpossible" in output:
                raise UnsolvableError(str(failure))
            raise failure
        try:
            raw_report = report_path.read_text(encoding="utf-8")
        except OSError as exc:
            raise UpdaterError(
                f"pip completed without writing its {report_name} report."
            ) from exc
    return parse_json_output(raw_report, action[:1].lower() + action[1:])


def report_install_items(report, message):
    """Return a pip report's install list of objects, or raise ``message``."""
    items = report.get("install") if isinstance(report, dict) else None
    if not isinstance(items, list) or not all(isinstance(item, dict) for item in items):
        raise UpdaterError(message)
    return items


def report_download(raw_item):
    """Return ``(url, sha256)`` from a pip report item; sha256 None if unusable.

    A usable digest is a 64-digit hex SHA-256, returned lowercased.
    """
    download = raw_item.get("download_info") or {}
    sha256 = ((download.get("archive_info") or {}).get("hashes") or {}).get("sha256")
    if not isinstance(sha256, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", sha256):
        sha256 = None
    return download.get("url"), sha256.lower() if sha256 else None


def is_index_artifact(raw_item):
    """True unless a report item comes from a direct URL, VCS, or directory."""
    download = raw_item.get("download_info") or {}
    return not (
        raw_item.get("is_direct")
        or download.get("vcs_info")
        or download.get("dir_info")
    )


def cached_http_body(cache_root, url):
    """Locate pip's separate cached response body for an exact URL."""
    if cache_root is None:
        return None
    digest = hashlib.sha224(url.encode("utf-8")).hexdigest()
    relative = Path(*digest[:5]) / (digest + ".body")
    for cache_name in ("http-v2", "http"):
        candidate = cache_root / cache_name / relative
        if candidate.is_file():
            return candidate
    return None


def copy_verified_cache_body(body, target, expected_sha256):
    """Copy a pip HTTP-cache body only when it matches the resolver hash."""
    if body is None:
        return False
    temporary = target.parent / f".{target.name}.pip-updater-cache"
    digest = hashlib.sha256()
    try:
        with open(body, "rb") as source, open(temporary, "xb") as output:
            while True:
                chunk = source.read(1024 * 1024)
                if not chunk:
                    break
                digest.update(chunk)
                output.write(chunk)
            output.flush()
            os.fsync(output.fileno())
        if digest.hexdigest() != expected_sha256:
            temporary.unlink()
            return False
        os.replace(temporary, target)
        return True
    except OSError:
        with contextlib.suppress(OSError):
            temporary.unlink()
        return False


ARIA2_MAX_CONCURRENT_FILES = 4
ARIA2_CONNECTIONS_PER_FILE = 8


def download_with_aria2(artifacts, destination, progress):
    """Fetch cache misses with bounded file and HTTP-range parallelism."""
    aria2 = shutil.which("aria2c")
    if not aria2 or not artifacts:
        return False
    lines = []
    for item in artifacts:
        if wheel_filename_from_url(item["url"]) != item["filename"] or not re.fullmatch(
            r"[a-fA-F0-9]{64}", item["sha256"]
        ):
            raise UpdaterError("Unsafe parallel-download artifact.")
        if urlsplit(item["url"]).scheme not in {"http", "https"}:
            return False
        lines += [
            item["url"],
            f"  out={item['filename']}",
            f"  checksum=sha-256={item['sha256']}",
        ]
    progress.network_downloads(
        len(artifacts),
        ARIA2_MAX_CONCURRENT_FILES,
        ARIA2_CONNECTIONS_PER_FILE,
    )
    result = stream_command(
        [
            aria2,
            "--no-conf=true",
            "--input-file=-",
            f"--dir={destination}",
            f"--max-concurrent-downloads={ARIA2_MAX_CONCURRENT_FILES}",
            f"--split={ARIA2_CONNECTIONS_PER_FILE}",
            f"--max-connection-per-server={ARIA2_CONNECTIONS_PER_FILE}",
            "--min-split-size=1M",
            "--file-allocation=none",
            "--auto-file-renaming=false",
            "--allow-overwrite=false",
            "--check-integrity=true",
            "--max-tries=5",
            "--retry-wait=1",
            "--timeout=30",
            "--connect-timeout=15",
            "--console-log-level=warn",
            "--summary-interval=0",
            "--show-console-readout=false",
            "--download-result=hide",
        ],
        input_data="\n".join(lines) + "\n",
        timeout=1800,
        hooks=StreamHooks(on_tick=progress.tick),
    )
    if result.returncode != 0:
        # Some private indexes reject ranged requests even though pip's normal
        # one-connection client works. Remove only this transaction's known
        # partial targets, then let the caller use the universal pip fallback.
        progress.parallel_failed()
        for item in artifacts:
            target = Path(destination) / item["filename"]
            for partial in (target, Path(str(target) + ".aria2")):
                with contextlib.suppress(OSError):
                    partial.unlink()
        print(
            " ",
            paint("[INFO]", "info"),
            "Parallel transfer was unavailable; retrying these files with pip.",
            file=progress.display.stream,
            flush=True,
        )
        return False
    progress.parallel_finished()
    return True


def _download_with_pip(prefix, specs, destination, progress):
    """Use pip's compatible serial downloader as the universal fallback."""
    result = stream_command(
        pip_command(prefix)
        + [
            "download",
            "--only-binary=:all:",
            "--no-deps",
            "--no-input",
            "--disable-pip-version-check",
            "--dest",
            str(destination),
        ]
        + specs,
        timeout=1800,
        hooks=StreamHooks(progress.watch, progress.note, progress.tick),
    )
    if result.returncode != 0:
        raise command_failure("Downloading transaction wheels", result)


def download_exact_wheels(prefix, specs, destination, title=None, artifacts=None):
    """Download exact binary wheels before any environment mutation.

    These are the slowest steps in the whole run -- multi-gigabyte CUDA wheels
    are routine -- so the output is streamed and a progress line is kept alive.
    Without it the updater looks hung for minutes at the riskiest-looking moment.
    """
    if not specs:
        return
    progress = DownloadProgress(title or "Downloading", len(specs), destination)
    progress.tick()
    try:
        remaining_specs = list(specs)
        ordered = _artifacts_in_spec_order(specs, artifacts)
        if ordered is not None:
            misses = _copy_cached_wheels(prefix, ordered, destination, progress)
            if not misses or download_with_aria2(misses, destination, progress):
                remaining_specs = []
            else:
                missed = {canonicalize_name(item["name"]) for item in misses}
                remaining_specs = [
                    spec
                    for spec in specs
                    if canonicalize_name(spec.split("==", 1)[0]) in missed
                ]
        if remaining_specs:
            _download_with_pip(prefix, remaining_specs, destination, progress)
    finally:
        progress.finish()


def _artifacts_in_spec_order(specs, artifacts):
    """Return ``artifacts`` ordered like ``specs``, or None if any is missing.

    Without an artifact for every spec, pip's own downloader must fetch them.
    """
    if not artifacts or len(artifacts) != len(specs):
        return None
    by_name = {canonicalize_name(item["name"]): item for item in artifacts}
    filenames = [item.get("filename") for item in artifacts]
    if len(by_name) != len(artifacts) or len(set(filenames)) != len(filenames):
        raise UpdaterError(
            "The resolved download set contains duplicate names or filenames."
        )
    ordered = [by_name.get(canonicalize_name(spec.split("==", 1)[0])) for spec in specs]
    return None if None in ordered else ordered


def _copy_cached_wheels(prefix, ordered, destination, progress):
    """Copy hash-verified wheels out of pip's HTTP cache; return the misses."""
    cache_root = pip_cache_root(prefix)
    misses = []
    for item in ordered:
        target = Path(destination) / item["filename"]
        body = cached_http_body(cache_root, item["url"])
        if copy_verified_cache_body(body, target, item["sha256"]):
            progress.cache_hit(item["filename"])
            progress.tick()
        else:
            misses.append(item)
    return misses


def _selected_causes(name, items):
    """Return the user-selected updates that transitively pull in ``name``."""
    causes = set()
    pending = [canonicalize_name(name)]
    seen = set(pending)
    while pending:
        dependency = pending.pop()
        for parent in items.get(dependency, {}).get("parents", ()):
            item = items.get(parent, {})
            if item.get("requested"):
                causes.add(item.get("name", parent))
            elif parent not in seen:
                seen.add(parent)
                pending.append(parent)
    return causes


def explain_owner_collisions(collisions):
    """Name an example path for each pair without suggesting an uninstall."""
    return "\n".join(
        f"{updating} would replace {count_label(len(paths), 'file')} belonging "
        f"to {owner}, including {min(paths)}."
        for (updating, owner), paths in sorted(collisions.items())
    )


def _check_downloaded_artifacts(plan, new_wheels, *, require_complete):
    """Require downloaded wheels to be exactly the plan's reported artifacts."""
    planned_names = {canonicalize_name(item["name"]) for item in plan}
    downloaded_names = set(new_wheels)
    invalid = downloaded_names - planned_names
    if invalid or (require_complete and downloaded_names != planned_names):
        missing = planned_names - downloaded_names
        raise UpdaterError(
            "Downloaded wheel set differs from plan "
            f"(missing={sorted(missing)}, extra={sorted(invalid)})."
        )
    for item in plan:
        wheel = new_wheels.get(canonicalize_name(item["name"]))
        if wheel is None:
            continue
        if wheel["version"] != item["version"] or wheel["sha256"] != item["sha256"]:
            raise UpdaterError(
                f"Downloaded artifact for {item['name']} does not match the "
                "resolved report."
            )


class _WheelOwnershipCheck:
    """File-ownership rules for installing one transaction's new wheels.

    Ownership decisions always use the complete plan, so a package already
    scheduled for replacement is never mistaken for a fixed external owner.
    """

    def __init__(self, prefix, plan, new_wheels, inventory, ownership):
        self.prefix = prefix
        self.planned = {canonicalize_name(item["name"]) for item in plan}
        self.downloaded = set(new_wheels)
        self.conda_paths = ownership["paths"]
        self.owners, with_records, self.shared = ownership.get(
            "installed_files"
        ) or installed_file_owners(prefix, inventory)
        self.proposed = {}
        self.wheels = new_wheels
        self.inventory = inventory
        self._ledgers = InstallLedgers(prefix)
        self._recorded = {}
        self._hashes = {}
        self._shared_copies = {}
        root = Path(prefix).resolve()
        self.bytecode_sources = {
            cache.relative_to(root).as_posix(): target
            for target in self.owners
            if target.endswith(".py")
            for cache in _bytecode_paths(root / target)
        }
        self._check_installed_records(inventory, with_records)

    def _check_installed_records(self, inventory, with_records):
        for name in self.downloaded:
            if name in inventory and name not in with_records:
                raise UpdaterError(
                    f"Cannot safely replace {name}: installed RECORD is missing."
                )
        for target, installed_owner in self.owners.items():
            claimants = self.shared.get(target, {installed_owner})
            implicated = sorted(claimants & self.downloaded)
            if implicated and target in self.conda_paths:
                raise UpdaterError(
                    f"Installed pip RECORD for {implicated[0]} claims Conda-owned "
                    f"file {target}."
                )

    def claim_targets(self, new_wheels):
        """Claim every new wheel target; return ownership collisions found.

        Collisions map ``(updating, owner)`` to the files both claim.  Every
        other unsafe target raises UpdaterError immediately.
        """
        collisions = {}
        prefix_path = Path(self.prefix).resolve(strict=False)
        for normalized, wheel in new_wheels.items():
            for target in wheel["targets"]:
                self._claim(normalized, wheel, target, prefix_path, collisions)
        return collisions

    def _claim(self, normalized, wheel, target, prefix_path, collisions):
        """Record ``wheel`` as the new owner of ``target``, or reject it."""
        if target in self.conda_paths:
            raise UpdaterError(
                f"Wheel {wheel['name']} would overwrite Conda-owned file {target}."
            )
        installed_owner = self.owners.get(target)
        claimants = self.shared.get(target) or (
            {installed_owner} if installed_owner else set()
        )
        # The wheel's own predecessor being a claimant makes this an
        # in-place replacement, not a takeover -- generated console
        # scripts especially are claimed by every distribution that
        # declares them, in whichever order RECORDs were read.
        if claimants and normalized not in claimants:
            # Gathered rather than raised one at a time: a single filename
            # says nothing, but the whole set names the two packages that
            # cannot both stay installed.
            for owner in sorted(claimants):
                collisions.setdefault((wheel["name"], owner), []).append(target)
            return
        previous = self.proposed.get(target)
        if (
            previous
            and previous != normalized
            and not {previous, normalized} <= claimants
        ):
            raise UpdaterError(
                f"Planned wheels {previous} and {normalized} both install {target}."
            )
        self.proposed[target] = normalized
        target_path = prefix_path / Path(*PurePosixPath(target).parts)
        if target_path.is_symlink() or (
            target_path.exists() and not target_path.is_file()
        ):
            raise UpdaterError(f"Wheel target is not a regular file: {target}.")
        if len(claimants) > 1:
            self._check_shared_copy(normalized, wheel, target, claimants, target_path)
        if (
            target_path.exists()
            and installed_owner not in self.planned
            and target not in self.shared
        ):
            raise UpdaterError(
                f"Wheel {wheel['name']} would overwrite unowned existing file {target}."
            )

    def _recorded_hash(self, name, target):
        """Return the hash installed ``name`` records for ``target``, or None."""
        if name not in self._recorded:
            self._recorded[name] = self._ledgers.hashes(self.inventory[name])[1]
        return self._recorded[name].get(target)

    def _check_shared_copy(self, normalized, wheel, target, claimants, target_path):
        """Refuse to replace a shared file with anything but a correct copy.

        A claimant that stays installed keeps its RECORD, so its copy must
        survive byte for byte while it is the one on disk.  When the copy on
        disk is instead the recorded copy of a package this plan replaces, the
        staying claimants' copies were overwritten before this update, and the
        replacement writing its own new copy takes nothing from them
        (flashinfer-python and torch-c-dlpack-ext both ship a top-level
        build_backend.py).  Updated claimants must agree on the new bytes, or
        pip's installation order would pick the survivor.
        """
        expected = wheel.get("target_hashes", {}).get(target)
        new = _hash_field(bytes.fromhex(expected)) if expected else None
        first, first_copy = self._shared_copies.setdefault(target, (normalized, new))
        if first != normalized and (new is None or new != first_copy):
            raise UpdaterError(
                f"Updating {first} and {normalized} would install different copies "
                f"of shared file {target}, so pip's installation order would "
                "decide which one remains."
            )
        if target not in self._hashes:
            self._hashes[target] = _file_hash_field(target_path)
        on_disk = self._hashes[target]
        if new is not None and new == on_disk:
            return
        staying = claimants - self.planned
        recorded = {name: self._recorded_hash(name, target) for name in claimants}
        copy_owners = {
            name for name, value in recorded.items() if on_disk and value == on_disk
        }
        kept = sorted(copy_owners & staying)
        unhashed = sorted(name for name in staying if recorded[name] is None)
        if copy_owners and not kept and not unhashed:
            return
        if kept:
            whose = (
                f"the copy on disk is {' and '.join(kept)}'s copy, which stays "
                "installed"
            )
        elif unhashed:
            whose = (
                f"{', '.join(unhashed)} records no hash for it, so its copy "
                "cannot be ruled out"
            )
        elif on_disk is None:
            whose = "the file is missing or unreadable"
        else:
            whose = "the copy on disk matches no installed package's recorded copy"
        cappers = kept or unhashed or sorted(staying)
        raise WheelRefusal(
            f"Updating {wheel['name']} would replace shared file {target}, but "
            f"{whose}.",
            {normalized},
            cappers,
        )

    def check_stranded_shared_files(self):
        """Reject deleting a shared file that no planned wheel puts back."""
        # A path claimed by several installed distributions is already decided
        # by whichever wheel was written last; this transaction did not create
        # that ambiguity and refusing to run would strand the environment
        # forever (the NVIDIA cu12/cu13 wheels share one `nvidia/` namespace by
        # design).  The one outcome that is genuinely worse than the status quo
        # is a shared file that disappears: --force-reinstall removes every path
        # the planned package's own RECORD lists, so if no planned wheel ships
        # it back, the other claimants silently lose a file that nothing will
        # restore.
        for target, claimants in sorted(self.shared.items()):
            implicated = claimants & self.downloaded
            if not implicated:
                continue
            # pip uninstalls and installs one distribution at a time. Every
            # affected claimant must put the file back, regardless of ordering.
            missing = [
                name
                for name in implicated
                if target not in self.wheels[name]["targets"]
            ]
            if not missing:
                continue
            source = self.bytecode_sources.get(target)
            if source in self.proposed and all(
                source in self.wheels[name]["targets"] for name in implicated
            ):
                # --no-compile intentionally removes stale bytecode; every
                # updated owner writes the shared source back, and Python
                # recompiles it on import.
                continue
            updating = ", ".join(sorted(missing))
            raise WheelRefusal(
                f"Updating {updating} would delete {target}, which "
                f"{', '.join(sorted(claimants))} share. Each updated owner must "
                "retain the identical shared file, regardless of installation order.",
                missing,
                claimants - implicated,
            )


def _check_wheel_ownership(prefix, plan, new_wheels, inventory, ownership):
    check = _WheelOwnershipCheck(prefix, plan, new_wheels, inventory, ownership)
    collisions = check.claim_targets(new_wheels)
    if collisions:
        wheels = {canonicalize_name(name) for name, _ in collisions}
        owners = {owner for _, owner in collisions}
        raise WheelRefusal(
            explain_owner_collisions(collisions),
            wheels,
            owners,
        )
    check.check_stranded_shared_files()


def validate_wheels(prefix, plan, new_wheels, inventory, ownership, *, complete):
    """Reject a wrong artifact or an ownership collision among ``new_wheels``.

    ``complete`` requires the whole plan to be present; the newly introduced
    dependencies are checked before the large main download with a partial
    set, judged against the complete plan, and the assembled wheelhouse is
    checked again complete.
    """
    with _FileProgress().track("File ownership checks"):
        _check_downloaded_artifacts(plan, new_wheels, require_complete=complete)
        _check_wheel_ownership(prefix, plan, new_wheels, inventory, ownership)


def _cache_subdir(name):
    """Return a private child after securing the updater cache root."""
    ensure_cache_root()
    return secure_directory(CACHE_ROOT / name)


def _save_manifest(transaction_dir, manifest):
    """Journal a transaction's manifest before its next step can run."""
    write_json_atomic(
        Path(transaction_dir) / "manifest.json", manifest, indent=2, sort_keys=True
    )


def _safe_remove_transaction(path):
    """Remove only a validated updater-owned transaction directory."""
    root = _cache_subdir("transactions").resolve()
    if Path(path).is_symlink():
        raise UpdaterError(f"Refusing symlinked transaction path {path}.")
    candidate = Path(path).resolve()
    if candidate.parent != root or not candidate.name.startswith("txn-"):
        raise UpdaterError(f"Refusing to remove unsafe transaction path {candidate}.")
    shutil.rmtree(candidate)


@contextlib.contextmanager
def environment_lock(prefix):
    """Prevent concurrent updater transactions for the same prefix.

    Lock files are never unlinked: unlinking would let another opener lock a
    new inode while this one still holds the old.
    """
    resolved = str(Path(prefix).resolve())
    digest = hashlib.sha256(resolved.encode("utf-8")).hexdigest()
    lock_path = _cache_subdir("locks") / f"{digest}.lock"
    flags = os.O_RDWR | os.O_CREAT
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    try:
        fd = os.open(lock_path, flags, 0o600)
    except OSError as exc:
        raise UpdaterError(
            f"Could not securely open environment lock {lock_path}: {exc}"
        ) from exc
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise UpdaterError(
                f"Another updater transaction is active for {prefix}."
            ) from exc
        # Record the prefix so an abandoned lock can later be identified.
        with contextlib.suppress(OSError):
            os.ftruncate(fd, 0)
            os.write(fd, resolved.encode("utf-8"))
        yield
    finally:
        with contextlib.suppress(OSError):
            fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


def _recorded_inventory(prefix, manifest, message):
    """Return the indexed inventory, or raise ``message`` if it left the manifest's state."""
    inventory = index_inventory(get_environment_inventory(prefix), prefix)
    if _inventory_state(inventory) != manifest["inventory"]:
        raise UpdaterError(message)
    return inventory


def _verify_transaction_result(prefix, versions, baseline, failures, removed=()):
    """Prove the environment holds ``versions`` and is no less healthy than before.

    Every package in ``versions`` must be installed by pip at exactly that
    version, and none of ``removed`` may remain.  Only *new* ``pip check``
    conflicts fail: one that already existed is not caused by the
    transaction, and may even be resolved by it.  Conda's records and health
    report must be unchanged.  ``failures`` gives the messages for a new
    conflict, changed Conda records and changed Conda health.
    """
    inventory = index_inventory(get_environment_inventory(prefix), prefix)
    for name in removed:
        if canonicalize_name(name) in inventory:
            raise UpdaterError(
                f"Postflight: {name} is still installed after its removal."
            )
    for name, version in versions.items():
        normalized = canonicalize_name(name)
        item = inventory.get(normalized)
        if (
            not item
            or item.get("version") != version
            or item.get("installer") not in UPDATABLE_INSTALLERS
        ):
            actual = item.get("version") if item else "missing"
            raise UpdaterError(
                f"Postflight version mismatch for {normalized}: {actual} != {version}."
            )
    conflicts, records, health = failures
    regressions = pip_check_report(prefix) - set(baseline.get("pip_broken", []))
    if regressions:
        raise UpdaterError(
            f"{conflicts}:\n  "
            + "\n  ".join(describe_pip_conflict(line) for line in sorted(regressions))
        )
    digest = load_conda_ownership(prefix)["records_digest"]
    if digest != baseline["conda_records_digest"]:
        raise UpdaterError(records)
    snapshot = doctor_snapshot(prefix)
    if snapshot != baseline["doctor"] or _file_damage(
        _checked_doctor_sections(snapshot), prefix
    ):
        raise UpdaterError(health)


def _environment_identity(prefix):
    """Distinguish an environment from another later created at the same path."""
    root = Path(prefix).stat()
    python = Path(environment_python(prefix)).stat()
    return [root.st_dev, root.st_ino, python.st_dev, python.st_ino]


def _inventory_state(inventory):
    """Fingerprint metadata as well as versions before crossing into mutation."""
    state = {}
    for name, row in inventory.items():
        metadata = Path(row.get("metadata_path") or "")
        state[name] = {
            "version": row.get("version"),
            "installer": row.get("installer"),
            "metadata": {
                filename: _file_hash_field(metadata / filename)
                for filename in (
                    "METADATA",
                    "RECORD",
                    "INSTALLER",
                    "entry_points.txt",
                    "direct_url.json",
                )
            },
        }
    return state


def _snapshot_files(transaction_dir, prefix, targets):
    """Keep exact pre-install bytes; never substitute a same-version index wheel.

    A backup is a hard link to the installed inode, which pip never writes in
    place: it unlinks a file before writing its replacement and renames old
    files aside on uninstall.  Anything that did modify the inode would fail
    the recorded SHA-256 before rollback restores a single file.  A copy is
    the fallback when the cache and the environment cannot share an inode.
    """
    backup_dir = transaction_dir / "backup"
    backup_dir.mkdir(mode=0o700)
    root = Path(prefix).resolve()
    snapshot, directories = {}, {}
    for number, relative in enumerate(sorted(targets)):
        _safe_relative_target(prefix, root, relative)
        target = root / relative
        for parent in target.parents:
            if parent == root:
                break
            key = parent.relative_to(root).as_posix()
            if key not in directories:
                directories[key] = (
                    stat.S_IMODE(parent.stat().st_mode) if parent.exists() else None
                )
        if not target.exists():
            snapshot[relative] = None
            continue
        if not target.is_file():
            raise UpdaterError(f"Cannot back up non-regular package file {target}.")
        if target.stat().st_uid != os.getuid():
            raise UpdaterError(f"Cannot preserve ownership of package file {target}.")
        backup = backup_dir / f"{number:08d}"
        try:
            os.link(target, backup)
        except OSError:
            shutil.copy2(target, backup)
            with backup.open("rb") as handle:
                os.fsync(handle.fileno())
        info = backup.stat()
        snapshot[relative] = {
            "file": backup.name,
            "sha256": file_sha256(backup).hexdigest(),
            "mode": stat.S_IMODE(info.st_mode),
            "mtime_ns": info.st_mtime_ns,
            "xattrs": _file_xattrs(target),
        }
    _fsync_directory(backup_dir)
    return snapshot, directories


def _file_xattrs(path):
    return {
        key: base64.b64encode(os.getxattr(path, key)).decode("ascii")
        for key in os.listxattr(path)
    }


def _validate_snapshot(transaction_dir, manifest):
    """Validate the whole recovery input before touching a single target."""
    if manifest.get("version") != 2:
        raise UpdaterError(
            "This legacy journal lacks verified file backups. Preserve it for manual recovery; automatic reinstall is unsafe."
        )
    if (
        not isinstance(manifest.get("prefix"), str)
        or not Path(manifest["prefix"]).is_absolute()
        or not isinstance(manifest.get("baseline"), dict)
        or not isinstance(manifest["baseline"].get("doctor"), str)
        or not isinstance(manifest["baseline"].get("pip_broken"), list)
        or not isinstance(manifest.get("inventory"), dict)
        or not isinstance(manifest.get("old_versions"), dict)
        or not isinstance(manifest.get("new_versions"), dict)
    ):
        raise UpdaterError(
            "Incomplete transaction recovery journal; no files were restored."
        )
    prefix = manifest["prefix"]
    if manifest.get("environment_identity") != _environment_identity(prefix):
        raise UpdaterError(
            "The environment was replaced since this transaction; recovery data was preserved."
        )
    root = Path(prefix).resolve()
    snapshot = manifest.get("files")
    directories = manifest.get("directories")
    if (
        not isinstance(snapshot, dict)
        or not snapshot
        or not isinstance(directories, dict)
    ):
        raise UpdaterError("Transaction journal has an invalid file snapshot.")
    ownership = load_conda_ownership(prefix)
    if ownership["records_digest"] != manifest["baseline"].get("conda_records_digest"):
        raise UpdaterError(
            "Conda records changed since the recovery snapshot; inspect the environment before restoring."
        )
    owned = ownership["paths"]
    for relative, entry in snapshot.items():
        _safe_relative_target(prefix, root, relative)
        if relative in owned:
            raise UpdaterError(f"Recovery would alter Conda-owned file {relative}.")
        target = root / relative
        if target.exists() and not target.is_file():
            raise UpdaterError(f"Recovery target is not a regular file: {target}.")
        if entry is None:
            continue
        if (
            not isinstance(entry, dict)
            or not isinstance(entry.get("file"), str)
            or not re.fullmatch(r"[0-9]{8}", entry["file"])
            or not isinstance(entry.get("sha256"), str)
            or not re.fullmatch(r"[a-f0-9]{64}", entry["sha256"])
            or type(entry.get("mode")) is not int
            or not 0 <= entry["mode"] <= 0o7777
            or type(entry.get("mtime_ns")) is not int
            or not isinstance(entry.get("xattrs"), dict)
        ):
            raise UpdaterError(f"Invalid backup record for {relative}.")
        backup = Path(transaction_dir) / "backup" / entry["file"]
        if (
            backup.parent.is_symlink()
            or backup.is_symlink()
            or not backup.is_file()
            or file_sha256(backup).hexdigest() != entry["sha256"]
            or _file_xattrs(backup) != entry["xattrs"]
        ):
            raise UpdaterError(
                f"Recovery backup is missing or corrupt for {relative}; no files were restored."
            )
    for relative, mode in directories.items():
        _safe_relative_target(prefix, root, relative)
        if mode is not None and (type(mode) is not int or not 0 <= mode <= 0o7777):
            raise UpdaterError("Invalid directory mode in recovery journal.")
    return snapshot


def _verify_snapshot(prefix, snapshot):
    for relative, entry in snapshot.items():
        target = Path(prefix) / relative
        if entry is None:
            if os.path.lexists(target):
                raise UpdaterError(
                    f"File appeared outside the prepared state: {target}."
                )
        elif (
            not target.is_file()
            or target.is_symlink()
            or file_sha256(target).hexdigest() != entry["sha256"]
            or stat.S_IMODE(target.stat().st_mode) != entry["mode"]
            or _file_xattrs(target) != entry["xattrs"]
        ):
            raise UpdaterError(
                f"Package file differs from the recovery snapshot: {target}."
            )


def rollback_transaction(transaction_dir, manifest):
    """Restore exact saved files, idempotently, without running pip uninstall."""
    snapshot = _validate_snapshot(transaction_dir, manifest)
    prefix = manifest["prefix"]
    with _defer_termination():
        manifest["status"] = "rolling_back"
        _save_manifest(transaction_dir, manifest)
        announce("INFO", "Restoring the exact saved package files...")
        for relative, entry in snapshot.items():
            target = Path(prefix) / relative
            if entry is None:
                target.unlink(missing_ok=True)
                if target.parent.exists():
                    _fsync_directory(target.parent)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            temporary = None
            try:
                with tempfile.NamedTemporaryFile(
                    dir=target.parent, prefix=".pip-updater-restore-", delete=False
                ) as output:
                    temporary = Path(output.name)
                    with (Path(transaction_dir) / "backup" / entry["file"]).open(
                        "rb"
                    ) as source:
                        shutil.copyfileobj(source, output, 1024 * 1024)
                    output.flush()
                    for key in os.listxattr(output.fileno()):
                        if key not in entry["xattrs"]:
                            os.removexattr(output.fileno(), key)
                    for key, value in entry["xattrs"].items():
                        os.setxattr(
                            output.fileno(), key, base64.b64decode(value, validate=True)
                        )
                    os.fchmod(output.fileno(), entry["mode"])
                    os.utime(output.fileno(), ns=(entry["mtime_ns"], entry["mtime_ns"]))
                    os.fsync(output.fileno())
                os.replace(temporary, target)
                _fsync_directory(target.parent)
            finally:
                if temporary is not None:
                    temporary.unlink(missing_ok=True)
        for relative, mode in sorted(
            manifest["directories"].items(),
            key=lambda pair: len(PurePosixPath(pair[0]).parts),
            reverse=True,
        ):
            directory = Path(prefix) / relative
            if mode is None:
                with contextlib.suppress(FileNotFoundError):
                    # Refuse to remove unexpected content; never use rmtree here.
                    directory.rmdir()
            elif directory.exists():
                directory.chmod(mode)
        _verify_snapshot(prefix, snapshot)
        # Persist package writes before the journal records a terminal state;
        # one sync(2) avoids serializing writeback of every file.
        os.sync()
        _recorded_inventory(
            prefix,
            manifest,
            "Installed package metadata differs after restoring the saved files.",
        )
        _verify_transaction_result(
            prefix,
            manifest["old_versions"],
            manifest["baseline"],
            (
                "Rollback left new dependency conflicts",
                "Conda records changed during rollback.",
                "Conda health differs after rollback.",
            ),
        )
        manifest["status"] = "rolled_back"
        _save_manifest(transaction_dir, manifest)


def recover_incomplete_transactions(prefix, *, dry_run=False):
    """Recover transactions interrupted after mutation began."""
    root = _cache_subdir("transactions")
    resolved_prefix = str(Path(prefix).resolve())
    now = time.time()
    for transaction_dir in sorted(root.glob("txn-*")):
        if transaction_dir.is_symlink() or not transaction_dir.is_dir():
            raise UpdaterError(
                f"Unsafe transaction directory {transaction_dir}; recovery stopped."
            )
        manifest_path = transaction_dir / "manifest.json"
        if manifest_path.is_symlink():
            raise UpdaterError(
                f"Unsafe transaction journal {manifest_path}; recovery stopped."
            )
        if not manifest_path.is_file():
            if any(transaction_dir.iterdir()):
                raise UpdaterError(
                    f"Recovery workspace {transaction_dir} has files but no journal. It was preserved for inspection; no packages were changed."
                )
            try:
                age = now - transaction_dir.stat().st_mtime
            except OSError:
                continue
            if age > ORPHAN_TRANSACTION_MAX_AGE_SECONDS and not dry_run:
                announce(
                    "INFO",
                    f"Removing abandoned download workspace "
                    f"{transaction_dir.name} ({int(age // 3600)}h old, no journal).",
                )
                with contextlib.suppress(UpdaterError, OSError):
                    _safe_remove_transaction(transaction_dir)
            continue
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            if not isinstance(manifest, dict):
                raise TypeError("journal is not a JSON object")
            journal_prefix = str(Path(manifest["prefix"]).resolve())
        except (OSError, ValueError, KeyError, TypeError) as exc:
            raise UpdaterError(
                f"Transaction journal {manifest_path} could not be read ({exc}).\n"
                "It may describe a partially applied update, so it is not removed "
                "automatically.\n"
                f"Inspect {transaction_dir}, confirm the environment is correct, "
                "then delete that directory to continue."
            ) from exc
        if journal_prefix != resolved_prefix:
            continue
        status = manifest.get("status")
        if status not in {
            "preparing",
            "prepared",
            "applying",
            "rolling_back",
            "rollback_failed",
            "complete",
            "rolled_back",
        }:
            raise UpdaterError(
                f"Unknown transaction state in {manifest_path}; journal preserved."
            )
        if dry_run:
            if status in {"applying", "rolling_back", "rollback_failed"}:
                raise UpdaterError(
                    f"Interrupted update requires recovery at {transaction_dir}. A dry run will not restore or install packages; run without --dry-run to recover first."
                )
            continue
        if status in {"preparing", "prepared"}:
            # No mutation happened yet; the downloaded wheels can be discarded.
            _safe_remove_transaction(transaction_dir)
        elif status in {"applying", "rolling_back", "rollback_failed"}:
            print(f"Recovering interrupted transaction {transaction_dir.name}...")
            try:
                rollback_transaction(transaction_dir, manifest)
            except Exception as exc:
                manifest["status"] = "rollback_failed"
                _save_manifest(transaction_dir, manifest)
                raise UpdaterError(
                    f"Automatic recovery failed; preserved journal at {transaction_dir}: {exc}"
                ) from exc
            _safe_remove_transaction(transaction_dir)
        elif status in {"complete", "rolled_back"}:
            _safe_remove_transaction(transaction_dir)


def _initialize_transaction(transaction_dir, prefix):
    """Journal the prefix and create the wheelhouses of a new transaction."""
    transaction_dir.chmod(0o700)
    _fsync_directory(transaction_dir.parent)
    # Claim the workspace before doing anything slow.  Preparation makes
    # several subprocess calls and two network downloads; a signal arriving
    # in any of them must leave behind either nothing at all or a journal
    # that identifies the prefix -- never an anonymous directory of wheels.
    _save_manifest(
        transaction_dir,
        {
            "version": 2,
            "prefix": str(Path(prefix).resolve()),
            "created_at": int(time.time()),
            "status": "preparing",
        },
    )
    for name in ("new", "new-dependency-preflight"):
        (transaction_dir / name).mkdir(mode=0o700)


def _exact_specs(items):
    return [f"{item['name']}=={item['version']}" for item in items]


def _download_new_wheels(
    prefix, plan, transaction_dir, inventory, ownership, recheck=frozenset()
):
    """Download and validate every new wheel into ``transaction_dir/new``."""
    new_dir = transaction_dir / "new"
    preflight_dir = transaction_dir / "new-dependency-preflight"
    # Check replacements for rejected wheels before fetching unrelated
    # packages again. A single large CUDA wheel can dwarf the whole retry.
    early, remaining = [], []
    for item in plan:
        if (
            item["current_version"] is None
            or canonicalize_name(item["name"]) in recheck
        ):
            early.append(item)
        else:
            remaining.append(item)
    if early and remaining:
        announce(
            "INFO",
            "Checking shared files, new dependencies and replacements first.",
        )
        download_exact_wheels(
            prefix,
            _exact_specs(early),
            preflight_dir,
            "Preflight wheels ",
            artifacts=early,
        )
        validate_wheels(
            prefix,
            plan,
            inspect_wheelhouse(preflight_dir, prefix),
            inventory,
            ownership,
            complete=False,
        )
    else:
        remaining = plan

    download_exact_wheels(
        prefix,
        _exact_specs(remaining),
        new_dir,
        "New packages     ",
        artifacts=remaining,
    )
    for wheel in preflight_dir.glob("*.whl"):
        os.replace(wheel, new_dir / wheel.name)
    # Nothing has touched the environment yet, so reject an unsafe new
    # wheel as soon as its exact paths are known.  In particular, do not
    # make the user fetch a second multi-gigabyte rollback batch for a
    # transaction that can never be applied.
    wheels = inspect_wheelhouse(new_dir, prefix)
    validate_wheels(prefix, plan, wheels, inventory, ownership, complete=True)
    return wheels


def prepare_transaction(prefix, plan, baseline, *, recheck=frozenset()):
    """Validate new wheels and save the exact files this transaction can change."""
    transaction_dir = None
    try:
        transaction_dir = Path(
            tempfile.mkdtemp(prefix="txn-", dir=_cache_subdir("transactions"))
        )
        _initialize_transaction(transaction_dir, prefix)
        inventory = index_inventory(get_environment_inventory(prefix), prefix)
        ownership = load_conda_ownership(prefix)
        old_versions = {}
        new_only = []
        for item in plan:
            installed = inventory.get(canonicalize_name(item["name"]))
            current = installed["version"] if installed else None
            if current != item["current_version"]:
                raise UpdaterError(
                    f"Installed {item['name']} changed during preparation."
                )
            if installed:
                old_versions[item["name"]] = installed["version"]
            else:
                new_only.append(item["name"])

        installs = [item for item in plan if not item.get("remove")]
        removed = {
            item["name"]: item["current_version"] for item in plan if item.get("remove")
        }
        # Use one inventory throughout preparation. The final check reads
        # every RECORD again before touching the environment.
        with _FileProgress().track("Checking installed file ownership"):
            ownership["installed_files"] = installed_file_owners(prefix, inventory)
        owners, _, shared = ownership["installed_files"]
        shared_names = {name for group in shared.values() for name in group}
        new_wheels = _download_new_wheels(
            prefix,
            installs,
            transaction_dir,
            inventory,
            ownership,
            recheck | shared_names,
        )
        # A removed package's files are saved too, so a rollback restores it.
        planned = {canonicalize_name(item["name"]) for item in plan}
        targets = {
            target for wheel in new_wheels.values() for target in wheel["targets"]
        }
        targets.update(
            target
            for target, owner in owners.items()
            if shared.get(target, {owner}) & planned
        )
        with _FileProgress().track(f"Saving recovery data for {len(targets):,} paths"):
            snapshot, directories = _snapshot_files(transaction_dir, prefix, targets)
        manifest = {
            "version": 2,
            "prefix": str(Path(prefix).resolve()),
            "created_at": int(time.time()),
            "status": "prepared",
            "baseline": baseline,
            "old_versions": old_versions,
            "new_only": new_only,
            "new_versions": {item["name"]: item["version"] for item in installs},
            "removed": removed,
            "plan_signature": plan_signature(plan),
            "environment_identity": _environment_identity(prefix),
            "inventory": _inventory_state(inventory),
            "files": snapshot,
            "directories": directories,
            "artifacts": [
                {key: item[key] for key in ("name", "version", "sha256", "filename")}
                for item in installs
            ],
        }
        # apply_transaction validates and verifies the snapshot before pip runs.
        _save_manifest(transaction_dir, manifest)
        return transaction_dir, manifest
    except BaseException:
        # Preparation never mutates the environment, so any failure -- including
        # KeyboardInterrupt and SIGTERM -- can discard the workspace entirely.
        if transaction_dir is not None:
            with contextlib.suppress(UpdaterError, OSError):
                _safe_remove_transaction(transaction_dir)
        raise


def installed_record_targets(prefix, wheel_dir):
    """Map each wheel in a wheelhouse to the RECORD its installation writes.

    The binary-distribution format requires a wheel's ``.dist-info`` directory
    to be named after the distribution and version fields of its filename, and
    pip writes that directory's RECORD as the very last step of installing a
    package.  Both library roots are candidates because either may be the
    wheel's install base.
    """
    layout = environment_layout(prefix)
    roots = sorted({layout["purelib"], layout["platlib"]})
    targets = []
    for wheel in sorted(Path(wheel_dir).glob("*.whl")):
        fields = wheel.name.split("-")
        if len(fields) < 2:
            continue
        targets.append(
            {
                "wheel": wheel.name,
                "label": f"{fields[0]} {fields[1]}",
                "records": [
                    Path(root, f"{fields[0]}-{fields[1]}.dist-info", "RECORD")
                    for root in roots
                ],
            }
        )
    return targets


def _install_local_wheels(prefix, wheel_dir, versions, labels, *, artifacts):
    """Install exact ``versions`` of prevalidated wheels with live progress.

    ``labels`` is ``(progress title, action named if pip fails)``.
    """
    title, action = labels
    try:
        expected = installed_record_targets(prefix, wheel_dir)
    except (UpdaterError, OSError):
        # Progress is advisory: a failed layout probe must not stop the
        # transaction, so the bar only loses its per-package counter, and any
        # real environment problem will surface from pip itself just below.
        expected = []
    progress = InstallProgress(title, expected)
    progress.tick()
    try:
        requirements = Path(wheel_dir).parent / "install-requirements.txt"
        requirements.write_text(
            "\n".join(
                f"{canonicalize_name(item['name'])}=={item['version']} --hash=sha256:{item['sha256']}"
                for item in artifacts
            )
            + "\n",
            encoding="utf-8",
        )
        result = stream_command(
            pip_command(prefix, local=True)
            + [
                "install",
                "--no-index",
                "--find-links",
                str(wheel_dir),
                "--no-deps",
                "--no-compile",
                "--require-hashes",
                "--force-reinstall",
                "--quiet",
                "--disable-pip-version-check",
            ]
            + ["-r", str(requirements)],
            timeout=1800,
            hooks=StreamHooks(on_start=progress.watch, on_tick=progress.tick),
        )
    finally:
        progress.finish()
    if result.returncode != 0:
        raise command_failure(action, result)


def _uninstall_packages(prefix, removed):
    """Uninstall ``removed`` (``{name: version}``) through their RECORDs."""
    announce(
        "INFO",
        "Removing "
        + ", ".join(f"{name} {version}" for name, version in sorted(removed.items()))
        + "...",
    )
    result = stream_command(
        pip_command(prefix, local=True)
        + [
            "uninstall",
            "--yes",
            "--no-input",
            "--quiet",
            "--disable-pip-version-check",
            *sorted(removed),
        ],
        timeout=1800,
    )
    if result.returncode != 0:
        raise command_failure("Removing packages", result)


def apply_transaction(transaction_dir, manifest):
    """Remove and install only as journaled, and roll back on any failure.

    Removals run first: a wheel that replaces files a removed package claimed
    must land after pip has deleted that package's RECORD.
    """
    prefix = manifest["prefix"]
    removed = manifest.get("removed") or {}
    with _FileProgress().track("Verifying recovery data") as progress:
        progress.current = "Backup files"
        _validate_snapshot(transaction_dir, manifest)
        progress.current = "Installed files"
        _verify_snapshot(prefix, manifest["files"])
        progress.current = "Package metadata"
        inventory = _recorded_inventory(
            prefix,
            manifest,
            "Installed metadata changed after preparation; no packages were changed.",
        )
    wheels = inspect_wheelhouse(Path(transaction_dir) / "new", prefix)
    validate_wheels(
        prefix,
        manifest["artifacts"],
        wheels,
        inventory,
        load_conda_ownership(prefix),
        complete=True,
    )
    # Detect file/health changes during potentially long downloads before pip
    # starts, instead of rolling back somebody else's work afterward.
    with _FileProgress().track("Final environment check"):
        if preflight_health(prefix) != manifest["baseline"]:
            raise UpdaterError(
                "Environment health changed during preparation; no packages were changed."
            )
    manifest["status"] = "applying"
    _save_manifest(transaction_dir, manifest)
    try:
        if removed:
            _uninstall_packages(prefix, removed)
        if manifest["new_versions"]:
            _install_local_wheels(
                prefix,
                Path(transaction_dir) / "new",
                manifest["new_versions"],
                ("Installing       ", "Applying prevalidated wheels"),
                artifacts=manifest["artifacts"],
            )
        announce("INFO", "Verifying the updated environment...")
        _verify_transaction_result(
            prefix,
            manifest["new_versions"],
            manifest["baseline"],
            (
                "the update would have created new dependency conflicts",
                "Conda package records changed during the pip transaction.",
                "Conda-managed files or health changed during the pip transaction.",
            ),
            removed=removed,
        )
        after = _inventory_state(
            index_inventory(get_environment_inventory(prefix), prefix)
        )
        changed = {canonicalize_name(name) for name in manifest["new_versions"]}
        changed.update(canonicalize_name(name) for name in removed)
        if {name: row for name, row in after.items() if name not in changed} != {
            name: row
            for name, row in manifest["inventory"].items()
            if name not in changed
        }:
            raise UpdaterError("An unplanned package changed during installation.")
        # Persist package writes before the journal records a terminal state;
        # one sync(2) avoids serializing writeback of every file.
        os.sync()
    except BaseException as exc:
        # BaseException, not Exception: KeyboardInterrupt and the SIGTERM/SIGHUP
        # exception must also unwind through rollback, because the environment
        # has already been mutated by this point.
        try:
            rollback_transaction(transaction_dir, manifest)
        except BaseException as rollback_exc:
            manifest["status"] = "rollback_failed"
            _save_manifest(transaction_dir, manifest)
            raise UpdaterError(
                f"Update failed ({exc}); automatic rollback also failed ({rollback_exc}). "
                f"Recovery data is preserved at {transaction_dir}."
            ) from rollback_exc
        _safe_remove_transaction(transaction_dir)
        if not isinstance(exc, Exception):
            raise
        raise UpdaterError(
            f"Update failed and was rolled back successfully: {exc}"
        ) from exc

    manifest["status"] = "complete"
    _save_manifest(transaction_dir, manifest)
    _safe_remove_transaction(transaction_dir)


def update_packages(prefix, env_label, names, expected_plan, *, refused=None):
    """Run an ownership-safe, journaled pip transaction.

    The locked resolution must enforce the same wheel exclusions as the preview.
    """
    if expected_plan and all(item.get("conda") for item in expected_plan):
        apply_conda_moves(prefix, env_label, expected_plan)
        return
    # ``names`` also counts selections the resolver held back; the plan is
    # what actually changes, matching the PACKAGE CHANGES summary.
    print(
        f"\nPreparing the safe update of {count_label(len(expected_plan), 'package')}...",
        flush=True,
    )
    announce(
        "INFO",
        "Downloading the new packages, then saving exact local recovery copies.",
    )
    with environment_lock(prefix):
        recover_incomplete_transactions(prefix)
        baseline = preflight_health(prefix)
        current_plan = resolve_update_plan(
            prefix, names, explain=False, refused=refused
        )
        if plan_signature(current_plan) != plan_signature(expected_plan):
            raise UpdaterError(
                "The update plan changed during recheck. No packages were modified."
            )
        transaction_dir, manifest = prepare_transaction(
            prefix, current_plan, baseline, recheck={name for name, _ in refused or ()}
        )
        announce(
            "OK",
            "Downloads, checksums, file ownership, and recovery backups passed.",
        )
        announce(
            "INFO",
            f"Installing the verified packages into '{env_label}'...",
        )
        apply_transaction(transaction_dir, manifest)


# ─── Help screen ─────────────────────────────────────────────────────────────
# The same block is pasted into each standalone script in this folder; keep the copies identical.

_HELP_MAX_WIDTH = 100
_HELP_FLAG_MAX_WIDTH = 28
_HELP_DEFAULT_RE = re.compile(r"\s*(\(default: [^)]*\))$")
_HELP_STYLES = {
    "heading": "\033[1m\033[96m",
    "flag": "\033[92m",
    "value": "\033[93m",
    "bold": "\033[1m",
    "dim": "\033[2m",
}


def _metavar(action: argparse.Action) -> str:
    """Display name for an action's value; argparse also allows a tuple metavar."""
    if isinstance(action.metavar, tuple):
        return " ".join(action.metavar)
    return action.metavar or action.dest.upper()


def _help_color_enabled() -> bool:
    """Color help on a terminal unless NO_COLOR, TERM=dumb or --no-color opts out; FORCE_COLOR opts in."""
    if os.environ.get("NO_COLOR") or "--no-color" in sys.argv:
        return False
    if os.environ.get("FORCE_COLOR"):
        return True
    return sys.stdout.isatty() and os.environ.get("TERM") != "dumb"


class HelpParser(argparse.ArgumentParser):
    """ArgumentParser with a short usage line and a grouped, colored help screen.

    Sections are the parser's argument groups, in order. ``examples`` holds
    ``(what it does, arguments after the program name)`` pairs. Automatic -h is
    off, so add ``-h/--help`` with ``action='help'`` to the group it belongs in.
    """

    def __init__(
        self,
        *,
        title: str,
        version: str = "",
        examples: Sequence[tuple[str, str]] = (),
        **kwargs: Any,
    ) -> None:
        super().__init__(add_help=False, **kwargs)
        self.help_title = title
        self.help_version = version
        self.help_examples = examples

    def _positional_usage(self) -> list[str]:
        parts = []
        for action in self._actions:
            if action.option_strings or action.help == argparse.SUPPRESS:
                continue
            name = _metavar(action)
            forms: dict[object, str] = {
                "?": f"[{name}]",
                "*": f"[{name} ...]",
                "+": f"{name} ...",
            }
            parts.append(forms.get(action.nargs, name))
        return parts

    def format_usage(self) -> str:
        return (
            f"usage: {' '.join([self.prog, '[OPTIONS]', *self._positional_usage()])}\n"
        )

    def error(self, message: str):
        self.print_usage(sys.stderr)
        self.exit(
            2,
            f"{self.prog}: error: {message}\nRun '{self.prog} --help' to see all options.\n",
        )

    def format_help(self) -> str:
        use_color = _help_color_enabled()

        def paint(text: str, style: str) -> str:
            return f"{_HELP_STYLES[style]}{text}\033[0m" if use_color and text else text

        def help_text(action) -> str:
            text = action.help or ""
            return text % {**vars(action), "prog": self.prog} if "%" in text else text

        width = min(
            shutil.get_terminal_size((_HELP_MAX_WIDTH, 24)).columns, _HELP_MAX_WIDTH
        )
        # Action groups are argparse's only record of section membership and order.
        sections = [
            (
                group.title or "",
                [
                    a
                    for a in group._group_actions
                    if a.option_strings and a.help != argparse.SUPPRESS
                ],
            )
            for group in self._action_groups
        ]
        sections = [(title, actions) for title, actions in sections if actions]
        all_options = [a for _, actions in sections for a in actions]

        def split_flags(action) -> tuple[str, str, str]:
            shorts = [o for o in action.option_strings if not o.startswith("--")]
            longs = [o for o in action.option_strings if o.startswith("--")]
            short = ", ".join(shorts) + (", " if shorts and longs else "")
            metavar = ""
            if action.nargs != 0:
                metavar = _metavar(action)
                if action.nargs in ("+", "*"):
                    metavar += "..."
                elif action.nargs == "?":
                    metavar = f"[{metavar}]"
            return short, ", ".join(longs), metavar

        short_col = max((len(split_flags(a)[0]) for a in all_options), default=0)

        def flag_cell(action) -> tuple[str, str]:
            short, long, metavar = split_flags(action)
            plain = short.rjust(short_col) + long + (f" {metavar}" if metavar else "")
            colored = (
                " " * (short_col - len(short))
                + paint(short, "flag")
                + paint(long, "flag")
                + (f" {paint(metavar, 'value')}" if metavar else "")
            )
            return plain, colored

        flag_width = min(
            max((len(flag_cell(a)[0]) for a in all_options), default=0),
            _HELP_FLAG_MAX_WIDTH,
        )
        help_col = 2 + flag_width + 3
        # Too narrow for two columns: put each description under its flags.
        stacked = width - help_col < 24
        text_col = short_col + 4 if stacked else help_col
        text_width = max(width - text_col, 20)

        def row(plain: str, colored: str, text: str) -> list[str]:
            match = _HELP_DEFAULT_RE.search(text)
            body = text[: match.start()] if match else text
            lines = textwrap.wrap(body, text_width) or [""]
            if match:
                default = match.group(1)
                if len(lines[-1]) + 1 + len(default) <= text_width:
                    lines[-1] = f"{lines[-1]} {paint(default, 'dim')}".lstrip()
                else:
                    lines.append(paint(default, "dim"))
            indent = " " * text_col
            if stacked or len(plain) > flag_width:
                return [f"  {colored}"] + [indent + line for line in lines]
            first = f"  {colored}{' ' * (help_col - 2 - len(plain))}{lines[0]}"
            return [first] + [indent + line for line in lines[1:]]

        def heading(title: str) -> list[str]:
            return ["", paint(title.upper(), "heading")]

        out = [
            paint(self.help_title, "heading")
            + (paint(f" v{self.help_version}", "dim") if self.help_version else "")
        ]
        if self.description:
            out += textwrap.wrap(self.description, width)

        out += heading("Usage")
        out.append(
            " ".join(
                [
                    f"  {paint(self.prog, 'bold')}",
                    paint("[OPTIONS]", "flag"),
                    *(paint(p, "value") for p in self._positional_usage()),
                ]
            )
        )
        for action in self._actions:
            if not action.option_strings and action.help != argparse.SUPPRESS:
                name = _metavar(action)
                out.append("")
                out += row(name, paint(name, "value"), help_text(action))

        for title, actions in sections:
            out += heading(title)
            for action in actions:
                out += row(*flag_cell(action), help_text(action))

        if self.help_examples:
            out += heading("Examples")
            for what, cmd_args in self.help_examples:
                out.append(f"  {paint('# ' + what, 'dim')}")
                out.append(
                    f"  {paint('$', 'dim')} {paint(self.prog, 'bold')} {cmd_args}".rstrip()
                )
        out.append("")
        return "\n".join(out)


# (what it does, arguments after the program name)
HELP_EXAMPLES = [
    ("Pick an environment, then packages, from menus", ""),
    ("Update every environment, with base last", "--all"),
    ("Preview all environments without installing anything", "--all --dry-run"),
    ("Pick packages in the 'myenv' environment", "myenv"),
    ("Update every eligible package in 'myenv' only", "myenv --all"),
    ("Ask before applying updates and repairs", "myenv --all --confirm"),
    ("Update just two packages", "myenv --packages numpy,requests"),
]


def parse_args():
    parser = HelpParser(
        title="Conda Environment Updater",
        # A partial option such as --a must never start a run across every environment.
        allow_abbrev=False,
        description=(
            "Update Python packages with Conda and pip in one or all named environments. "
            "Updates and repairs run without confirmation by default. Repairs may "
            "upgrade packages, downgrade them when only an older release fits, or "
            "remove an unused package whose requirements cannot be satisfied. "
            "Conda updates its own Python packages first, including pip. "
            "Python and Conda itself stay in place. Packages already on a prerelease "
            "may advance within their release stage. Each run saves a private log in /tmp."
        ),
        examples=HELP_EXAMPLES,
    )
    parser.add_argument(
        "env_name",
        nargs="?",
        metavar="ENV",
        help="Limit updates to one Conda environment. Omit to choose from a menu unless using --all",
    )
    what = parser.add_argument_group("What to update (pick one, or use the menu)")
    choice = what.add_mutually_exclusive_group()
    choice.add_argument(
        "--all",
        action="store_true",
        help=(
            "Update all eligible packages without menus. Conda installs missing "
            "pip first. Omit ENV to update each environment in sequence, ending with base"
        ),
    )
    choice.add_argument(
        "--packages",
        metavar="NAMES",
        help="Update only these packages, comma-separated, e.g. numpy,requests",
    )
    how = parser.add_argument_group("How to run")
    how.add_argument(
        "--dry-run",
        action="store_true",
        help="Show what would be updated and what to run next, without changing anything",
    )
    how.add_argument(
        "-c",
        "--confirm",
        action="store_true",
        help="Ask before applying each update or repair plan",
    )
    how.add_argument(
        "--refresh",
        action="store_true",
        help="Ignore the cached scan and check for updates again",
    )
    how.add_argument(
        "--details",
        action="store_true",
        help="Also show file paths and full package checksums",
    )
    general = parser.add_argument_group("General")
    general.add_argument("-h", "--help", action="help", help="Show this help and exit")
    return parser.parse_args()


def parse_package_list(raw):
    """Return a normalized list of package names from comma-separated input."""
    names = [p.strip() for p in raw.split(",")]
    names = [p for p in names if p]
    if not names:
        raise UpdaterError("--packages requires at least one package name.")
    invalid = [name for name in names if not SAFE_PROJECT_NAME.fullmatch(name)]
    if invalid:
        raise UpdaterError("Invalid package name(s): " + ", ".join(invalid))
    return names


def select_non_interactive(packages, *, select_all=False, requested_csv=None):
    if select_all:
        return [pkg["name"] for pkg in packages]
    selected, missing = reconcile_selected(parse_package_list(requested_csv), packages)
    if missing:
        available = ", ".join(pkg["name"] for pkg in packages) or "<none>"
        raise UpdaterError(
            "These packages are not eligible and outdated in this environment: "
            + ", ".join(missing)
            + f". Eligible outdated packages: {available}"
        )

    return selected


def reconcile_selected(selected, packages):
    """Match names to ``packages``; return ``(kept, dropped)``.

    ``kept`` holds each matched package's own spelling once, in selection
    order; ``dropped`` the names no package in the list matches.
    """
    latest_map = {canonicalize_name(pkg["name"]): pkg["name"] for pkg in packages}
    kept = {}
    dropped = []
    for name in selected:
        actual = latest_map.get(canonicalize_name(name))
        if not actual:
            dropped.append(name)
        else:
            kept.setdefault(actual)
    return list(kept), dropped


def version_major(version):
    """Return a simple leading numeric major version for display warnings."""
    if version is None:
        return None
    try:
        from packaging.version import Version

        return Version(str(version)).release[0]
    except (ImportError, ValueError):
        return None


def is_major_version_change(item):
    """Identify likely semantic-major jumps without flagging calendar years."""
    current = version_major(item.get("current_version"))
    proposed = version_major(item.get("version"))
    if current is None or proposed is None:
        return False
    if current >= 100 or proposed >= 100:
        return False
    return current != proposed


def count_label(count, singular, plural=None):
    """Return a readable count with the correct singular or plural noun."""
    noun = singular if count == 1 else (plural or singular + "s")
    return f"{count} {noun}"


def format_plan_change(item, name_width=0, version_width=0):
    """Format one package change in user-facing current-to-new form.

    The widths pad the name and current version into columns so a group's
    arrows line up.
    """
    current = item.get("current_version") or "not installed"
    name = paint(f"{item['name'] + ':':<{name_width}}", "strong")
    arrow = paint("->", "muted")
    line = (
        f"  {name} {paint(f'{current:<{version_width}}', 'muted')} {arrow} "
        f"{paint(item['version'] or 'removed', 'new')}"
    )
    if item.get("newest"):
        note = f"(newest is {item['newest']}; limited by compatibility checks)"
        line += " " + paint(note, "note")
    if item.get("conda"):
        line += " " + paint(f"({item['repair']})", "note")
    elif item.get("remove"):
        line += " " + paint(f"(unsatisfiable: {item['remove']})", "note")
    elif item.get("repair"):
        line += " " + paint(f"(repairs: {item['repair']})", "note")
    return line


def print_plan_group(title, items):
    if not items:
        return
    print_section(f"{title} ({len(items)}):")
    # A single very long name should not push every other row far right.
    name_width = min(40, max(len(item["name"]) + 1 for item in items))
    version_width = min(
        20, max(len(item.get("current_version") or "not installed") for item in items)
    )
    for item in _by_name(items):
        print(format_plan_change(item, name_width, version_width))


def _plan_groups(plan):
    """Split a plan into the groups every report names; each item lands in one.

    ``conda`` holds Conda's own moves.  Of the pip items, a ``selected`` one is
    also ``major`` or ``routine`` by its version jump; the rest are
    ``removals``, ``downgrades``, ``repairs`` or ``dependencies``.
    """
    keys = (
        "conda",
        "selected",
        "major",
        "routine",
        "removals",
        "downgrades",
        "repairs",
        "dependencies",
    )
    groups = {key: [] for key in keys}
    for item in plan:
        if item.get("conda"):
            key = "conda"
        elif item["requested"]:
            groups["selected"].append(item)
            key = "major" if is_major_version_change(item) else "routine"
        elif item.get("remove"):
            key = "removals"
        elif item.get("downgrade"):
            key = "downgrades"
        elif item.get("repair"):
            key = "repairs"
        else:
            key = "dependencies"
        groups[key].append(item)
    return groups


def print_resolved_plan(plan, *, show_details=False):
    """Explain direct, dependency, and major-version changes in plain language."""
    groups = _plan_groups(plan)
    repaired = len(groups["repairs"]) + len(groups["downgrades"])
    print_section("PACKAGE CHANGES")
    selected_count = sum(1 for item in plan if item["requested"])
    print(
        f"  {count_label(selected_count, 'selected package')}, "
        + (
            count_label(
                repaired,
                "repair of an existing conflict",
                "repairs of existing conflicts",
            )
            + "; "
            if repaired
            else ""
        )
        + (
            count_label(len(groups["removals"]), "removal") + "; "
            if groups["removals"]
            else ""
        )
        + f"{count_label(len(groups['dependencies']), 'required dependency change')}"
        + (
            f", {count_label(len(groups['conda']), 'Conda update')}"
            if groups["conda"]
            else ""
        )
        + "."
    )
    for title, key in (
        (
            "Conda updates",
            "conda",
        ),
        ("Review major-version updates for behavior changes", "major"),
        (
            "Other selected updates" if groups["major"] else "Selected updates",
            "routine",
        ),
        ("Repairs of conflicts that already existed", "repairs"),
        (
            "Downgrades that repair existing conflicts (only an older release fits)",
            "downgrades",
        ),
        ("Removed because no version choice satisfies their requirements", "removals"),
        ("Extra dependencies required automatically", "dependencies"),
    ):
        print_plan_group(title, groups[key])

    pip_items = [item for item in plan if not item.get("conda")]
    if show_details and pip_items:
        print_section("Technical artifact checksums:")
        for item in _by_name(pip_items):
            print(f"  {item['name']}=={item['version']}: sha256:{item['sha256']}")


def display_script_command():
    """Return a usable script path for copy-and-paste follow-up commands."""
    script = Path(sys.argv[0])
    if not script.is_absolute() and script.parent == Path("."):
        return script.name
    return str(script)


def build_apply_command(env_name, args, selected):
    """Build the non-dry-run command matching the user's selection mode.

    With nothing selected the plan holds only conflict repairs, which every
    mode plans on its own; ``--all`` reaches them without a selector.
    """
    if args.all or (not selected and not args.packages):
        selection = ["--all"]
    else:
        selection = ["--packages", args.packages or ",".join(selected)]
    return build_update_command(env_name, selection, args)


def build_update_command(env_name, selection, args):
    """Build a copy-and-paste command updating ``selection`` after a fresh scan."""
    command = [sys.executable, display_script_command(), env_name, *selection]
    command.append("--refresh")
    if args.confirm:
        command.append("--confirm")
    if args.details:
        command.append("--details")
    return shlex.join(command)


PIP_MISSING_PATTERN = re.compile(
    r"^(?P<holder>\S+) (?P<holder_version>\S+) requires (?P<missing>\S+), "
    r"which is not installed\.?$"
)


def conflict_package_names(line):
    """Return the package names one raw `pip check` line is about."""
    line = line.strip()
    match = PIP_CONFLICT_PATTERN.match(line)
    if match:
        return {
            canonicalize_name(match["holder"]),
            canonicalize_name(match["installed"]),
        }
    match = PIP_MISSING_PATTERN.match(line)
    if match:
        return {canonicalize_name(match["holder"]), canonicalize_name(match["missing"])}
    return set()


def _print_conflict_outlook(existing_conflicts, plan):
    """Say how many pre-existing conflicts this plan addresses."""
    planned = {canonicalize_name(item["name"]) for item in plan}
    covered = [
        line for line in existing_conflicts if conflict_package_names(line) & planned
    ]
    if covered:
        pronoun = "it" if len(covered) == 1 else "them"
        announce(
            "OK",
            "This plan installs or updates the packages behind "
            f"{len(covered)} of "
            f"{count_label(len(existing_conflicts), 'existing conflict')}, "
            f"which should repair {pronoun}.",
        )
    remaining = len(existing_conflicts) - len(covered)
    if remaining:
        verb, pronoun = ("involves", "it") if remaining == 1 else ("involve", "they")
        announce(
            "!",
            f"{count_label(remaining, 'existing conflict')} {verb} packages "
            f"this plan does not touch, so {pronoun} will still be there afterward.",
        )


def print_dry_run_result(env_name, args, selected, plan, baseline=None):
    """End a preview with an interpretation and a concrete next action.

    ``baseline`` is the environment health check's result, when there is one.
    """
    baseline = baseline or {}
    existing_conflicts = set(baseline.get("pip_broken") or ())
    repair_pending = bool(baseline.get("repair_pending"))
    groups = _plan_groups(plan)
    major_changes = groups["major"]
    major_repairs = [
        item for item in plan if not item["requested"] and is_major_version_change(item)
    ]
    conda_moves = groups["conda"]
    print("\n  " + paint("Preview complete. No changes made.", "preview"))
    if conda_moves:
        names = ", ".join(
            f"{item['name']} to {item['version']}" for item in _by_name(conda_moves)
        )
        announce(
            "INFO",
            f"A real run lets Conda move {names} first, then plans the pip "
            "updates again. Any pip changes shown here are provisional.",
        )
    if repair_pending:
        announce(
            "REPAIR",
            "The damaged Conda files require a separate repair before updating.",
        )
    if existing_conflicts:
        _print_conflict_outlook(existing_conflicts, plan)
    elif not repair_pending:
        announce("OK", "The environment health and package-ownership checks passed.")
    announce(
        "OK",
        "Conda found a compatible move."
        if _conda_only(plan)
        else "pip found a compatible installation plan.",
    )
    if not conda_moves and not repair_pending:
        announce("OK", "This plan leaves Conda-managed packages untouched.")
    announce(
        "INFO", "Package files are downloaded and inspected only during a real update."
    )
    if major_changes:
        names = ", ".join(item["name"] for item in _by_name(major_changes))
        verb = "needs" if len(major_changes) == 1 else "need"
        announce(
            "REVIEW",
            f"{count_label(len(major_changes), 'major-version change')} "
            f"{verb} extra care: {names}.",
        )
    if major_repairs:
        names = ", ".join(
            f"{item['name']} {item['current_version']} -> {item['version']}"
            for item in _by_name(major_repairs)
        )
        announce(
            "REVIEW",
            f"{count_label(len(major_repairs), 'conflict repair')} also "
            f"{'crosses' if len(major_repairs) == 1 else 'cross'} a major version "
            f"(planned whatever you select): {names}.",
        )

    print_section("What to do next:")
    if major_changes:
        print(
            "  Safest approach: update and test the major-version packages "
            "one at a time:"
        )
        for item in _by_name(major_changes):
            command = build_update_command(env_name, ["--packages", item["name"]], args)
            print("\n    " + paint(command, "command"))
        print("\n  After each update, start the application or run its tests.")
        print("  Then run your preview command again to see what remains.")
        print("\n  Faster but higher risk: apply every update at once:")
        print(
            "\n    " + paint(build_apply_command(env_name, args, selected), "command")
        )
    else:
        print("  To apply this selection, run:")
        print(
            "\n    " + paint(build_apply_command(env_name, args, selected), "command")
        )
        print("\n  Afterward, start the application or run its tests.")
    if args.confirm:
        print("\nThe updater will recheck the plan and ask before applying changes.")
    else:
        print("\nThe updater will recheck the plan and apply changes without asking.")
    print(
        "\n"
        + paint(
            "Note: these checks protect package integrity; they cannot predict "
            "every application-level behavior change.",
            "muted",
        )
    )


def print_no_updates_result(env_name, *, all_held=False, waiting=()):
    """Explain a pass that changed nothing as a successful no-op.

    ``waiting`` lists offered updates left unselected, so the result must not
    claim the whole environment is current.
    """
    name = paint(env_name, "env")
    if all_held:
        print(
            "  " + paint("[INFO]", "info"),
            "Keeping the current versions for compatibility.",
        )
    elif not waiting:
        message = "has no eligible updates."
        if len(env_name) + len(message) + 8 > LiveDisplay.width():
            print("  " + paint("[OK]", "ok"), "No eligible updates.")
        else:
            print("  " + paint("[OK]", "ok"), name, message)
    if waiting:
        print_labeled(
            f"Unselected ({len(waiting)}):", ", ".join(p["name"] for p in waiting)
        )


def print_update_success(env_name, plan, before_conflicts=(), after_conflicts=()):
    """Report a successful transaction and its recommended follow-up."""
    before = set(before_conflicts)
    after = set(after_conflicts)
    groups = _plan_groups(plan)
    conda_moves = groups["conda"]
    plan = [item for item in plan if not item.get("conda")]
    selected_count = len(groups["selected"])
    removal_count = len(groups["removals"])
    repair_count = len(groups["repairs"]) + len(groups["downgrades"])
    dependency_count = len(groups["dependencies"])
    repaired = (
        count_label(
            repair_count,
            "package that repairs an existing conflict",
            "packages that repair existing conflicts",
        )
        + ", and "
        if repair_count
        else "and "
    )
    print("\n  " + paint("[Updated]", "ok"), paint(env_name, "env"))
    for item in conda_moves:
        announce(
            "OK",
            f"Conda moved {item['name']} {item['current_version']} -> "
            f"{item['version']} in '{env_name}' ({item['repair']}).",
        )
    if plan:
        announce(
            "OK",
            f"Updated {count_label(selected_count, 'selected package')}"
            f"{', ' if repair_count else ' '}{repaired}"
            f"{count_label(dependency_count, 'required dependency package')} "
            f"in '{env_name}'"
            + (
                f"; removed {count_label(removal_count, 'package')} whose requirements "
                "no version choice could satisfy"
                if removal_count
                else ""
            )
            + ".",
        )
    capped = sorted(item["name"] for item in plan if item.get("newest"))
    if capped:
        announce(
            "INFO",
            f"{count_label(len(capped), 'package')} went only as far as "
            f"compatibility checks allow: {', '.join(capped)}.",
        )
        print("       Future scans will check for newer compatible releases.")
    if after:
        if before - after:
            announce(
                "OK",
                f"Repaired {count_label(len(before - after), 'conflict')} "
                "that existed before this update.",
            )
        one = len(after) == 1
        announce(
            "!",
            f"{count_label(len(after), 'conflict')} still "
            f"{'needs' if one else 'need'} attention:",
        )
        for line in sorted(after):
            print(f"      {describe_pip_conflict(line)}")
        print(
            f"    This update did not cause {'it' if one else 'them'} "
            f"and did not make {'it' if one else 'them'} worse."
        )
    else:
        announce("OK", "pip reports no broken requirements.")
        if before:
            announce(
                "OK",
                f"The {count_label(len(before), 'conflict')} that existed "
                f"before this update {'is' if len(before) == 1 else 'are'} now "
                "resolved.",
            )
    if conda_moves:
        announce("OK", "Conda's files are intact after its own change.")
    else:
        announce("OK", "Conda-managed files and environment health are unchanged.")
    print(
        "\n" + paint("Next:", "strong"),
        "start the application or run its tests to confirm normal behavior.",
    )


@dataclasses.dataclass
class _UpdateTarget:
    """The environment one pass of main() works on, and the run's options."""

    args: argparse.Namespace
    env_name: str
    prefix: str
    fixed: bool
    position: str = ""
    result: str = "No changes"
    env_key: str = dataclasses.field(init=False)
    # Set when this pass leaves no offered update waiting: everything was
    # installed or held back, or nothing was outdated.  The picker then shows
    # the environment in green with an [ok] label.
    up_to_date: bool = dataclasses.field(default=False, init=False)

    def __post_init__(self):
        self.env_key = str(Path(self.prefix).resolve())


def _choose_environment(selectable, environments, up_to_date):
    """Let the user pick an environment; None when they quit."""
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        raise UpdaterError(
            "env_name is required in non-interactive mode. Available named "
            "environments: " + ", ".join(selectable)
        )
    try:
        env_name = curses.wrapper(interactive_select_env, selectable, up_to_date)
    except curses.error as exc:
        raise UpdaterError(
            f"Failed to initialize environment selector ({exc}). "
            "Run the script directly in a local terminal session."
        ) from exc
    if not env_name:
        return None
    return env_name, environments[env_name]


def _install_missing_pip(target):
    """Add pip and its required packaging tools only to a pip-free prefix."""
    prefix = target.prefix
    with _FileProgress().track("Planning pip installation"):
        before, after = _conda_actions(prefix, ["pip"], "--freeze-installed")
    inventory = index_inventory(get_environment_inventory(prefix), prefix)
    if (
        before
        or "pip" not in after
        or after.keys() & inventory.keys()
        or not after.keys() <= PROTECTED_BOOTSTRAP_PACKAGES | {"packaging"}
    ):
        raise UpdaterError("Conda cannot add pip without changing other packages.")
    plan = []
    for name, (version, build, channel) in after.items():
        if not CONDA_CHANNEL_URL.fullmatch(channel) or "/t/" in channel:
            raise UpdaterError(f"Cannot verify the Conda channel for {name}.")
        plan.append(
            {
                "name": name,
                "current_version": None,
                "version": version,
                "requested": name == "pip",
                "repair": "needed to run pip",
                "conda": f"{channel}::{name}=={version}={build}",
                "conda_name": name,
                "before": None,
                "after": after[name],
            }
        )
    print_plan_group("Conda packages needed before the first pip scan", plan)
    if target.args.dry_run:
        _check_conda_selection(prefix, plan)
        target.result = "Planned"
        announce("PREVIEW", "The package scan will run after pip is installed.")
        return False
    if not _confirmed(target):
        target.result = "Declined"
        announce("INFO", "Pip installation declined. Skipping this environment.")
        return False
    apply_conda_moves(prefix, target.env_name, plan)
    target.result = "Updated"
    announce("OK", "Conda installed pip. Continuing the package scan.")
    return True


def _check_environment(target, root_prefix):
    """
    Activate, recover interrupted updates, and read environment health.

    Damaged Conda files are repaired here in a real run.
    Return the baseline and inventory after any repairs, or None if installing
    pip was previewed or declined and the package scan cannot run yet.
    """
    prefix = target.prefix
    dry_run = target.args.dry_run
    print_step("1/3", "Checking environment health")
    activate_environment(prefix, root_prefix)
    with environment_lock(prefix):
        recover_incomplete_transactions(prefix, dry_run=dry_run)
        baseline = preflight_health(
            prefix,
            dry_run=dry_run,
            repair=None if dry_run else functools.partial(repair_conda_damage, target),
            allow_missing_pip=target.args.all,
        )
    if baseline.get("missing_pip"):
        if not _install_missing_pip(target):
            return None
        baseline = preflight_health(prefix)
    existing_conflicts = set(baseline["pip_broken"])
    conda_issues = baseline.get("conda_issues") or {}
    if existing_conflicts or conda_issues:
        announce("OK", "Conda's files passed verification.")
    elif target.args.details:
        announce("OK", "Environment health checks passed.")
    print_conda_inconsistencies(conda_issues)
    if existing_conflicts:
        print_existing_conflicts(existing_conflicts)
    inventory = index_inventory(get_environment_inventory(prefix), prefix)
    print_user_site_shadowing(prefix, inventory)
    return baseline, inventory


def _live_scan(target, *, report_exclusions=True):
    packages = scan_outdated_packages(
        target.prefix, report_exclusions=report_exclusions
    )
    set_cached_packages(target.env_key, packages)
    return packages


def _verify_cached_offers(packages, inventory):
    """Split cached offers into ``(kept, changed)`` by their installed version.

    A package whose installed version differs from the one the scan saw was
    updated, downgraded or removed since, by this updater or anything else,
    so its cached row is stale.  Versions are compared as pip spells them; a
    spelling difference only costs a live recheck, which can offer the
    package again.
    """
    kept = []
    changed = []
    for package in packages:
        row = inventory.get(canonicalize_name(package["name"]))
        if row is not None and row["version"] == package["version"]:
            kept.append(package)
        else:
            changed.append(package["name"])
    return kept, changed


def _find_outdated(target, inventory):
    """Return ``(packages, from_cache, live)``, or None when nothing is outdated.

    ``live`` means the list came from a scan completed in this run.  A cached
    list is first checked against ``inventory``, the installed packages, so a
    package changed since that scan is not offered from stale data.
    """
    args = target.args
    print_step("2/3", "Scanning for package updates")
    packages, from_cache = get_outdated_packages(
        target.env_key, target.prefix, refresh=args.refresh
    )
    if from_cache:
        packages, changed = _verify_cached_offers(packages, inventory)
        if changed:
            announce(
                "INFO",
                "Changed since that scan, no longer offered: " + ", ".join(changed),
            )
            set_cached_packages(target.env_key, packages)
    if args.details:
        announce("DETAIL", f"Scan cache: {CACHE_FILE}")
    if packages:
        if from_cache and not (args.all or args.packages):
            announce(
                "INFO",
                f"Showing {count_label(len(packages), 'cached update')} while scanning.",
            )
        return packages, from_cache, not from_cache
    if not from_cache or args.refresh:
        return None
    if args.details:
        announce("DETAIL", "Cache empty. Checking the package index.")
    packages = _live_scan(target)
    if not packages:
        return None
    return packages, from_cache, True


def _package_names(packages):
    """Return the sorted normalized names of a scan's offered packages."""
    return sorted(canonicalize_name(str(package["name"])) for package in packages)


def _choose_non_interactive(target, packages, live):
    """Apply --all/--packages; return ``(selected, packages)``, or None."""
    # For non-interactive modes, prefer correctness over stale cache.
    if not live:
        if target.args.details:
            announce("DETAIL", "Rechecking cached updates.")
        cached = packages
        packages = _live_scan(target)
        if not packages:
            return None
        if _package_names(packages) != _package_names(cached):
            announce(
                "OK",
                f"Live scan found {count_label(len(packages), 'package')} that can "
                "be updated; the cached list was out of date.",
            )
    selected = select_non_interactive(
        packages,
        select_all=target.args.all,
        requested_csv=target.args.packages,
    )
    return selected, packages


def _start_background_refresh(target, package_state):
    """Rescan in a thread while the user chooses from the cached list."""
    package_state["scan_in_progress"] = True
    package_state["scan_done"] = False
    progress = PackageScanProgress(
        cached_count=len(package_state["packages"]), render=False
    )
    package_state["scan_progress"] = progress
    thread = threading.Thread(
        target=refresh_packages_background,
        args=(target.env_key, target.prefix, package_state, progress),
        daemon=True,
    )
    thread.start()
    return thread, progress


def _choose_interactive(target, packages, from_cache, live):
    """Run the selector; return ``(selected, packages, live)``, QUIT or BACK_TO_ENV.

    A cached list is refreshed in the background while the user chooses; the
    selector shows the refreshed list as soon as it lands.  A list is live
    once any scan completed cleanly in this run, however long the selector
    stayed open: the plan step resolves against the index live, so there is
    nothing to rescan for.
    """
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        raise UpdaterError(
            "Interactive selection requires a TTY terminal; use --all or "
            "--packages for non-interactive usage."
        )

    package_state = {
        "lock": threading.Lock(),
        "packages": packages,
        "scan_in_progress": False,
        "scan_done": True,
        "scan_error": None,
        "cache_mismatch": False,
        "started_from_cache": from_cache,
        "scan_progress": None,
    }
    refresh_thread = refresh_progress = None
    if from_cache and not live and not target.args.refresh:
        refresh_thread, refresh_progress = _start_background_refresh(
            target, package_state
        )

    print(
        f"Opening the selector with {count_label(len(packages), 'available update')}..."
    )
    try:
        selected = curses.wrapper(interactive_select, package_state, not target.fixed)
    except curses.error as exc:
        raise UpdaterError(
            f"Failed to initialize terminal UI ({exc}). Run this in a local terminal."
        ) from exc
    wait_for_background_scan(refresh_thread, refresh_progress)
    if refresh_progress and refresh_progress.warning:
        announce("!", refresh_progress.warning)
    if selected in (BACK_TO_ENV, QUIT):
        return selected

    if refresh_thread:
        with package_state["lock"]:
            packages = list(package_state["packages"])
            had_mismatch = package_state["cache_mismatch"]
            scan_ok = package_state["scan_error"] is None
        if had_mismatch:
            selected, dropped = reconcile_selected(selected, packages)
            if dropped:
                print_section("Removed stale selections no longer outdated:")
                print("  " + ", ".join(dropped))
        live = live or scan_ok
    return selected, packages, live


def _read_key():
    """Return one keypress as soon as it is typed, or "" at end of input.

    Echo is off while waiting, and any unread remainder of a multi-byte key
    (an arrow's escape sequence) is discarded so it cannot leak into the next
    prompt or selector.  Signals stay enabled, so Ctrl-C still interrupts.
    """
    if not sys.stdin.isatty():
        return sys.stdin.readline()[:1]
    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd, termios.TCSANOW)
        return os.read(fd, 1).decode("utf-8", "replace")
    finally:
        termios.tcsetattr(fd, termios.TCSAFLUSH, saved)


def _clear_screen():
    """Wipe the visible terminal screen; scrollback keeps the earlier output.

    Curses draws the picker on the alternate screen and restores this one when
    it closes, so without a wipe the next pass prints below the last one.
    """
    if sys.stdout.isatty():
        sys.stdout.write("\x1b[H\x1b[2J")
        sys.stdout.flush()


def _another_environment_wanted(target):
    """After a result, wait for a key before the environment picker returns.

    The picker takes over the whole terminal, so reopening it at once would
    wipe the result off the screen before it could be read. Named and batch
    targets have no picker to return to.
    """
    if target.fixed:
        return False
    print(
        f"\nPress {paint('Enter', 'strong')} to choose another environment, "
        f"or {paint('q', 'strong')} to quit: ",
        end="",
        flush=True,
    )
    while True:
        key = _read_key()
        if key in {"\n", "\r"}:
            print()
            return True
        # Ctrl-D and a closed input end the run, like q.
        if key in {"q", "Q", "\x04", ""}:
            print("q")
            return False


def _nothing_to_update(target, waiting=(), *, all_held=False):
    """Report a pass that changed nothing; True means choose another environment.

    ``waiting`` lists the outdated packages the user left unselected.
    """
    print_no_updates_result(target.env_name, all_held=all_held, waiting=waiting)
    if all_held and target.result == "No changes":
        target.result = "Kept"
    target.up_to_date = not waiting
    return _another_environment_wanted(target)


def _unselected(packages, selected):
    chosen = {canonicalize_name(name) for name in selected}
    return [p for p in packages if canonicalize_name(p["name"]) not in chosen]


def _confirmed(target):
    if not target.args.confirm:
        return True
    if not sys.stdin.isatty():
        raise UpdaterError("--confirm requires an interactive terminal.")
    try:
        answer = input(f"\nApply these changes to '{target.env_name}'? [y/N] ")
    except EOFError:  # Ctrl-D answers no, like any other non-"y" reply.
        print()
        return False
    return answer.strip().lower() == "y"


def _conda_only(plan):
    """True when the plan holds nothing but moves Conda makes."""
    return bool(plan) and all(item.get("conda") for item in plan)


def _plan_and_apply(target, selected, live_packages, baseline):
    """
    Resolve and apply updates. Return True to choose another environment.

    ``live_packages`` is the outdated list when it is fresh from this run,
    otherwise None and it is rescanned first. After a Conda move, pip updates
    are planned again. A repeated move stops the run.
    """
    args = target.args
    print_step(
        "3/3",
        "Checking updates and dependencies"
        if selected
        else "Checking for dependency repairs",
    )
    if live_packages is None:
        live_packages = _live_scan(target, report_exclusions=False)
    selected, dropped = reconcile_selected(selected, live_packages)
    if dropped:
        announce("INFO", "No longer need an update: " + ", ".join(dropped))
    waiting = _unselected(live_packages, selected)

    moved = set()
    requested = list(selected)
    conda_plan = [
        dict(
            pkg,
            current_version=pkg["version"],
            version=pkg["latest_version"],
            requested=True,
            sha256=None,
            repair="managed by Conda",
        )
        for pkg in live_packages
        if pkg.get("conda") and pkg["name"] in selected
    ]
    if conda_plan:
        managed = {item["name"] for item in conda_plan}
        selected = [name for name in selected if name not in managed]
        if args.dry_run:
            _check_conda_selection(target.prefix, conda_plan)
            provisional = (
                resolve_update_plan(target.prefix, selected) if selected else []
            )
            preview = conda_plan + provisional
            print_resolved_plan(preview, show_details=args.details)
            target.result = "Planned"
            print_dry_run_result(target.env_name, args, requested, preview, baseline)
            return _another_environment_wanted(target)
    plan = conda_plan or resolve_update_plan(target.prefix, selected)
    while True:
        if not plan:
            if selected:
                remove_cached_packages(target.env_key, selected)
            if moved and not selected and not waiting:
                target.up_to_date = True
                return _another_environment_wanted(target)
            return _nothing_to_update(target, waiting, all_held=bool(selected))
        if _conda_only(plan):
            print_resolved_plan(plan, show_details=args.details)
            if args.dry_run:
                break
            signature = tuple(plan_signature(plan))
            if signature in moved:
                raise UpdaterError(
                    "Conda made this move already and the conflict is still "
                    "reported; no further change was made."
                )
            if _apply_with_holds(target, selected, plan) is None:
                return _another_environment_wanted(target)
            moved.add(signature)
            _report_success(target, plan, baseline)
            announce("INFO", "Planning the pip updates again after Conda's move.")
            baseline = preflight_health(target.prefix)
            live_packages = _live_scan(target, report_exclusions=False)
            pip_offers = [pkg for pkg in live_packages if not pkg.get("conda")]
            if args.all:
                selected = [pkg["name"] for pkg in pip_offers]
            else:
                selected, _ = reconcile_selected(selected, pip_offers)
            waiting = _unselected(live_packages, selected)
            plan = resolve_update_plan(target.prefix, selected)
            continue
        announce("OK", "pip found a compatible update plan.")
        print_resolved_plan(plan, show_details=args.details)
        try:
            with _FileProgress().track("Finding shared files"):
                shared = shared_file_report(target.prefix, plan)
            print_shared_file_warning(shared)
        except (UpdaterError, OSError) as exc:
            announce("INFO", f"Could not check for shared files ({exc}).")
        break

    if args.dry_run:
        target.result = "Planned"
        print_dry_run_result(target.env_name, args, selected, plan, baseline)
        return _another_environment_wanted(target)
    refused = {}
    applied = _apply_with_holds(target, selected, plan, refused)
    if applied is None:
        return _another_environment_wanted(target)
    selected, plan = applied
    if not plan:
        remove_cached_packages(target.env_key, selected)
        return _nothing_to_update(target, waiting, all_held=True)
    # The plan can also update unselected offered packages (conflict repairs,
    # dependencies); one now at its offered version is no longer waiting.
    # pip reports raw METADATA text but normalized latest_version, so a
    # spelling difference errs toward still offering the update.
    reached = {canonicalize_name(item["name"]): item["version"] for item in plan}
    done = [
        package["name"]
        for package in waiting
        if reached.get(canonicalize_name(package["name"])) == package["latest_version"]
    ]
    waiting = _unselected(waiting, done)
    remove_cached_packages(target.env_key, [*selected, *done])
    _report_success(target, plan, baseline)
    _repair_until_settled(target, refused)
    target.up_to_date = not waiting
    return _another_environment_wanted(target)


def _unheld(selected, hold):
    return [name for name in selected if canonicalize_name(name) not in hold]


def _report_success(target, plan, baseline):
    """Report an applied plan against the health baseline it started from."""
    target.result = "Updated"
    print_update_success(
        target.env_name,
        plan,
        set(baseline["pip_broken"]),
        pip_check_report(target.prefix),
    )


def _refused_wheels(plan, refusal):
    """Associate each rejected wheel with the selections that require it."""
    items = {canonicalize_name(item["name"]): item for item in plan}
    return {
        (name, items[name]["version"]): (
            refusal.cappers,
            {canonicalize_name(parent) for parent in _selected_causes(name, items)},
        )
        for name in refusal.wheels
        if name in items and items[name]["version"]
    }


def _apply_with_holds(target, selected, plan, refused=None):
    """
    Keep conflicting installed packages in place and recheck the remaining plan.
    A refused new dependency can still be replaced by a compatible version.
    """
    if refused is None:
        refused = {}
    while True:
        if not _confirmed(target):
            target.result = (
                "Partial" if target.result in {"Updated", "Repaired"} else "Declined"
            )
            print(paint("Cancelled. This plan was not applied.", "warn"))
            return None
        try:
            update_packages(
                target.prefix, target.env_name, selected, plan, refused=refused
            )
            return selected, plan
        except WheelRefusal as refusal:
            rejected = _refused_wheels(plan, refusal)
            if not rejected or rejected.keys() & refused.keys():
                raise UpdaterError(
                    "The resolver repeated a refused wheel. No packages were changed."
                ) from refusal
            announce("INFO", str(refusal))
            refused.update(rejected)
            held = {
                canonicalize_name(item["name"])
                for item in plan
                if canonicalize_name(item["name"]) in refusal.wheels
                and item.get("requested")
                and item.get("current_version")
                and refusal.cappers
            }
            if held:
                announce(
                    "INFO",
                    "Keeping the installed version of "
                    + ", ".join(sorted(held))
                    + " to protect shared files. Rechecking the remaining updates.",
                )
            else:
                versions = ", ".join(
                    f"{name} {version}" for name, version in sorted(rejected)
                )
                announce("INFO", f"Checking for alternatives to {versions}.")
            previous = [
                item for item in plan if canonicalize_name(item["name"]) not in held
            ]
            plan = resolve_update_plan(target.prefix, selected, refused=refused)
            if any(canonicalize_name(item["name"]) in held for item in plan):
                raise UpdaterError(
                    "The revised plan still changes a protected shared file."
                )
            if not plan:
                announce("OK", "Nothing else can be updated or repaired right now.")
                return selected, []
            if (
                target.args.confirm
                or target.args.details
                or plan_signature(previous) != plan_signature(plan)
            ):
                print_resolved_plan(plan, show_details=target.args.details)
            else:
                announce(
                    "INFO",
                    f"The remaining {count_label(len(plan), 'change')} can proceed.",
                )


MAX_REPAIR_ROUNDS = 3


def _repair_until_settled(target, refused=None):
    """
    Re-plan after a successful update and apply any repair it still finds.

    The changes just made can expose a repair the previous plan could not
    make: a removal deferred past the resolution pass limit, or a hold that
    lifted once another package moved.  Each further round is planned from
    the live environment until nothing repairable remains or the round limit
    stops it.
    """
    args = target.args
    if refused is None:
        refused = {}
    for round_number in range(2, MAX_REPAIR_ROUNDS + 2):
        baseline = preflight_health(target.prefix)
        plan = resolve_update_plan(target.prefix, [], refused=refused)
        if not plan:
            return
        announce(
            "INFO",
            f"Repair round {round_number}: the previous changes left conflicts "
            "that can still be repaired.",
        )
        print_resolved_plan(plan, show_details=args.details)
        applied = _apply_with_holds(target, [], plan, refused)
        if applied is None or not applied[1]:
            return
        _report_success(target, applied[1], baseline)
    announce(
        "!",
        f"Stopped after {MAX_REPAIR_ROUNDS} repair rounds; run the updater again "
        "to continue.",
    )


def _update_environment(target, root_prefix):
    """One full pass over an environment; True means choose another one."""
    args = target.args
    print_environment_header(target.env_name, target.position)
    if args.dry_run:
        print("  " + paint("Preview only. No packages will change.", "preview"))
    checked = _check_environment(target, root_prefix)
    if checked is None:
        return _another_environment_wanted(target)
    baseline, inventory = checked

    found = _find_outdated(target, inventory)
    if found is None:
        # Nothing to select; existing conflicts are still repaired.
        return _plan_and_apply(target, [], [], baseline)
    packages, from_cache, live = found
    if args.all or args.packages:
        chosen = _choose_non_interactive(target, packages, live)
        if chosen is None:
            return _plan_and_apply(target, [], [], baseline)
        (selected, packages), live = chosen, True
    else:
        chosen = _choose_interactive(target, packages, from_cache, live)
        if chosen == BACK_TO_ENV:
            return True
        if chosen == QUIT:
            print("\nQuit. Exiting.")
            return False
        selected, packages, live = chosen

    # An empty selection is planned like any other: a live scan that emptied
    # the list reports the environment as current and offers the picker again,
    # and unticked packages stay waiting.
    # A list from a scan completed in this run is not rescanned: that only
    # repeats a network round trip (measured at ~2.6s, about a quarter of
    # total runtime).  Time-of-use safety does not depend on it:
    # resolve_update_plan queries pip live, and update_packages re-resolves
    # under the environment lock and refuses to proceed if the plan moved.
    return _plan_and_apply(target, selected, packages if live else None, baseline)


def _update_all_environments(args, selectable, environments, root_prefix):
    """Process each target once and report failures after the last one."""
    started = time.monotonic()
    results = []
    failed = []
    print_section(
        "CONDA ENVIRONMENT UPDATE PREVIEW"
        if args.dry_run
        else "CONDA ENVIRONMENT UPDATE"
    )
    digits = len(str(len(selectable)))
    for index, name in enumerate(selectable, 1):
        target = _UpdateTarget(
            args,
            name,
            environments[name],
            fixed=True,
            position=f"{index:0{digits}d}/{len(selectable)}",
        )
        before = time.monotonic()
        try:
            _update_environment(target, root_prefix)
        except (UpdaterError, OSError) as exc:
            target.result = "Failed"
            failed.append(name)
            sys.stdout.flush()
            report_fatal(f"Failed in {name}:", exc, lead="\n")
        results.append((name, target.result, format_elapsed(time.monotonic() - before)))

    roles = {
        "Updated": "ok",
        "Repaired": "ok",
        "No changes": "info",
        "Planned": "preview",
        "Partial": "warn",
        "Kept": "info",
        "Declined": "warn",
        "Failed": "error",
    }
    print_banner("PREVIEW SUMMARY" if args.dry_run else "UPDATE SUMMARY")
    print(paint("  Result       Time  Environment", "strong"))
    for name, result, elapsed in results:
        print(
            "  " + paint(f"{result:<10}", roles[result]),
            paint(elapsed, "strong"),
            paint(name, "env"),
            sep="  ",
        )
    total = count_label(len(results), "environment")
    print(
        "\n" + paint(total, "strong"),
        "processed in",
        paint(format_elapsed(time.monotonic() - started), "info"),
        flush=True,
    )
    if failed:
        raise UpdaterError("Could not finish processing " + ", ".join(failed) + ".")


def main():
    """Select an environment, choose updates, and apply them transactionally."""
    args = parse_args()
    paint.configure(sys.stdout)
    install_termination_handlers()
    with contextlib.suppress(UpdaterError):
        prune_stale_cache()

    environments, root_prefix = get_known_environments()
    # Process the environment that runs Conda only after the others finish.
    selectable = sorted(environments, key=lambda name: (name == "base", name))
    fixed_environment = (
        resolve_environment(args.env_name, environments)
        if args.env_name is not None
        else None
    )
    if args.all and fixed_environment is None:
        return _update_all_environments(args, selectable, environments, root_prefix)

    # Remembered for this run only; the next run scans every environment anew.
    up_to_date = set()
    while True:
        chosen = fixed_environment or _choose_environment(
            selectable, environments, up_to_date
        )
        if chosen is None:
            print("No environment selected. Exiting.")
            return
        env_name, prefix = chosen
        target = _UpdateTarget(args, env_name, prefix, fixed=bool(fixed_environment))
        if not _update_environment(target, root_prefix):
            return
        if target.up_to_date:
            up_to_date.add(env_name)
        else:
            up_to_date.discard(env_name)
        _clear_screen()


def report_fatal(label, *details, lead=""):
    """Print why the run ended to stderr, colored only when stderr is a terminal."""
    styled = paint.enabled and sys.stderr.isatty()
    print(
        lead + (paint(label, "error") if styled else label), *details, file=sys.stderr
    )


if __name__ == "__main__":
    with (
        contextlib.nullcontext()
        if {"-h", "--help"}.intersection(sys.argv[1:])
        else run_log()
    ):
        try:
            main()
        except KeyboardInterrupt:
            report_fatal("Cancelled.", lead="\n")
            sys.exit(130)
        except UpdateInterrupted as exc:
            report_fatal("Stopped:", f"{exc}.", lead="\n")
            sys.exit(143)
        except UpdaterError as exc:
            report_fatal("Error:", exc)
            sys.exit(1)
        except OSError as exc:
            report_fatal("Filesystem or subprocess error:", exc)
            sys.exit(1)
        finally:
            _shutdown_subprocesses()
