#!/usr/bin/env python3
"""Update Pi-hole, but only when a newer version has been released.

Uses only the Python standard library because it is started with
`sudo python3 update_pihole.py`, and sudo selects the system Python, which has no
third-party packages. Supports Python 3.9+ and Pi-hole v6 installed on the host.
"""

from __future__ import annotations

import argparse
import fcntl
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import NoReturn

VERSION = "1.0.0"
PROG = "update_pihole.py"
REPO_URL = "https://github.com/slyfox1186/pihole-regex"
PIHOLE = "pihole"
FTL = "pihole-FTL"
# Pi-hole's `updatechecker` keeps the installed and the latest version of every
# component here; its web interface reads the same file.
VERSIONS_FILE = Path("/etc/pihole/versions")
# Pi-hole's own copy of its Core repository, which the updater rewrites. Locking this
# root-owned directory needs no lock file in a folder other users can write to.
LOCK_PATH = Path("/etc/.pihole")
CHECK_TIMEOUT = 120
DNS_WAIT = 30
DNS_POLL = 2

EXIT_OK, EXIT_ERROR, EXIT_USAGE, EXIT_UPDATE_AVAILABLE, EXIT_CANCELLED = 0, 1, 2, 100, 130
CURRENT, UPDATE, UNKNOWN = "up to date", "update available", "unknown"


class AppError(Exception):
    """A failure with a message meant for the user."""


# ---------------------------------------------------------------------------
# Terminal output
# ---------------------------------------------------------------------------

class Palette:
    def __init__(self, enabled: bool) -> None:
        def code(n: int) -> str:
            return f"\033[{n}m" if enabled else ""

        self.reset, self.bold, self.dim = code(0), code(1), code(2)
        self.red, self.green, self.yellow = code(31), code(32), code(33)
        self.magenta, self.cyan = code(35), code(36)


def _color_wanted(argv: list[str]) -> bool:
    # Follows the NO_COLOR convention (https://no-color.org) and keeps escape
    # codes out of pipes and log files.
    return (sys.stdout.isatty() and os.environ.get("NO_COLOR", "") == ""
            and os.environ.get("TERM") != "dumb" and "--no-color" not in argv)


C = Palette(_color_wanted(sys.argv))


def heading(text: str) -> None:
    print(f"\n{C.bold}{C.cyan}{text}{C.reset}")


def success(text: str) -> None:
    print(f"{C.green}{text}{C.reset}")


def note(text: str) -> None:
    print(f"{C.dim}{text}{C.reset}")


def warn(text: str) -> None:
    sys.stdout.flush()  # keep stdout and stderr in order when both are piped
    print(f"{C.yellow}Warning:{C.reset} {text}", file=sys.stderr)


def error(text: str) -> None:
    sys.stdout.flush()
    print(f"{C.red}{C.bold}Error:{C.reset} {text}", file=sys.stderr)


def confirm(question: str, *, assume_yes: bool) -> bool:
    if assume_yes:
        return True
    if not sys.stdin.isatty():
        warn(f"{question} Not asked because input is not a terminal; pass --yes to agree.")
        return False
    while True:
        reply = input(f"{C.yellow}{question}{C.reset} [y/N] ").strip().lower()
        if reply in ("", "n", "no"):
            return False
        if reply in ("y", "yes"):
            return True
        print("Please answer y or n.")


# ---------------------------------------------------------------------------
# Versions
# ---------------------------------------------------------------------------

def version_key(text: str) -> tuple[int, ...] | None:
    """Turn 'v6.6.1' into (6, 6, 1) for comparing; None when it is not a version."""
    # A release tag, or `git describe` output based on one (v6.6-3-gabc1234, v5.14-0-gabc1234-dirty).
    # Pi-hole records a bare commit hash when it finds no tag, and that must not read as a version.
    match = re.fullmatch(r"v(\d+(?:\.\d+)*)(?:-\d+-g[0-9a-f]+)?(?:-dirty)?", text)
    if match is None:
        return None
    parts = [int(part) for part in match.group(1).split(".")]
    # v6.6.0 and v6.6 are the same release.
    while parts and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def same_commit(first: str, second: str) -> bool:
    # Pi-hole v5 abbreviates the installed and the latest hash to different lengths.
    return first != "" and second != "" and (first.startswith(second) or second.startswith(first))


@dataclass(frozen=True)
class Component:
    """One of Pi-hole's three parts, as recorded in its versions file."""
    name: str
    repo: str
    installed: str
    latest: str
    branch: str
    installed_hash: str
    latest_hash: str

    @property
    def on_release(self) -> bool:
        return self.branch == "master"

    @property
    def state(self) -> str:
        # The same rule as Pi-hole's web interface (scripts/js/footer.js): releases
        # compare version numbers, and any other branch compares commit hashes.
        if self.on_release:
            installed, latest = version_key(self.installed), version_key(self.latest)
            if installed is None or latest is None:
                return UNKNOWN
            return UPDATE if installed < latest else CURRENT
        if self.installed_hash == "" or self.latest_hash == "":
            return UNKNOWN
        return CURRENT if same_commit(self.installed_hash, self.latest_hash) else UPDATE

    @property
    def installed_text(self) -> str:
        if self.on_release:
            return self.installed or "unknown"
        return f"{self.branch or 'unknown branch'} {self.installed_hash}".strip()

    @property
    def latest_text(self) -> str:
        return (self.latest if self.on_release else self.latest_hash) or "unknown"

    @property
    def notes_url(self) -> str:
        base = f"https://github.com/pi-hole/{self.repo}"
        return f"{base}/releases/tag/{self.latest}" if self.on_release else f"{base}/commits/{self.branch}"

    def has_reached(self, target: Component) -> bool:
        """True when this component now runs what `target` offered before the update."""
        if target.on_release:
            now, wanted = version_key(self.installed), version_key(target.latest)
            return now is not None and wanted is not None and now >= wanted
        # A branch can gain commits while the update runs, so the commit Pi-hole now names as
        # the latest counts as well as the one offered.
        return self.branch == target.branch and (same_commit(self.installed_hash, target.latest_hash)
                                                 or same_commit(self.installed_hash, self.latest_hash))


PARTS = (("Core", "CORE", "pi-hole"), ("Web", "WEB", "web"), ("FTL", "FTL", "FTL"))


def read_versions() -> dict[str, str]:
    try:
        text = VERSIONS_FILE.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        raise AppError(f"Cannot read {VERSIONS_FILE}: {exc.strerror}. "
                       "Is Pi-hole v6 installed on this system?") from None
    values = {}
    for line in text.splitlines():
        key, separator, value = line.partition("=")
        if separator:
            value = value.strip()
            # Pi-hole writes "null" for a value it could not look up.
            values[key.strip()] = "" if value == "null" else value
    return values


def load_components() -> list[Component]:
    values = read_versions()
    if values.get("DOCKER_VERSION", "") != "":
        raise AppError("This Pi-hole runs in Docker, where pihole -up is not supported. Update it "
                       "by replacing the image: https://docs.pi-hole.net/docker/upgrading/")
    return [Component(name, repo,
                      installed=values.get(f"{key}_VERSION", ""),
                      latest=values.get(f"GITHUB_{key}_VERSION", ""),
                      branch=values.get(f"{key}_BRANCH", ""),
                      installed_hash=values.get(f"{key}_HASH", ""),
                      latest_hash=values.get(f"GITHUB_{key}_HASH", ""))
            for name, key, repo in PARTS]


def file_identity(path: Path) -> tuple[int, int] | None:
    try:
        status = path.stat()
    except OSError:
        return None
    return status.st_ino, status.st_mtime_ns


def refresh_versions() -> None:
    """Have Pi-hole look up the installed and latest versions again."""
    before = file_identity(VERSIONS_FILE)
    try:
        # No pipes: after a timeout, run() would wait on them for as long as a stuck
        # download started by the command keeps them open.
        subprocess.run([PIHOLE, "updatechecker"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=CHECK_TIMEOUT, check=False)
    except subprocess.TimeoutExpired:
        raise AppError(f"pihole updatechecker did not finish in {CHECK_TIMEOUT} seconds. "
                       "Nothing was changed.") from None
    after = file_identity(VERSIONS_FILE)
    # updatechecker exits 0 even when it fails; it replaces the file only on success.
    if after is None or after == before:
        raise AppError(f"pihole updatechecker did not rewrite {VERSIONS_FILE}, so the latest "
                       "versions are not known. Nothing was changed.")


def print_table(components: list[Component]) -> None:
    colors = {CURRENT: C.green, UPDATE: C.yellow, UNKNOWN: C.red}
    rows = [(c.name, c.installed_text, c.latest_text, c.state) for c in components]
    headers = ("Component", "Installed", "Latest", "Status")
    widths = [max(len(headers[i]), *(len(row[i]) for row in rows)) for i in range(3)]
    print("  " + "  ".join(f"{C.dim}{headers[i]:<{widths[i]}}{C.reset}" for i in range(3))
          + f"  {C.dim}{headers[3]}{C.reset}")
    for row in rows:
        cells = "  ".join(f"{row[i]:<{widths[i]}}" for i in range(3))
        print(f"  {cells}  {colors[row[3]]}{row[3]}{C.reset}")


# ---------------------------------------------------------------------------
# Updating
# ---------------------------------------------------------------------------

def extend_path() -> None:
    # cron starts jobs with PATH=/usr/bin:/bin. Pi-hole's own cron jobs add these two
    # folders, which hold the pihole command and system tools its updater calls.
    folders = os.environ.get("PATH", "").split(os.pathsep)
    folders += [folder for folder in ("/usr/sbin", "/usr/local/bin") if folder not in folders]
    os.environ["PATH"] = os.pathsep.join(folders)


@contextmanager
def update_lock() -> Iterator[None]:
    try:
        handle = os.open(LOCK_PATH, os.O_RDONLY)
    except OSError as exc:
        raise AppError(f"Cannot open {LOCK_PATH}: {exc.strerror}. Pi-hole's updater needs it; "
                       "reinstall Pi-hole from https://pi-hole.net") from None
    try:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise AppError(f"Another {PROG} is updating Pi-hole right now.") from None
        yield
    finally:
        os.close(handle)


def give_to_sudo_user(path: Path) -> None:
    """Under sudo, hand files written into the user's folders back to that user."""
    uid, gid = os.environ.get("SUDO_UID"), os.environ.get("SUDO_GID")
    if os.geteuid() == 0 and uid and gid and uid.isdigit() and gid.isdigit():
        os.chown(path, int(uid), int(gid))


def backup_folder(value: str) -> Path:
    folder = Path(value).expanduser().resolve() if value else Path.cwd()
    if not folder.is_dir():
        raise AppError(f"{folder} is not a folder. Create it first, or choose another one.")
    return folder


def save_backup(folder: Path) -> Path:
    """Save a Teleporter archive (settings and lists) that Pi-hole can import again."""
    failed = "The Teleporter backup failed, so Pi-hole was not updated."
    try:
        result = subprocess.run([FTL, "--teleporter"], cwd=folder, stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, errors="replace", check=False)
    except OSError as exc:
        raise AppError(f"{failed}\nCould not start {FTL}: {exc.strerror}") from None
    # pihole-FTL writes the archive into the current folder and prints its name.
    lines = result.stdout.strip().splitlines()
    path = folder / lines[-1].strip() if lines else None
    if result.returncode != 0 or path is None or not path.is_file():
        detail = (result.stderr or result.stdout).strip()
        raise AppError(failed + (f"\n{detail}" if detail else ""))
    give_to_sudo_user(path)
    return path


def run_updater() -> bool:
    """Run `pihole -up`; return True when Ctrl+C was pressed while it ran."""
    interrupted = False

    def remember(signum: int, frame: object) -> None:
        nonlocal interrupted
        interrupted = True

    # The terminal sends Ctrl+C to Pi-hole's updater as well, and it stops by itself.
    # Python's default would raise here and kill the installer in the middle of its work.
    previous = signal.signal(signal.SIGINT, remember)
    try:
        sys.stdout.flush()
        subprocess.run([PIHOLE, "-up"], check=False)
    finally:
        signal.signal(signal.SIGINT, previous)
    return interrupted


def dns_running() -> bool:
    # `pihole status web` prints the DNS port, 0 when blocking is off, or -1 when
    # pihole-FTL is not running or not listening.
    result = subprocess.run([PIHOLE, "status", "web"], stdin=subprocess.DEVNULL,
                            capture_output=True, text=True, errors="replace", check=False)
    return result.stdout.strip() not in ("", "-1")


def wait_for_dns() -> bool:
    deadline = time.monotonic() + DNS_WAIT
    while not dns_running():
        if time.monotonic() >= deadline:
            return False
        time.sleep(DNS_POLL)
    return True


def check_result(targets: list[Component], interrupted: bool) -> int:
    """Decide whether the update worked; `pihole -up` exits 0 whatever happened."""
    # The updater rewrites the versions file as its last step, so the installed
    # versions in it are new only when the update ran to its end.
    components = load_components()
    now = {c.name: c for c in components}
    behind = [t.name for t in targets if not now[t.name].has_reached(t)]
    running = wait_for_dns()

    heading("After the update")
    print_table(components)
    if behind:
        error(f"Not updated: {', '.join(behind)}. See the output of pihole -up above.")
    if not running:
        error("Pi-hole's DNS service is not running. Check: sudo systemctl status pihole-FTL")
    if behind and interrupted:
        print(f"{C.yellow}Cancelled.{C.reset}", file=sys.stderr)
        return EXIT_CANCELLED
    if behind or not running:
        return EXIT_ERROR
    success("Pi-hole is updated and its DNS service is running.")
    return EXIT_OK


# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

def help_text() -> str:
    b, r, h, o, a, d = C.bold, C.reset, C.bold + C.cyan, C.green, C.magenta, C.dim

    def row(flags: str, arg: str, text: str) -> str:
        # Pad on the visible width; the color codes would otherwise skew the column.
        visible = len(flags) + (len(arg) + 1 if arg else 0)
        colored = ", ".join(f"{o}{flag}{r}" for flag in flags.split(", "))
        colored += f" {a}{arg}{r}" if arg else ""
        return f"  {colored}{' ' * (22 - visible)}{text}"

    options = "\n".join((
        row("-c, --check", "", "Only report the installed and the latest versions.\n"
            f"      Exit code {EXIT_UPDATE_AVAILABLE} when an update is available, 0 when not."),
        row("-y, --yes", "", f"Update without asking {d}(for cron and scripts){r}"),
        row("-b, --backup", "", "Save a Teleporter backup before updating.\n"
            "      No value: saves it in the current folder.\n"
            "      Optional value: the folder to save it in.\n"
            f"      Examples: {b}--backup{r}   {b}--backup ~/backups{r}"),
        row("-q, --quiet", "", "Print nothing when Pi-hole is already up to date"),
        row("--no-color", "", f"Plain output {d}(the NO_COLOR variable works too){r}"),
        row("-h, --help", "", "Show this help"),
        row("--version", "", "Show the version"),
    ))
    return f"""
{h}{PROG}{r} {d}v{VERSION}{r}  Update Pi-hole when a newer version has been released

{h}USAGE{r}
  sudo python3 {PROG}            {d}# check, ask, update, confirm the result{r}
  sudo python3 {PROG} --check    {d}# only report{r}

{h}OPTIONS{r}
{options}

{h}EXAMPLES{r}
  sudo python3 {PROG} -y                {d}# update without asking{r}
  sudo python3 {PROG} -y -b ~/backups   {d}# back up first, then update{r}
  sudo python3 {PROG} -y -q             {d}# for cron: silent unless there is an update{r}
  python3 {PROG} -c                     {d}# no sudo: the versions Pi-hole looked up last{r}

{h}GOOD TO KNOW{r}
  Pi-hole is updated only when Core, Web or FTL has a newer release than the one
  installed. When nothing is newer, {b}pihole -up{r} is never started.
  Before asking, the script lists the release notes of every update. Pi-hole's
  documentation says to read them first.
  After an update the script reads the installed versions again and waits for
  Pi-hole's DNS service to answer.
  Without sudo, {o}--check{r} shows the versions Pi-hole itself looks up once a day.
  Pi-hole in Docker is updated by replacing the image, so this script stops there.

  {d}Exit codes: 0 up to date or updated, 1 error, 2 bad option,
  {EXIT_UPDATE_AVAILABLE} update available (--check), 130 cancelled.  {REPO_URL}{r}
"""


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        error(f"{message}\n       Run {C.bold}{PROG} --help{C.reset} to see the options.")
        sys.exit(EXIT_USAGE)


class HelpAction(argparse.Action):
    def __init__(self, option_strings: list[str], dest: str, **kwargs: object) -> None:
        super().__init__(option_strings, dest, nargs=0, default=argparse.SUPPRESS)

    def __call__(self, parser, namespace, values, option_string=None):
        print(help_text())
        sys.exit(EXIT_OK)


def build_parser() -> Parser:
    parser = Parser(prog=PROG, add_help=False, allow_abbrev=False)
    parser.add_argument("-c", "--check", action="store_true")
    parser.add_argument("-y", "--yes", action="store_true")
    parser.add_argument("-b", "--backup", nargs="?", const="", metavar="FOLDER")
    parser.add_argument("-q", "--quiet", action="store_true")
    parser.add_argument("--no-color", action="store_true")
    parser.add_argument("-h", "--help", action=HelpAction)
    parser.add_argument("--version", action="version", version=f"{PROG} {VERSION}")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.check and (args.yes or args.backup is not None):
        parser.error("--check only reports, so it cannot be combined with --yes or --backup")
    extend_path()
    if shutil.which(PIHOLE) is None:
        raise AppError("The pihole command was not found. Is Pi-hole installed on this system?")
    root = os.geteuid() == 0
    if not root and not args.check:
        raise AppError(f"Updating Pi-hole needs root. Run: sudo python3 {PROG}\n"
                       f"       Without sudo, only {PROG} --check works.")
    folder = backup_folder(args.backup) if args.backup is not None else None

    if root:
        refresh_versions()
    components = load_components()
    unknown = [c.name for c in components if c.state == UNKNOWN]
    outdated = [c for c in components if c.state == UPDATE]
    if args.quiet and not unknown and not outdated:
        return EXIT_OK

    heading("Pi-hole versions")
    print_table(components)
    if not root:
        checked = datetime.fromtimestamp(VERSIONS_FILE.stat().st_mtime).astimezone()
        note(f"  As looked up by Pi-hole on {checked:%Y-%m-%d at %H:%M}. "
             "Run with sudo for a fresh check.")
    if unknown:
        raise AppError(f"Cannot compare versions for {', '.join(unknown)}: the installed or the latest "
                       "version is not known (GitHub unreachable or rate-limited?). "
                       "Nothing was changed. Try again later.")
    if not outdated:
        success("Pi-hole is up to date.")
        return EXIT_OK

    print("\nRelease notes:")
    for component in outdated:
        print(f"  {component.name} {component.latest_text}: {component.notes_url}")
    if args.check:
        return EXIT_UPDATE_AVAILABLE
    if not confirm("Update Pi-hole now?", assume_yes=args.yes):
        print("Pi-hole was not updated.")
        return EXIT_OK

    with update_lock():
        if folder is not None:
            success(f"Backup saved: {save_backup(folder)}")
        heading("Running pihole -up")
        interrupted = run_updater()
        return check_result(outdated, interrupted)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AppError as exc:
        error(str(exc))
        sys.exit(EXIT_ERROR)
    except (KeyboardInterrupt, EOFError):
        print(f"\n{C.yellow}Cancelled.{C.reset}", file=sys.stderr)
        sys.exit(EXIT_CANCELLED)
