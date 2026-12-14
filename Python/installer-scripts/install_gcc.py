#!/usr/bin/env python3
"""
Build and install a signed GNU GCC release tuned for this computer.

Runs on Debian, Ubuntu, Fedora, RHEL-compatible systems, openSUSE, Arch Linux and their derivatives.
See ``install_gcc.py --help``. Standard library only; needs Python 3.9 or newer (RHEL 8 and openSUSE
Leap 15 default to 3.6: run it with a newer one, e.g. ``python3.11 install_gcc.py``).
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as _dt
import errno
import fcntl
import glob
import hashlib
import http.client
import json
import os
import queue
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, TYPE_CHECKING, Any, ClassVar, NoReturn, final

SCRIPT_NAME = "install_gcc.py"
MIN_PYTHON = (3, 9)
MIN_MAJOR = 11

GNU_INDEX_URL = "https://ftp.gnu.org/gnu/gcc/"
TARBALL_URL_BASES = ("https://ftpmirror.gnu.org/gcc/", "https://ftp.gnu.org/gnu/gcc/")
SIGNATURE_URL_BASE = "https://ftp.gnu.org/gnu/gcc/"
KEYRING_URL = "https://ftp.gnu.org/gnu/gnu-keyring.gpg"
# The GNU keyring holds hundreds of maintainers' keys, so the signer must also be one of the release
# keys listed on gcc.gnu.org/mirrors.html (Richard Guenther's entry is his RSA signing subkey).
# Releases 11.1.0 to 16.2.0 are all signed by 7F74…A641 or D3A9…FA62.
RELEASE_KEYS_PAGE = "https://gcc.gnu.org/mirrors.html"
GCC_RELEASE_KEYS = {
    "B215C1633BCA0477615F1B35A5B3A004745C015A": "Gerald Pfeifer",
    "B3C42148A44E6983B3E4CC0793FA9B1AB75C61B8": "Mark Mitchell",
    "90AA470469D3965A87A5DCB494D03953902C9419": "Gabriel Dos Reis",
    "80F98B2E0DAB6C8281BDF541A7C8C3B2F71EDF1C": "Joseph Myers",
    "7F74F97C103468EE5D750B583AB00996FC26A641": "Richard Guenther (Biener)",
    "33C235A34C46AA3FFB293709A328C3A2C3C45C06": "Jakub Jelinek (2004 key)",
    "D3A93CAD751C2AF4F8C7AD516C35B99309B5FA62": "Jakub Jelinek",
}
FINGERPRINT_RE = re.compile(r"^[0-9A-F]{40}$")
HTTP_TIMEOUT = 60
HTTP_ATTEMPTS = 3
# This script's own User-Agent: the last fallback, and the one used to ask Chrome's API.
OWN_USER_AGENT = f"{SCRIPT_NAME} (+https://gcc.gnu.org/install/)"
UA_LOOKUP_URL = (
    "https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/"
    "user-agent-lookup.sh"
)
# The same official sources and format user-agent-lookup.sh uses (Windows Chrome by default).
CHROME_VERSION_URLS = (
    (
        "https://versionhistory.googleapis.com/v1/chrome/platforms/win/channels/stable/versions"
        "?pageSize=1&order_by=version%20desc"
    ),
    "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Windows&num=1",
)
CHROME_VERSION_RE = re.compile(r'"version"\s*:\s*"([1-9][0-9]{0,3})\.[0-9]+\.[0-9]+\.[0-9]+"')
CHROME_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/{major}.0.0.0 Safari/537.36"
)
# Printable ASCII on one line: anything else could break or inject an HTTP header.
USER_AGENT_RE = re.compile(r"[\x20-\x7e]{8,512}")


def _words(text: str) -> tuple[str, ...]:
    return tuple(text.split())


# Passed to the lookup's curl so it works behind a proxy or with a custom CA bundle.
NETWORK_ENV_VARS = _words(
    "http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY "
    "CURL_CA_BUNDLE SSL_CERT_FILE SSL_CERT_DIR"
)

DEFAULT_PREFIX_ROOT = "/usr/local/programs"
DEFAULT_WORK_DIR = f"/tmp/install_gcc-{os.getuid()}"
# Login PATH. The build PATH leaves out /usr/local so locally installed make, as, ld or ccache
# cannot leak into the bootstrap.
DEFAULT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
BUILD_PATH = "/usr/sbin:/usr/bin:/sbin:/bin"
HOST_CC = "/usr/bin/gcc"
HOST_CXX = "/usr/bin/g++"
HOST_MAKE = "/usr/bin/make"
CONFIG_SHELL = "/bin/bash"  # INSTALL/prerequisites.html: "use bash to be sure"

# os-release ID / ID_LIKE values for each family; derivatives (Mint, Rocky, Manjaro, …) match
# through ID_LIKE.
FAMILY_IDS: tuple[tuple[str, frozenset[str]], ...] = tuple(
    (family, frozenset(_words(ids)))
    for family, ids in (
        ("debian", "debian ubuntu"),
        ("fedora", "fedora rhel centos rocky almalinux ol amzn"),
        ("suse", "suse opensuse opensuse-leap opensuse-tumbleweed sles"),
        ("arch", "arch archlinux"),
    )
)
NATIVE_IDS = frozenset(
    _words(
        "debian ubuntu fedora rhel centos rocky almalinux opensuse-leap opensuse-tumbleweed arch"
    )
)


@dataclass(frozen=True)
class FamilyPackages:
    """
    Package names for one distribution family; optional ones are installed if the repositories
    have them.
    """

    manager: str
    build: tuple[str, ...]
    gpg: str
    optional: tuple[str, ...] = ()
    test: tuple[str, ...] = ("dejagnu", "expect")
    # INSTALL/prerequisites.html: autogen is "Necessary to run 'make check' for fixinc".
    optional_test: tuple[str, ...] = ("autogen",)
    multilib: tuple[str, ...] = ()
    hint: str = ""


PACKAGES: dict[str, FamilyPackages] = {
    "debian": FamilyPackages(
        manager="apt",
        gpg="gpgv",
        build=_words(
            "build-essential libgmp-dev libmpfr-dev libmpc-dev libisl-dev libzstd-dev "
            "zlib1g-dev flex bison m4 gawk xz-utils gpgv file"
        ),
        # libc6-dev-i386 is the 32-bit glibc. gcc-multilib makes asm/errno.h reachable for -m32;
        # without it a multilib bootstrap fails in libgcc.
        multilib=("gcc-multilib", "libc6-dev-i386"),
    ),
    "fedora": FamilyPackages(
        manager="dnf",
        gpg="gnupg2",
        build=_words(
            "gcc gcc-c++ make binutils glibc-devel gmp-devel mpfr-devel libmpc-devel "
            "libzstd-devel zlib-devel flex bison m4 gawk xz gnupg2 file diffutils tar"
        ),
        # RHEL-compatible systems get isl-devel from EPEL.
        optional=("isl-devel",),
        multilib=("glibc-devel.i686", "libgcc.i686"),
        hint="On RHEL, CentOS Stream, Rocky, Alma and Oracle Linux, enable the CodeReady "
        "Builder (CRB) and EPEL repositories, then run again.",
    ),
    "suse": FamilyPackages(
        manager="zypper",
        gpg="gpg2",
        build=_words(
            "gcc gcc-c++ make binutils glibc-devel gmp-devel mpfr-devel mpc-devel isl-devel "
            "libzstd-devel zlib-devel flex bison m4 gawk xz gpg2 file diffutils tar"
        ),
        multilib=("gcc-32bit", "glibc-devel-32bit"),
    ),
    "arch": FamilyPackages(
        manager="pacman",
        gpg="gnupg",
        build=_words(
            "base-devel gmp mpfr libmpc libisl zstd zlib flex bison m4 gawk xz gnupg file diffutils"
        ),
        multilib=("lib32-glibc", "lib32-gcc-libs"),
        hint="Run 'sudo pacman -Syu' first; --multilib also needs the [multilib] repository "
        "enabled in /etc/pacman.conf.",
    ),
}
MULTILIB_PROBE = "#include <errno.h>\n#include <gnu/stubs.h>\nint main(void){return EINTR==0;}\n"
ISL_HEADER = "/usr/include/isl/version.h"
# INSTALL/prerequisites.html: "Binutils 2.35 or newer is required for LTO to work correctly with
# GNU libtool that includes doing a bootstrap with LTO enabled."
MIN_LTO_BINUTILS = (2, 35)

DEFAULT_LANGUAGES = ("c", "c++", "fortran", "objc")
# Language name -> directory under gcc/ in the source tree.
LANGUAGE_DIRS = {
    "c": "c",
    "c++": "cp",
    "fortran": "fortran",
    "objc": "objc",
    "obj-c++": "objcp",
    "go": "go",
    "d": "d",
    "ada": "ada",
    "m2": "m2",
    "rust": "rust",
    "cobol": "cobol",
    "algol68": "algol68",
}
# INSTALL/prerequisites.html: these front ends need an existing toolchain for their language.
LANGUAGE_PREREQS = {"ada": "gnat", "d": "gdc", "rust": "cargo"}

# Planning heuristics; the manifest records measured values.
GIB = 1024**3
MEM_GIB_PER_JOB = 2
MEM_GIB_PER_LINK = 8
MAX_LINK_SERIALIZATION = 4
MIN_BUILD_DISK_GIB = 40
MIN_PREFIX_DISK_GIB = 3
LOW_MEMORY_GIB = 8
# Output meaning a compiler or linker was killed for lack of memory. The build then resumes with
# half the jobs, at most MAX_OOM_RETRIES times.
OOM_RE = re.compile(
    r"Killed signal terminated program|terminated with signal 9|virtual memory exhausted"
    r"|out of memory allocating|[Cc]annot allocate memory|internal compiler error: Killed"
)
MAX_OOM_RETRIES = 2

ALT_GROUP = "local-gcc"
ALT_BIN_DIR = "/usr/local/bin"
# (slave link, tool that provides it); cc and c++ are the C and C++ drivers.
ALT_SLAVES = (
    ("g++", "g++"),
    ("cc", "gcc"),
    ("c++", "g++"),
    ("cpp", "cpp"),
    ("gfortran", "gfortran"),
    ("gcc-ar", "gcc-ar"),
    ("gcc-nm", "gcc-nm"),
    ("gcc-ranlib", "gcc-ranlib"),
    ("gcov", "gcov"),
    ("gcov-dump", "gcov-dump"),
    ("gcov-tool", "gcov-tool"),
    ("lto-dump", "lto-dump"),
)
CANDIDATE_ROOTS = ("/usr/local", "/usr/local/programs", "/opt")

STATE_FILE = ".install_gcc-state.json"
SOURCE_MARKER = ".install_gcc-source.json"
BUILD_MARKER = ".install_gcc-build.json"
LOCK_FILE = ".lock"
INSTALLER_DIR_RE = re.compile(r"^gcc_\d+\.\d+\.\d+_installer$")
STAGE_MARKER = ".install_gcc-stage.json"
SAFE_PATH_RE = re.compile(r"^/[A-Za-z0-9._+/-]+$")
VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
SERIES_RANGE_RE = re.compile(r"^(\d+)-(\d+)$")

# Type-checker-only aliases, so an old Python still reaches main()'s version message.
if TYPE_CHECKING:
    Version = tuple[int, int, int]
    Milestone = tuple[re.Pattern[str], Callable[[re.Match[str]], str]]


class InstallerError(Exception):
    """A failure that is reported to the user without a traceback."""

    def __init__(self, message: str, hint: str = "") -> None:
        super().__init__(message)
        self.hint = hint


class UsageError(InstallerError):
    pass


class Terminated(KeyboardInterrupt):
    """SIGTERM or SIGHUP: unwinds through the same cleanup as Ctrl-C."""

    def __init__(self, signum: int) -> None:
        super().__init__(signum)
        self.signum = signum


def signal_number(exc: KeyboardInterrupt) -> int:
    return exc.signum if isinstance(exc, Terminated) else signal.SIGINT


def signal_name(exc: KeyboardInterrupt) -> str:
    return signal.Signals(signal_number(exc)).name


def _raise_terminated(signum: int, _frame: object) -> None:
    raise Terminated(signum)


def install_signal_handlers() -> None:
    """Turn SIGTERM and SIGHUP into Terminated, so the make tree stops too."""
    for signum in (signal.SIGTERM, signal.SIGHUP):
        if signal.getsignal(signum) is not signal.SIG_IGN:  # respect nohup
            signal.signal(signum, _raise_terminated)


# ───────────────────────────────────────────────────────────────────────────── terminal output


def color_enabled(no_color_flag: bool, stream: IO[str], environ: dict[str, str]) -> bool:
    """Color only interactive output unless disabled."""
    if no_color_flag or "NO_COLOR" in environ or not stream.isatty():
        return False
    force = environ.get("FORCE_COLOR")
    if force and force != "0":
        return True
    return environ.get("TERM", "") != "dumb"


class Style:
    CODES: ClassVar[dict[str, str]] = {
        "bold": "1",
        "dim": "2",
        "italic": "3",
        "underline": "4",
        "red": "31",
        "green": "32",
        "yellow": "33",
        "blue": "34",
        "magenta": "35",
        "cyan": "36",
        "white": "37",
        "bred": "91",
        "bgreen": "92",
        "byellow": "93",
        "bblue": "94",
        "bmagenta": "95",
        "bcyan": "96",
    }

    def __init__(self, enabled: bool, unicode_ok: bool) -> None:
        self.enabled = enabled
        self.unicode = unicode_ok

    def __call__(self, text: str, *styles: str) -> str:
        if not self.enabled or not styles or not text:
            return text
        codes = ";".join(self.CODES[s] for s in styles)
        return f"\033[{codes}m{text}\033[0m"

    def configure(self, enabled: bool, unicode_ok: bool) -> None:
        self.enabled = enabled
        self.unicode = unicode_ok

    def sym(self, fancy: str, plain: str) -> str:
        return fancy if self.unicode else plain


def _unicode_ok(stream: IO[str]) -> bool:
    encoding = (getattr(stream, "encoding", None) or "").lower().replace("-", "")
    return encoding in ("utf8", "utf8sig")


S = Style(False, False)
_ANSI_RE = re.compile(r"\033\[[0-9;]*m")
# Every printed line sits on one grid: the body starts under the phase title, labels share one
# column and values, messages and progress bars start in the next.
GRID_INDENT = 5
GRID_LABEL = 13
GRID_VALUE = GRID_INDENT + GRID_LABEL
BAR_WIDTH = 24


def visible_len(text: str) -> int:
    return len(_ANSI_RE.sub("", text))


def out(text: str = "") -> None:
    print(text, flush=True)


def _flow(text: str, width: int) -> list[str]:
    """Wrap each paragraph independently, without counting or splitting color codes."""
    lines = []
    for line in text.expandtabs().splitlines() or [""]:
        if visible_len(line) <= width:
            lines.append(line)
        else:
            lines.extend(
                textwrap.wrap(_ANSI_RE.sub("", line), width, break_on_hyphens=False) or [""]
            )
    return lines


def _cell(label: str, *styles: str) -> str:
    """The label column of the grid."""
    return " " * GRID_INDENT + S(label, *styles) + " " * max(1, GRID_LABEL - len(label))


def _message(label: str, text: str, color: str, *, error: bool = False) -> None:
    lines = _flow(text, min(term_width(), 96) - GRID_VALUE)
    print(
        _cell(label, color, "bold") + ("\n" + " " * GRID_VALUE).join(lines),
        file=sys.stderr if error else sys.stdout,
        flush=True,
    )


def info(text: str) -> None:
    _message("Info", text, "bcyan")


def ok(text: str) -> None:
    _message("OK", text, "bgreen")


def warn(text: str) -> None:
    _message("Warning", text, "byellow")


def fail(text: str) -> None:
    _message("Error", text, "bred", error=True)


def heading(title: str, color: str = "bcyan") -> None:
    out()
    for line in _flow(title, min(term_width(), 96) - GRID_INDENT):
        out(" " * GRID_INDENT + S(line, "bold", color))


def report_row(label: str, value: str, col: int = GRID_LABEL) -> None:
    width = min(term_width(), 96) - GRID_INDENT
    # Put wide paths on their own line when that keeps them intact.
    if len(label) + 2 > col or any(
        len(word) > width - col for word in _ANSI_RE.sub("", value).split()
    ):
        out(" " * GRID_INDENT + S(label, "bold"))
        label, col = "", 2
    for i, part in enumerate(_flow(value, width - col)):
        key = S(label, "bold") if i == 0 else ""
        out(" " * GRID_INDENT + key + " " * (col - visible_len(key)) + part)


class Phases:
    def __init__(self) -> None:
        self.number = 0

    def start(self, title: str) -> None:
        self.number += 1
        width = min(term_width(), 96)
        title_lines = _flow(title, width - 5)
        rule = S.sym("─", "-") * max(0, width - visible_len(title_lines[-1]) - 6)
        out()
        number = S(f"{self.number:>3}", "bold", "bcyan")
        title = "\n     ".join(title_lines)
        out(f"{number}  {S(title, 'bold')}" + (" " + S(rule, "dim") if rule else ""))


def term_width() -> int:
    return max(40, shutil.get_terminal_size((100, 24)).columns)


def fmt_duration(seconds: float) -> str:
    seconds = int(seconds)
    return f"{seconds // 3600:d}:{seconds % 3600 // 60:02d}:{seconds % 60:02d}"


def fmt_bytes(n: float) -> str:
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{int(n)} B"
        n /= 1024
    return f"{n:.1f} TiB"


# ───────────────────────────────────────────────────────────────────────────── help screen


@dataclass(frozen=True)
class Opt:
    flags: tuple[str, ...]
    help: str
    metavar: str = ""
    kind: str = "flag"  # flag | int | str
    dest: str = ""
    default: Any = None


OPTION_GROUPS: tuple[tuple[str, tuple[Opt, ...]], ...] = (
    (
        "Version selection",
        (
            Opt(
                ("--major",),
                "Build the newest release in each series. Use one number (15), a list (13,15), "
                "a range (11-13) or all.",
                "LIST",
                "str",
                "major",
            ),
            Opt(
                ("--gcc-version",),
                "Build exact releases, such as 16.2.0 or 14.3.0,16.2.0.",
                "X.Y.Z",
                "str",
                "gcc_version",
            ),
            Opt(
                ("--trust-key",),
                "Trust additional 40-digit hex fingerprints, comma-separated. "
                f"Verify each key at {RELEASE_KEYS_PAGE}.",
                "FPR",
                "str",
                "trust_key",
            ),
        ),
    ),
    (
        "Build tuning",
        (
            Opt(
                ("--languages",),
                "Choose front ends by name, separated by commas. C and C++ are required. "
                "Other options include obj-c++, go, d, ada, m2, rust, cobol and algol68.",
                "LIST",
                "str",
                "languages",
                ",".join(DEFAULT_LANGUAGES),
            ),
            Opt(
                ("--jobs",),
                f"Set parallel jobs. By default each needs a CPU and {MEM_GIB_PER_JOB} GiB free. "
                f"Memory failures halve the job count up to {MAX_OOM_RETRIES} times.",
                "N",
                "int",
                "jobs",
            ),
            Opt(
                ("--multilib",),
                "Build 32-bit runtimes on x86_64. Requires 32-bit C library packages.",
                dest="multilib",
            ),
            Opt(
                ("--portable",),
                "Disable native CPU tuning for GCC and the code it generates.",
                dest="portable",
            ),
            Opt(
                ("--no-pgo",),
                "Skip profile-guided optimization and compare bootstrap stages 2 and 3.",
                dest="no_pgo",
            ),
            Opt(
                ("--quick",),
                "Build GCC once with the compiler your OS already has, then install it. By "
                "default the script compiles GCC four times in a row so that the last copy can be "
                "optimized with measurements of GCC at work (profile-guided optimization) and "
                "with link-time optimization (LTO). Both make GCC itself run faster. --quick "
                "passes --disable-bootstrap to configure and runs 'make all', one compile pass in "
                "place of four, so the build ends much sooner and loads the CPU for a shorter "
                "time. The installed GCC has the same languages, options and optimizations for "
                "the programs you compile. In exchange, GCC itself runs slower every time you "
                "compile with it, and GCC is never rebuilt by itself, a step the GCC install "
                "guide suggests because it tests the new compiler more completely. The script "
                "still compiles and runs its test programs with the new GCC. Adding --no-pgo "
                "changes nothing, because --quick already leaves out profile-guided "
                "optimization. Switching between --quick and a full build starts the build over, "
                "because the two cannot resume each other.",
                dest="quick",
            ),
            Opt(
                ("--run-tests",),
                "Run 'make -k check' before installing. Needs DejaGnu and Expect. Can add hours.",
                dest="run_tests",
            ),
            Opt(
                ("--resume",),
                "Continue a matching build without asking. Unattended runs need this option "
                "to reuse a build beside the script. Other unattended builds start over by default.",
                dest="resume",
            ),
            Opt(
                ("--clean",),
                "Delete gcc_X.Y.Z_installer/ folders in the work folder and beside the script. "
                "Keep tarballs and installed compilers. Use --cleanup to uninstall GCC.",
                dest="clean",
            ),
        ),
    ),
    (
        "Installation",
        (
            Opt(
                ("-c", "--cleanup"),
                "Restore the OS compiler and uninstall all GCC releases installed by this script "
                "in /usr/local/programs, /usr/local and /opt, including their links. "
                "Use --prefix-root to limit removal to one root. Preview with --dry-run. "
                "Requires confirmation even with --yes.",
                dest="cleanup",
            ),
            Opt(
                ("--prefix-root",),
                "Directory that receives gcc-X.Y.Z/.",
                "DIR",
                "str",
                "prefix_root",
                DEFAULT_PREFIX_ROOT,
            ),
            Opt(
                ("--work-dir",),
                "Private download and build folder. Existing builds beside the script stay there "
                "unless you specify a different folder. Choose a disk if /tmp is a small tmpfs.",
                "DIR",
                "str",
                "work_dir",
                DEFAULT_WORK_DIR,
            ),
            Opt(
                ("--keep-cache",),
                "Keep source and build trees without prompting.",
                dest="keep_cache",
            ),
            Opt(
                ("--versioned-commands",),
                f"Add gcc-X.Y.Z and related commands to {ALT_BIN_DIR} without changing the default.",
                dest="versioned_commands",
            ),
        ),
    ),
    (
        "Default compiler",
        (
            Opt(
                ("--switch-only",),
                "Choose the default GCC without building. On Debian and Ubuntu, you can transfer "
                "existing build-gcc.sh links to update-alternatives after confirmation.",
                dest="switch_only",
            ),
        ),
    ),
    (
        "General",
        (
            Opt(
                ("-y", "--yes"),
                "Accept package, build, resource and test failure prompts. Use --resume to keep "
                "a matching build. Compiler changes and removal still require confirmation.",
                dest="yes",
            ),
            Opt(
                ("-v", "--verbose"),
                "Show full commands, package and build output, and individual test results.",
                dest="verbose",
            ),
            Opt(
                ("--dry-run",),
                "Select, download, verify and extract, then print the configure and make plan. No "
                "sudo, packages, build or install.",
                dest="dry_run",
            ),
            Opt(
                ("--no-color",),
                "Disable colors (NO_COLOR and FORCE_COLOR are also honored).",
                dest="no_color",
            ),
            Opt(("-h", "--help"), "Show this help and exit.", dest="help"),
        ),
    ),
)

EXAMPLES = (
    ("", "Build the newest stable GCC"),
    ("--major 15", "Build the newest GCC 15 release"),
    ("--major 14-16", "Build GCC 14, 15 and 16 in order"),
    ("--gcc-version 16.2.0", "Build exactly GCC 16.2.0"),
    ("--resume", "Continue a matching build"),
    ("--quick", "Build GCC once, without the self-rebuild"),
    ("--dry-run", "Preview the build plan"),
    ("--clean --dry-run", "Preview build folder removal"),
    ("--cleanup --dry-run", "Preview installed GCC and link removal"),
    ("-c", "Confirm removal and restore the OS compiler"),
)

WORKFLOW = (
    ("Select", "Choose stable releases from ftp.gnu.org and process the oldest first."),
    ("Prepare", "Reuse or download the archive and check for missing packages."),
    ("Verify", "Check the signature against GCC release keys before extracting."),
    ("Build", "Use the OS compiler for stage 1, then let GCC rebuild itself."),
    ("Install", "Stage as your user, copy with sudo and set RUNPATH for the new libraries."),
    ("Check", "Compile and run test programs before offering to change the default."),
)

NOTES = (
    ("Space", "Allow about 40 GiB per build. Use --work-dir for a larger disk."),
    ("Logs", "Find logs and manifest.json in gcc_X.Y.Z_installer/ under the work folder."),
    ("Progress", "A ~ marks an estimate from compile counts or partial LTO work."),
    ("Privileges", "Run as your user. sudo handles packages, installation and compiler links."),
    (
        "Safety",
        "Existing installs are protected. Removing an incomplete install requires confirmation.",
    ),
    (
        "Resume",
        "After Ctrl-C, use --resume with the same settings. After a crash or power loss, start over.",
    ),
    ("Portability", "Native builds target this CPU. Use --portable for generic code."),
    (
        "Hardening",
        "PIE and stack protection depend on toolchain support. For GCC 14 or newer, consider -fhardened for your programs.",
    ),
    ("iconv", "The build prefers glibc's iconv.h without changing system headers."),
    (
        "User-Agent",
        "Tries user-agent-lookup.sh via curl and bash, then $USER_AGENT, Chrome's release API and the script name.",
    ),
)

USAGE = (
    ("", "Build and install the newest stable GCC"),
    ("--switch-only", "Choose the default compiler"),
    ("--clean", "Delete leftover build folders"),
    ("-c, --cleanup", "Uninstall managed GCC releases and restore the OS compiler"),
)

HELP_MAX_WIDTH = 100
# Inline highlighting in help text: one token kind per group, matched on the plain text.
HELP_TOKEN_RE = re.compile(
    r"""
      (?P<url>https?://[^\s)]*[^\s).,;])
    | (?P<quote>(?<!\w)'[^'\s][^']*?'(?!\w))
    | (?P<flag>(?<![\w/.+-])--?[A-Za-z](?:[\w+=.,-]*[\w+])?)
    | (?P<path><[\w-]+>(?:/[\w.+-]+)*/?
        | (?<![\w.])/[\w.+-]+(?:/[\w.+-]+)*/?
        | (?<![\w.])[A-Za-z_][\w.+-]*/(?:[\w.+-]+/?)*)
    | (?P<file>(?<![\w-])(?:gcc|g\+\+)-(?:X\.Y\.Z|\d+\.\d+\.\d+)(?:\.tar\.xz)?
        | \blibstdc\+\+ | \b[\w+-]+\.(?:so\.\d+|h)\b)
    | (?P<host>\b[a-z][\w-]*(?:\.[\w-]+)*\.(?:org|com|net|io)\b)
    | (?P<env>\b[A-Z][A-Z0-9]*_[A-Z0-9_]+\b)
    | (?P<tool>\b(?:apt|dnf|zypper|pacman|sudo)\b)
    """,
    re.VERBOSE,
)
HELP_TOKEN_STYLES: dict[str, tuple[str, ...]] = {
    "url": ("underline", "bblue"),
    "quote": ("byellow",),
    "flag": ("bgreen",),
    "path": ("bcyan",),
    "host": ("bcyan",),
    "file": ("bcyan",),
    "env": ("byellow",),
    "tool": ("bold",),
}


def highlight(text: str) -> str:
    """Color the flags, paths, files, commands and variables inside one line of help text."""
    if not S.enabled:
        return text
    parts: list[str] = []
    last = 0
    for match in HELP_TOKEN_RE.finditer(text):
        kind = match.lastgroup or ""
        parts += [text[last : match.start()], S(match.group(0), *HELP_TOKEN_STYLES[kind])]
        last = match.end()
    parts.append(text[last:])
    return "".join(parts)


def _wrap(text: str, width: int) -> list[str]:
    return textwrap.wrap(text, width=max(20, width), break_on_hyphens=False) or [""]


def _columns(
    left_plain: str, left: str, text: str, *, indent: int, col: int, width: int
) -> list[str]:
    """
    `left` in a column of `col` characters, then `text` wrapped beside it.

    When `left` does not fit the column, or the screen is narrow, the text goes below it.
    """
    pad = " " * indent
    if width < 72 or len(left_plain) > col - 2:
        body = _wrap(text, width - indent - 4)
        return [pad + left] + [f"{pad}    {highlight(w)}" for w in body]
    body = _wrap(text, width - indent - col)
    first = f"{pad}{left}{' ' * (col - len(left_plain))}{highlight(body[0])}"
    return [first] + [f"{pad}{' ' * col}{highlight(w)}" for w in body[1:]]


def render_help() -> str:
    width = min(term_width(), HELP_MAX_WIDTH)
    lines: list[str] = []

    def section(title: str) -> None:
        rule = S.sym("─", "-") * max(0, width - len(title) - 1)
        lines.extend(["", S(title, "bold", "bmagenta") + " " + S(rule, "magenta")])

    lines.append(S(SCRIPT_NAME, "bold", "bcyan") + "  Build GCC from source")
    lines.append("")
    intro = (
        "Install a signed release on Debian, Ubuntu, Fedora, RHEL, openSUSE, Arch Linux "
        "or their derivatives. Compiler links stay in /usr/local/bin."
    )
    lines.extend(f"  {highlight(w)}" for w in _wrap(intro, width - 2))

    section("USAGE")
    usage_col = max(len(f"{SCRIPT_NAME} {a}") for a, _ in USAGE) + 4
    for args, what in USAGE:
        plain = f"{SCRIPT_NAME} {args}" if args else SCRIPT_NAME
        styled = S(SCRIPT_NAME, "bold") + (" " + S(args, "bgreen") if args else "")
        lines += _columns(plain, styled, what, indent=2, col=usage_col, width=width)

    section("OPTIONS")
    entries = [
        (
            ", ".join(opt.flags) + (f" {opt.metavar}" if opt.metavar else ""),
            ", ".join(S(f, "bold", "bgreen") for f in opt.flags)
            + (" " + S(opt.metavar, "byellow") if opt.metavar else ""),
            opt,
        )
        for _, opts in OPTION_GROUPS
        for opt in opts
    ]
    col = min(max(len(plain) for plain, _, _ in entries) + 3, 26)
    for group, opts in OPTION_GROUPS:
        lines.extend(["", "  " + S(group, "bold", "bblue")])
        for plain, styled, opt in (e for e in entries if e[2] in opts):
            if width < 72:
                lines.append("")
            lines += _columns(plain, styled, opt.help, indent=4, col=col, width=width)
            if opt.default:
                default = S("default: ", "dim") + S(str(opt.default), "byellow")
                text_col = 8 if width < 72 or len(plain) > col - 2 else 4 + col
                lines.extend(" " * text_col + line for line in _flow(default, width - text_col))

    section("EXAMPLES")
    commands = [f"./{SCRIPT_NAME}" + (f" {a}" if a else "") for a, _ in EXAMPLES]
    ex_col = max(len(c) for c in commands) + 3
    for cmd, (args, what) in zip(commands, EXAMPLES):
        styled_args = " ".join(
            S(token, "bgreen") if token.startswith("-") else S(token, "byellow")
            for token in args.split()
        )
        styled = S(f"./{SCRIPT_NAME}", "bold") + (f" {styled_args}" if args else "")
        lines += _columns(cmd, styled, what, indent=2, col=ex_col, width=width)

    section("WHAT IT DOES")
    label_w = max(len(label) for label, _ in WORKFLOW) + 2
    for i, (label, step) in enumerate(WORKFLOW, 1):
        plain = f"{i:>2}  {label}"
        styled = S(f"{i:>2}", "bold", "bmagenta") + "  " + S(label, "bold", "bcyan")
        lines += _columns(plain, styled, step, indent=2, col=label_w + 4, width=width)

    section("GOOD TO KNOW")
    note_w = max(len(label) for label, _ in NOTES) + 4
    bullet = "-"
    for label, note in NOTES:
        plain = f"{bullet} {label}"
        styled = S(bullet, "bmagenta") + " " + S(label, "bold", "byellow")
        lines += _columns(plain, styled, note, indent=2, col=note_w, width=width)
    lines.append("")
    text = "\n".join(lines)
    return text if S.unicode else text.replace("…", "...")


class _HelpAction(argparse.Action):
    def __call__(
        self,
        parser: argparse.ArgumentParser,
        namespace: argparse.Namespace,
        values: Any,
        option_string: str | None = None,
    ) -> None:
        out(render_help())
        parser.exit(0)


class _Parser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        fail(message)
        _message("Usage", f"Run {SCRIPT_NAME} --help for the options.", "bcyan", error=True)
        self.exit(2)


def build_parser() -> argparse.ArgumentParser:
    parser = _Parser(prog=SCRIPT_NAME, add_help=False, allow_abbrev=False)
    for _, opts in OPTION_GROUPS:
        for opt in opts:
            if opt.dest == "help":
                parser.add_argument(*opt.flags, action=_HelpAction, nargs=0)
            elif opt.kind == "flag":
                parser.add_argument(*opt.flags, dest=opt.dest, action="store_true")
            else:
                parser.add_argument(
                    *opt.flags,
                    dest=opt.dest,
                    metavar=opt.metavar,
                    type=int if opt.kind == "int" else str,
                    default=opt.default,
                )
    return parser


# ───────────────────────────────────────────────────────────────────────────── subprocess helpers


def clean_env(extra: dict[str, str] | None = None, path: str = BUILD_PATH) -> dict[str, str]:
    """A minimal, explicit environment: nothing from the caller's toolchain setup leaks in."""
    env = {"PATH": path, "LC_ALL": "C"}
    for key in ("HOME", "USER", "LOGNAME", "TMPDIR", "TERM"):
        if key in os.environ:
            env[key] = os.environ[key]
    if extra:
        env.update(extra)
    return env


def capture(
    cmd: Sequence[str],
    *,
    env: dict[str, str] | None = None,
    cwd: Path | None = None,
    input_text: str | None = None,
    timeout: float = 120,
) -> subprocess.CompletedProcess[str]:
    """Run a short probe and capture its output; never raises for a nonzero exit."""
    try:
        return subprocess.run(
            list(cmd),
            env=env if env is not None else clean_env(path=DEFAULT_PATH),
            cwd=cwd,
            input=input_text,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError:
        return subprocess.CompletedProcess(list(cmd), 127, "", f"{cmd[0]}: not found")
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(list(cmd), 124, "", f"{cmd[0]}: timed out")
    except OSError as exc:
        # Permission denied, or "Exec format error" for a program this kernel cannot run.
        return subprocess.CompletedProcess(list(cmd), 126, "", f"{cmd[0]}: {exc.strerror or exc}")


def is_root() -> bool:
    return os.geteuid() == 0


def privileged(cmd: Sequence[str]) -> list[str]:
    return list(cmd) if is_root() else ["sudo", "--", *cmd]


class SudoKeeper:
    """Keeps the sudo timestamp fresh during a long build so the final install does not stall."""

    def __init__(self) -> None:
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def start(self, reason: str) -> None:
        if is_root() or self._thread is not None:
            return
        if shutil.which("sudo") is None:
            raise InstallerError("sudo is required for " + reason + " but is not installed.")
        info(f"sudo is needed for {reason}.")
        if subprocess.run(["sudo", "-v"], check=False).returncode != 0:
            raise InstallerError(
                "sudo authentication failed.",
                "Run the script from a terminal so sudo can ask for your password.",
            )
        self._thread = threading.Thread(target=self._loop, name="sudo-keepalive", daemon=True)
        self._thread.start()

    def _loop(self) -> None:
        while not self._stop.wait(60):
            subprocess.run(
                ["sudo", "-n", "-v"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )

    def stop(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5)
            self._thread = None


@final
class MemorySampler:
    """Records the lowest MemAvailable seen while a step runs."""

    def __init__(self) -> None:
        self.minimum: int | None = None
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop, name="mem-sampler", daemon=True)

    def __enter__(self) -> MemorySampler:
        self._thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self._stop.set()
        self._thread.join(timeout=10)

    def _loop(self) -> None:
        while True:
            avail = read_meminfo().get("MemAvailable")
            if avail is not None and (self.minimum is None or avail < self.minimum):
                self.minimum = avail
            if self._stop.wait(5):
                return


def _component(path: str) -> str:
    """'./gcc' -> 'gcc'; 'x86_64-linux-gnu/libstdc++-v3' -> 'libstdc++-v3 (runtime library)'."""
    parts = [p for p in path.split("/") if p not in ("", ".")]
    if len(parts) < 2:
        return parts[0] if parts else path
    if parts[0].startswith("build-"):
        return f"{parts[-1]} (build-machine tool)"
    return f"{parts[-1]} (runtime library)"


# Progress lines from GCC's top-level Makefile and DejaGnu summaries.
BUILD_MILESTONES: tuple[Milestone, ...] = (
    (
        re.compile(r"^Configuring stage (\S+) in (\S+)"),
        lambda m: f"stage {m.group(1)}: configuring {_component(m.group(2))}",
    ),
    (re.compile(r"^Configuring in (\S+)"), lambda m: f"configuring {_component(m.group(1))}"),
    (
        re.compile(r"^Comparing stages (\d+) and (\d+)"),
        lambda m: f"comparing stage {m.group(1)} and stage {m.group(2)} object files",
    ),
    (re.compile(r"^Bootstrap comparison failure!"), lambda m: "bootstrap comparison FAILED"),
)
ERROR_LINE_RE = re.compile(r": (?:fatal )?error:|\*\*\* |\bError \d+$|^E: ")
WARNING_LINE_RE = re.compile(r": warning:|^W: ")
CHECK_MILESTONES: tuple[Milestone, ...] = (
    (re.compile(r"^\s*=== (\S+) Summary ===?"), lambda m: f"{m.group(1)} test suite finished"),
)
STAGE_NAMES = {
    "stage1": "Initial compiler",
    "stage2": "Rebuilt compiler",
    "stage3": "Comparison build",
    "stageprofile": "Instrumented compiler",
    "stagetrain": "Profile training",
    "stagefeedback": "Optimized compiler",
    "final": "Remaining libraries",
}
PROFILE_STAGES = ("stage1", "stageprofile", "stagetrain", "stagefeedback")
BOOTSTRAP_STAGES = ("stage1", "stage2", "stage3")
# After the last bootstrap stage make builds the libraries and tools that are compiled only once.
# stage_current keeps naming the last stage, so the status line tracks this part itself.
FINAL_STAGE = "final"


def live_terminal() -> bool:
    return sys.stdout.isatty() and os.environ.get("TERM") != "dumb"


def progress_row(
    label: str, percent: int | None, suffix: str = "", *, estimate: bool = False, state: str = ""
) -> str:
    """
    One grid row: label, bar, percentage, text. The text is plain; it is clipped to the
    terminal before any color is added, so a row never wraps under the live redraw.

    state is "pending" (not started), "failed", "minor" (a detail of the row above) or "".
    """
    width = max(GRID_VALUE + 6, shutil.get_terminal_size((100, 24)).columns - 1)
    # Leave room for a time and the longest stage name on an 80-column terminal.
    size = min(BAR_WIDTH, max(4, width - GRID_VALUE - 9 - 30))
    fill, track = S.sym("━", "#"), S.sym("─", ".")
    before, moving, after = 0, 0, size
    if percent is None:
        # Activity only. A moving segment makes no claim about time remaining.
        pos = int(time.monotonic() * 3) % (2 * (size - 3))
        before, moving = min(pos, 2 * (size - 3) - pos), 3
        after = size - before - moving
    elif state != "pending":
        moving = max(int(percent > 0), size * percent // 100)
        after = size - moving
    done = percent == 100 and not state
    color = "bred" if state == "failed" else "bgreen" if done else "bcyan"
    bar = S(track * before, "dim") + S(fill * moving, color) + S(track * after, "dim")
    if state == "failed":
        bar = S(track * size, "bred")
    shown = percent is not None and state in ("", "minor")
    value = f"{'~' if estimate else ''}{percent}%" if shown else ""
    room = width - GRID_VALUE - size - 9
    if len(suffix) > room:
        suffix = suffix[: max(0, room - 3)].rstrip() + "..." if room > 3 else ""
    if state == "pending":
        return _cell(label[: GRID_LABEL - 1], "dim") + bar + " " * 9 + S(suffix, "dim")
    running = ("bold",) if done else ("bold", "bcyan")
    label_style = {"failed": ("bold", "bred"), "minor": ("dim",)}.get(state, running)
    value_style = ("bold", "bgreen") if done else ("bold",)
    text = S(suffix, "bred") if state == "failed" else suffix
    row = _cell(label[: GRID_LABEL - 1], *label_style) + bar + "  "
    return (row + S(f"{value:>5}", *value_style) + "  " + text).rstrip()


def show_progress(label: str, done: int, total: int, detail: str = "") -> None:
    if live_terminal():
        pct = min(99, done * 100 // total) if total else None
        sys.stdout.write("\r\033[2K" + progress_row(label, pct, detail))
        sys.stdout.flush()


def clear_progress() -> None:
    if live_terminal():
        sys.stdout.write("\r\033[2K")
        sys.stdout.flush()


def _activity(name: str, line: str) -> tuple[str, str] | None:
    if name.startswith("build"):
        if line.startswith("Linking "):
            m = re.match(r"Linking (\S+) \|([ =>-]+)\|", line)
            if m:
                # GCC's percentage is the target index. Parallel links finish out of order.
                return ("link" if "--" in m[2] else "linked", m[1])
        if " -c " in line and " -o " in line:
            obj = re.search(r" -o (\S+\.o)(?:\s|$)", line)
            if obj:
                source = re.search(r" (\S+\.(?:c|cc|cpp|cxx|S|m|f90))(?:\s|$)", line)
                return "compile", os.path.basename(source[1] if source else obj[1])
    if name == "configure" and line.startswith("checking "):
        return "check", line[9:].split("...", 1)[0]
    if name == "check":
        if line.startswith("Running ") and ".exp" in line:
            return "test", os.path.basename(line.split(".exp", 1)[0]) + ".exp"
        if line.startswith(("PASS:", "FAIL:", "XFAIL:", "XPASS:", "UNSUPPORTED:", "UNRESOLVED:")):
            return "result", line.strip()
    if name == "install" and " -> " in line:
        return "copy", os.path.basename(line.split(" -> ", 1)[0].strip("'"))
    if name.startswith("install-") and "install" in line and line.strip():
        return "install", os.path.basename(line.split()[-1].strip("'"))
    if name.endswith(("-install", "-update")) and line.strip():
        return "package", line.strip()
    return None


class Runner:
    """Keep the complete output in the log in both terminal modes."""

    def __init__(self, log_dir: Path, verbose: bool) -> None:
        self.log_dir = log_dir
        self.verbose = verbose
        self.counter = 0
        # Set when stopping a command took SIGKILL, which leaves make no chance to delete
        # half-written targets.
        self.forced_stop = False
        # Whether the last command's output matched its `watch` pattern.
        self.watch_hit = False

    def run(
        self,
        name: str,
        cmd: Sequence[str],
        *,
        env: dict[str, str] | None = None,
        cwd: Path | None = None,
        privileged_cmd: bool = False,
        stage_file: Path | None = None,
        milestones: Sequence[Milestone] = (),
        check: bool = True,
        umask: int = -1,
        watch: re.Pattern[str] | None = None,
        label: str = "",
    ) -> int:
        """name is the log file's name; label is what the progress row shows."""
        self.watch_hit = False
        label = label or name
        while True:
            self.counter += 1
            log_path = self.log_dir / f"{self.counter:02d}-{name}.log"
            if not os.path.lexists(log_path):
                break
        full = privileged(cmd) if privileged_cmd else list(cmd)
        tail: deque[str] = deque(maxlen=40)
        events: queue.Queue[tuple[str, str]] = queue.Queue()
        # make briefly switches back to stage 1 to check prerequisites on resume.
        resume_stage = current_stage(stage_file.parent) if stage_file else ""
        started = time.monotonic()
        if self.verbose:
            heading(label)
            show_command(full)
        with open(log_path, "x", encoding="utf-8", errors="replace") as log:
            log.write(f"$ {shlex.join(full)}\n# cwd: {cwd or os.getcwd()}\n\n")
            log.flush()
            try:
                proc = subprocess.Popen(
                    full,
                    env=env,
                    cwd=cwd,
                    stdin=None if privileged_cmd else subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    # Unprivileged children get their own session so Ctrl-C can stop the whole
                    # make tree; sudo stays in the terminal's process group so it gets SIGINT.
                    start_new_session=not privileged_cmd,
                    umask=umask,
                )
            except FileNotFoundError as exc:
                raise InstallerError(f"Cannot run {full[0]}: {exc}") from exc
            if proc.stdout is None:
                raise InstallerError(f"No output pipe for {full[0]}.")
            pump = _Pump(
                proc.stdout,
                log,
                tail,
                events,
                milestones,
                name=name,
                echo=self.verbose,
                watch=watch,
            )
            reader = threading.Thread(target=pump.run, name=f"pump-{name}", daemon=True)
            reader.start()
            status = _StatusLine(
                name,
                started,
                stage_file,
                events,
                quiet=not self.verbose,
                target=cmd[-1],
                scratch=env.get("TMPDIR") if stage_file and env else None,
                resume_stage=resume_stage,
                label=label,
            )
            try:
                status.tick()
                while True:
                    try:
                        rc = proc.wait(timeout=0.33 if status.tty else 1)
                        break
                    except subprocess.TimeoutExpired:
                        status.tick()
            except (KeyboardInterrupt, OSError):
                # Stop the children first: after a hangup, writing to the terminal can fail.
                self.forced_stop = _terminate(proc, own_group=not privileged_cmd)
                with contextlib.suppress(OSError):
                    status.clear()
                raise
            finally:
                reader.join(timeout=30)
                pump.close()
                # A leftover process holding the pipe keeps the reader blocked, and closing the pipe
                # would block too, so it is left to the daemon thread.
                if not reader.is_alive():
                    proc.stdout.close()
                self.watch_hit = pump.watch_hit
            status.finish(success=rc == 0)
            if reader.is_alive():
                warn(f"{name}: a leftover process still holds its output; the rest is not logged.")
        took = fmt_duration(time.monotonic() - started)
        if self.verbose:
            if rc == 0:
                ok(f"{label} ({took})")
            else:
                _message(f"Exit {rc}", f"{label} ({took})", "bred")
        elif not status.tty and rc == 0:
            ok(f"{label} ({took})")
        if rc != 0 and check:
            hint = []
            if not self.verbose:
                lines = [line.strip() for line in tail if line.strip()]
                diagnostics = [
                    line for line in lines if ERROR_LINE_RE.search(line) or OOM_RE.search(line)
                ]
                for line in diagnostics[:5] or lines[-5:]:
                    hint.append(line if len(line) <= 240 else line[:120] + " ... " + line[-115:])
            hint.append(f"Full log: {log_path}")
            raise InstallerError(f"{label} failed (exit {rc}) after {took}.", "\n".join(hint))
        return rc


class _Pump:
    """Copies child output to the log (and the terminal in verbose mode) and queues milestones."""

    def __init__(
        self,
        stream: IO[bytes],
        log: IO[str],
        tail: deque[str],
        events: queue.Queue[tuple[str, str]],
        milestones: Sequence[Milestone],
        *,
        name: str,
        echo: bool,
        watch: re.Pattern[str] | None = None,
    ) -> None:
        self.stream, self.log, self.tail, self.events = stream, log, tail, events
        self.name = name
        self.milestones, self.echo, self.watch = milestones, echo, watch
        self.watch_hit = False
        self._lock = threading.Lock()
        self._closed = False

    def close(self) -> None:
        """Stop writing before the caller closes the log; later output is only drained."""
        with self._lock:
            self._closed = True
            self.log.flush()

    def run(self) -> None:
        last = ""
        for raw in iter(self.stream.readline, b""):
            line = raw.decode("utf-8", errors="replace")
            with self._lock:
                if self._closed:
                    continue
                self.log.write(line)
            self.tail.append(line)
            if self.watch is not None and not self.watch_hit and self.watch.search(line):
                self.watch_hit = True
            if self.echo:
                self._echo(line)
                continue
            for pattern, describe in self.milestones:
                match = pattern.match(line)
                if match:
                    text = describe(match)
                    if text != last:
                        self.events.put(("milestone", text))
                        last = text
                    break
            else:
                activity = _activity(self.name, line)
                if activity:
                    self.events.put(activity)

    def _echo(self, line: str) -> None:
        text = line.rstrip("\r\n").rsplit("\r", 1)[-1]
        if ERROR_LINE_RE.search(text):
            text = S(text, "bred")
        elif WARNING_LINE_RE.search(text):
            text = S(text, "yellow")
        elif any(pattern.match(text) for pattern, _ in self.milestones):
            text = S(text, "bold", "bcyan")
        out(" " * GRID_INDENT + text)


def _terminate(proc: subprocess.Popen[bytes], own_group: bool) -> bool:
    """
    Stop a child after Ctrl-C, SIGTERM or SIGHUP; True if its group needed SIGKILL.

    An unprivileged child leads its own session, so its process group gets TERM, then KILL. sudo
    shares the terminal's process group, so Ctrl-C already reached it; it relays SIGTERM, and is
    never SIGKILLed because that would orphan its root child.
    """
    if proc.poll() is not None:
        return False
    if own_group:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(proc.pid, signal.SIGTERM)
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(proc.pid, signal.SIGKILL)
            with contextlib.suppress(subprocess.TimeoutExpired):
                proc.wait(timeout=10)
            return True
        return False
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            proc.terminate()
        with contextlib.suppress(subprocess.TimeoutExpired):
            proc.wait(timeout=10)
    return False


def lto_progress(scratch: str) -> dict[str, tuple[int, int]]:
    """
    GCC's lto-wrapper generates a silent makefile for each parallel link. Its input
    partitions stay in place until make exits. Output files can still be open.
    """
    try:
        files = os.listdir(scratch)
    except OSError:
        return {}
    counts = {}
    for name in files:
        if not name.endswith(".mk"):
            continue
        path = Path(scratch) / name
        if not owned_file(path):
            continue
        try:
            with path.open(encoding="utf-8", errors="replace") as stream:
                first, recipe = stream.readline(4096), stream.readline(65536)
        except OSError:
            continue
        prefix = re.fullmatch(r"(\w+\.ltrans)\d+\.ltrans\.o:", os.path.basename(first.strip()))
        target = re.search(r"'-dumpbase' '(?:\./)?([\w.+-]+)\.ltrans\d+\.ltrans'", recipe)
        if not prefix or not target:
            continue
        objects = [f for f in files if f.startswith(prefix[1]) and f.endswith(".o")]
        outputs = sum(f.endswith(".ltrans.o") for f in objects)
        total = len(objects) - outputs
        if total and outputs <= total:
            counts[target[1]] = outputs, total
    return counts


# GCC's generated Makefile lists the enabled link targets by language index.
# The executable names come from the corresponding Make-lang.in files.
LINK_PROGRAMS = {
    "c": "cc1",
    "c++": "cc1plus",
    "lto1": "lto1",
    "lto2": "lto-dump",
    "fortran": "f951",
    "objc": "cc1obj",
    "obj-c++": "cc1objplus",
    "ada": "gnat1",
    "d": "d21",
    "go": "go1",
    "m2": "cc1gm2",
    "cobol": "cobol1",
    "algol68": "a681",
    "rust": "crab1",
}


def compiler_links(directory: Path) -> set[str]:
    try:
        text = (directory / "Makefile").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return set()
    count = re.search(r"^SERIAL_COUNT\s*=\s*(\d+)$", text, re.MULTILINE)
    indices = re.findall(r"^INDEX\.(\S+)\s*=\s*\d+$", text, re.MULTILINE)
    names = {LINK_PROGRAMS[key] for key in indices if key in LINK_PROGRAMS}
    return names if count and str(len(names)) == count[1] else set()


class _StatusLine:
    """Redraw only the current command. Redirected output keeps timestamped milestones."""

    def __init__(
        self,
        name: str,
        started: float,
        stage_file: Path | None,
        events: queue.Queue[tuple[str, str]],
        *,
        quiet: bool,
        target: str,
        scratch: str | None = None,
        resume_stage: str = "",
        label: str = "",
    ) -> None:
        self.name, self.started = name, started
        self.label = label or name
        self.stage_file, self.events, self.quiet = stage_file, events, quiet
        self.tty = quiet and live_terminal()
        self.scratch = scratch
        self.last_plain = self.stage_started = started
        stages = PROFILE_STAGES if target == "profiledbootstrap" else BOOTSTRAP_STAGES
        self.stages = (*stages, FINAL_STAGE)
        self.resume_stage = resume_stage
        self.stage = ""
        self.completed: dict[str, str] = {}
        self.compiles = self.rows = 0
        # Each stage compiles the compiler, links its programs, then compiles that stage's
        # runtime libraries. The compile counts at the first and the last link divide the three
        # steps, and the previous stage's counts are the reference for the estimates.
        self.link_at: int | None = None
        self.libs_at: int | None = None
        self.prev_compile = self.prev_libs = 0
        self.links: set[str] = set()
        self.linked: set[str] = set()
        self.partials: dict[str, float] = {}
        self.targets: set[str] | None = None
        self.counts: dict[str, int] = {}
        self.detail = ""

    def _change_stage(self, stage: str) -> None:
        # stage_current still names the last bootstrap stage during the final part.
        if stage not in self.stages or stage == self.stage or self.stage == FINAL_STAGE:
            return
        now = time.monotonic()
        if self.stage:
            if self.stages.index(stage) > self.stages.index(self.stage):
                reused = self.stage in self.completed and not self.compiles and not self.linked
                if not reused:
                    self.completed[self.stage] = fmt_duration(now - self.stage_started)
                # Only a stage watched from its first compile to its last is a reference.
                watched = self.stage != self.resume_stage and None not in (
                    self.link_at,
                    self.libs_at,
                )
                self.prev_compile = (self.link_at or 0) if watched else 0
                self.prev_libs = self.compiles - (self.libs_at or 0) if watched else 0
            else:
                # make revisits earlier stages when resuming a bootstrap.
                self.prev_compile = self.prev_libs = 0
                self.completed.clear()
            self.compiles = 0
            self.link_at = self.libs_at = None
            self.links.clear()
            self.linked.clear()
            self.partials.clear()
            self.targets = None
            self.detail = ""
        self.stage, self.stage_started = stage, now
        if self.resume_stage in self.stages:
            for earlier in self.stages[: self.stages.index(self.resume_stage)]:
                self.completed.setdefault(earlier, "Reused")
        if not self.tty:
            report_row(fmt_duration(now - self.started), STAGE_NAMES[stage])

    def _drain(self) -> None:
        while True:
            try:
                kind, text = self.events.get_nowait()
            except queue.Empty:
                break
            text = re.sub(r"[^ -~]", "?", text[:200])
            if kind == "milestone":
                if text.startswith("stage "):
                    key, _, text = text.partition(": ")
                    self._change_stage(key.replace(" ", ""))
                elif (
                    self.stage == self.stages[-2]
                    and text.startswith("configuring ")
                    and "build-machine" not in text
                ):
                    # The top-level Makefile names no stage for what it configures once the
                    # bootstrap is over.
                    self._change_stage(FINAL_STAGE)
                if not self.tty or "FAILED" in text:
                    self.clear()
                    report_row(fmt_duration(time.monotonic() - self.started), text)
                self.detail = text
            elif kind == "compile":
                self.compiles += 1
                self.detail = f"Compiling {text}"
            elif kind == "link":
                if self.link_at is None:
                    self.link_at = self.compiles
                self.links.add(text)
                self.linked.discard(text)
                self.partials.pop(text, None)
            elif kind == "linked":
                self.libs_at = self.compiles
                self.links.discard(text)
                self.linked.add(text)
                self.detail = f"Linked {text}"
            else:
                self.counts[kind] = self.counts.get(kind, 0) + 1
                labels = {
                    "check": "checks",
                    "test": "test scripts",
                    "result": "results",
                    "copy": "entries",
                    "install": "install lines",
                    "package": "updates",
                }
                self.detail = f"{self.counts[kind]:,} {labels[kind]}  {text}"
        if self.stage_file is not None:
            with contextlib.suppress(OSError, UnicodeError):
                self._change_stage(self.stage_file.read_text(encoding="ascii").strip())

    def _link_counts(self, active: set[str]) -> tuple[int, int]:
        resumed = self.stage == self.resume_stage
        if not self.targets and self.stage_file and (active or self.linked or resumed):
            directory = self.stage_file.parent / "gcc"
            self.targets = compiler_links(directory)
            if resumed:
                for name in self.targets - active:
                    program = directory / name
                    if owned_file(program) and os.access(program, os.X_OK):
                        self.linked.add(name)
        if not self.targets or not active.issubset(self.targets):
            return len(self.linked - active), 0
        return len((self.linked & self.targets) - active), len(self.targets)

    def _counted(self, label: str, count: int, reference: int) -> str:
        """A compile step: an estimate against the same step of the previous stage, if any."""
        pct = min(99, count * 100 // reference) if reference else None
        text = f"{count:,} files  {self.detail}".rstrip()
        return progress_row(label, pct, text, estimate=True)

    def _step_rows(
        self, active: set[str], lto: dict[str, tuple[int, int]], spare: int
    ) -> list[str]:
        done, total = self._link_counts(active)
        linking = bool(active) or (bool(self.linked) and done < total)
        if not linking and not self.linked:
            return [
                self._counted("  Compile", self.compiles, self.prev_compile),
                progress_row("  Link", 0, "Pending", state="pending"),
                progress_row("  Libraries", 0, "Pending", state="pending"),
            ]
        # A resumed stage starts counting after its compiler was already built.
        compiled = f"{self.link_at:,} files" if self.link_at else "Done in an earlier run"
        rows = [progress_row("  Compile", 100, compiled)]
        if not linking:
            rows.append(progress_row("  Link", 100, f"{len(self.linked)} programs"))
            count = self.compiles - (self.libs_at or 0)
            return [*rows, self._counted("  Libraries", count, self.prev_libs)]
        if total:
            # GCC removes its temporary files before announcing the finished link.
            for name, (n, size) in lto.items():
                self.partials[name] = n / size
            partial = sum(self.partials.get(name, 0) for name in active)
            pct = min(99, int(100 * (done + partial) / total))
            text = f"{done} of {total} programs"
            rows.append(progress_row("  Link", pct, text, estimate=partial > 0))
        else:
            rows.append(progress_row("  Link", None, f"{done} programs finished"))
        for name in sorted(lto)[: max(0, spare)]:
            n, size = lto[name]
            pct = min(99, n * 100 // size)
            text = f"{n} of {size} parts"
            rows.append(progress_row(f"  {name}", pct, text, estimate=True, state="minor"))
        return [*rows, progress_row("  Libraries", 0, "Pending", state="pending")]

    def _lines(self, success: bool | None = None) -> list[str]:
        now = time.monotonic()
        elapsed = fmt_duration(now - self.started)
        height = shutil.get_terminal_size((100, 24)).lines
        if not self.stage:
            if success is False:
                return [progress_row(self.label, 0, f"{elapsed}  Failed", state="failed")]
            if success:
                return [progress_row(self.label, 100, elapsed)]
            detail = "Linking " + ", ".join(sorted(self.links)) if self.links else self.detail
            if self.compiles:
                detail = f"{self.compiles:,} files  {detail}"
            return [progress_row(self.label, None, f"{elapsed}  {detail}".rstrip())]
        lto = lto_progress(self.scratch) if self.scratch and success is None else {}
        active = self.links.union(lto)
        # A short terminal shows only the running stage, so the redraw never scrolls.
        compact = height < len(self.stages) + 6
        spare = height - 6 - (1 if compact else len(self.stages))
        rows = []
        for i, stage in enumerate(self.stages, 1):
            label = "Final" if stage == FINAL_STAGE else f"Stage {i}"
            name = STAGE_NAMES[stage]
            if stage == self.stage:
                took = fmt_duration(now - self.stage_started)
                if success:
                    rows.append(progress_row(label, 100, f"{took:<7}  {name}"))
                elif success is False:
                    rows.append(
                        progress_row(label, 0, f"{took:<7}  {name}: failed", state="failed")
                    )
                elif stage == FINAL_STAGE:
                    text = f"{took:<7}  {name}  {self.compiles:,} files  {self.detail}".rstrip()
                    rows.append(progress_row(label, None, text))
                else:
                    rows.append(progress_row(label, None, f"{took:<7}  {name}"))
                    rows += self._step_rows(active, lto, spare)
            elif compact and success is None:
                continue
            elif stage in self.completed:
                rows.append(progress_row(label, 100, f"{self.completed[stage]:<7}  {name}"))
            elif success is None:
                skipped = i <= self.stages.index(self.stage)
                text = f"{'Skipped' if skipped else '':<7}  {name}"
                rows.append(progress_row(label, 0, text, state="pending"))
        if success is None:
            rows.append(_cell("Elapsed", "bold") + elapsed)
        return rows[: max(1, height - 1)]

    def tick(self) -> None:
        if not self.quiet:
            return
        self._drain()
        if self.tty:
            self.clear()
            lines = self._lines()
            sys.stdout.write("\n".join(lines))
            sys.stdout.flush()
            self.rows = len(lines)
        elif time.monotonic() - self.last_plain >= 30:
            self.last_plain = time.monotonic()
            elapsed = fmt_duration(self.last_plain - self.started)
            detail = "Linking " + ", ".join(sorted(self.links)) if self.links else self.detail
            count = f"  {self.compiles:,} files" if self.compiles else ""
            where = STAGE_NAMES.get(self.stage, self.label)
            report_row(elapsed, f"{where}  {detail}{count}".strip())

    def finish(self, *, success: bool) -> None:
        if self.quiet:
            self._drain()
            self.clear()
            if self.tty:
                out("\n".join(self._lines(success)))

    def clear(self) -> None:
        if self.rows:
            sys.stdout.write("\r\033[2K" + "\033[1A\r\033[2K" * (self.rows - 1))
            sys.stdout.flush()
            self.rows = 0


# ───────────────────────────────────────────────────────────────────────────── prompts


def interactive() -> bool:
    return sys.stdin.isatty() and sys.stdout.isatty()


def ask(prompt: str, default: str = "") -> str:
    if not interactive():
        raise InstallerError(
            f"Input needed ({prompt.strip()}) but no terminal is attached.",
            "Pass the matching command-line option (see --help).",
        )
    suffix = f" [{S(default, 'bold')}]" if default else ""
    question = f"{_cell('Question', 'bmagenta', 'bold')}{prompt}{suffix}: "
    if visible_len(question) + 3 > min(term_width(), 96):
        _message("Question", prompt, "bmagenta")
        question = _cell("Answer", "bmagenta", "bold") + (f"{suffix.strip()}: " if default else "")
    try:
        answer = input(question).strip()
    except EOFError as exc:
        raise InstallerError("Input closed; cancelled.") from exc
    return answer or default


def confirm(prompt: str, *, default: bool, assume_yes: bool = False) -> bool:
    if assume_yes:
        _message("Question", f"{prompt} {S('yes (--yes)', 'dim')}", "bmagenta")
        return True
    if not interactive():
        raise InstallerError(
            f"Confirmation needed ({prompt}) but no terminal is attached.",
            "Re-run with --yes to accept, or run it in a terminal.",
        )
    choices = "Y/n" if default else "y/N"
    while True:
        answer = ask(f"{prompt} ({choices})").lower()
        if not answer:
            return default
        if answer in ("y", "yes"):
            return True
        if answer in ("n", "no"):
            return False
        warn("Please answer y or n.")


# ───────────────────────────────────────────────────────────────────────────── system facts


def read_os_release(path: Path = Path("/etc/os-release")) -> dict[str, str]:
    data: dict[str, str] = {}
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return data
    for raw in text.splitlines():
        entry = raw.strip()
        if not entry or entry.startswith("#") or "=" not in entry:
            continue
        key, _, value = entry.partition("=")
        try:
            parts = shlex.split(value)
        except ValueError:
            continue
        data[key] = parts[0] if parts else ""
    return data


@dataclass(frozen=True)
class Distro:
    family: str  # a key of PACKAGES
    pretty: str
    native: bool  # the family's own distribution, not a derivative

    @property
    def packages(self) -> FamilyPackages:
        return PACKAGES[self.family]


def check_os(os_release: dict[str, str]) -> Distro:
    """The distribution family from os-release; raises for an unknown system."""
    distro_id = os_release.get("ID", "").lower()
    like = os_release.get("ID_LIKE", "").lower().split()
    pretty = os_release.get("PRETTY_NAME") or distro_id or "unknown"
    for candidate in [distro_id, *like]:
        for family, ids in FAMILY_IDS:
            if candidate in ids:
                distro = Distro(family, pretty, distro_id in NATIVE_IDS)
                if not distro.native:
                    warn(f"{pretty}: using the {family} family's packages (best effort).")
                return distro
    raise InstallerError(
        f"Unsupported operating system: {pretty}.",
        "Supported: Debian, Ubuntu, Fedora, RHEL-compatible systems, openSUSE, Arch Linux and "
        "their derivatives (glibc-based, with apt, dnf, zypper or pacman).",
    )


def read_meminfo() -> dict[str, int]:
    values: dict[str, int] = {}
    try:
        with open("/proc/meminfo", encoding="ascii") as fh:
            for line in fh:
                key, _, rest = line.partition(":")
                parts = rest.split()
                if parts and parts[0].isdigit():
                    values[key] = int(parts[0]) * 1024
    except OSError:
        pass
    return values


def cgroup_memory_limit() -> int | None:
    """Tightest cgroup v2 memory headroom (max - current) on this process's cgroup path."""
    try:
        text = Path("/proc/self/cgroup").read_text(encoding="ascii")
    except OSError:
        return None
    rel = next((ln[3:] for ln in text.splitlines() if ln.startswith("0::")), None)
    if rel is None:
        return None
    best: int | None = None
    path = Path("/sys/fs/cgroup") / rel.lstrip("/")
    root = Path("/sys/fs/cgroup")
    while True:
        try:
            limit = (path / "memory.max").read_text().strip()
            current = int((path / "memory.current").read_text().strip())
            if limit != "max":
                headroom = max(0, int(limit) - current)
                best = headroom if best is None else min(best, headroom)
        except (OSError, ValueError):
            pass
        if path in (root, path.parent):
            return best
        path = path.parent


@dataclass
class Resources:
    cpus: int
    mem_available: int
    jobs: int
    link_serialization: int
    jobs_source: str
    heuristic_jobs: int = 0


def plan_resources(requested_jobs: int | None) -> Resources:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    avail = read_meminfo().get("MemAvailable", 0)
    cg = cgroup_memory_limit()
    if cg is not None:
        avail = min(avail, cg) if avail else cg
    mem_gib = avail // GIB
    heuristic = max(1, min(cpus, mem_gib // MEM_GIB_PER_JOB))
    link = max(1, min(MAX_LINK_SERIALIZATION, mem_gib // MEM_GIB_PER_LINK))
    if requested_jobs is not None:
        return Resources(cpus, avail, requested_jobs, link, "--jobs", heuristic)
    return Resources(cpus, avail, heuristic, link, "heuristic", heuristic)


def free_space(path: Path) -> int:
    probe = path
    while not probe.exists():
        probe = probe.parent
    st = os.statvfs(probe)
    return st.f_bavail * st.f_frsize


def dpkg_installed(packages: Sequence[str]) -> set[str]:
    """Packages whose dpkg status is exactly 'install ok installed' (config-files is not)."""
    result = capture(["dpkg-query", "-W", "-f=${Package}\t${Status}\n", *packages])
    installed: set[str] = set()
    for line in result.stdout.splitlines():
        name, _, status = line.partition("\t")
        if status.strip() == "install ok installed":
            installed.add(name.split(":")[0])
    return installed


RPM_ARCH_RE = re.compile(r"\.(?:i686|x86_64|aarch64|noarch)$")


def installed_packages(family: str, packages: Sequence[str]) -> set[str]:
    """Which of the packages (or capabilities they name) are installed."""
    if not packages:
        return set()
    if family == "debian":
        return dpkg_installed(packages)
    if family in ("fedora", "suse"):
        found: set[str] = set()
        for name in packages:
            # name.arch is queried by name; other names may come from another package (Fedora's
            # zlib-devel is provided by zlib-ng-compat-devel).
            how = [] if RPM_ARCH_RE.search(name) else ["--whatprovides"]
            if capture(["rpm", "-q", "--quiet", *how, name]).returncode == 0:
                found.add(name)
        return found
    if family == "arch":
        # pacman -T prints the dependencies that are not satisfied, provides included.
        result = capture(["pacman", "-T", *packages])
        if result.returncode not in (0, 127):
            return set()
        missing = set(result.stdout.split())
        return {name for name in packages if name not in missing}
    raise InstallerError(f"No package query for the {family} family.")


APT = (
    "env",
    "DEBIAN_FRONTEND=noninteractive",
    "apt",
    "-o",
    "Apt::Cmd::Disable-Script-Warning=true",
)


def package_install_commands(family: str, packages: Sequence[str]) -> list[tuple[str, list[str]]]:
    """(log name, command) steps that install packages non-interactively; run them with sudo."""
    if family == "debian":
        return [("apt-install", [*APT, "install", "-y", "--no-install-recommends", *packages])]
    if family == "fedora":
        dnf = "dnf" if shutil.which("dnf", path=DEFAULT_PATH) else "yum"
        return [(f"{dnf}-install", [dnf, "install", "-y", *packages])]
    if family == "suse":
        zypper = ["zypper", "--non-interactive", "install", "--no-recommends", *packages]
        return [("zypper-install", zypper)]
    if family == "arch":
        # No -y: refreshing the databases without upgrading is a partial upgrade on Arch.
        return [("pacman-install", ["pacman", "-S", "--needed", "--noconfirm", *packages])]
    raise InstallerError(f"No package manager for the {family} family.")


def native_triplet() -> str:
    """
    The host triplet the system gcc reports (x86_64-linux-gnu, x86_64-redhat-linux,
    x86_64-pc-linux-gnu, …), checked against dpkg where it exists.
    """
    env = clean_env()  # built from scratch, so DEB_HOST_* overrides cannot leak in
    machine = capture([HOST_CC, "-dumpmachine"], env=env).stdout.strip()
    if not machine:
        raise InstallerError(
            f"{HOST_CC} -dumpmachine printed nothing.", "Install the C and C++ compilers."
        )
    if shutil.which("dpkg-architecture", path=BUILD_PATH):
        arch = capture(["dpkg-architecture", "-qDEB_HOST_GNU_TYPE"], env=env).stdout.strip()
        if arch and arch != machine:
            raise InstallerError(
                f"Host compiler {HOST_CC} targets '{machine}' but dpkg reports '{arch}'.",
                "Only native builds are supported; check the compiler installation.",
            )
    return machine


@dataclass
class HostToolchain:
    cc: str
    cxx: str
    version: str
    real_cc: str
    make: str
    make_version: str
    ld_version: str
    linker_plugin: bool
    ssp_strong_default: bool
    iconv_header: str
    iconv_shim: str  # include directory that makes the build use glibc's iconv.h, or ''


def binutils_version(ld_version: str) -> tuple[int, int] | None:
    """
    Binutils release from the first line of 'ld --version', e.g.

    'GNU ld (GNU Binutils for Ubuntu) 2.42'                          -> (2, 42)
    'GNU ld version 2.41-37.fc40'                                    -> (2, 41)
    'GNU ld (GNU Binutils; openSUSE Tumbleweed) 2.43.1.20241009-1.1' -> (2, 43)
    'GNU gold (GNU Binutils for Ubuntu 2.42) 1.16'                   -> (2, 42)
    """
    match = (
        re.search(r"\(GNU Binutils[^)]*?\b(\d+)\.(\d+)", ld_version)
        or re.search(r"(?:\)|\bversion)\s+v?(\d+)\.(\d+)", ld_version)
        or re.search(r"\b(\d+)\.(\d+)", ld_version)
    )
    return (int(match.group(1)), int(match.group(2))) if match else None


def host_toolchain(target_major: int, iconv_shim_dir: Path) -> HostToolchain:
    """
    The OS gcc/g++ that build stage 1; later stages use the new GCC.

    INSTALL/build.html recommends GCC for stage 1 of 'make profiledbootstrap'.
    """
    env = clean_env()
    cc, cxx = HOST_CC, HOST_CXX
    for tool in (cc, cxx, HOST_MAKE):
        if not os.access(tool, os.X_OK):
            raise InstallerError(f"{tool} is missing.", "Install the C and C++ compilers and make.")
    cc_ver = capture([cc, "-dumpfullversion"], env=env).stdout.strip()
    cxx_ver = capture([cxx, "-dumpfullversion"], env=env).stdout.strip()
    if not cc_ver or cc_ver != cxx_ver:
        raise InstallerError(
            f"{cc} ({cc_ver or '?'}) and {cxx} ({cxx_ver or '?'}) are not the same release.",
            "Make both commands point at the same gcc version.",
        )
    # INSTALL/prerequisites.html: GCC 15+ needs C++14 to build; earlier releases need C++11.
    std = "c++14" if target_major >= 15 else "c++11"
    probe = capture(
        [cxx, f"-std={std}", "-x", "c++", "-", "-o", os.devnull],
        env=env,
        input_text="#include <memory>\nint main(){auto p=std::unique_ptr<int>(new int(0));"
        "return *p;}\n",
    )
    if probe.returncode != 0:
        raise InstallerError(f"{cxx} cannot build {std} programs:\n{probe.stderr.strip()}")
    ld_help = capture(["ld", "--help"], env=env).stdout
    iconv_header, iconv_shim = glibc_iconv(cc, env, iconv_shim_dir)
    ssp = capture([HOST_CC, "-Q", "--help=common"], env=env).stdout
    return HostToolchain(
        cc=cc,
        cxx=cxx,
        version=cc_ver,
        real_cc=os.path.realpath(cc),
        make=HOST_MAKE,
        make_version=capture([HOST_MAKE, "--version"], env=env).stdout.split("\n")[0],
        ld_version=capture(["ld", "--version"], env=env).stdout.split("\n")[0],
        linker_plugin="-plugin" in ld_help,
        ssp_strong_default=re.search(
            r"^\s*-fstack-protector-strong\s+\[enabled\]", ssp, re.MULTILINE
        )
        is not None,
        iconv_header=iconv_header,
        iconv_shim=iconv_shim,
    )


def check_multilib_headers(packages: Sequence[str], *, dry_run: bool) -> None:
    """
    Fail early if the OS gcc cannot build a 32-bit program.

    The -m32 runtimes need the same 32-bit headers and libraries, so a missing package shows up in
    seconds instead of hours into the bootstrap.
    """
    with tempfile.TemporaryDirectory(prefix="install_gcc-m32.") as tmp:
        res = capture(
            [HOST_CC, "-m32", "-x", "c", "-", "-o", os.path.join(tmp, "a.out")],
            env=clean_env(),
            input_text=MULTILIB_PROBE,
        )
    if res.returncode == 0:
        ok("32-bit (-m32) headers and libraries are usable.")
        return
    detail = (res.stderr.strip().splitlines() or ["no output"])[0]
    message = f"{HOST_CC} -m32 cannot build a test program: {detail}"
    hint = "Install " + " ".join(packages) + ", or drop --multilib."
    if dry_run:
        warn(f"{message} ({hint})")
        return
    raise InstallerError(message, hint)


ICONV_PROBE = "#include <iconv.h>\n#ifdef _LIBICONV_VERSION\ninstall_gcc_gnu_libiconv\n#endif\n"
GLIBC_ICONV_H = "/usr/include/iconv.h"
# Searched like -isystem, ahead of /usr/local/include (GCC manual, "Environment Variables Affecting
# GCC"); the OS gcc and every stage read them.
INCLUDE_PATH_VARS = ("C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH")


def _probe_iconv(cc: str, env: dict[str, str]) -> tuple[str, bool]:
    """The <iconv.h> that cc finds, and whether it is GNU libiconv's."""
    probe = capture([cc, "-E", "-H", "-x", "c", "-"], env=env, input_text=ICONV_PROBE)
    # -H prints each header on stderr; ". " marks one included directly by the input.
    header = next((ln[2:].strip() for ln in probe.stderr.splitlines() if ln.startswith(". ")), "")
    if probe.returncode != 0 or not header:
        raise InstallerError(
            f"{cc} cannot find <iconv.h>.",
            "Install the C library headers (libc6-dev, glibc-devel).",
        )
    return header, "install_gcc_gnu_libiconv" in probe.stdout


def iconv_include_env(shim: str) -> dict[str, str]:
    return {var: shim for var in INCLUDE_PATH_VARS} if shim else {}


def glibc_iconv(cc: str, env: dict[str, str], shim_dir: Path) -> tuple[str, str]:
    """
    (the <iconv.h> every stage compiles against, include directory selecting it or '').

    GCC searches /usr/local/include before /usr/include, so a GNU libiconv installed there would
    replace glibc's iconv for the whole build, and libstdc++.so.6 and the compiler would then need
    libiconv.so.2 at run time (libstdc++ manual, PR libstdc++/93602). A directory holding only a
    link to glibc's header, given to the build alone, puts glibc's first again.
    """
    header, gnu = _probe_iconv(cc, env)
    if not gnu:
        return os.path.realpath(header), ""
    if shim_dir.is_symlink() or (shim_dir.exists() and not shim_dir.is_dir()):
        raise InstallerError(f"{shim_dir} is not a plain directory.")
    shim_dir.mkdir(exist_ok=True)
    link = shim_dir / "iconv.h"
    if link.is_symlink() or link.exists():
        link.unlink()
    link.symlink_to(GLIBC_ICONV_H)
    shimmed, still_gnu = _probe_iconv(cc, {**env, **iconv_include_env(str(shim_dir))})
    if still_gnu or os.path.realpath(shimmed) != GLIBC_ICONV_H:
        raise InstallerError(
            f"{cc} finds GNU libiconv's {header}, and glibc's {GLIBC_ICONV_H} could not be "
            "used in its place.",
            "A GCC built now would need libiconv.so.2 at run time. Check that the C library "
            f"headers provide {GLIBC_ICONV_H}.",
        )
    report_row("iconv", f"Using {GLIBC_ICONV_H} for this build only.")
    return GLIBC_ICONV_H, str(shim_dir)


# ───────────────────────────────────────────────────────────────────────────── release discovery


class InsecureRedirect(urllib.error.URLError):
    """A server tried to move the download off HTTPS."""


class _HttpsOnlyRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: IO[bytes],
        code: int,
        msg: str,
        headers: Any,
        newurl: str,
    ) -> urllib.request.Request | None:
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise InsecureRedirect(f"refusing non-HTTPS redirect to {newurl}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


_OPENER = urllib.request.build_opener(_HttpsOnlyRedirects())


def _open(url: str) -> Any:
    request = urllib.request.Request(url, headers={"User-Agent": user_agent()})
    return _OPENER.open(request, timeout=HTTP_TIMEOUT)


def valid_user_agent(text: str | None) -> str | None:
    text = (text or "").strip()
    return text if USER_AGENT_RE.fullmatch(text) else None


def ua_from_lookup_script() -> str | None:
    """Run `curl -qfsS UA_LOOKUP_URL | bash` as this user; its last line is the User-Agent."""
    if not (shutil.which("curl", path=DEFAULT_PATH) and shutil.which("bash", path=DEFAULT_PATH)):
        return None
    pipeline = 'set -o pipefail; curl -qfsS --connect-timeout 5 --max-time 20 "$1" | bash'
    network = {k: os.environ[k] for k in NETWORK_ENV_VARS if k in os.environ}
    result = capture(
        ["bash", "-c", pipeline, "user_agent_lookup", UA_LOOKUP_URL],
        env=clean_env(network, path=DEFAULT_PATH),
        timeout=60,
    )
    lines = result.stdout.strip().splitlines()
    return valid_user_agent(lines[-1]) if result.returncode == 0 and lines else None


def ua_from_environment() -> str | None:
    return valid_user_agent(os.environ.get("USER_AGENT"))


def ua_from_chrome_api() -> str | None:
    """The lookup script's method without bash or curl: Chrome's stable version from Google."""
    for url in CHROME_VERSION_URLS:
        request = urllib.request.Request(url, headers={"User-Agent": OWN_USER_AGENT})
        try:
            with _OPENER.open(request, timeout=10) as resp:
                body = resp.read(1 << 16).decode("utf-8", errors="replace")
        except (urllib.error.URLError, http.client.HTTPException, OSError, ValueError):
            continue
        match = CHROME_VERSION_RE.search(body)
        if match:
            return CHROME_UA.format(major=match.group(1))
    return None


USER_AGENT_SOURCES: tuple[tuple[str, Callable[[], str | None]], ...] = (
    ("user-agent-lookup.sh", ua_from_lookup_script),
    ("$USER_AGENT", ua_from_environment),
    ("Chrome's release API", ua_from_chrome_api),
)
_user_agent: str | None = None


def user_agent() -> str:
    """The User-Agent for every download, found once per run from USER_AGENT_SOURCES in order."""
    global _user_agent
    if _user_agent is None:
        for source, find in USER_AGENT_SOURCES:
            found = find()
            if found:
                report_row("User-Agent", source)
                break
        else:
            found = OWN_USER_AGENT
            report_row("User-Agent", SCRIPT_NAME)
        _user_agent = found
    return _user_agent


def fetch_text(url: str) -> str:
    last: Exception | None = None
    for attempt in range(1, HTTP_ATTEMPTS + 1):
        try:
            with _open(url) as resp:
                data: bytes = resp.read()
                return data.decode("utf-8", errors="replace")
        except (urllib.error.URLError, http.client.HTTPException, OSError) as exc:
            last = exc
            if attempt < HTTP_ATTEMPTS:
                time.sleep(2 * attempt)
    raise InstallerError(f"Could not fetch {url}: {last}", "Check the network connection.")


def parse_release_index(html: str) -> list[Version]:
    # Relative ("gcc-16.2.0/") or absolute (".../gnu/gcc/gcc-16.2.0/") directory links.
    pattern = r'href="(?:[^"]*/)?gcc-(\d+)\.(\d+)\.(\d+)/"'
    found = {(int(a), int(b), int(c)) for a, b, c in re.findall(pattern, html)}
    return sorted(v for v in found if v[0] >= MIN_MAJOR)


def vstr(version: Version) -> str:
    return ".".join(map(str, version))


def parse_version(text: str) -> Version:
    match = VERSION_RE.match(text.strip())
    if not match:
        raise UsageError(f"'{text}' is not a release number like 16.2.0.")
    a, b, c = (int(x) for x in match.groups())
    return (a, b, c)


def by_major(releases: Sequence[Version]) -> dict[int, list[Version]]:
    grouped: dict[int, list[Version]] = {}
    for v in releases:
        grouped.setdefault(v[0], []).append(v)
    for versions in grouped.values():
        versions.sort()
    return dict(sorted(grouped.items()))


def parse_series(text: str, available: Sequence[int] | None = None) -> list[int]:
    """
    '15', '13,15', '11-13' or 'all' -> sorted series numbers.

    With `available`, each number must be published, 'all' means all of them and a range keeps the
    published ones. Without it, only the syntax and the minimum are checked.
    """
    chosen: set[int] = set()
    items = [t.strip().lower() for t in text.split(",") if t.strip()]
    if not items:
        raise UsageError("No GCC series given.")
    for item in items:
        if item == "all":
            chosen.update(available or ())
            continue
        rng = SERIES_RANGE_RE.match(item)
        if rng:
            low, high = int(rng.group(1)), int(rng.group(2))
            if low > high:
                raise UsageError(f"Series range '{item}' runs backwards.")
            wanted = list(range(low, high + 1))
        elif item.isdigit():
            low = high = int(item)
            wanted = [low]
        else:
            raise UsageError(f"'{item}' is not a series number, a range like 11-13, or all.")
        if low < MIN_MAJOR:
            raise UsageError(f"GCC {low} is older than the oldest supported series, {MIN_MAJOR}.")
        if available is None:
            chosen.update(wanted)
            continue
        published = [m for m in wanted if m in available]
        if not published or (not rng and low not in available):
            raise UsageError(
                f"GCC {item} has no published release.",
                "Available series: " + ", ".join(map(str, available)),
            )
        chosen.update(published)
    return sorted(chosen)


def select_versions(
    releases: Sequence[Version], *, major: str | None, exact: str | None
) -> list[Version]:
    """Select exact releases or the newest release of each requested series, oldest first."""
    grouped = by_major(releases)
    if not grouped:
        raise InstallerError("No GCC releases found on the GNU server.")
    series = parse_series(major, list(grouped)) if major is not None else None
    if exact is not None:
        chosen: list[Version] = []
        for item in (t for t in exact.split(",") if t.strip()):
            wanted = parse_version(item)
            if series is not None and wanted[0] not in series:
                raise UsageError(f"--gcc-version {item.strip()} is not in --major {major}.")
            if wanted not in releases:
                raise UsageError(
                    f"GCC {vstr(wanted)} is not a published stable release.",
                    "Available: " + ", ".join(vstr(v) for v in grouped.get(wanted[0], [])),
                )
            if wanted not in chosen:
                chosen.append(wanted)
        if not chosen:
            raise UsageError("--gcc-version is empty.")
        return sorted(chosen)
    if series is None:
        series = [max(grouped)]
    return [grouped[m][-1] for m in series]


# ───────────────────────────────────────────────────────────────────────────── download & verify


def download(urls: Sequence[str], dest: Path, label: str) -> None:
    """Stream to a unique temporary file beside dest, then rename it into place atomically."""
    last: Exception | None = None
    for url in urls:
        for attempt in range(1, HTTP_ATTEMPTS + 1):
            fd, tmp_name = tempfile.mkstemp(
                prefix=f".{dest.name}.", suffix=".part", dir=dest.parent
            )
            tmp = Path(tmp_name)
            try:
                with os.fdopen(fd, "wb") as fh, _open(url) as resp:
                    total = int(resp.headers.get("Content-Length") or 0)
                    _stream(resp, fh, total, label)
                    fh.flush()
                    os.fsync(fh.fileno())
                    fh_size = fh.tell()
                    if total and fh_size != total:
                        raise OSError(f"short read: {fh.tell()} of {total} bytes")
                # mkstemp creates 0600 files; downloads get the normal umask-based mode.
                os.chmod(tmp, 0o666 & ~_umask())
                os.replace(tmp, dest)
                if live_terminal():
                    out(progress_row("Download", 100, f"{label}  {fmt_bytes(fh_size)}"))
                else:
                    ok(f"{label} downloaded ({fmt_bytes(fh_size)})")
                return
            except (urllib.error.URLError, http.client.HTTPException, OSError, ValueError) as exc:
                last = exc
                tmp.unlink(missing_ok=True)
                if _permanent(exc):
                    # Retrying cannot help after a downgrade redirect or a 4xx answer.
                    info(
                        f"{label}: {urllib.parse.urlsplit(url).netloc} unusable ({exc}); "
                        "trying the next source."
                    )
                    break
                warn(f"{label}: {url} attempt {attempt} failed: {exc}")
                if attempt < HTTP_ATTEMPTS:
                    time.sleep(2 * attempt)
            except BaseException:
                tmp.unlink(missing_ok=True)
                raise
    raise InstallerError(f"Could not download {label}: {last}")


def _umask() -> int:
    mask = os.umask(0)
    os.umask(mask)
    return mask


def _permanent(exc: BaseException) -> bool:
    if isinstance(exc, InsecureRedirect):
        return True
    return isinstance(exc, urllib.error.HTTPError) and 400 <= exc.code < 500


def _stream(resp: Any, fh: IO[bytes], total: int, label: str) -> None:
    done = 0
    next_report = 25
    started = time.monotonic()
    try:
        while True:
            chunk = resp.read(1 << 20)
            if not chunk:
                break
            fh.write(chunk)
            done += len(chunk)
            if live_terminal():
                rate = done / max(time.monotonic() - started, 1e-6)
                detail = f"{label}  {fmt_bytes(done)}  {fmt_bytes(rate)}/s"
                show_progress("Download", done, total, detail)
            elif total and done * 100 >= total * next_report and done < total:
                info(f"{label}  {done * 100 // total}% of {fmt_bytes(total)}")
                next_report = (done * 100 // total // 25 + 1) * 25
    finally:
        clear_progress()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    total = path.stat().st_size
    try:
        with open(path, "rb") as fh:
            for block in iter(lambda: fh.read(1 << 20), b""):
                digest.update(block)
                show_progress("SHA256", fh.tell(), total, fmt_bytes(fh.tell()))
    finally:
        clear_progress()
    return digest.hexdigest()


@dataclass
class Signature:
    signing_key: str
    primary_key: str
    signer: str


def parse_fingerprints(text: str | None) -> dict[str, str]:
    """--trust-key value -> {fingerprint: label}; spaces inside a fingerprint are ignored."""
    keys: dict[str, str] = {}
    for item in (text or "").split(","):
        fpr = re.sub(r"\s+", "", item).upper()
        if not fpr:
            continue
        if not FINGERPRINT_RE.match(fpr):
            raise UsageError(f"--trust-key: '{item.strip()}' is not a 40-hex-digit fingerprint.")
        keys[fpr] = "--trust-key"
    return keys


def parse_validsig(status: str) -> list[tuple[str, str]]:
    """
    (signing key, primary key) fingerprints from gpgv's VALIDSIG status lines.

    Fields after VALIDSIG: fpr, date, timestamp, expiry, version, reserved, pubkey-algo,
    hash-algo, class, primary-key fpr (the last one is absent when it equals the first).
    """
    found: list[tuple[str, str]] = []
    for line in status.splitlines():
        parts = line.split()
        if parts[:2] == ["[GNUPG:]", "VALIDSIG"] and len(parts) > 2:
            fields = [p.upper() for p in parts[2:]]
            found.append((fields[0], fields[9] if len(fields) > 9 else fields[0]))
    return found


def find_gpgv() -> str | None:
    """gpgv, or gpgv2 where only that name is installed (openSUSE Leap)."""
    for name in ("gpgv", "gpgv2"):
        found = shutil.which(name, path=BUILD_PATH)
        if found:
            return found
    return None


def gpgv_verify(
    tarball: Path, sig: Path, keyring: Path, trusted: dict[str, str], gpgv: str = "gpgv"
) -> Signature:
    """
    Verify against a keyring file (gpgv rejects a pipe or fd keyring).

    gpgv trusts every key in the keyring, so the signer (signing subkey or its primary key) must
    also be in `trusted`.
    """
    with tempfile.TemporaryDirectory(prefix="install_gcc-gnupg.") as home:
        os.chmod(home, 0o700)
        result = capture(
            [
                gpgv,
                "--homedir",
                home,
                "--status-fd",
                "1",
                "--keyring",
                str(keyring.resolve()),
                str(sig),
                str(tarball),
            ],
            # The PATH Session.verify() checked, so a gpgv in /usr/local/bin is never used.
            env=clean_env(),
            timeout=300,
        )
    status = result.stdout
    rejected = re.search(
        r"^\[GNUPG:\] (BADSIG|ERRSIG|EXPSIG|EXPKEYSIG|REVKEYSIG)\b", status, re.MULTILINE
    )
    valid = parse_validsig(status)
    if result.returncode != 0 or rejected or "[GNUPG:] GOODSIG" not in status or not valid:
        detail = (result.stderr or status).strip().splitlines()
        raise InstallerError(
            f"GnuPG signature check FAILED for {tarball.name}.",
            "\n".join(detail[-6:]),
        )
    for signing, primary in valid:
        signer = trusted.get(signing) or trusted.get(primary)
        if signer:
            return Signature(signing_key=signing, primary_key=primary, signer=signer)
    primary = valid[0][1]
    raise InstallerError(
        f"{tarball.name} has a valid signature, but from key {primary}, which is not a GCC "
        "release key.",
        f"GCC's release keys are listed on {RELEASE_KEYS_PAGE}. Only if that page lists this "
        f"key, re-run with --trust-key {primary}.",
    )


# ───────────────────────────────────────────────────────────────────────────── filesystem safety


def write_json(path: Path, data: dict[str, Any]) -> None:
    tmp = path.with_name(f".{path.name}.tmp{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def read_json(path: Path) -> dict[str, Any] | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def ensure_plain_dir(path: Path) -> None:
    """Create path (not through a symlink) or confirm it is a real directory."""
    if path.is_symlink():
        raise InstallerError(f"{path} is a symbolic link; refusing to use it.")
    path.mkdir(exist_ok=True)
    if not path.is_dir():
        raise InstallerError(f"{path} exists and is not a directory.")


def ensure_private_dir(path: Path) -> Path:
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    st = path.lstat()
    if not stat.S_ISDIR(st.st_mode):
        raise InstallerError(f"{path} is not a plain directory.")
    if st.st_uid != os.geteuid() or st.st_mode & 0o022:
        raise InstallerError(
            f"{path} must belong to you and cannot be writable by other users.",
            "Choose a private directory with --work-dir DIR.",
        )
    return path


def owned_file(path: Path) -> bool:
    try:
        st = path.lstat()
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and st.st_size > 0


def find_existing_file(name: str, places: Sequence[Path]) -> Path | None:
    candidates = [*(d / name for d in places), Path("/tmp") / name]
    candidates.extend(sorted(Path("/tmp").glob(f"*/{name}")))
    for path in dict.fromkeys(candidates):
        if not path.parent.is_symlink() and owned_file(path):
            return path
    return None


def remove_owned_tree(path: Path, container: Path, marker: str) -> None:
    """Delete a directory this installer created (directly inside container and carrying marker)."""
    if path.is_symlink() or not path.is_dir():
        raise InstallerError(f"{path} is not a plain directory; refusing to delete it.")
    if path.resolve().parent != container.resolve():
        raise InstallerError(f"{path} is outside {container}; refusing to delete it.")
    if marker and not (path / marker).is_file():
        raise InstallerError(
            f"{path} was not created by this installer (no {marker}); refusing to delete it.",
            "Remove it yourself if it is not needed.",
        )
    shutil.rmtree(path)


def privileged_rmtree(path: Path) -> None:
    cmd = privileged(["rm", "-rf", "--one-file-system", "--", str(path)])
    if subprocess.run(cmd, check=False).returncode != 0:
        raise InstallerError(f"Could not delete {path}.")


@final
class DirLock:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.fh: IO[str] | None = None

    def __enter__(self) -> DirLock:
        self.fh = open(self.path, "a+", encoding="utf-8")
        try:
            fcntl.flock(self.fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            self.fh.close()
            if exc.errno in (errno.EAGAIN, errno.EACCES):
                raise InstallerError(
                    f"Another {SCRIPT_NAME} run is using {self.path.parent}.",
                    "Wait for it to finish.",
                ) from None
            raise
        return self

    def __exit__(self, *_: object) -> None:
        if self.fh is not None:
            fcntl.flock(self.fh.fileno(), fcntl.LOCK_UN)
            self.fh.close()


def check_tar_members(tarball: Path, root: str) -> int:
    """Every member must live under root/ and no link may point outside it."""
    count = 0
    try:
        total = tarball.stat().st_size
        with tarball.open("rb") as raw, tarfile.open(fileobj=raw, mode="r:xz") as tar:
            for member in tar:
                count += 1
                if count % 256 == 1:
                    show_progress("Checking", raw.tell(), total, f"{count:,} archive entries")
                name = member.name.rstrip("/")
                parts = Path(name).parts
                if name.startswith("/") or ".." in parts or not parts or parts[0] != root:
                    raise InstallerError(
                        f"Unsafe archive member '{member.name}' in {tarball.name}."
                    )
                if member.isdev() or member.isfifo():
                    raise InstallerError(f"Unexpected device member '{member.name}'.")
                if member.issym() or member.islnk():
                    target = member.linkname
                    if member.issym():
                        target = os.path.normpath(os.path.join(os.path.dirname(name), target))
                    tparts = Path(target).parts
                    if target.startswith("/") or ".." in tparts or not tparts or tparts[0] != root:
                        raise InstallerError(
                            f"Archive link '{member.name}' -> '{member.linkname}' escapes {root}/."
                        )
    except (tarfile.TarError, EOFError, OSError) as exc:
        raise InstallerError(f"{tarball.name} is not a readable .tar.xz archive: {exc}") from exc
    finally:
        clear_progress()
    if count == 0:
        raise InstallerError(f"{tarball.name} is empty.")
    return count


def _unpack(tarball: Path, staging: Path) -> None:
    # tar and its xz child share this file offset, so measuring input needs no second scan.
    total = tarball.stat().st_size
    deadline = time.monotonic() + 3600
    with (
        tarball.open("rb") as raw,
        subprocess.Popen(
            ["tar", "-xJf", "-", "-C", str(staging), "--no-same-owner"],
            env=clean_env(),
            stdin=raw,
            stderr=subprocess.PIPE,
            start_new_session=True,
        ) as proc,
    ):
        try:
            while True:
                show_progress("Extracting", raw.tell(), total, fmt_bytes(raw.tell()))
                try:
                    _, errors = proc.communicate(timeout=0.25)
                    break
                except subprocess.TimeoutExpired:
                    if time.monotonic() >= deadline:
                        raise InstallerError("tar timed out after one hour.") from None
        finally:
            if proc.poll() is None:
                _terminate(proc, own_group=True)
            clear_progress()
        if proc.returncode:
            raise InstallerError("tar failed: " + errors.decode("utf-8", "replace").strip()[-2000:])


def extract_source(tarball: Path, installer: Path, version: str, digest: str) -> Path:
    src = installer / f"gcc-{version}"
    if src.exists() or src.is_symlink():
        marker = read_json(src / SOURCE_MARKER) if src.is_dir() and not src.is_symlink() else None
        if marker and marker.get("tarball_sha256") == digest and marker.get("version") == version:
            ok(f"Reusing verified extraction {src}")
            return src
        raise InstallerError(
            f"{src} exists but does not match the verified tarball.",
            f"Delete it (rm -rf '{src}') and run again.",
        )
    for stale in installer.glob(".extract-*"):
        if stale.is_dir() and not stale.is_symlink():
            shutil.rmtree(stale)
    if not live_terminal():
        info("Checking archive members")
    count = check_tar_members(tarball, f"gcc-{version}")
    staging = Path(tempfile.mkdtemp(prefix=".extract-", dir=installer))
    try:
        if not live_terminal():
            info(f"Extracting {count:,} entries")
        _unpack(tarball, staging)
        tree = staging / f"gcc-{version}"
        base_ver = (tree / "gcc" / "BASE-VER").read_text(encoding="ascii").strip()
        if base_ver != version:
            raise InstallerError(f"Archive gcc/BASE-VER says {base_ver}, expected {version}.")
        write_json(tree / SOURCE_MARKER, {"version": version, "tarball_sha256": digest})
        os.rename(tree, src)
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    if live_terminal():
        out(progress_row("Extracted", 100, f"{count:,} entries"))
    report_row("Source", str(src))
    return src


# ───────────────────────────────────────────────────────────────────────────── configure options


def ac_user_opts(configure: Path) -> set[str]:
    """The exact option variables an autoconf configure script accepts."""
    try:
        text = configure.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return set()
    match = re.search(r"^ac_user_opts='\n(.*?)'", text, re.MULTILINE | re.DOTALL)
    return set(match.group(1).split()) if match else set()


def config_gcc_list(src: Path, variable: str) -> set[str]:
    try:
        text = (src / "gcc" / "config.gcc").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return set()
    match = re.search(rf'^{variable}="(.*?)"', text, re.MULTILINE | re.DOTALL)
    return set(match.group(1).replace("\\\n", " ").split()) if match else set()


def resolve_languages(requested: str, src: Path | None) -> list[str]:
    names = [n.strip().lower() for n in requested.split(",") if n.strip()]
    if not names:
        raise UsageError("--languages is empty.")
    languages: list[str] = []
    for name in names:
        if name == "lto":
            continue  # INSTALL/configure.html: built by default via --enable-lto
        if name in ("all", "jit"):
            raise UsageError(f"--languages {name} is not supported by this installer.")
        if name not in LANGUAGE_DIRS:
            raise UsageError(
                f"Unknown language '{name}'.",
                "Choose from: " + ", ".join(LANGUAGE_DIRS),
            )
        if name not in languages:
            languages.append(name)
    for required in ("c++", "c"):
        if required not in languages:
            languages.insert(0, required)
    order = list(LANGUAGE_DIRS)
    languages.sort(key=order.index)
    if src is not None:
        missing = [n for n in languages if not (src / "gcc" / LANGUAGE_DIRS[n]).is_dir()]
        if missing:
            raise UsageError(f"This GCC release has no front end for: {', '.join(missing)}.")
    for name in languages:
        tool = LANGUAGE_PREREQS.get(name)
        if tool and shutil.which(tool, path=DEFAULT_PATH) is None:
            raise UsageError(
                f"Building {name} needs an existing '{tool}' (INSTALL/prerequisites.html).",
                f"Install it first or drop {name} from --languages.",
            )
    return languages


@dataclass
class BuildPlan:
    version: str
    triplet: str
    prefix: Path
    languages: list[str]
    configure_args: list[str]
    make_target: str
    make_vars: list[str]
    jobs: int
    notes: list[str] = field(default_factory=list)


def build_plan(
    *,
    src: Path,
    version: Version,
    triplet: str,
    prefix: Path,
    languages: list[str],
    toolchain: HostToolchain,
    resources: Resources,
    portable: bool,
    pgo: bool,
    quick: bool = False,
    multilib: bool = False,
    multiarch: bool = True,
    isl: bool = True,
) -> BuildPlan:
    gcc_opts = ac_user_opts(src / "gcc" / "configure")
    lib_opts = ac_user_opts(src / "libstdc++-v3" / "configure")
    notes: list[str] = []
    x86_64 = triplet.startswith("x86_64-")
    if multilib and not x86_64:
        raise UsageError(f"--multilib is only supported on x86_64, not on {triplet}.")
    args = [
        f"--build={triplet}",
        f"--host={triplet}",
        f"--target={triplet}",
        f"--prefix={prefix}",
        f"--enable-languages={','.join(languages)}",
        "--enable-shared",
        "--enable-lto",
        "--enable-plugin",
        # INSTALL/configure.html: without --with-multilib-list, x86-64 Linux builds the 32-bit
        # and 64-bit run-time libraries.
        "--enable-multilib" if multilib else "--disable-multilib",
        "--enable-checking=release",
        "--disable-werror",
        "--enable-threads=posix",
        "--enable-__cxa_atexit",
        "--enable-clocale=gnu",
        "--enable-gnu-unique-object",
        "--enable-linker-build-id",
        "--with-linker-hash-style=gnu",
        "--with-system-zlib",
    ]
    # Debian's library layout (/usr/lib/x86_64-linux-gnu); other distributions use lib64/lib.
    if multiarch:
        args.append("--enable-multiarch")
    if not isl:
        args.append("--without-isl")
        notes.append(
            f"No ISL ({ISL_HEADER} is missing): the Graphite loop optimizations are left out."
        )
    if "enable_default_pie" in gcc_opts:
        args.append("--enable-default-pie")
    if "enable_default_ssp" in gcc_opts and toolchain.ssp_strong_default:
        args.append("--enable-default-ssp")
        notes.append("--enable-default-ssp: the distro compiler enables -fstack-protector-strong.")
    if "enable_libstdcxx_backtrace" in lib_opts:
        args.append("--enable-libstdcxx-backtrace")
    if "enable_link_serialization" in gcc_opts:
        args.append(f"--enable-link-serialization={resources.link_serialization}")
    if multilib:
        notes.append("--multilib: 32-bit (-m32) runtime libraries are built alongside 64-bit.")

    make_vars: list[str] = []
    build_config: list[str] = []
    binutils = binutils_version(toolchain.ld_version)
    if quick:
        # INSTALL/build.html: --disable-bootstrap turns off the 3-stage bootstrap, so the OS
        # compiler builds GCC once and the bootstrap-only BUILD_CONFIG files do not apply.
        args.append("--disable-bootstrap")
        notes.append(
            "--quick: the OS compiler builds GCC once (--disable-bootstrap, 'make all'). GCC "
            "itself gets no profile-guided or link-time optimization and is not rebuilt by itself."
        )
    elif binutils is None or binutils < MIN_LTO_BINUTILS:
        found = (
            "an unknown binutils" if binutils is None else f"binutils {binutils[0]}.{binutils[1]}"
        )
        notes.append(
            f"No LTO bootstrap: the linker is {found}; INSTALL/prerequisites.html requires "
            "binutils 2.35 or newer for it."
        )
    elif (src / "config" / "bootstrap-lto.mk").is_file() and toolchain.linker_plugin:
        build_config.append("bootstrap-lto")
    elif (src / "config" / "bootstrap-lto-noplugin.mk").is_file():
        build_config.append("bootstrap-lto-noplugin")
        notes.append("The linker has no plugin support: using bootstrap-lto-noplugin.")
    if portable:
        if x86_64:
            args.append("--with-tune=generic")
        notes.append("--portable: no -march=native for GCC itself or for generated code.")
    elif x86_64:
        if "native" not in config_gcc_list(src, "x86_64_archs"):
            raise InstallerError(
                f"GCC {vstr(version)} does not accept --with-arch=native on x86_64.",
                "Use --portable.",
            )
        args += ["--with-arch=native", "--with-tune=native"]
        # Both settings tune stage 2 and later, which a --quick build does not have.
        if not quick:
            if (src / "config" / "bootstrap-native.mk").is_file():
                build_config.append("bootstrap-native")
            else:
                # INSTALL/build.html: stage2+ compiler flags go into BOOT_CFLAGS (default -g -O2).
                make_vars.append("BOOT_CFLAGS=-g -O2 -march=native -mtune=native")
    else:
        notes.append(f"No CPU-specific tuning on {triplet}: only x86_64 tuning is validated.")
    if build_config:
        args.append(f"--with-build-config={' '.join(build_config)}")
    return BuildPlan(
        version=vstr(version),
        triplet=triplet,
        prefix=prefix,
        languages=languages,
        configure_args=args,
        make_target="all" if quick else "profiledbootstrap" if pgo else "bootstrap",
        make_vars=make_vars,
        jobs=resources.jobs,
        notes=notes,
    )


# ───────────────────────────────────────────────────────────────────────────── install & verify


def prefix_state(prefix: Path) -> dict[str, Any] | None:
    return read_json(prefix / STATE_FILE)


def privileged_write(path: Path, content: str, scratch: Path) -> None:
    fd, tmp = tempfile.mkstemp(prefix=".install_gcc.", dir=scratch)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(content)
    try:
        cmd = ["install", "-D", "-m", "0644", tmp, str(path)]
        result = subprocess.run(privileged(cmd), check=False)
        if result.returncode != 0:
            raise InstallerError(f"Could not write {path}.")
    finally:
        os.unlink(tmp)


def claim_prefix(prefix: Path) -> None:
    """Create the prefix; fails if it exists, so two runs never share one."""
    parent = prefix.parent
    mkdir_parent = privileged(["mkdir", "-p", "--", str(parent)])
    if not parent.is_dir() and subprocess.run(mkdir_parent, check=False).returncode:
        raise InstallerError(f"Could not create {parent}.")
    result = subprocess.run(privileged(["mkdir", "-m", "0755", "--", str(prefix)]), check=False)
    if result.returncode != 0:
        raise InstallerError(f"Could not create {prefix} (does it already exist?).")


def runpath_specs(builtin: str, libdir: str, libdir32: str = "") -> str:
    """
    The built-in specs plus a RUNPATH on every dynamic link (not -static/-static-pie).

    A specs file in the install directory replaces the built-in specs: set_up_specs() in gcc/gcc.cc
    then skips init_spec(), losing EXTRA_SPECS such as x86's cc1_cpu, which resolves -march=native.
    So the file starts from 'gcc -dumpspecs' (GCC FAQ, #rpath) and ends with a "*link:" entry whose
    leading '+' appends to the dumped link spec (set_spec()).

    With multilib, -m32 links get the 32-bit library directory. The loader skips libraries of the
    wrong ELF class, so a 64-bit RUNPATH alone would let 32-bit programs fall back to an older
    system libstdc++.
    """
    if libdir32:
        dirs = f"%{{m32:-rpath={libdir32}}}%{{!m32:-rpath={libdir}}}"
    else:
        dirs = f"-rpath={libdir}"
    rpath = f"*link:\n+ %{{!static:%{{!static-pie:{dirs} --enable-new-dtags}}}}\n\n"
    return builtin.rstrip("\n") + "\n\n" + rpath


def runtime_libdir(gcc: str, prefix: Path, flags: Sequence[str] = ()) -> str:
    """The directory holding libgcc_s.so.1 for this multilib; must be inside prefix."""
    found = capture([gcc, *flags, "-print-file-name=libgcc_s.so.1"], env=clean_env())
    libgcc_s = found.stdout.strip()
    libdir = os.path.dirname(os.path.realpath(libgcc_s)) if os.path.isabs(libgcc_s) else ""
    label = " ".join([*flags, "libgcc_s.so.1"])
    if not libdir or not Path(libdir).is_relative_to(prefix.resolve()):
        raise InstallerError(f"{label} resolved to '{libgcc_s}', outside {prefix}.")
    if not SAFE_PATH_RE.match(libdir):
        raise InstallerError(f"Library path {libdir} contains characters unsafe in GCC specs.")
    return libdir


def install_specs(prefix: Path, scratch: Path, multilib: bool = False) -> tuple[Path, str, str]:
    """Write the RUNPATH specs file; returns (specs, 64-bit libdir, 32-bit libdir or '')."""
    gcc = str(prefix / "bin" / "gcc")
    env = clean_env()
    real_prefix = prefix.resolve()
    libdir = runtime_libdir(gcc, prefix)
    libdir32 = runtime_libdir(gcc, prefix, ["-m32"]) if multilib else ""
    if libdir32 == libdir:
        raise InstallerError(f"The 32-bit and 64-bit runtime libraries both resolve to {libdir}.")
    search = capture([gcc, "-print-search-dirs"], env=env).stdout
    match = re.search(r"^install: (.+)$", search, re.MULTILINE)
    if not match:
        raise InstallerError("Could not find the compiler's install directory.")
    specs = Path(match.group(1).strip()) / "specs"
    if not specs.resolve().is_relative_to(real_prefix):
        raise InstallerError(f"Specs location {specs} is outside {prefix}.")
    if specs.exists():
        raise InstallerError(f"{specs} already exists; refusing to overwrite it.")
    # Dumped while no specs file exists, so these are the built-in specs.
    builtin = capture([gcc, "-dumpspecs"], env=env)
    if builtin.returncode != 0 or "*link:" not in builtin.stdout:
        raise InstallerError(f"'{gcc} -dumpspecs' did not print the built-in specs.")
    privileged_write(specs, runpath_specs(builtin.stdout, libdir, libdir32), scratch)
    reading = capture([gcc, "-v"], env=env).stderr
    if f"Reading specs from {specs}" not in reading:
        raise InstallerError(f"{gcc} does not read the new specs file {specs}.")
    return specs, libdir, libdir32


@dataclass
class Check:
    name: str
    passed: bool
    detail: str = ""


SMOKE_SOURCES = {
    "hello.c": '#include <stdio.h>\nint main(void){puts("c-ok");return 0;}\n',
    "hello.cc": (
        "#include <filesystem>\n#include <iostream>\n#include <stdexcept>\n#include <string>\n"
        "#include <thread>\n#include <vector>\n"
        "int main(){std::vector<std::thread> t;int v[4]={0,0,0,0};\n"
        " for(int i=0;i<4;++i)t.emplace_back([&v,i]{v[i]=i+1;});\n"
        " for(auto&x:t)x.join();\n"
        ' try{throw std::runtime_error("x");}catch(const std::exception&e){}\n'
        ' std::cout<<"cxx-ok "<<(v[0]+v[1]+v[2]+v[3])<<" "\n'
        '  <<std::filesystem::path("/a/b").filename().string()<<std::endl;}\n'
    ),
    "hello.f90": 'program hello\n  print "(a)", "fortran-ok"\nend program hello\n',
    "hello.m": (
        "#include <objc/runtime.h>\n#include <stdio.h>\n"
        "@interface G { Class isa; } + (int) answer; @end\n"
        "@implementation G + (int) answer { return 42; } @end\n"
        'int main(void){ printf("objc-ok %d\\n", [G answer]); return 0; }\n'
    ),
    "omp.c": (
        "#include <omp.h>\n#include <stdio.h>\n"
        "int main(void){long s=0;\n#pragma omp parallel for reduction(+:s)\n"
        ' for(int i=1;i<=1000;++i)s+=i;printf("omp-ok %ld\\n",s);return 0;}\n'
    ),
    "lto_a.c": "int twice(int x);\nint main(void){return twice(21)==42?0:1;}\n",
    "lto_b.c": "int twice(int x){return 2*x;}\n",
    "lib.cc": '#include <string>\nstd::string greet(){return std::string("shared-ok");}\n',
    "uselib.cc": "#include <iostream>\n#include <string>\nstd::string greet();\n"
    "int main(){std::cout<<greet()<<std::endl;}\n",
}

RUNTIME_LIBS = (
    "libstdc++",
    "libgcc_s",
    "libgfortran",
    "libquadmath",
    "libgomp",
    "libobjc",
    "libatomic",
    "libitm",
)


OS_LIBRARY_DIRS = ("/lib/", "/lib32/", "/lib64/", "/usr/lib/", "/usr/lib32/", "/usr/lib64/")


def foreign_libraries(prefix: Path, libdirs: Sequence[str]) -> list[str]:
    """
    Shared libraries the installed programs and runtimes load from outside the OS library
    directories and this GCC (such as a hand-built one in /usr/local/lib).
    """
    real = prefix.resolve()
    home = f"{real}/"
    found: list[str] = []
    for root in (real / "bin", real / "libexec", *(Path(d) for d in libdirs if d)):
        for path in sorted(root.rglob("*") if root.is_dir() else ()):
            if path.is_symlink() or not path.is_file():
                continue
            with path.open("rb") as handle:
                if handle.read(4) != b"\x7fELF":
                    continue
            ldd = capture(["ldd", str(path)], env=clean_env()).stdout
            for m in re.finditer(r"^\s*(\S+) => (/\S+)", ldd, re.MULTILINE):
                if not os.path.realpath(m.group(2)).startswith((home, *OS_LIBRARY_DIRS)):
                    found.append(f"{path.relative_to(real)}: {m.group(1)} => {m.group(2)}")
    return found


def smoke_test(
    prefix: Path,
    libdir: str,
    languages: Sequence[str],
    work: Path,
    libdir32: str = "",
    *,
    graphite: bool = True,
) -> list[Check]:
    bindir = prefix / "bin"
    env = clean_env(path=f"{bindir}:{BUILD_PATH}")
    checks: list[Check] = []
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    for name, text in SMOKE_SOURCES.items():
        (work / name).write_text(text, encoding="utf-8")

    total = 12 + ("fortran" in languages) + ("objc" in languages) + graphite + 3 * bool(libdir32)

    def add(name: str, passed: bool, detail: str = "") -> None:
        checks.append(Check(name, passed, detail))
        show_progress("Verifying", len(checks), total, f"{len(checks)}/{total}  {name}")

    def step(name: str, cmds: Sequence[Sequence[str]], expect: str = "") -> None:
        show_progress("Verifying", len(checks), total, f"{len(checks)}/{total}  {name}")
        output = ""
        for cmd in cmds:
            res = capture(cmd, env=env, cwd=work, timeout=600)
            output = res.stdout + res.stderr
            if res.returncode != 0:
                # The first lines carry the error; later ones are often long notes.
                head = [line[:240] for line in output.strip().splitlines()[:8]]
                add(name, False, "\n".join([f"$ {shlex.join(cmd)}", *head]))
                return
        if expect and expect not in output:
            add(name, False, f"expected '{expect}', got: {output.strip()[-300:]}")
            return
        add(name, True, expect)

    gcc, gxx = str(bindir / "gcc"), str(bindir / "g++")
    step("C compile and run", [[gcc, "-O2", "hello.c", "-o", "c.out"], ["./c.out"]], "c-ok")
    step(
        "C++17 threads, exceptions, <filesystem>",
        [[gxx, "-std=c++17", "-O2", "-pthread", "hello.cc", "-o", "cxx.out"], ["./cxx.out"]],
        "cxx-ok 10 b",
    )
    if "fortran" in languages:
        step(
            "Fortran compile and run",
            [[str(bindir / "gfortran"), "hello.f90", "-o", "f.out"], ["./f.out"]],
            "fortran-ok",
        )
    if "objc" in languages:
        step(
            "Objective-C compile and run",
            [[gcc, "hello.m", "-lobjc", "-o", "m.out"], ["./m.out"]],
            "objc-ok 42",
        )
    step("OpenMP", [[gcc, "-fopenmp", "-O2", "omp.c", "-o", "omp.out"], ["./omp.out"]], "500500")
    step(
        "LTO through a gcc-ar archive",
        [
            [gcc, "-flto", "-O2", "-c", "lto_a.c", "lto_b.c"],
            [str(bindir / "gcc-ar"), "rcs", "libtwice.a", "lto_b.o"],
            [gcc, "-flto", "-O2", "lto_a.o", "-L.", "-ltwice", "-o", "lto.out"],
            ["./lto.out"],
        ],
    )
    step(
        "C++ shared library",
        [
            [gxx, "-fPIC", "-shared", "lib.cc", "-o", "libgreet.so"],
            [gxx, "uselib.cc", "-L.", "-lgreet", "-Wl,-rpath,$ORIGIN", "-o", "uselib.out"],
            ["./uselib.out"],
        ],
        "shared-ok",
    )
    step(
        "Static libstdc++/libgcc",
        [
            [gxx, "-static-libstdc++", "-static-libgcc", "hello.cc", "-pthread", "-o", "st.out"],
            ["./st.out"],
        ],
        "cxx-ok",
    )
    step(
        "Relocatable link (-r)",
        [[gcc, "-c", "lto_b.c", "-o", "r1.o"], [gcc, "-r", "r1.o", "-o", "r.o"]],
    )
    # Without ISL, gcc/toplev.cc rejects the Graphite options with a "sorry" error.
    if graphite:
        step(
            "Graphite loop optimizer (ISL)",
            [[gcc, "-O2", "-floop-nest-optimize", "-c", "lto_b.c", "-o", "graphite.o"]],
        )
    if libdir32:
        step(
            "32-bit C and C++ build (-m32)",
            [
                [gcc, "-m32", "-O2", "hello.c", "-o", "c32.out"],
                [gxx, "-m32", "-std=c++17", "-O2", "-pthread", "hello.cc", "-o", "cxx32.out"],
            ],
        )
        if (work / "cxx32.out").exists():
            res = capture(["./cxx32.out"], env=env, cwd=work, timeout=600)
            ran = res.returncode == 0 and "cxx-ok 10 b" in res.stdout
            if res.returncode == 126 and "Exec format error" in res.stderr:
                add("32-bit C++ program runs", True, "not run: this kernel cannot run it")
            else:
                output = "cxx-ok 10 b" if ran else (res.stdout + res.stderr).strip()[-300:]
                add("32-bit C++ program runs", ran, output)
        else:
            total -= 1

    def runpath_check(name: str, binary: str, expected: str) -> None:
        if not (work / binary).exists():
            add(name, False, f"not checked: {binary} was not built")
            return
        elf = capture(["readelf", "-d", str(work / binary)], env=env).stdout
        found = re.search(r"\((?:RUNPATH|RPATH)\)\s+Library r(?:un)?path: \[(.*?)\]", elf)
        dirs = found.group(1) if found else ""
        add(name, expected in dirs.split(":"), dirs or "no RUNPATH")

    if (work / "cxx.out").exists():
        elf = capture(["readelf", "-h", str(work / "cxx.out")], env=env).stdout
        elf_type = re.search(r"^\s*Type:\s+(\S+)", elf, re.MULTILINE)
        kind = elf_type.group(1) if elf_type else "unknown"
        add("Default PIE executable", "DYN (" in elf, f"ELF type {kind}")
    else:
        add("Default PIE executable", False, "not checked: cxx.out was not built")
    runpath_check("RUNPATH points at this GCC", "cxx.out", libdir)
    if libdir32:
        runpath_check("32-bit RUNPATH points at this GCC's 32-bit libraries", "cxx32.out", libdir32)
    binaries = [(b, libdir) for b in ("c.out", "cxx.out", "omp.out", "uselib.out")]
    binaries += [("f.out", libdir)] if "fortran" in languages else []
    binaries += [("m.out", libdir)] if "objc" in languages else []
    binaries += [(b, libdir32) for b in ("c32.out", "cxx32.out")] if libdir32 else []
    stray: list[str] = []
    seen: set[str] = set()
    for binary, expected_dir in binaries:
        if not (work / binary).exists():
            continue
        ldd = capture(["ldd", str(work / binary)], env=clean_env()).stdout
        for line in ldd.splitlines():
            m = re.match(r"\s*(\S+) => (\S+)", line)
            if not m or not m.group(1).startswith(RUNTIME_LIBS):
                continue
            seen.add(m.group(1))
            if not os.path.realpath(m.group(2)).startswith(expected_dir + "/"):
                stray.append(f"{binary}: {m.group(1)} => {m.group(2)}")
    loaded = ", ".join(sorted(seen)) or "not checked: no test program was built"
    add(
        "GCC runtimes load from this installation",
        not stray and bool(seen),
        "; ".join(stray) or loaded,
    )
    show_progress("Verifying", len(checks), total, "Checking installed libraries")
    foreign = foreign_libraries(prefix, [libdir, libdir32])
    more = f" (+{len(foreign) - 4} more)" if len(foreign) > 4 else ""
    add(
        "Installed programs load only OS and GCC libraries",
        not foreign,
        "; ".join(foreign[:4]) + more,
    )
    version_text = capture([gcc, "-v"], env=env).stderr
    zstd = re.search(r"Supported LTO compression algorithms: (.*)", version_text)
    algorithms = zstd.group(1) if zstd else ""
    add("LTO zstd compression", "zstd" in algorithms.split(), algorithms or "not reported")
    return checks


@dataclass
class TestSummary:
    ran: bool
    counts: dict[str, int]
    per_suite: dict[str, dict[str, int]]


SUM_KEYS = (
    "expected passes",
    "unexpected failures",
    "unexpected successes",
    "expected failures",
    "unresolved testcases",
    "unsupported tests",
    "untested testcases",
)


def parse_test_summaries(build: Path) -> TestSummary:
    per_suite: dict[str, dict[str, int]] = {}
    for sum_file in sorted(build.rglob("*.sum")):
        try:
            text = sum_file.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        counts: dict[str, int] = {}
        for key in SUM_KEYS:
            match = re.search(rf"^# of {key}\s+(\d+)", text, re.MULTILINE)
            if match:
                counts[key] = int(match.group(1))
        if counts:
            per_suite[str(sum_file.relative_to(build))] = counts
    total: dict[str, int] = {}
    for counts in per_suite.values():
        for key, value in counts.items():
            total[key] = total.get(key, 0) + value
    return TestSummary(ran=bool(per_suite), counts=total, per_suite=per_suite)


# ───────────────────────────────────────────────────────────────────────────── default compiler


@dataclass
class Candidate:
    version: str
    gcc: str
    tools: dict[str, str]
    origin: str
    machine: str

    @property
    def complete(self) -> bool:
        return "g++" in self.tools

    @property
    def priority(self) -> int:
        a, b, c = parse_version(self.version)
        return a * 10000 + b * 100 + c


def discover_candidates(extra_roots: Sequence[str] = ()) -> list[Candidate]:
    """Every native GCC on this computer, found read-only."""
    env = clean_env()
    host_machine = capture([HOST_CC, "-dumpmachine"], env=env).stdout.strip()
    found: dict[str, Candidate] = {}
    tool_list = sorted({src for _, src in ALT_SLAVES} | {"gcc"})

    def consider(gcc: str, suffix: str, origin: str) -> None:
        real = os.path.realpath(gcc)
        if not os.path.isfile(gcc) or not os.access(gcc, os.X_OK):
            return
        bindir = os.path.dirname(gcc)
        paths = {t: os.path.join(bindir, t + suffix) for t in tool_list}
        tools = {t: p for t, p in paths.items() if os.path.isfile(p) and os.access(p, os.X_OK)}
        if real in found and (found[real].complete or "g++" not in tools):
            return
        version = capture([gcc, "-dumpfullversion"], env=env).stdout.strip()
        machine = capture([gcc, "-dumpmachine"], env=env).stdout.strip()
        if not VERSION_RE.match(version) or not machine:
            return
        if host_machine and machine != host_machine:
            return
        found[real] = Candidate(version, gcc, tools, origin, machine)

    def scan(bindir: str, origin: str) -> None:
        # Prefer a versioned driver over its generic alias so its peers stay in the same suite.
        for gcc in sorted(glob.glob(os.path.join(bindir, "gcc-[0-9]*"))):
            match = re.fullmatch(r"gcc(-[0-9]+(?:\.[0-9]+){0,2})", os.path.basename(gcc))
            if match:
                consider(gcc, match.group(1), origin)
        consider(os.path.join(bindir, "gcc"), "", origin)

    scan("/usr/bin", "distribution package")
    # RHEL-family GCC Toolset (gcc-toolset-N) lives under /opt/rh.
    for root in sorted(glob.glob("/opt/rh/gcc-toolset-[0-9]*/root/usr")):
        scan(os.path.join(root, "bin"), root.split("/root/")[0])
    roots = list(dict.fromkeys([*extra_roots, *CANDIDATE_ROOTS]))
    for root in roots:
        for prefix in sorted(glob.glob(os.path.join(root, "gcc-[0-9]*"))):
            scan(os.path.join(prefix, "bin"), prefix)
    return sorted(found.values(), key=lambda c: c.priority, reverse=True)


def default_links(cand: Candidate, bin_dir: str) -> dict[str, str]:
    links = {os.path.join(bin_dir, "gcc"): cand.gcc}
    for tool, source in ALT_SLAVES:
        target = cand.gcc if source == "gcc" else cand.tools.get(source)
        if target:
            links[os.path.join(bin_dir, tool)] = target
    return links


def require_selectable(cand: Candidate, problems: Sequence[str]) -> None:
    if not cand.complete:
        raise InstallerError(f"GCC {cand.version} at {cand.gcc} has no g++; not selectable.")
    if problems:
        raise InstallerError(
            "Refusing to change the default compiler:\n    " + "\n    ".join(problems)
        )


def check_links_resolve(links: dict[str, str]) -> None:
    for link, target in links.items():
        if os.path.realpath(link) != os.path.realpath(target):
            raise InstallerError(f"{link} resolves to {os.path.realpath(link)}, not {target}.")


@dataclass
class AltState:
    status: str
    value: str


class Alternatives:
    """
    The update-alternatives group 'local-gcc', with its links in /usr/local/bin.

    Handles dpkg's tool (Debian, Ubuntu, openSUSE) and the chkconfig rewrite that Fedora and RHEL
    install under the same name. That one takes the same commands but has no --query, so its
    --display output is parsed instead.
    """

    def __init__(
        self,
        bin_dir: str = ALT_BIN_DIR,
        altdir: str | None = None,
        admindir: str | None = None,
        log: str | None = None,
        use_sudo: bool = True,
    ) -> None:
        self.bin_dir = bin_dir
        self.altdir = altdir or "/etc/alternatives"
        self.base = ["update-alternatives"]
        for opt, value in (("--altdir", altdir), ("--admindir", admindir), ("--log", log)):
            if value:
                self.base += [opt, value]
        self.use_sudo = use_sudo
        self._chkconfig: bool | None = None

    @property
    def chkconfig(self) -> bool:
        """True for Fedora/RHEL's alternatives, whose --version prints 'alternatives version …'."""
        if self._chkconfig is None:
            version = self._run(["--version"], mutate=False).stdout
            self._chkconfig = version.lstrip().lower().startswith("alternatives version")
        return self._chkconfig

    def current(self) -> str | None:
        state = self.query()
        return state.value if state and state.value else None

    def _run(self, args: Sequence[str], mutate: bool) -> subprocess.CompletedProcess[str]:
        cmd = self.base + list(args)
        if mutate and self.use_sudo:
            cmd = privileged(cmd)
        return capture(cmd, env=clean_env(path=DEFAULT_PATH))

    def links(self) -> list[tuple[str, str]]:
        """(link path, alternative name) for the master and every slave."""
        pairs = [(os.path.join(self.bin_dir, "gcc"), ALT_GROUP)]
        pairs += [(os.path.join(self.bin_dir, tool), f"local-{tool}") for tool, _ in ALT_SLAVES]
        return pairs

    def query(self, name: str = ALT_GROUP) -> AltState | None:
        if self.chkconfig:
            res = self._run(["--display", name], mutate=False)
            status_re, value_re = r" - status is (\w+)\.", r"^ link currently points to (.*)$"
        else:
            res = self._run(["--query", name], mutate=False)
            status_re, value_re = r"^Status: (\S+)", r"^Value: (.*)$"
        if res.returncode != 0 or not res.stdout.strip():
            return None
        status = re.search(status_re, res.stdout, re.MULTILINE)
        value = re.search(value_re, res.stdout, re.MULTILINE)
        return AltState(status.group(1) if status else "", value.group(1).strip() if value else "")

    def build_gcc_links(self, cand: Candidate) -> dict[str, str]:
        """Recognize only direct links created by build-gcc.sh for this native compiler."""
        prefix = Path(cand.gcc).parent.parent
        marker = prefix / ".gnu-installer"
        suffix = "-" + cand.version.split(".")[0]
        if self.chkconfig or not cand.complete or prefix.name != f"gcc-{cand.version}":
            return {}
        links: dict[str, str] = {}
        try:
            if marker.is_symlink() or not marker.is_file():
                return {}
            if self.use_sudo and marker.stat().st_uid != 0:
                return {}
            if marker.read_bytes() != b"build-gcc.sh\n":
                return {}
            for link, name in self.links():
                if os.path.lexists(os.path.join(self.altdir, name)):
                    return {}
                if not os.path.lexists(link):
                    continue
                # The old installer links c++ to c++-N, even when g++-N is the same binary.
                target = prefix / "bin" / (os.path.basename(link) + suffix)
                if not os.path.islink(link) or os.readlink(link) != str(target):
                    return {}
                if target.is_symlink() or not target.is_file() or not os.access(target, os.X_OK):
                    return {}
                links[link] = str(target)
        except OSError:
            return {}
        return links if links.get(os.path.join(self.bin_dir, "gcc")) == cand.gcc else {}

    def conflicts(self, adopting: dict[str, str] | None = None) -> list[str]:
        problems: list[str] = []
        for link, name in self.links():
            expected = os.path.join(self.altdir, name)
            if os.path.lexists(link):
                if not os.path.islink(link):
                    problems.append(f"{link} is a regular file, not an alternatives link")
                else:
                    target = os.readlink(link)
                    if target != expected and target != (adopting or {}).get(link):
                        problems.append(f"{link} -> {target} is not managed by {ALT_GROUP}")
            if name != ALT_GROUP and self.query(name) is not None:
                problems.append(f"alternative name '{name}' already belongs to another group")
        return problems

    def slave_args(self, cand: Candidate) -> list[str]:
        args: list[str] = []
        for link, target in default_links(cand, self.bin_dir).items():
            if os.path.basename(link) != "gcc":
                args += ["--slave", link, f"local-{os.path.basename(link)}", target]
        return args

    def apply(self, cand: Candidate, *, adopting: dict[str, str] | None = None) -> None:
        require_selectable(cand, self.conflicts(adopting) if cand.complete else ())
        prior = self.query()
        if adopting and (prior is not None or self.build_gcc_links(cand) != adopting):
            raise InstallerError("The existing GCC links changed. Run --switch-only again.")
        master = os.path.join(self.bin_dir, "gcc")
        install = ["--install", master, ALT_GROUP, cand.gcc, str(cand.priority)]
        steps = [install + self.slave_args(cand), ["--set", ALT_GROUP, cand.gcc]]
        try:
            for args in steps:
                res = self._run(args, mutate=True)
                if res.returncode != 0:
                    raise InstallerError("update-alternatives failed: " + res.stderr.strip())
            self.verify(cand)
        except (InstallerError, KeyboardInterrupt):
            if adopting:
                self._restore_direct_links(adopting)
            else:
                self._restore(prior)
            raise

    def _restore_direct_links(self, links: dict[str, str]) -> None:
        """Undo an incomplete transfer without overwriting any new files."""
        if self.current() == links[os.path.join(self.bin_dir, "gcc")]:
            self.remove()
        for link, target in links.items():
            if not os.path.lexists(link):
                args = ["ln", "-sT", "--", target, link]
                capture(privileged(args) if self.use_sudo else args, env=clean_env())
        check_links_resolve(links)

    def verify(self, cand: Candidate) -> None:
        expected = default_links(cand, self.bin_dir)
        for link, _ in self.links():
            if link not in expected and os.path.lexists(link):
                tool = os.path.basename(link)
                raise InstallerError(
                    f"{link} still exists although GCC {cand.version} has no {tool}."
                )
        check_links_resolve(expected)

    def _restore(self, prior: AltState | None) -> None:
        if prior is None:
            self._run(["--remove-all", ALT_GROUP], mutate=True)
        elif prior.value and prior.status == "manual":
            self._run(["--set", ALT_GROUP, prior.value], mutate=True)
        else:
            self._run(["--auto", ALT_GROUP], mutate=True)

    def remove(self) -> bool:
        if self.query() is None:
            return False
        res = self._run(["--remove-all", ALT_GROUP], mutate=True)
        if res.returncode != 0:
            raise InstallerError("update-alternatives --remove-all failed: " + res.stderr.strip())
        if os.path.lexists(os.path.join(self.bin_dir, "gcc")):
            raise InstallerError(f"{self.bin_dir}/gcc still exists after restoring the OS default.")
        return True


LINK_STATE_FILE = "/usr/local/share/install_gcc/default-compiler.json"


class LinkSwitcher:
    """
    The default compiler without update-alternatives (Arch Linux by default).

    Plain links in ALT_BIN_DIR, recorded in a state file so only links this script made are ever
    replaced or removed.
    """

    def __init__(
        self, bin_dir: str = ALT_BIN_DIR, state: str = LINK_STATE_FILE, use_sudo: bool = True
    ) -> None:
        self.bin_dir, self.state, self.use_sudo = bin_dir, Path(state), use_sudo

    def _sh(self, cmd: Sequence[str]) -> None:
        full = privileged(cmd) if self.use_sudo else list(cmd)
        if subprocess.run(full, check=False).returncode != 0:
            raise InstallerError("Command failed: " + shlex.join(full))

    def owned(self) -> dict[str, str]:
        links = (read_json(self.state) or {}).get("links")
        if not isinstance(links, dict):
            return {}
        return {str(k): str(v) for k, v in links.items()}

    def current(self) -> str | None:
        gcc = os.path.join(self.bin_dir, "gcc")
        target = self.owned().get(gcc)
        if target and os.path.islink(gcc) and os.readlink(gcc) == target:
            return target
        return None

    def apply(self, cand: Candidate) -> None:
        owned, wanted = self.owned(), default_links(cand, self.bin_dir)
        problems = [
            f"{link} exists and was not created by {SCRIPT_NAME}"
            for link in wanted
            if os.path.lexists(link) and not (link in owned and os.path.islink(link))
        ]
        require_selectable(cand, problems)
        stale = [link for link in owned if link not in wanted and os.path.islink(link)]
        if stale:
            self._sh(["rm", "-f", "--", *stale])
        for link, target in wanted.items():
            self._sh(["ln", "-sfn", "--", target, link])
        self._save(wanted)
        check_links_resolve(wanted)

    def remove(self) -> bool:
        owned = self.owned()
        if not owned:
            return False
        ours = [k for k, t in owned.items() if os.path.islink(k) and os.readlink(k) == t]
        if ours:
            self._sh(["rm", "-f", "--", *ours])
        self._sh(["rm", "-f", "--", str(self.state)])
        return True

    def _save(self, links: dict[str, str]) -> None:
        content = json.dumps({"links": links}, indent=2, sort_keys=True) + "\n"
        if self.use_sudo:
            privileged_write(self.state, content, Path(tempfile.gettempdir()))
        else:
            self.state.parent.mkdir(parents=True, exist_ok=True)
            self.state.write_text(content, encoding="utf-8")


def default_switcher() -> Alternatives | LinkSwitcher:
    if shutil.which("update-alternatives", path=DEFAULT_PATH):
        return Alternatives()
    return LinkSwitcher()


def versioned_command_links(prefix: Path, version: str) -> list[tuple[str, str]]:
    """
    (link in ALT_BIN_DIR, program in prefix/bin) for each driver, named <tool>-X.Y.Z.

    The full version avoids the distributions' gcc-N names, which DKMS and kernel builds use.
    Target-prefixed names (x86_64-linux-gnu-gcc, …) are skipped.
    """
    bindir = prefix / "bin"
    machine = capture([str(bindir / "gcc"), "-dumpmachine"], env=clean_env()).stdout.strip()
    pairs: list[tuple[str, str]] = []
    for entry in sorted(bindir.iterdir()) if bindir.is_dir() else ():
        name = entry.name
        if (machine and name.startswith(f"{machine}-")) or name.endswith(f"-{version}"):
            continue
        if entry.is_file() and os.access(entry, os.X_OK):
            pairs.append((os.path.join(ALT_BIN_DIR, f"{name}-{version}"), str(entry)))
    return pairs


def add_versioned_commands(prefix: Path, version: str) -> list[str]:
    """Create the missing links; returns those that point into prefix."""
    made: list[str] = []
    for link, target in versioned_command_links(prefix, version):
        if os.path.lexists(link):
            if os.path.islink(link) and os.readlink(link) == target:
                made.append(link)
            else:
                warn(f"{link} already exists and is not a link to {target}; left alone.")
            continue
        if subprocess.run(privileged(["ln", "-s", "--", target, link]), check=False).returncode:
            warn(f"Could not create {link}.")
            continue
        made.append(link)
    return made


def kernel_compiler_major() -> int | None:
    try:
        text = Path("/proc/version").read_text(encoding="ascii", errors="replace")
    except OSError:
        return None
    m = re.search(r"gcc(?:-\d+)? \([^)]*\) (\d+)\.", text) or re.search(
        r"gcc version (\d+)\.", text
    )
    return int(m.group(1)) if m else None


def kernel_cc_name(config: Path | None = None) -> str | None:
    """
    The compiler named by the running kernel's CONFIG_CC_VERSION_TEXT, if installed.

    DKMS 3.x (/usr/sbin/dkms) builds modules with it instead of 'gcc' when it exists.
    """
    if config is None:
        config = Path("/lib/modules") / os.uname().release / "build" / ".config"
    try:
        text = config.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    m = re.search(r'^CONFIG_CC_VERSION_TEXT="?(\S+) ', text, re.MULTILINE)
    if not m or shutil.which(m.group(1), path=DEFAULT_PATH) is None:
        return None
    return m.group(1)


def cuda_gcc_limits(roots: Sequence[str] | None = None) -> list[tuple[str, int]]:
    """(CUDA toolkit, newest host GCC major its nvcc accepts), from crt/host_config.h."""
    if roots is None:
        roots = sorted(glob.glob("/usr/local/cuda-*"))
    limits: dict[str, int] = {}
    for root in roots:
        real = os.path.realpath(root)
        headers = glob.glob(os.path.join(real, "targets", "*", "include", "crt", "host_config.h"))
        for header in headers[:1]:
            try:
                text = Path(header).read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            m = re.search(r"^#if __GNUC__ > (\d+)", text, re.MULTILINE)
            if m:
                limits[real] = int(m.group(1))
    return sorted(limits.items())


def report_kernel_and_cuda(major: int) -> None:
    kcc = kernel_cc_name()
    kmajor = kernel_compiler_major()
    if kcc and kcc not in ("gcc", "cc"):
        report_row(
            "Kernel", f"Kernel modules (DKMS) keep using {kcc}. This choice does not affect them."
        )
    elif kmajor is not None and kmajor != major:
        warn(
            f"Kernel built with GCC {kmajor}. If DKMS fails with GCC {major}, "
            "restore the OS default."
        )
    for root, limit in cuda_gcc_limits():
        if major > limit:
            warn(f"{root} supports up to GCC {limit}. Use nvcc -ccbin {HOST_CXX}.")


def report_resolution(title: str, expected: str) -> bool:
    """Compare the standard login PATH with the caller's PATH after a switch."""
    system = shutil.which("gcc", path=DEFAULT_PATH)
    resolved = os.path.realpath(system) if system else ""
    matches = resolved == os.path.realpath(expected)
    version = ""
    if matches and system:
        result = capture([system, "-dumpfullversion"], env=clean_env(), timeout=5)
        version = result.stdout.strip()
        matches = result.returncode == 0 and bool(VERSION_RE.fullmatch(version))
    heading(title if matches else "Check the default compiler", "bgreen" if matches else "byellow")
    if VERSION_RE.fullmatch(version):
        report_row("GCC", version)
    report_row("Compiler", resolved or "Missing from the login PATH")
    if not matches:
        warn(f"Expected {expected} on the login PATH.")

    shell = shutil.which("gcc")
    if not shell:
        warn("Your shell PATH has no gcc.")
        return False
    if os.path.realpath(shell) == resolved:
        report_row("This shell", "Run hash -r or open a new terminal so it picks up the change.")
        return matches
    # ccache has its own executable path. Compare the actual compiler it invokes.
    cache = shutil.which("ccache", path=BUILD_PATH)
    if system and cache and os.path.realpath(shell) == os.path.realpath(cache):
        direct = capture([system, "-print-prog-name=cc1"], env=clean_env(), timeout=5)
        wrapped = capture([shell, "-print-prog-name=cc1"], env=dict(os.environ), timeout=5)
        backend = direct.stdout.strip()
        actual = wrapped.stdout.strip()
        if (
            direct.returncode == wrapped.returncode == 0
            and os.path.isabs(backend)
            and os.path.isabs(actual)
        ):
            if os.path.realpath(backend) == os.path.realpath(actual):
                report_row("This shell", "Runs gcc through ccache, which uses this same compiler.")
                return matches
            report_row("ccache", actual)
            warn("ccache uses a different compiler. Check PATH and CCACHE_COMPILER.")
            return False
        warn("Could not verify which compiler ccache uses.")
    else:
        warn("Your shell finds a different gcc first. Check PATH.")
    report_row("Shell PATH", shell)
    return False


def _compiler_choices(
    candidates: Sequence[Candidate], current: str | None, fresh: set[str], blocked: bool
) -> dict[str, Candidate]:
    """Number only the rows a user can select."""
    width = term_width()
    system = os.path.realpath(HOST_CC)
    rows: list[tuple[Candidate, str]] = []
    unavailable = []
    for cand in candidates:
        real = os.path.realpath(cand.gcc)
        if not cand.complete:
            unavailable.append(cand.version + (" (current)" if real == current else ""))
            continue
        marks = []
        if real == current:
            marks.append(S("Current", "bold", "bgreen"))
        if real == system:
            marks.append(S("OS default", "bblue"))
        if real in fresh:
            marks.append(S("New", "bmagenta"))
        missing = [t for t in ("gfortran", "cpp") if t not in cand.tools]
        if missing:
            marks.append(S("No " + ", ".join(missing), "yellow"))
        rows.append((cand, " / ".join(marks) or "Available"))

    report_row(
        "About",
        "The default compiler is what the commands gcc, g++, cc and gfortran run. Choosing one "
        f"points the links in {ALT_BIN_DIR} at it. The OS compiler in {os.path.dirname(HOST_CC)} "
        "is never changed.",
    )
    out()
    # Choices sit in the label column and every other column starts at the value column, so
    # the table, the R and K rows and the rows around them share the same left edges.
    if rows:
        version_w = max(3, max(len(c.version) for c, _ in rows)) + 3
        status_w = max(6, max(visible_len(m) for _, m in rows)) + 3
        wide = GRID_VALUE + version_w + status_w + max(len(c.gcc) for c, _ in rows) <= width
        header = "GCC".ljust(version_w) + "Status".ljust(status_w) + "Location" * wide
        out(_cell("Choice", "bold") + S(header.rstrip(), "bold"))
        for idx, (cand, status) in enumerate(rows, 1):
            line = _cell(str(idx), "bold", "bcyan") + S(cand.version.ljust(version_w), "bold")
            if wide:
                out(line + status + " " * (status_w - visible_len(status)) + cand.gcc)
                continue
            if visible_len(line + status) > width:
                status = ("\n" + " " * (GRID_VALUE + version_w)).join(status.split(" / "))
            out(line + status)
            path = cand.gcc
            alone = sum(c.version == cand.version for c, _ in rows) == 1
            if len(path) > width - GRID_VALUE and alone:
                path = ".../" + "/".join(Path(path).parts[-3:])
            for part in _wrap(path, width - GRID_VALUE):
                out(" " * GRID_VALUE + S(part, "dim"))
    else:
        info("No selectable GCC versions found.")
    if blocked:
        warn("Switching is blocked by an unmanaged gcc link.")
    else:
        out(_cell("R", "bold", "bcyan") + "Restore the OS compiler as the default")
    out(_cell("K", "bold", "bcyan") + "Keep the current default and change nothing")
    if unavailable:
        out()
        report_row("Unavailable", ", ".join(unavailable) + ": no C++ compiler (g++) installed.")
    out()
    return {str(i): cand for i, (cand, _) in enumerate(rows, 1)}


def _confirm_link_transfer(
    legacy: Candidate, selected: Candidate | None, links: dict[str, str], bin_dir: str
) -> bool:
    heading("One-time setup for update-alternatives")
    report_row(
        "About",
        f"build-gcc.sh made direct links in {bin_dir} for GCC {legacy.version}. "
        "update-alternatives takes them over so the default can be switched and restored.",
    )
    if selected is None:
        report_row("Default", "Restore the OS compiler")
        report_row("Remove", f"{len(links)} overrides in {bin_dir}")
    else:
        action = "Keep" if selected is legacy else "Use"
        report_row("Default", f"{action} GCC {selected.version}")
        report_row("Transfer", f"{len(links)} links in {bin_dir}")
        wanted = default_links(selected, bin_dir)
        added = wanted.keys() - links.keys()
        removed = links.keys() - wanted.keys()
        if added:
            report_row("Add", ", ".join(sorted(added)))
        if removed:
            report_row("Remove", ", ".join(sorted(removed)))
    report_row("Unchanged", "Versioned commands")
    out()
    return confirm("Let update-alternatives take over these links?", default=False)


def switch_menu(prefix_roots: Sequence[str], highlight: Sequence[str] = ()) -> None:
    switcher = default_switcher()
    candidates = discover_candidates(prefix_roots)
    chosen = shutil.which("gcc", path=DEFAULT_PATH)
    current = os.path.realpath(chosen) if chosen else None
    external = chosen == os.path.join(switcher.bin_dir, "gcc") and not switcher.current()
    legacy = next((c for c in candidates if c.gcc == current), None) if external else None
    links = (
        switcher.build_gcc_links(legacy) if legacy and isinstance(switcher, Alternatives) else {}
    )
    blocked = external and not links
    fresh = {os.path.realpath(h) for h in highlight}
    selectable = _compiler_choices(candidates, current, fresh, blocked)
    while True:
        answer = ask("Enter a number, R or K", "K").strip().upper()
        if answer == "K":
            info("Default compiler unchanged.")
            return
        if answer != "R" and answer not in selectable:
            warn("Enter one of the numbers in the list, R or K.")
            continue
        if blocked:
            raise InstallerError(f"Cannot change the default while {chosen} is unmanaged.")
        if links and legacy and isinstance(switcher, Alternatives):
            if not _confirm_link_transfer(legacy, selectable.get(answer), links, switcher.bin_dir):
                info("Default compiler unchanged.")
                return
            switcher.apply(legacy, adopting=links)
            if selectable.get(answer) is legacy:
                report_resolution("Compiler links transferred", legacy.gcc)
                return
        if answer == "R":
            removed = switcher.remove()
            report_resolution("OS default restored" if removed else "OS default unchanged", HOST_CC)
            return
        cand = selectable[answer]
        switcher.apply(cand)
        report_resolution("Default compiler selected", cand.gcc)
        missing = [t for t, s in ALT_SLAVES if s != "gcc" and s not in cand.tools]
        if missing:
            report_row("Not linked", ", ".join(missing) + ": this compiler does not provide them.")
        report_kernel_and_cuda(parse_version(cand.version)[0])
        report_row("Undo", f"Run {SCRIPT_NAME} --switch-only and choose R.")
        return


# ───────────────────────────────────────────────────────────────────────────── main flow


def show_command(args: Sequence[str]) -> None:
    """Keep shell arguments intact when wrapping a command for the terminal."""
    width = min(term_width(), 100) - 2
    line = " " * GRID_INDENT
    for arg in args:
        word = shlex.quote(arg)
        if line.strip() and len(line) + len(word) + 1 > width:
            out(S(line + " \\", "bgreen"))
            line = " " * (GRID_INDENT + 2)
        if line.strip():
            line += " "
        # Close and reopen quoted words across continuations without adding spaces.
        while len(line) + len(word) > width:
            take = max(1, width - len(line) - 2)
            out(S(line + shlex.quote(arg[:take]) + "\\", "bgreen"))
            line, arg = "", arg[take:]
            word = shlex.quote(arg)
        line += word
    out(S(line, "bgreen"))


def show_plan(
    plan: BuildPlan,
    src: Path,
    build: Path,
    res: Resources,
    tc: HostToolchain,
    *,
    commands: bool = True,
) -> None:
    report_row("Prefix", str(plan.prefix))
    report_row("Languages", ", ".join(plan.languages) + " (+ LTO)")
    report_row("Host GCC", f"{tc.version} ({tc.cc}, {tc.cxx})")
    report_row("Make", tc.make_version)
    report_row("Linker", tc.ld_version)
    report_row("Build", plan.make_target)
    report_row("Jobs", f"{plan.jobs} ({res.jobs_source})")
    report_row("Available", f"{res.cpus} CPUs, {fmt_bytes(res.mem_available)} memory")
    for note in plan.notes:
        info(note)
    if commands:
        heading("Configure")
        show_command(["cd", str(build)])
        show_command([CONFIG_SHELL, str(src / "configure"), *plan.configure_args])
        heading("Build")
        show_command([HOST_MAKE, f"-j{plan.jobs}", *plan.make_vars, plan.make_target])
    else:
        report_row("Full plan", "Use --dry-run to see the commands.")


LINK_SERIALIZATION_ARG = "--enable-link-serialization="
BUILD_SETTING_LABELS = {
    "tarball_sha256": "GCC source tarball",
    "configure_args": "configure options",
    "make_target": "make target",
    "make_vars": "make variables",
    "host_compiler": "stage-1 compiler",
    "iconv_header": "<iconv.h>",
}
# States in which configure had finished, so make can continue in the tree.
RESUMABLE_STATES = ("configured", "building", "stopped", "failed", "built")


def build_settings(
    plan: BuildPlan, toolchain: HostToolchain, tarball_sha256: str
) -> dict[str, Any]:
    """
    What a resumed build must share with the one it continues.

    Link serialization is left out: it follows free memory at planning time and only limits
    concurrent large links, so a new value does not make a configured tree stale.
    """
    return {
        "tarball_sha256": tarball_sha256,
        "configure_args": [
            a for a in plan.configure_args if not a.startswith(LINK_SERIALIZATION_ARG)
        ],
        "make_target": plan.make_target,
        "make_vars": list(plan.make_vars),
        "host_compiler": [toolchain.version, toolchain.cc, toolchain.cxx],
        "iconv_header": toolchain.iconv_header,
    }


@dataclass(frozen=True)
class PriorBuild:
    """The build directory an earlier run left behind, as recorded in its marker."""

    state: str
    stage: str
    stopped_by: str
    forced: bool
    configure_args: tuple[str, ...]
    differs: tuple[str, ...]
    recorded: bool  # the marker holds the settings the tree was configured with

    @property
    def resumable(self) -> bool:
        return self.recorded and not self.differs and self.state in RESUMABLE_STATES

    def obstacle(self) -> str:
        """Why it cannot be resumed ('' if it can)."""
        if not self.recorded:
            return "its build settings were not recorded, so they cannot be compared"
        if self.differs:
            verb = "differs" if len(self.differs) == 1 else "differ"
            return f"its {', '.join(self.differs)} {verb} from this run"
        if self.state not in RESUMABLE_STATES:
            return "configure had not finished"
        return ""

    @property
    def clean(self) -> bool:
        """make had the chance to delete any half-written target (GNU make manual, 5.6)."""
        if self.state == "stopped":
            return not self.forced
        return self.state in ("configured", "failed", "built")

    def describe(self) -> str:
        during = f" during {self.stage}" if self.stage else ""
        if self.state == "configuring":
            return "configure did not finish"
        if self.state == "configured":
            return "configured, but the build had not started"
        if self.state == "building":
            return (
                f"cut off{during} without this script recording why (killed with -9, crashed, "
                "or the computer stopped)"
            )
        if self.state == "stopped":
            how = "Ctrl-C" if self.stopped_by == "SIGINT" else self.stopped_by or "a signal"
            forced = "; its processes had to be force-killed" if self.forced else ""
            return f"stopped by {how}{during}{forced}"
        if self.state == "failed":
            return f"failed{during}"
        if self.state == "built":
            return "finished building; testing or installing did not complete"
        return "its state was not recorded"


def current_stage(build: Path) -> str:
    """The bootstrap stage the top-level Makefile records in stage_current, or ''."""
    try:
        return (build / "stage_current").read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def read_prior_build(build: Path, settings: dict[str, Any]) -> PriorBuild | None:
    if not build.exists() and not build.is_symlink():
        return None
    marker = (read_json(build / BUILD_MARKER) if build.is_dir() else None) or {}
    recorded = marker.get("settings")
    if isinstance(recorded, dict):
        differs = tuple(
            label
            for key, label in BUILD_SETTING_LABELS.items()
            if recorded.get(key) != settings[key]
        )
    else:
        differs = ()
    args = marker.get("configure_args")
    return PriorBuild(
        state=str(marker.get("state", "")),
        stage=current_stage(build) or str(marker.get("stage", "")),
        stopped_by=str(marker.get("stopped_by", "")),
        forced=bool(marker.get("forced", False)),
        configure_args=tuple(str(a) for a in args) if isinstance(args, list) else (),
        differs=differs,
        recorded=isinstance(recorded, dict),
    )


@dataclass
class Outcome:
    """How one release of a run ended (one row of the batch summary)."""

    version: str
    prefix: Path
    status: str  # installed | dry run | cancelled | not installed | failed | skipped
    detail: str = ""
    seconds: float = 0.0
    installer: Path | None = None
    src: Path | None = None
    build: Path | None = None

    @property
    def good(self) -> bool:
        return self.status in ("installed", "dry run", "cancelled")


def as_installer_error(exc: Exception) -> InstallerError:
    if isinstance(exc, InstallerError):
        return exc
    if isinstance(exc, OSError):
        return InstallerError(f"{exc.strerror or exc}: {exc.filename or ''}".rstrip(": "))
    return InstallerError(str(exc))


def _report_error(exc: InstallerError) -> None:
    fail(str(exc))
    if exc.hint:
        for line in _flow(exc.hint, min(term_width(), 96) - GRID_VALUE):
            print(" " * GRID_VALUE + line, file=sys.stderr, flush=True)


def run_install(args: argparse.Namespace) -> int:
    phases = Phases()
    prefix_root = Path(args.prefix_root)
    # A ".." would let the staged copy of the prefix leave the staging folder.
    plain = SAFE_PATH_RE.match(str(prefix_root)) and ".." not in prefix_root.parts
    if not prefix_root.is_absolute() or not plain:
        raise UsageError(
            f"--prefix-root must be an absolute path of plain characters: {prefix_root}"
        )
    languages = resolve_languages(args.languages, None)
    if args.jobs is not None and args.jobs < 1:
        raise UsageError("--jobs must be at least 1.")
    if args.multilib and os.uname().machine != "x86_64":
        raise UsageError(f"--multilib is only supported on x86_64, not on {os.uname().machine}.")

    phases.start("Checking this computer")
    requested_dir = work_dir_from(args)
    distro = check_os(read_os_release())
    ok(f"{distro.pretty} ({distro.packages.manager}), Python {sys.version.split()[0]}")

    phases.start("Choosing the GCC release")
    releases = parse_release_index(fetch_text(GNU_INDEX_URL))
    versions = select_versions(releases, major=args.major, exact=args.gcc_version)
    batch = len(versions) > 1
    report_row("Selected", "GCC " + ", ".join(map(vstr, versions)))

    outcomes: list[Outcome] = []
    todo: list[Version] = []
    for version in versions:
        prefix = prefix_root / f"gcc-{vstr(version)}"
        if prefix.exists() and not args.dry_run:
            try:
                _occupied_prefix(prefix, prefix_state(prefix))
            except InstallerError as exc:
                if not batch:
                    raise
                _report_error(exc)
                outcomes.append(Outcome(vstr(version), prefix, "skipped", str(exc)))
                continue
        todo.append(version)

    clean_as_you_go = False
    if batch and todo and not args.dry_run:
        names = ", ".join(vstr(v) for v in todo)
        report_row(
            "About",
            f"GCC {names} are built, installed and verified one after another. A release that "
            "fails is reported and the others still run.",
        )
        question = f"Build and install these {len(todo)} releases?"
        if not confirm(question, default=True, assume_yes=args.yes):
            info("Cancelled before building.")
            return 0
        if not args.keep_cache and interactive():
            report_row(
                "Build files",
                "Each release leaves its unpacked source and compiled objects behind. They take "
                "a lot of disk space and only save time if you reinstall that exact release. "
                "Tarballs and logs are kept either way.",
            )
            clean_as_you_go = confirm(
                "Delete them after each verified install?",
                default=True,
            )

    keeper = SudoKeeper()
    try:
        for index, version in enumerate(todo, 1):
            ver = vstr(version)
            prefix = prefix_root / f"gcc-{ver}"
            work_dir = release_work_dir(requested_dir, ver)
            installer = work_dir / f"gcc_{ver}_installer"
            session_phases = phases
            if batch:
                session_phases = Phases()
                heading(f"GCC {ver} ({index} of {len(todo)})")
            started = time.monotonic()
            outcome = Outcome(ver, prefix, "failed", installer=installer)
            try:
                ensure_private_dir(work_dir)
                report_row("Work folder", str(work_dir))
                ensure_plain_dir(installer)
                with DirLock(installer / LOCK_FILE):
                    session = Session(
                        args,
                        session_phases,
                        work_dir,
                        installer,
                        version,
                        prefix,
                        list(languages),
                        keeper=keeper,
                        confirmed=batch,
                        distro=distro,
                    )
                    outcome.src, outcome.build = session.src, session.build
                    outcome.status = session.run()
                    outcome.src = session.src
            except (InstallerError, OSError) as exc:
                if not batch:
                    raise
                error = as_installer_error(exc)
                _report_error(error)
                outcome.detail = str(error)
            outcome.seconds = time.monotonic() - started
            outcomes.append(outcome)
            if clean_as_you_go and outcome.status == "installed":
                _delete_trees(outcome)

        installed = [o for o in outcomes if o.status == "installed"]
        if batch:
            _batch_summary(outcomes)
        if installed:
            _after_install(args, phases, prefix_root, installed, cleanup=not clean_as_you_go)
    finally:
        keeper.stop()
    if not batch and outcomes and outcomes[0].status == "not installed":
        return 1
    return 0 if all(o.good for o in outcomes) else 1


def _batch_summary(outcomes: Sequence[Outcome]) -> None:
    heading("Release summary")
    for result in outcomes:
        elapsed = fmt_duration(result.seconds) if result.seconds else ""
        style = "bgreen" if result.good else "bred"
        status = S(result.status.ljust(14), style) + elapsed
        report_row(f"GCC {result.version}", status.rstrip())
        if result.status == "installed":
            report_row("Location", str(result.prefix))
        elif result.detail:
            report_row("Reason", result.detail.splitlines()[0])
    bad = sum(not o.good for o in outcomes)
    if bad:
        fail(f"{bad} of {len(outcomes)} releases did not install.")


def _after_install(
    args: argparse.Namespace,
    phases: Phases,
    prefix_root: Path,
    installed: Sequence[Outcome],
    *,
    cleanup: bool,
) -> None:
    """Once per run: shell warnings, the default compiler, versioned commands, cleanup."""
    for note in shell_environment_notes(installed[-1].prefix, dict(os.environ)):
        warn(note)
    phases.start("Default compiler")
    # The compilers are installed and verified; a failure here is reported and the remaining steps
    # still run.
    try:
        if interactive():
            highlight = [str(o.prefix / "bin" / "gcc") for o in installed]
            switch_menu([str(prefix_root)], highlight=highlight)
        else:
            report_row("Default", f"Unchanged. Use {SCRIPT_NAME} --switch-only to switch.")
    except InstallerError as exc:
        _report_error(exc)
        info(f"Check the default with {SCRIPT_NAME} --switch-only.")
    try:
        _offer_versioned_commands(args, installed)
    except InstallerError as exc:
        _report_error(exc)
    if cleanup:
        _offer_cleanup(args, installed)


def _offer_versioned_commands(args: argparse.Namespace, installed: Sequence[Outcome]) -> None:
    def listed(links: Sequence[str]) -> str:
        more = f" and {len(links) - 3} more" if len(links) > 3 else ""
        return ", ".join(os.path.basename(link) for link in links[:3]) + more

    last = installed[-1]
    if not args.versioned_commands and not interactive():
        report_row(
            "Versioned", f"Skipped gcc-{last.version} and related links. Use --versioned-commands."
        )
        return
    heading("Versioned commands")
    if not args.versioned_commands:
        planned = [link for link, _ in versioned_command_links(last.prefix, last.version)]
        report_row(
            "About",
            "Extra command names that always run one exact release, whichever compiler is the "
            f"default: {listed(planned)}.",
        )
        report_row("Location", f"Links in {ALT_BIN_DIR}. The default compiler does not change.")
        if not confirm("Add these commands?", default=True):
            return
    for o in installed:
        links = add_versioned_commands(o.prefix, o.version)
        if links:
            ok(f"GCC {o.version}: {listed(links)} in {ALT_BIN_DIR}")
            report_row("Link target", f"{o.prefix}/bin/")


def _delete_trees(outcome: Outcome) -> None:
    """Delete one release's source and build trees while holding its lock."""
    if outcome.installer is None:
        return
    trees = [
        (t, m)
        for t, m in ((outcome.build, BUILD_MARKER), (outcome.src, SOURCE_MARKER))
        if t is not None and t.is_dir() and not t.is_symlink()
    ]
    if not trees:
        return
    freed = sum(_du(t) for t, _ in trees)
    try:
        with DirLock(outcome.installer / LOCK_FILE):
            for tree, marker in trees:
                remove_owned_tree(tree, outcome.installer, marker)
    except (InstallerError, OSError) as exc:
        error = as_installer_error(exc)
        warn(f"GCC {outcome.version}: build trees not deleted: {error}")
        return
    ok(f"GCC {outcome.version}: freed {fmt_bytes(freed)} of source and build trees (logs kept).")


def cleanup_prefixes(
    roots: Sequence[Path], *, privileged_install: bool, show_skipped: bool = False
) -> list[Path]:
    prefixes = []
    for base in roots:
        if not SAFE_PATH_RE.fullmatch(str(base)) or ".." in base.parts or base == Path("/"):
            raise UsageError(f"Unsafe --prefix-root for cleanup: {base}")
        if os.path.realpath(base) != str(base):
            raise InstallerError(f"Refusing cleanup through a symbolic link: {base}")
        if not base.exists():
            continue
        for prefix in sorted(base.iterdir()):
            if not re.fullmatch(r"gcc-\d+\.\d+\.\d+", prefix.name):
                continue
            marker = prefix / STATE_FILE
            if prefix.is_symlink() or not prefix.is_dir() or not os.path.lexists(marker):
                if show_skipped:
                    report_row("Keep", f"{prefix} is not a marked installation directory.")
                continue
            if marker.is_symlink() or not marker.is_file() or os.path.ismount(prefix):
                raise InstallerError(f"Unsafe installation or state file: {prefix}")
            if privileged_install:
                for path in (marker, *marker.parents):
                    st = path.lstat()
                    if st.st_uid != 0 or st.st_mode & 0o022:
                        raise InstallerError(
                            f"Cleanup requires a protected root-owned path: {path}"
                        )
            state = prefix_state(prefix) or {}
            if state.get("version") != prefix.name[4:] or state.get("state") not in (
                "complete",
                "unverified",
            ):
                raise InstallerError(f"Invalid or unfinished installation: {marker}")
            prefixes.append(prefix)
    return prefixes


def cleanup_links(
    switcher: Alternatives | LinkSwitcher, prefixes: Sequence[Path]
) -> dict[str, str]:
    """Only exact command names and targets created by this installer qualify."""
    bindir = Path(switcher.bin_dir)
    links = {}
    for link in bindir.iterdir() if bindir.exists() else ():
        if not link.is_symlink():
            continue
        raw = os.readlink(link)
        target = Path(raw)
        if target.parent.name != "bin" or target.parent.parent not in prefixes:
            continue
        version = target.parent.parent.name[4:]
        if raw == str(target) and link.name == f"{target.name}-{version}":
            links[str(link)] = raw
    return links


def cleanup_defaults(switcher: Alternatives | LinkSwitcher, prefixes: Sequence[Path]) -> list[str]:
    """Refuse a mixed default group instead of removing another installation's links."""
    bindir = Path(switcher.bin_dir)
    tools = {"gcc": "gcc", **dict(ALT_SLAVES)}
    if isinstance(switcher, LinkSwitcher):
        if switcher.state.is_symlink():
            raise InstallerError(f"Refusing symbolic link: {switcher.state}")
        owned = switcher.owned()
        if switcher.state.exists() and not owned:
            raise InstallerError(f"Invalid link state: {switcher.state}")
        for link, target in owned.items():
            path = Path(link)
            tool = tools.get(path.name)
            if (
                not tool
                or path.parent != bindir
                or not any(target == str(p / "bin" / tool) for p in prefixes)
            ):
                raise InstallerError(f"Unrelated default link in {switcher.state}: {link}")
            if os.path.lexists(path) and (not path.is_symlink() or os.readlink(path) != target):
                raise InstallerError(f"Default link was replaced: {link}")
        return sorted(owned)

    option = "--display" if switcher.chkconfig else "--query"
    res = switcher._run([option, ALT_GROUP], mutate=False)
    if res.returncode:
        if res.returncode == 2 and "no alternatives for" in res.stderr.lower():
            return []
        # chkconfig returns 2 without diagnostics when the group does not exist.
        if switcher.chkconfig and res.returncode == 2 and not (res.stdout or res.stderr):
            return []
        raise InstallerError(f"Cannot inspect {ALT_GROUP}: {res.stderr.strip()}")
    allowed = {(name, link) for link, name in switcher.links()}
    allowed.update(
        (f"local-{tool}", str(p / "bin" / source)) for p in prefixes for tool, source in ALT_SLAVES
    )
    if switcher.chkconfig:
        members = re.findall(r"^(/\S+) - .*priority", res.stdout, re.MULTILINE)
        for line in res.stdout.splitlines():
            if line.startswith((" follower ", " slave ")):
                name, _, target = line.strip().split(maxsplit=1)[-1].partition(": ")
                if (name, target) not in allowed and not (
                    target == "(null)" and name in {f"local-{tool}" for tool in tools}
                ):
                    raise InstallerError(f"Unexpected follower in {ALT_GROUP}: {line.strip()}")
    else:
        members = re.findall(r"^Alternative: (.+)$", res.stdout, re.MULTILINE)
        if f"Link: {bindir}/gcc" not in res.stdout.splitlines():
            raise InstallerError(f"Unexpected master link for {ALT_GROUP}.")
        for line in res.stdout.splitlines():
            if line.startswith(" ") and tuple(line.split(maxsplit=1)) not in allowed:
                raise InstallerError(f"Unexpected slave in {ALT_GROUP}: {line.strip()}")
    if not members or not set(members) <= {str(p / "bin/gcc") for p in prefixes}:
        raise InstallerError(
            f"{ALT_GROUP} includes a compiler outside this cleanup. Check --switch-only."
        )
    links = []
    for link, name in switcher.links():
        alt = os.path.join(switcher.altdir, name)
        if os.path.lexists(link):
            if not os.path.islink(link) or os.readlink(link) != alt:
                raise InstallerError(f"Unmanaged command: {link}")
            links.append(link)
        if os.path.lexists(alt):
            links.append(alt)
    if not links:
        raise InstallerError(f"{ALT_GROUP} has no visible links. Check update-alternatives.")
    return links


def check_cleanup_references(
    switcher: Alternatives | LinkSwitcher, prefixes: Sequence[Path], planned: Sequence[str]
) -> None:
    """Leave user-created aliases intact and avoid breaking them by deleting their targets."""
    if not prefixes:
        return
    locations = [Path(switcher.bin_dir)]
    if isinstance(switcher, Alternatives):
        locations.append(Path(switcher.altdir))
    for directory in locations:
        for link in directory.iterdir() if directory.exists() else ():
            if link.is_symlink() and str(link) not in planned:
                target = Path(os.path.realpath(link))
                if any(p == target or p in target.parents for p in prefixes):
                    raise InstallerError(f"Unmanaged link would break: {link} -> {target}")


def cleanup_installs(root: Path | None, *, dry_run: bool) -> int:
    heading("Uninstall preview" if dry_run else "Uninstall GCC")
    switcher = default_switcher()
    roots = [Path(r) for r in CANDIDATE_ROOTS] if root is None else [root]
    report_row("Search", ", ".join(map(str, roots)))
    prefixes = cleanup_prefixes(roots, privileged_install=switcher.use_sudo, show_skipped=True)
    if not os.access(HOST_CC, os.X_OK) or any(
        p in Path(HOST_CC).resolve().parents for p in prefixes
    ):
        raise InstallerError(f"Cannot restore the OS compiler at {HOST_CC}.")
    defaults = cleanup_defaults(switcher, prefixes)
    links = cleanup_links(switcher, prefixes)
    check_cleanup_references(switcher, prefixes, [*defaults, *links])
    report_row("OS compiler", HOST_CC)
    if defaults:
        report_row(
            "Remove", ALT_GROUP if isinstance(switcher, Alternatives) else str(switcher.state)
        )
    for prefix in prefixes:
        report_row("Delete tree", str(prefix))
    for link in [*defaults, *sorted(links)]:
        report_row("Remove link", link)
    if not prefixes:
        info("No managed GCC installations found.")
    else:
        warn("Programs that depend on these GCC runtime libraries may stop working.")
    if dry_run:
        ok("Preview only. Nothing changed.")
        return 0
    if prefixes:
        if not interactive():
            raise InstallerError("Run --cleanup in a terminal to confirm removal.")
        if not confirm(
            "Delete these entire installations and restore the OS compiler?", default=False
        ):
            info("Cancelled. Nothing changed.")
            return 0
        if (
            cleanup_prefixes(roots, privileged_install=switcher.use_sudo) != prefixes
            or cleanup_defaults(switcher, prefixes) != defaults
            or cleanup_links(switcher, prefixes) != links
        ):
            raise InstallerError(
                "Installations or links changed. Review --cleanup --dry-run again."
            )
        check_cleanup_references(switcher, prefixes, [*defaults, *links])
        if defaults and not switcher.remove():
            raise InstallerError("Could not remove the default compiler links.")
        if cleanup_defaults(switcher, prefixes) or any(os.path.lexists(k) for k in defaults):
            raise InstallerError("Default compiler links or registrations remain.")
    if not report_resolution("OS compiler", HOST_CC):
        raise InstallerError(
            "Could not verify the OS compiler. No installation directories removed."
        )
    if links:
        if cleanup_links(switcher, prefixes) != links:
            raise InstallerError("Versioned links changed. Installations retained.")
        result = subprocess.run(privileged(["rm", "--", *links]), check=False)
        if result.returncode or any(os.path.lexists(k) for k in links):
            raise InstallerError("Could not remove all versioned links. Installations retained.")
    check_cleanup_references(switcher, prefixes, [])
    for prefix in prefixes:
        privileged_rmtree(prefix)
        if os.path.lexists(prefix):
            raise InstallerError(f"Installation still exists: {prefix}")
        ok(f"Removed {prefix}")
    if prefixes:
        ok(f"Cleanup complete. The default compiler is {HOST_CC}.")
    return 0


def clean_build_files(places: Sequence[Path], *, dry_run: bool) -> int:
    Phases().start("Cleanup preview" if dry_run else "Cleaning earlier build files")
    info(
        "Build folders only. Installed compilers and links stay in place. Use --cleanup to uninstall."
    )
    folders = []
    for place in dict.fromkeys(places):
        for path in sorted(place.iterdir()) if place.is_dir() else ():
            if not INSTALLER_DIR_RE.fullmatch(path.name):
                continue
            if path.is_symlink() or not path.is_dir() or path.stat().st_uid != os.geteuid():
                warn(f"Skipped {path}. Only plain directories you own can be cleaned.")
            else:
                folders.append(path)
    if not folders:
        where = " or ".join(str(p) for p in dict.fromkeys(places))
        ok("No build folders to clean.")
        report_row("Checked", where)
        return 0
    failed, freed = 0, 0
    for folder in folders:
        size = _du(folder)
        if dry_run:
            report_row(fmt_bytes(size), str(folder))
            continue
        try:
            _delete_installer_dir(folder)
        except InstallerError as exc:
            failed += 1
            _report_error(exc)
            continue
        freed += size
        report_row(fmt_bytes(size), f"Deleted {folder}")
    out()
    if dry_run:
        ok(f"Dry run complete. Nothing deleted. Folders found: {len(folders)}.")
        return 0
    if failed:
        fail(f"Could not delete {failed} of {len(folders)} folders. Freed {fmt_bytes(freed)}.")
        return 1
    ok(f"Build folder cleanup complete. Freed {fmt_bytes(freed)}.")
    return 0


def _delete_installer_dir(folder: Path) -> None:
    """
    Delete folder while holding its lock, so a build running there is never removed underneath
    it.
    """
    try:
        with DirLock(folder / LOCK_FILE):
            for entry in folder.iterdir():
                if entry.name == LOCK_FILE:
                    continue
                if entry.is_dir() and not entry.is_symlink():
                    shutil.rmtree(entry)
                else:
                    entry.unlink()
            (folder / LOCK_FILE).unlink()
        folder.rmdir()
    except OSError as exc:
        raise InstallerError(
            f"Could not delete {folder}: {exc.strerror or exc} ({exc.filename or folder}).",
            "It may hold files owned by root from an older version of this script; remove "
            f"it with: sudo rm -rf -- '{folder}'",
        ) from exc


def _occupied_prefix(prefix: Path, state: dict[str, Any] | None) -> None:
    if state and state.get("state") == "complete":
        raise InstallerError(
            f"GCC is already installed in {prefix}.",
            "Use --switch-only to select it. Preview removal of all managed releases with "
            f"--cleanup --dry-run --prefix-root {prefix.parent}.",
        )
    if state and state.get("state") in ("installing", "unverified"):
        warn(f"{prefix} holds an incomplete installation from an earlier run of this script.")
        report_row(
            "About",
            "That run stopped while copying files there, or its checks failed, so the folder is "
            "not a usable compiler. Deleting it lets this run install a complete one.",
        )
        if interactive() and confirm(
            f"Delete {prefix} so it can be installed again?", default=False
        ):
            privileged_rmtree(prefix)
            ok(f"Deleted {prefix}")
            return
        raise InstallerError(
            f"{prefix} is not empty.",
            f"Remove it (sudo rm -rf '{prefix}') and run again; a finished build can be resumed "
            "without compiling again.",
        )
    raise InstallerError(
        f"{prefix} already exists and was not created by this script.",
        "Choose another --prefix-root or move that directory away.",
    )


class Session:
    """One locked run for one GCC release, split into phases."""

    def __init__(
        self,
        args: argparse.Namespace,
        phases: Phases,
        work_dir: Path,
        installer: Path,
        version: Version,
        prefix: Path,
        languages: list[str],
        *,
        keeper: SudoKeeper | None = None,
        confirmed: bool = False,
        distro: Distro | None = None,
    ) -> None:
        self.args, self.phases = args, phases
        self.distro = distro or Distro("debian", "Debian", True)
        self.has_isl = True
        # confirmed: the build was already approved for the whole batch.
        self.confirmed = confirmed
        self.version, self.ver = version, vstr(version)
        self.installer, self.prefix, self.languages = installer, prefix, languages
        self.legacy = (
            work_dir == Path(__file__).resolve().parent and args.work_dir == DEFAULT_WORK_DIR
        )
        self.logs = installer / "logs"
        self.verify_dir = installer / "verify"
        self.build = installer / "build"
        self.src = installer / f"gcc-{self.ver}"
        self.tarball = work_dir / f"gcc-{self.ver}.tar.xz"
        self.sig = self.verify_dir / f"gcc-{self.ver}.tar.xz.sig"
        self.keyring = self.verify_dir / "gnu-keyring.gpg"
        self.trusted = {**GCC_RELEASE_KEYS, **parse_fingerprints(args.trust_key)}
        self.stage = installer / "stage"
        self.tarball_urls = [f"{b}gcc-{self.ver}/gcc-{self.ver}.tar.xz" for b in TARBALL_URL_BASES]
        self.timings: dict[str, float] = {}
        self.manifest: dict[str, Any] = {
            "version": self.ver,
            "script": SCRIPT_NAME,
            "started": _now(),
            "timings_seconds": self.timings,
        }
        self.own_keeper = keeper is None
        self.keeper = keeper if keeper is not None else SudoKeeper()
        self.runner = Runner(self.logs, verbose=args.verbose)
        self.reused_meta = False
        self.cached = False
        self.tests = TestSummary(False, {}, {})

    def save_manifest(self) -> None:
        write_json(self.installer / "manifest.json", self.manifest)

    @contextlib.contextmanager
    def _timed(self, step: str) -> Iterator[None]:
        started = time.monotonic()
        yield
        self.timings[step] = time.monotonic() - started

    def run(self) -> str:
        """Returns 'installed', 'dry run', 'cancelled' or 'not installed'; raises on failure."""
        ensure_plain_dir(self.logs)
        ensure_plain_dir(self.verify_dir)
        try:
            self.download()
            self.dependencies()
            self.verify()
            self.extract()
            plan, toolchain, resources = self.plan_build()
            settings = build_settings(plan, toolchain, str(self.manifest["tarball_sha256"]))
            prior = read_prior_build(self.build, settings)
            if self.args.dry_run:
                if prior:
                    info(f"{self.build} holds an earlier build: {prior.describe()}.")
                    info(
                        "A real run would offer to resume it."
                        if prior.resumable
                        else "A real run would start over."
                    )
                out()
                ok("Dry run complete. Nothing built or installed.")
                report_row("Source", str(self.src))
                return "dry run"
            mode = self.choose_resume(prior)
            if mode == "cancel" or not self.confirm_build(resources):
                info("Cancelled before building.")
                return "cancelled"
            env = clean_env(
                {
                    "CC": toolchain.cc,
                    "CXX": toolchain.cxx,
                    "CONFIG_SHELL": CONFIG_SHELL,
                    **iconv_include_env(toolchain.iconv_shim),
                }
            )
            self.save_manifest()
            if mode == "fresh":
                self.configure(plan, env, settings)
            if mode != "built":
                self.make(plan, toolchain, env, resumed=mode == "resume")
            if self.args.run_tests and not self.test_suite(plan, toolchain, env):
                return "not installed"
            libdir, libdir32 = self.install(toolchain, env)
            self.verify_install(libdir, libdir32)
        finally:
            if self.own_keeper:
                self.keeper.stop()
        _summary(
            self.phases,
            self.ver,
            self.prefix,
            self.timings,
            self.tests,
            self.installer,
            verbose=self.args.verbose,
        )
        return "installed"

    def download(self) -> None:
        self.phases.start("Downloading")
        with self._timed("download"):
            if self.tarball.is_symlink() or (self.tarball.exists() and not self.tarball.is_file()):
                raise InstallerError(f"{self.tarball} is not a regular file.")
            if not self.tarball.exists():
                found = find_existing_file(self.tarball.name, [Path(__file__).resolve().parent])
                if found:
                    if (
                        found.parent == Path(__file__).resolve().parent
                        and (found.parent / self.installer.name / "build" / BUILD_MARKER).is_file()
                    ):
                        shutil.copyfile(found, self.tarball)
                        info(f"Copied {found} without disturbing the existing build.")
                    else:
                        shutil.move(str(found), str(self.tarball))
                        info(f"Moved {found} to {self.tarball} for verification.")
            self.cached = owned_file(self.tarball)
            if self.cached:
                report_row("Archive", str(self.tarball))
            else:
                download(self.tarball_urls, self.tarball, self.tarball.name)
            self._fetch_signature_files(refresh=False)

    def _fetch_signature_files(self, *, refresh: bool) -> None:
        sig_url = f"{SIGNATURE_URL_BASE}gcc-{self.ver}/gcc-{self.ver}.tar.xz.sig"
        self.reused_meta = False
        for url, path in ((sig_url, self.sig), (KEYRING_URL, self.keyring)):
            if not refresh and owned_file(path):
                self.reused_meta = True
                report_row("Cached", path.name)
            else:
                download([url], path, path.name)

    def dependencies(self) -> None:
        self.phases.start("Build dependencies")
        pkgs = self.distro.packages
        wanted = list(pkgs.build)
        wanted += list(pkgs.test) if self.args.run_tests else []
        wanted += list(pkgs.multilib) if self.args.multilib else []
        optional = list(pkgs.optional)
        optional += list(pkgs.optional_test) if self.args.run_tests else []
        installed = installed_packages(self.distro.family, wanted + optional)
        missing = [p for p in wanted if p not in installed]
        missing_optional = [p for p in optional if p not in installed]
        if not missing and not missing_optional:
            ok("All build packages are installed.")
            return
        if missing:
            report_row("Required", " ".join(missing))
        if missing_optional:
            report_row("Optional", " ".join(missing_optional))
        if self.args.dry_run:
            info("Dry run. Package installation skipped.")
            return
        report_row(
            "About",
            "Required packages are needed to compile GCC. Optional ones enable extra compiler "
            f"features, and the build continues without them. {pkgs.manager} installs them "
            "through sudo.",
        )
        question = f"Install them with {pkgs.manager} now?"
        if not confirm(question, default=True, assume_yes=self.args.yes):
            if missing:
                raise InstallerError("Cannot build without: " + " ".join(missing))
            return
        self.keeper.start(f"installing packages with {pkgs.manager}")
        if self.distro.family == "debian" and self.runner.run(
            "apt-update", [*APT, "update"], privileged_cmd=True, check=False, label="apt update"
        ):
            warn("apt update reported errors (often an unrelated repository). Continuing.")
        if missing:
            self._install_packages(missing)
            now = installed_packages(self.distro.family, missing)
            still = [p for p in missing if p not in now]
            if still:
                hint = f"See the {pkgs.manager} log in {self.logs}."
                raise InstallerError(
                    "Still not installed: " + " ".join(still), f"{hint} {pkgs.hint}".strip()
                )
        for name in missing_optional:
            # One at a time: a package these repositories lack must not block the others.
            self._install_packages([name])
            if name not in installed_packages(self.distro.family, [name]):
                warn(f"Optional package {name} is not available; continuing without it.")

    def _install_packages(self, packages: Sequence[str]) -> None:
        # Success is checked by querying afterwards, since zypper and dnf can exit nonzero over
        # unrelated repository trouble.
        for name, cmd in package_install_commands(self.distro.family, packages):
            self.runner.run(name, cmd, privileged_cmd=True, check=False, label="Packages")

    def verify(self) -> None:
        self.phases.start("Verifying the signature")
        gpgv = find_gpgv()
        if gpgv is None:
            raise InstallerError(
                "gpgv is not installed, so the download cannot be verified.",
                f"Install the {self.distro.packages.gpg} package (a dry run does not install packages).",
            )
        try:
            signature = self._check_signature(gpgv)
        except InstallerError:
            if not self.cached or self.tarball.exists():
                raise
            warn("The saved tarball failed verification. Downloading a fresh copy.")
            download(self.tarball_urls, self.tarball, self.tarball.name)
            signature = self._check_signature(gpgv)
        digest = sha256_file(self.tarball)
        ok(f"Signature verified for {signature.signer}.")
        report_row("Release key", signature.primary_key)
        report_row("SHA256", digest)
        self.manifest.update(
            tarball=str(self.tarball),
            tarball_sha256=digest,
            signing_subkey=signature.signing_key,
            signing_primary_key=signature.primary_key,
            signer=signature.signer,
        )

    def _check_signature(self, gpgv: str) -> Signature:
        if self.reused_meta:
            try:
                return gpgv_verify(self.tarball, self.sig, self.keyring, self.trusted, gpgv)
            except InstallerError:
                warn("Verification failed with the saved signature files. Fetching fresh copies.")
                self._fetch_signature_files(refresh=True)
        return _verify_or_quarantine(self.tarball, self.sig, self.keyring, self.trusted, gpgv)

    def extract(self) -> None:
        self.phases.start("Extracting")
        with self._timed("extract"):
            if shutil.which("xz", path=BUILD_PATH) is None:
                raise InstallerError("xz is not installed.", "Install xz (xz-utils on Debian).")
            digest = str(self.manifest["tarball_sha256"])
            self.src = extract_source(self.tarball, self.installer, self.ver, digest)
        self.languages = resolve_languages(",".join(self.languages), self.src)

    def plan_build(self) -> tuple[BuildPlan, HostToolchain, Resources]:
        self.phases.start("Planning the build")
        triplet = native_triplet()
        toolchain = host_toolchain(self.version[0], self.installer / "iconv-glibc")
        resources = plan_resources(self.args.jobs)
        if resources.jobs > resources.heuristic_jobs:
            warn(
                f"Requested {resources.jobs} jobs. This machine has capacity for about "
                f"{resources.heuristic_jobs}. The build may run out of memory."
            )
        if self.args.multilib:
            check_multilib_headers(self.distro.packages.multilib, dry_run=self.args.dry_run)
        self.has_isl = os.path.isfile(ISL_HEADER)
        plan = build_plan(
            src=self.src,
            version=self.version,
            triplet=triplet,
            prefix=self.prefix,
            languages=self.languages,
            toolchain=toolchain,
            resources=resources,
            portable=self.args.portable,
            pgo=not self.args.no_pgo,
            quick=self.args.quick,
            multilib=self.args.multilib,
            multiarch=self.distro.family == "debian",
            isl=self.has_isl,
        )
        show_plan(
            plan,
            self.src,
            self.build,
            resources,
            toolchain,
            commands=self.args.dry_run or self.args.verbose,
        )
        self.manifest.update(
            prefix=str(self.prefix),
            triplet=triplet,
            languages=self.languages,
            configure_args=plan.configure_args,
            make_target=plan.make_target,
            make_vars=plan.make_vars,
            jobs=plan.jobs,
            jobs_source=resources.jobs_source,
            link_serialization=resources.link_serialization,
            host_compiler=f"gcc {toolchain.version} ({toolchain.real_cc})",
            make=f"{toolchain.make} ({toolchain.make_version})",
            linker=toolchain.ld_version,
            distro=self.distro.pretty,
            distro_family=self.distro.family,
        )
        return plan, toolchain, resources

    def confirm_build(self, resources: Resources) -> bool:
        _preflight_space(self.installer, self.prefix, resources, self.args.yes)
        if self.prefix.exists():
            _occupied_prefix(self.prefix, prefix_state(self.prefix))
        if not self.confirmed and not self.args.yes:
            report_row(
                "About",
                f"Compiles GCC {self.ver} from source with {resources.jobs} parallel jobs. The "
                "CPU stays fully loaded for anything from under an hour to several hours. "
                f"Nothing is written to {self.prefix} until the build has finished. Ctrl-C "
                "stops it, and the same command resumes it later.",
            )
        question = f"Build and install GCC {self.ver} now?"
        if not self.confirmed and not confirm(question, default=True, assume_yes=self.args.yes):
            return False
        self.keeper.start(f"copying the finished build into {self.prefix}")
        return True

    def choose_resume(self, prior: PriorBuild | None) -> str:
        """
        'fresh', 'resume' (make continues), 'built' (skip make) or 'cancel'.

        Continuing in the same build directory is how GCC's bootstrap recovers (gccint, "Makefile":
        finished stages are reused). As with Spack's --dont-restage and crosstool-NG's RESTART,
        resuming is opt-in when nobody can be asked.
        """
        if prior is None:
            if self.args.resume:
                info("--resume: there is no earlier build to continue; starting fresh.")
            return "fresh"
        self.phases.start("Earlier build found")
        report_row("Build", str(self.build))
        report_row("Status", prior.describe())
        reason = prior.obstacle()
        if reason:
            if self.args.resume or self.legacy:
                raise InstallerError(
                    f"Cannot resume it: {reason}.",
                    "Run again with the same options as the interrupted run (--jobs may "
                    "change), or select a different --work-dir to start a separate build.",
                )
            info(f"Starting over: {reason}.")
            return "fresh"
        choice = self._ask_resume(prior)
        if choice != "fresh":
            self.manifest["resumed"] = {
                "state": prior.state,
                "stage": prior.stage,
                "stopped_by": prior.stopped_by,
                "forced": prior.forced,
            }
            self.manifest["configure_args"] = list(prior.configure_args)
            info("Reusing the saved configuration.")
        if choice == "resume" and prior.state == "built":
            return "built"
        return choice

    def _ask_resume(self, prior: PriorBuild) -> str:
        if self.args.resume:
            return "resume"
        if self.args.yes or not interactive():
            if self.legacy:
                raise InstallerError(
                    "An earlier build exists beside the script. Pass --resume to continue it."
                )
            info("Starting over. Use --resume to reuse the build.")
            return "fresh"
        if not prior.clean:
            warn(
                "Files that were being written when it stopped may be incomplete, and make "
                "cannot tell. Starting over is the safe choice."
            )
        out()
        for choice, effect in (
            ("R Resume", "Continue where it stopped. Finished stages are reused."),
            ("S Start over", "Delete the build folder and compile everything again."),
            ("C Cancel", "Change nothing and exit."),
        ):
            out(_cell(choice, "bold", "bcyan") + effect)
        out()
        default = "R" if prior.clean else "S"
        while True:
            answer = ask("Enter R, S or C", default).strip().lower()
            if answer in ("r", "resume"):
                return "resume"
            if answer in ("s", "start over"):
                return "fresh"
            if answer in ("c", "cancel"):
                return "cancel"
            warn("Please answer R, S or C.")

    def _mark_build(
        self, state: str, *, stage: str = "", stopped_by: str = "", forced: bool = False
    ) -> None:
        """Record in the build marker how far the build got (read by read_prior_build)."""
        marker = read_json(self.build / BUILD_MARKER) or {"version": self.ver}
        marker.update(
            state=state, stage=stage, stopped_by=stopped_by, forced=forced, updated=_now()
        )
        write_json(self.build / BUILD_MARKER, marker)

    def configure(self, plan: BuildPlan, env: dict[str, str], settings: dict[str, Any]) -> None:
        self.phases.start("Configuring")
        if self.build.exists() or self.build.is_symlink():
            info(f"Removing the previous build directory {self.build}")
            remove_owned_tree(self.build, self.installer, BUILD_MARKER)
        self.build.mkdir()
        write_json(
            self.build / BUILD_MARKER,
            {
                "version": self.ver,
                "created": _now(),
                "settings": settings,
                "configure_args": plan.configure_args,
                "state": "configuring",
            },
        )
        with self._timed("configure"):
            self.runner.run(
                "configure",
                [CONFIG_SHELL, str(self.src / "configure"), *plan.configure_args],
                env=env,
                cwd=self.build,
                label="Configure",
            )
            self._mark_build("configured")

    def make(
        self, plan: BuildPlan, toolchain: HostToolchain, env: dict[str, str], *, resumed: bool
    ) -> None:
        verb = "Resuming the build" if resumed else "Building"
        self.phases.start(f"{verb} ({plan.make_target}, -j{plan.jobs})")
        report_row("Logs", str(self.logs))
        if not self.args.verbose:
            report_row("Progress", "~ marks an estimate from the previous stage or partial links.")
        self._mark_build("building", stage=current_stage(self.build))
        try:
            # Only count LTO partitions from this build.
            scratch = tempfile.TemporaryDirectory(prefix="gcc-link-", dir=env.get("TMPDIR"))
            with scratch as tmp, self._timed("build"), MemorySampler() as mem:
                self._make_until_done(plan, toolchain, {**env, "TMPDIR": tmp})
        except KeyboardInterrupt as exc:
            self._mark_build(
                "stopped",
                stage=current_stage(self.build),
                stopped_by=signal_name(exc),
                forced=self.runner.forced_stop,
            )
            with contextlib.suppress(OSError):  # the terminal may be gone after SIGHUP
                info(
                    f"Run {SCRIPT_NAME} again with the same options (--jobs may change) to "
                    "resume this build."
                )
            raise
        except InstallerError as exc:
            self._mark_build("failed", stage=current_stage(self.build))
            if resumed:
                advice = (
                    "This build was resumed. If the failure is unexpected, run again and choose S "
                    "(start over) to rule out leftovers from the earlier stop."
                )
            elif self.runner.watch_hit:
                advice = (
                    f"The compiler ran out of memory even at -j{plan.jobs}. Free memory or add "
                    "swap, then run again to resume."
                )
            else:
                advice = "After fixing the cause, run again with the same options to resume. You can lower --jobs."
            raise InstallerError(str(exc), f"{exc.hint}\n{advice}".strip()) from exc
        self._mark_build("built")
        self.manifest.update(build_min_mem_available=mem.minimum, build_dir_bytes=_du(self.build))
        self.save_manifest()

    def _make_until_done(
        self, plan: BuildPlan, toolchain: HostToolchain, env: dict[str, str]
    ) -> None:
        for retry in range(MAX_OOM_RETRIES + 1):
            try:
                self.runner.run(
                    f"build-retry{retry}" if retry else "build",
                    [toolchain.make, f"-j{plan.jobs}", *plan.make_vars, plan.make_target],
                    env=env,
                    cwd=self.build,
                    stage_file=self.build / "stage_current",
                    milestones=BUILD_MILESTONES,
                    watch=OOM_RE,
                    label="Build",
                )
                return
            except InstallerError:
                if not self.runner.watch_hit or plan.jobs == 1 or retry == MAX_OOM_RETRIES:
                    raise
            fewer = max(1, plan.jobs // 2)
            warn(
                f"Out of memory with -j{plan.jobs}: resuming with -j{fewer} (retry {retry + 1} of {MAX_OOM_RETRIES})."
            )
            plan.jobs = fewer
            self.manifest.update(jobs=fewer, oom_retries=retry + 1)
            self.save_manifest()

    def test_suite(self, plan: BuildPlan, toolchain: HostToolchain, env: dict[str, str]) -> bool:
        self.phases.start("Running the test suite (make -k check)")
        with self._timed("tests"):
            self.runner.run(
                "check",
                [toolchain.make, "-k", f"-j{plan.jobs}", "check"],
                env=env,
                cwd=self.build,
                milestones=CHECK_MILESTONES,
                check=False,
                label="Tests",
            )
        self.tests = parse_test_summaries(self.build)
        _report_tests(self.tests)
        self.manifest["tests"] = {
            "ran": self.tests.ran,
            "totals": self.tests.counts,
            "per_suite": self.tests.per_suite,
        }
        if self.tests.ran:
            report = self._test_report()
            if report:
                self.manifest["tests"]["report"] = str(report)
        self.save_manifest()
        bad = self.tests.counts.get("unexpected failures", 0)
        if not self.tests.ran:
            # --run-tests asks for results before installing, and there are none to judge by.
            question = "The test suite produced no results. Install anyway?"
            return confirm(question, default=False, assume_yes=self.args.yes)
        if not bad:
            return True
        info(
            "GCC releases normally show some unexpected failures; compare the report with the "
            f"posts for GCC {self.ver} on {plan.triplet} at "
            "https://gcc.gnu.org/pipermail/gcc-testresults/"
        )
        question = f"{bad} unexpected test failures. Install anyway?"
        return confirm(question, default=True, assume_yes=self.args.yes)

    def _test_report(self) -> Path | None:
        """
        contrib/test_summary, in the gcc-testresults list's format.

        -t keeps it from renaming the .sum files; its output (a mail script) is only saved.
        """
        report = self.logs / "test_summary.txt"
        result = capture(
            ["/bin/sh", str(self.src / "contrib" / "test_summary"), "-t"],
            env=clean_env(),
            cwd=self.build,
            timeout=900,
        )
        if result.returncode != 0 or not result.stdout:
            warn("contrib/test_summary failed: " + (result.stderr.strip() or "no output"))
            return None
        report.write_text(result.stdout, encoding="utf-8")
        info(f"Test report (gcc-testresults format): {report}")
        return report

    def install(self, toolchain: HostToolchain, env: dict[str, str]) -> tuple[str, str]:
        """
        Stage 'make install-strip' as the user (DESTDIR), then copy it into place as root.

        No make recipe runs as root, so the build tree gets no root-owned files, and the prefix is
        created only once a complete staged tree exists.
        """
        self.phases.start("Installing")
        report_row("Prefix", str(self.prefix))
        with self._timed("install"):
            if self.stage.exists() or self.stage.is_symlink():
                remove_owned_tree(self.stage, self.installer, STAGE_MARKER)
            self.stage.mkdir()
            write_json(self.stage / STAGE_MARKER, {"version": self.ver, "created": _now()})
            self.runner.run(
                "install-staged",
                [toolchain.make, f"DESTDIR={self.stage}", "install-strip"],
                env=env,
                cwd=self.build,
                umask=0o022,
                label="Staging",
            )
            if "objc" in self.languages:
                # libobjc's install-strip rule is empty, so it is installed with its plain install
                # target (unstripped).
                self.runner.run(
                    "install-libobjc",
                    [toolchain.make, f"DESTDIR={self.stage}", "install-target-libobjc"],
                    env=env,
                    cwd=self.build,
                    umask=0o022,
                    label="libobjc",
                )
            staged = self.stage / self.prefix.relative_to("/")
            if not (staged / "bin" / "gcc").is_file():
                raise InstallerError(f"The staged installation has no {staged}/bin/gcc.")
            claim_prefix(self.prefix)
            self.manifest["state"] = "installing"
            self._write_state("installing")
            self.runner.run(
                "install",
                ["cp", "-av", "--no-preserve=ownership", "--", f"{staged}/.", str(self.prefix)],
                privileged_cmd=True,
                label="Copying",
            )
            remove_owned_tree(self.stage, self.installer, STAGE_MARKER)
            specs, libdir, libdir32 = install_specs(self.prefix, self.installer, self.args.multilib)
            report_row("RUNPATH", str(specs))
        self.manifest.update(specs=str(specs), runtime_libdir=libdir, prefix_bytes=_du(self.prefix))
        if libdir32:
            self.manifest["runtime_libdir32"] = libdir32
        return libdir, libdir32

    def _write_state(self, state: str) -> None:
        payload = json.dumps({"state": state, "version": self.ver})
        privileged_write(self.prefix / STATE_FILE, payload, self.installer)

    def verify_install(self, libdir: str, libdir32: str = "") -> None:
        self.phases.start("Verifying the installed compiler")
        try:
            checks = smoke_test(
                self.prefix,
                libdir,
                self.languages,
                self.installer / "smoke",
                libdir32,
                graphite=self.has_isl,
            )
        finally:
            clear_progress()
        count = sum(c.passed for c in checks)
        skipped = sum(c.detail.startswith("not run") for c in checks)
        if count == len(checks):
            ok(f"All {count - skipped} compiler checks passed.")
        else:
            fail(f"{len(checks) - count} of {len(checks)} compiler checks failed.")
        for check in checks:
            if check.detail.startswith("not run"):
                info(f"Skipped {check.name}. {check.detail.partition(': ')[2]}")
            elif not check.passed or self.args.verbose:
                detail = f"  {check.detail}" if check.detail else ""
                (ok if check.passed else fail)(check.name + detail)
        self.manifest["smoke_tests"] = [c.__dict__ for c in checks]
        gcc_v = capture([str(self.prefix / "bin" / "gcc"), "-v"], env=clean_env()).stderr
        self.manifest["gcc_v"] = gcc_v.strip()
        passed = all(c.passed for c in checks)
        self.manifest["state"] = "complete" if passed else "unverified"
        self.manifest["finished"] = _now()
        self.save_manifest()
        self._write_state(self.manifest["state"])
        privileged_write(
            self.prefix / "share" / "install_gcc" / "manifest.json",
            json.dumps(self.manifest, indent=2, sort_keys=True) + "\n",
            self.installer,
        )
        if not passed:
            raise InstallerError(
                f"GCC {self.ver} is installed in {self.prefix} but failed verification.",
                f"Build tree and logs are kept in {self.installer}.",
            )


def _verify_or_quarantine(
    tarball: Path, sig: Path, keyring: Path, trusted: dict[str, str], gpgv: str
) -> Signature:
    """On a failed check, rename the tarball aside (never delete it) and re-raise."""
    try:
        return gpgv_verify(tarball, sig, keyring, trusted, gpgv)
    except InstallerError:
        quarantine = tarball.with_name(f"{tarball.name}.invalid-{int(time.time())}")
        os.replace(tarball, quarantine)
        fail(f"Signature check failed; moved the tarball aside as {quarantine.name}")
        raise


def _now() -> str:
    return _dt.datetime.now(_dt.timezone.utc).isoformat(timespec="seconds")


def _du(path: Path) -> int:
    res = capture(["du", "-sb", "--", str(path)], env=clean_env(), timeout=1800)
    try:
        return int(res.stdout.split()[0])
    except (IndexError, ValueError):
        return 0


def _preflight_space(installer: Path, prefix: Path, res: Resources, assume_yes: bool) -> None:
    build_free = free_space(installer)
    prefix_free = free_space(prefix.parent)
    short = []
    if build_free < MIN_BUILD_DISK_GIB * GIB:
        short.append(
            f"{installer}: {fmt_bytes(build_free)} free, ~{MIN_BUILD_DISK_GIB} GiB advised "
            "(--work-dir can point at a larger disk)"
        )
    if prefix_free < MIN_PREFIX_DISK_GIB * GIB:
        short.append(
            f"{prefix.parent}: {fmt_bytes(prefix_free)} free, ~{MIN_PREFIX_DISK_GIB} GiB advised"
        )
    if res.mem_available < LOW_MEMORY_GIB * GIB:
        short.append(f"only {fmt_bytes(res.mem_available)} of memory available")
    for line in short:
        warn(line)
    if short:
        report_row(
            "About",
            "The build may stop partway when disk or memory runs out. It can be resumed after "
            "space is freed.",
        )
    if short and not confirm(
        "Resources look tight. Continue anyway?", default=False, assume_yes=assume_yes
    ):
        raise InstallerError("Stopped: not enough free resources.")


def _report_tests(tests: TestSummary) -> None:
    if not tests.ran:
        warn("No test summaries (*.sum) were produced: the test suite did NOT run.")
        return
    heading("Test results")
    for label, count in tests.counts.items():
        report_row(label.capitalize(), f"{count:,}", col=24)
    for suite, counts in tests.per_suite.items():
        failures = counts.get("unexpected failures", 0)
        successes = counts.get("unexpected successes", 0)
        if failures or successes:
            warn(f"{suite}  {failures:,} unexpected failures, {successes:,} unexpected successes")


def _summary(
    phases: Phases,
    ver: str,
    prefix: Path,
    timings: dict[str, float],
    tests: TestSummary,
    installer: Path,
    *,
    verbose: bool = False,
) -> None:
    phases.start(f"GCC {ver} installed and verified")
    report_row("Compiler", str(prefix / "bin" / "gcc"))
    report_row("Time", fmt_duration(sum(timings.values())))
    if tests.ran:
        passed = tests.counts.get("expected passes", 0)
        failed = tests.counts.get("unexpected failures", 0)
        report_row("Tests", f"{passed:,} passed, {failed:,} unexpected failures")
    report_row("Manifest", str(prefix / "share" / "install_gcc" / "manifest.json"))
    report_row("Logs", str(installer / "logs"))
    if verbose:
        heading("Step times")
        for name, seconds in timings.items():
            report_row(name.capitalize(), fmt_duration(seconds))
        heading("Optional shell and debugger settings")
        report_row("PATH", f"PATH={prefix}/bin:$PATH && export PATH")
        report_row("~/.gdbinit", f"add-auto-load-safe-path {prefix}")


def shell_environment_notes(prefix: Path, environ: dict[str, str]) -> list[str]:
    """
    Settings in the caller's shell that change how the new compiler and its programs behave.

    The build and smoke tests use a clean environment, so they cannot see these.
    """
    notes: list[str] = []
    if environ.get("LD_LIBRARY_PATH"):
        notes.append("LD_LIBRARY_PATH may load an older libstdc++ before this GCC's runtime.")
    conda = environ.get("CONDA_PREFIX")
    if conda and (Path(conda) / "lib" / "libstdc++.so.6").exists():
        notes.append(f"Python extensions in {conda} may use Conda's older libstdc++.")
    path = environ.get("PATH", "")
    for tool in ("as", "ld"):
        found = shutil.which(tool, path=path)
        system = f"/usr/bin/{tool}"
        if found and os.path.realpath(found) != os.path.realpath(system):
            notes.append(f"{prefix}/bin/gcc may use {found} from PATH instead of {system}.")
    return notes


def _offer_cleanup(args: argparse.Namespace, installed: Sequence[Outcome]) -> None:
    """Ask once whether to delete the source and build trees of the releases just installed."""
    dirs = ", ".join(str(o.installer) for o in installed)
    if args.keep_cache or not interactive():
        report_row("Build files", dirs)
        return
    trees = [t for o in installed for t in (o.build, o.src) if t is not None and t.is_dir()]
    if not trees:
        return
    size = sum(_du(t) for t in trees)
    heading("Build files")
    report_row("Folder", dirs)
    report_row("Size", f"{fmt_bytes(size)} of unpacked source and compiled objects")
    report_row(
        "About",
        "GCC is installed and runs without them. They only save time if you reinstall this "
        "exact release. The downloaded tarball and the logs are kept.",
    )
    if not confirm("Delete the build files?", default=True):
        return
    for o in installed:
        _delete_trees(o)


def work_dir_from(args: argparse.Namespace) -> Path:
    path = Path(os.path.abspath(os.path.expanduser(args.work_dir)))
    if not args.work_dir or not SAFE_PATH_RE.fullmatch(str(path)):
        raise UsageError(f"--work-dir must be a path of plain characters: {path}")
    return path


def release_work_dir(requested: Path, ver: str) -> Path:
    # Configured GCC trees contain absolute source and build paths. Resume them in place.
    legacy = Path(__file__).resolve().parent
    folder = legacy / f"gcc_{ver}_installer"
    if (
        requested == Path(DEFAULT_WORK_DIR)
        and not folder.is_symlink()
        and not (folder / "build").is_symlink()
        and owned_file(folder / "build" / BUILD_MARKER)
    ):
        return legacy
    return requested


def validate_args(args: argparse.Namespace) -> None:
    if args.gcc_version is not None:
        for item in args.gcc_version.split(","):
            if item.strip():
                parse_version(item)
    if args.major is not None:
        parse_series(args.major)
    parse_fingerprints(args.trust_key)
    build_flags = {
        "--major": args.major is not None,
        "--gcc-version": args.gcc_version is not None,
        "--trust-key": args.trust_key is not None,
        "--languages": args.languages != ",".join(DEFAULT_LANGUAGES),
        "--jobs": args.jobs is not None,
        "--portable": args.portable,
        "--multilib": args.multilib,
        "--no-pgo": args.no_pgo,
        "--quick": args.quick,
        "--run-tests": args.run_tests,
        "--keep-cache": args.keep_cache,
        "--versioned-commands": args.versioned_commands,
        "--resume": args.resume,
    }
    if args.cleanup:
        conflicts = {
            **build_flags,
            "--clean": args.clean,
            "--switch-only": args.switch_only,
            "--work-dir": args.work_dir != DEFAULT_WORK_DIR,
        }
        used = [f for f, on in conflicts.items() if on]
        if used:
            raise UsageError("--cleanup cannot be combined with " + ", ".join(used) + ".")
    if args.clean:
        used = [f for f, on in {**build_flags, "--switch-only": args.switch_only}.items() if on]
        if used:
            raise UsageError(
                "--clean runs on its own; it cannot be combined with " + ", ".join(used) + "."
            )
    if args.switch_only:
        extra = {"--dry-run": args.dry_run, "--work-dir": args.work_dir != DEFAULT_WORK_DIR}
        used = [f for f, on in {**build_flags, **extra}.items() if on]
        if used:
            raise UsageError("--switch-only cannot be combined with " + ", ".join(used) + ".")


def main(argv: Sequence[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    # A terminal that cannot show a character gets '?' instead of a crash.
    for stream in (sys.stdout, sys.stderr):
        with contextlib.suppress(AttributeError, ValueError):
            if hasattr(stream, "reconfigure"):
                stream.reconfigure(errors="replace")
    S.configure(
        color_enabled("--no-color" in argv, sys.stdout, dict(os.environ)), _unicode_ok(sys.stdout)
    )
    if sys.version_info < MIN_PYTHON:
        fail(f"Python {'.'.join(map(str, MIN_PYTHON))} or newer is required.")
        return 1
    args = build_parser().parse_args(argv)
    install_signal_handlers()
    try:
        validate_args(args)
        if sys.platform != "linux":
            raise InstallerError("This installer runs on Linux only.")
        if args.cleanup:
            explicit = any(a == "--prefix-root" or a.startswith("--prefix-root=") for a in argv)
            return cleanup_installs(
                Path(args.prefix_root) if explicit else None, dry_run=args.dry_run
            )
        if args.clean:
            work_dir = work_dir_from(args)
            if work_dir.exists() or work_dir.is_symlink():
                ensure_private_dir(work_dir)
            legacy = Path(__file__).resolve().parent
            return clean_build_files([work_dir, legacy], dry_run=args.dry_run)
        if args.switch_only:
            check_os(read_os_release())
            if not interactive():
                raise InstallerError("--switch-only needs an interactive terminal.")
            # No phase number here: a lone "1" beside the numbered choices reads as one of them.
            heading("Default compiler")
            switch_menu([args.prefix_root])
            return 0
        return run_install(args)
    except (InstallerError, OSError) as exc:
        _report_error(as_installer_error(exc))
        return 2 if isinstance(exc, UsageError) else 1
    except KeyboardInterrupt as exc:
        with contextlib.suppress(OSError):
            print(file=sys.stderr)
            fail(f"Stopped by {signal_name(exc)}.")
        return 128 + signal_number(exc)


if __name__ == "__main__":
    sys.exit(main())
