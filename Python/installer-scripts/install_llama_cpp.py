#!/usr/bin/env python3
"""
Build and install these CUDA-enabled llama.cpp binaries: llama, llama-cli,
llama-server and install the latest llama-swap release binary alongside them.

Tuned for this host: AMD Ryzen 9 7900X (Zen 4), NVIDIA RTX 4090
(compute capability 8.9), Ubuntu 26.04, system CUDA under /usr/local/cuda.

By default, build the latest published llama.cpp b<N> release with a matching
web UI asset, verified against GitHub's SHA-256 digest. A repeat run exits
before build setup when the retained release and installed files match both
upstream releases. Use --offline to rebuild from that cache. --latest-commit builds
master HEAD instead; untagged HEAD/PR builds may use a recent release UI with
a compatibility warning. --no-web-ui omits the UI. The build fails if the
requested embedding state is not achieved. --offline skips network operations
by the installer and disables CMake FetchContent downloads, using the checkout,
release assets and build number kept by default from an earlier online run.
Use --source-dir DIR to build an existing checkout in place without downloads, the web UI or llama-swap.
Use --no-keep-source to discard installer-owned working folders after success.
It is not a network sandbox for arbitrary upstream build code.

Run without sudo. APT installs missing build packages automatically; --apt
forces an update/install and --no-apt disables APT entirely. The script
escalates only for APT and privileged installs, checking credentials before each privileged phase; sudo may expire during a
long build. System-wide CUDA/driver cleanup is opt-in with --cleanup-cuda and
requires reviewing APT's proposed removals. New binaries are smoke-tested
before replacing the installed copies; ordinary install failures trigger
rollback. Working and installation directories are locked against overlapping
installer runs.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import logging
import os
import platform
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Collection, Iterator, Sequence
from contextlib import AbstractContextManager, ExitStack, contextmanager, nullcontext
from dataclasses import dataclass
from types import TracebackType
from typing import Any, ClassVar, TypedDict

REPO_URL = "https://github.com/ggml-org/llama.cpp"
REPO_DIR = "llama.cpp"
active_repo = REPO_DIR
LLAMA_SWAP_DIR = "llama-swap"
INSTALL_DIR = "/usr/local/bin"  # default for --install-dir
CUDA_HOME = "/usr/local/cuda"

# Default installation retains its existing private OpenMP library location.
# Custom installations get their own runtime, not a shared sibling directory.
# An $ORIGIN-relative RUNPATH works both in staging and after installation.
PRIVATE_LIB_SUBDIR = os.path.join(os.pardir, "lib", "llama.cpp")
CUSTOM_PRIVATE_LIB_SUBDIR = ".llama.cpp-lib"
WORK_OWNER_RECORD = ".llama-cpp-installer-owned"
TOOLCHAIN_RECORD = "llama-cpp-installer-toolchain.json"
SMOKE_TEST_TIMEOUT_SECONDS = 60

# Written into the build tree after each configure. The CMake cache keeps a
# -D value after the flag that set it is dropped, so a kept tree would silently
# reuse a previous run's --cmake-arg values without this record to compare.
CMAKE_ARGS_RECORD = "llama-cpp-installer-cmake-args.json"

# Initial-cache script in the build tree that selects online or offline FetchContent.
FETCHCONTENT_SCRIPT = "llama-cpp-installer-fetchcontent.cmake"

# Also in the build tree: per source commit, its upstream build number and the
# web UI release it was paired with, so --offline can reuse both. Entries are
# pruned to the tips of the checkout's local branches.
SOURCE_RECORD = "llama-cpp-installer-sources.json"

# llama-swap's cache folder records the release its tarball came from.
LLAMA_SWAP_RECORD = "release.json"

# The web UI is placed where upstream's scripts/ui-assets.cmake looks first
# (<ui dir>/dist), as upstream's release workflow does, from the release asset
# llama-<tag>-ui.tar.gz whose single top folder is llama-<tag>/. Tarballs are
# cached inside the build tree. The UI dir is the first of UI_DIRS holding
# ui.h.in: upstream moved it from tools/ui to ui/apps/chat in November 2026,
# and CMake generates ui.h at the same relative path in the build tree.
# Sources with neither (b10000 and older) use a UI layout this does not support.
UPSTREAM_REPO = "ggml-org/llama.cpp"
UI_DIRS = (os.path.join("ui", "apps", "chat"), os.path.join("tools", "ui"))
UI_CACHE = "web-ui"
# Numbered builds include prereleases. Scan until the required assets are ready.
UI_RELEASE_SCAN = 20
UI_RELEASE_PAGE_SIZE = 5
RELEASE_TAG_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
GIT_SHA_RE = re.compile(r"[0-9a-f]{40}")
SHA256_RE = re.compile(r"[0-9a-f]{64}")

# The web UI comes only from the verified release asset, never from CMake's own
# npm build or Hugging Face download, which only warn when they fail. The
# deprecated names still override the new ones when set (ui/apps/chat/CMakeLists.txt),
# so a kept cache loses them. Placed after --cmake-arg values, which may not set
# any of them.
MANAGED_UI_OPTIONS = (
    "LLAMA_BUILD_UI",
    "LLAMA_USE_PREBUILT_UI",
    "LLAMA_BUILD_WEBUI",
    "LLAMA_USE_PREBUILT_WEBUI",
)
MANAGED_UI_ARGS = (
    "-ULLAMA_BUILD_WEBUI",
    "-ULLAMA_USE_PREBUILT_WEBUI",
    "-DLLAMA_BUILD_UI=OFF",
    "-DLLAMA_USE_PREBUILT_UI=OFF",
)

SYSTEM_PACKAGES = (
    "build-essential",
    "ccache",  # upstream: "for faster repeated compilation, install ccache"
    "cmake",
    "git",
    "libssl-dev",  # upstream: HTTPS/TLS support (LLAMA_OPENSSL is ON by default)
    "ninja-build",
)

# CMake target -> binary it produces. llama-app is upstream's unified `llama`
# binary, which the README now leads with: `llama serve`, `llama cli`, `llama
# download`, plus bench, batched-bench, quantize, perplexity, fit-params and
# completion (`llama help all`). llama-cli and llama-server remain for callers
# that use those names; all three link the same llama-*-impl libraries, so the
# extra binaries cost little compile time.
BUILD_TARGETS = {
    "llama-app": "llama",
    "llama-cli": "llama-cli",
    "llama-server": "llama-server",
}

# llama-swap is a separate Go project, not a llama.cpp CMake target, so it is
# installed from its GitHub release (linux_<arch> tarball, verified against the
# GitHub asset digest, or the release checksums file for older releases).
LLAMA_SWAP_REPO = "mostlygeek/llama-swap"
LLAMA_SWAP_BINARY = "llama-swap"
LLAMA_SWAP_ARCHES = {"x86_64": "amd64", "aarch64": "arm64"}
HTTP_TIMEOUT_SECONDS = 60

# Host-compiler warnings turned off for CUDA sources only, per compiler family.
# Clang enables -Wtautological-compare by default, and fattn.cu's
# FATTN_VEC_CASE macro compares GGML_TYPE_F16 with itself by design. nvcc hands
# clang preprocessed host code, so clang cannot tell the comparison came from a
# macro and warns on every expansion.
CUDA_HOST_WARNING_OPT_OUTS = {"Clang": ("-Wno-tautological-compare",)}

# Runtime hardening per the OpenSSF Compiler Options Hardening Guide: the set
# GCC's -fhardened enables, spelled out because clang has no -fhardened. The
# self-built GCC and clang this script prefers lack Ubuntu's built-in defaults,
# and llama-server parses network input. PIE is omitted: both compilers default
# to it. _FORTIFY_SOURCE is undefined first because Ubuntu's GCC predefines it,
# and redefining it warns in every file. _GLIBCXX_ASSERTIONS bounds-checks
# libstdc++ containers in C++ code, at a small CPU-side cost.
HARDENING_COMPILE_FLAGS = (
    "-U_FORTIFY_SOURCE",
    "-D_FORTIFY_SOURCE=3",
    "-D_GLIBCXX_ASSERTIONS",
    "-ftrivial-auto-var-init=zero",
    "-fstack-protector-strong",
    "-fstack-clash-protection",
    "-fcf-protection=full",
)
HARDENING_LINK_FLAGS = ("-Wl,-z,relro", "-Wl,-z,now")

# With both UI options off and no <ui dir>/dist, scripts/ui-assets.cmake ends in
# this message(WARNING). It runs as a `cmake -P` build step whose command line is
# fixed upstream, so it is filtered out of ninja's output instead.
UI_NO_ASSETS_WARNING = "UI: no assets available"
CMAKE_COLOR = re.compile(r"\x1b\[[0-9;]*m")
NINJA_STATUS_RE = re.compile(r"\[\d+/\d+\] ")

# Directories checked, in order, for build tools before falling back to a PATH
# search, so a local install under /usr/local wins over the distro package.
# Copies inside a conda or venv prefix are skipped so the build does not depend
# on which environment was active.
SYSTEM_TOOL_DIRS = ("/usr/local/bin", "/usr/bin")

TOTAL_STEPS = 9

# Heuristic, not a measured requirement: a single-architecture CUDA build plus
# its ccache growth runs to several GiB, so anything under this is worth a look
# before spending twenty minutes on a compile.
LOW_DISK_WARN_GIB = 10


class Log:
    """Timestamped, labelled console output with step banners."""

    LABEL_WIDTH = 5
    INDENT = " " * 14  # len("[mm:ss] ") + LABEL_WIDTH + 1
    RULE_WIDTH = 78
    COLORS: ClassVar[dict[str, str]] = {
        "RUN": "36",
        "OK": "32",
        "WARN": "33",
        "ERROR": "31",
        "STEP": "1;36",
        "CURRENT": "1;32",
        "VERSION": "1;33",
        "DIM": "2",
        "SUCCESS": "1;37;42",
        "FAILURE": "1;37;41",
    }

    def __init__(self, *, total_steps: int) -> None:
        self.total_steps = total_steps
        self.warnings: list[str] = []
        self._color = sys.stdout.isatty() and "NO_COLOR" not in os.environ
        self._t0 = time.monotonic()
        self._step_index = 0
        self._step_t0 = self._t0
        self._step_title: str | None = None

    @staticmethod
    def format_duration(seconds: float) -> str:
        if seconds < 60:
            return f"{seconds:.1f}s"
        minutes, secs = divmod(round(seconds), 60)
        if minutes < 60:
            return f"{minutes}m{secs:02d}s"
        hours, minutes = divmod(minutes, 60)
        return f"{hours}h{minutes:02d}m{secs:02d}s"

    @property
    def elapsed(self) -> float:
        return time.monotonic() - self._t0

    def _paint(self, text: str, key: str) -> str:
        code = self.COLORS.get(key)
        if not self._color or code is None:
            return text
        return f"\033[{code}m{text}\033[0m"

    def _stamp(self) -> str:
        total = int(self.elapsed)
        return f"[{total // 60:02d}:{total % 60:02d}]"

    def _emit(self, label: str, message: str) -> None:
        painted = self._paint(label.ljust(self.LABEL_WIDTH), label)
        print(f"{self._stamp()} {painted} {message}", flush=True)

    def info(self, message: str) -> None:
        self._emit("INFO", message)

    def ok(self, message: str) -> None:
        self._emit("OK", message)

    def checking_releases(self, install_dir: str) -> None:
        print(f"Checking for updates in {self._paint(install_dir, 'STEP')}...", flush=True)

    def up_to_date(self, llama_tag: str, swap_tag: str) -> None:
        width = max(len(llama_tag), len(swap_tag))
        for name, tag in (("llama.cpp", llama_tag), ("llama-swap", swap_tag)):
            print(
                f"{self._paint(name.ljust(10), 'STEP')}  "
                f"{self._paint(tag.ljust(width), 'VERSION')}  "
                f"{self._paint('Up to date', 'CURRENT')}"
            )
        print(self._paint(f"Checked in {self.elapsed:.2f}s", "DIM"))
        print(self._paint("No updates needed", "CURRENT"), flush=True)

    def warning(self, message: str) -> None:
        self.warnings.append(message)
        self._emit("WARN", message)

    def error(self, message: str) -> None:
        self._emit("ERROR", message)

    def command(self, display: str) -> None:
        self._emit("RUN", display)

    def table(self, rows: Sequence[tuple[str, str]]) -> None:
        """Key/value lines aligned to the widest key in this group only.

        A fixed column width leaves a short key like "device" stranded far from
        its value, so the width is computed per group instead.
        """
        if not rows:
            return
        width = min(max(len(key) for key, _ in rows), 26)
        for key, value in rows:
            print(f"{self.INDENT}{key.ljust(width)}  {value}", flush=True)

    def bullet(self, text: str) -> None:
        print(f"{self.INDENT}{self._paint(text, 'DIM')}", flush=True)

    def result_banner(
        self, succeeded: bool, segments: Sequence[str], *, verdict: str | None = None
    ) -> None:
        """Final, unmissable verdict. Always the last output of the run.

        Segments are packed onto lines at the " | " separators, so a fact is
        never split across a line break the way "1" / "warning(s)" was.
        """
        if verdict is None:
            verdict = "BUILD SUCCEEDED" if succeeded else "BUILD FAILED"
        key = "SUCCESS" if succeeded else "FAILURE"
        width = self.RULE_WIDTH
        inner = width - 6  # leading "## " and trailing " ##"

        lines = [verdict]
        current = ""
        for segment in segments:
            candidate = segment if not current else f"{current} | {segment}"
            if len(candidate) <= inner:
                current = candidate
                continue
            if current:
                lines.append(current)
            if len(segment) <= inner:
                current = segment
            else:
                wrapped = textwrap.wrap(segment, inner) or [segment[:inner]]
                lines.extend(wrapped[:-1])
                current = wrapped[-1]
        if current:
            lines.append(current)

        print()
        print(self._paint("#" * width, key), flush=True)
        for line in lines:
            print(self._paint(f"## {line.ljust(inner)} ##", key), flush=True)
        print(self._paint("#" * width, key), flush=True)

    def output(self, text: str, *, limit: int = 20) -> None:
        """Show a captured command's output, indented and length-capped."""
        lines = [line.rstrip() for line in text.splitlines() if line.strip()]
        for line in lines[:limit]:
            self.bullet(line)
        if len(lines) > limit:
            hidden = len(lines) - limit
            self.bullet(f"[{plural(hidden, 'further line')} not shown]")

    def step(self, title: str) -> None:
        self.finish_step()
        self._step_index += 1
        self._step_title = title
        self._step_t0 = time.monotonic()
        rule = "=" * self.RULE_WIDTH
        heading = f"[{self._step_index}/{self.total_steps}] {title}"
        print()
        print(self._paint(rule, "STEP"), flush=True)
        print(self._paint(heading, "STEP"), flush=True)
        print(self._paint(rule, "STEP"), flush=True)

    def finish_step(self) -> None:
        if self._step_title is None:
            return
        title, self._step_title = self._step_title, None
        self.ok(f"{title} in {self.format_duration(time.monotonic() - self._step_t0)}")

    def heading(self, title: str) -> None:
        print()
        print(self._paint(f"{title}", "STEP"), flush=True)
        print(self._paint("-" * self.RULE_WIDTH, "DIM"), flush=True)


log = Log(total_steps=TOTAL_STEPS)


@dataclass(frozen=True)
class CompilerFamily:
    """How to find and version-check one compiler family's C/C++ pair."""

    name: str
    cc: str
    cxx: str
    # GCC 7+ needs -dumpfullversion for the full version; clang rejects that
    # flag but answers -dumpversion with its real version.
    version_flags: tuple[str, ...]


GCC = CompilerFamily("GCC", "gcc", "g++", ("-dumpfullversion", "-dumpversion"))
CLANG = CompilerFamily("Clang", "clang", "clang++", ("-dumpversion",))


@dataclass(frozen=True)
class Toolchain:
    """A version-matched C/C++ compiler pair."""

    family: str
    major: int
    cc: str
    cxx: str
    version: str


@dataclass(frozen=True)
class HostCompiler:
    """The toolchain for C/C++ and nvcc's host side, plus nvcc flags it needs."""

    toolchain: Toolchain
    nvcc_flags: tuple[str, ...] = ()


@dataclass(frozen=True)
class Gpu:
    """One NVIDIA device as reported by the driver."""

    index: int
    name: str
    driver: str
    memory_mib: int
    compute_cap: str

    @property
    def arch(self) -> str:
        """Compute capability as a CMAKE_CUDA_ARCHITECTURES entry (8.9 -> 89)."""
        return self.compute_cap.replace(".", "")


def run(
    cmd: Sequence[str] | str,
    *,
    check: bool = True,
    capture: bool = False,
    env: dict[str, str] | None = None,
    timeout: float | None = None,
    quiet: bool = False,
    show_output: bool = True,
    output_limit: int = 20,
    slow_after: float = 5.0,
    report_duration: bool = True,
) -> subprocess.CompletedProcess[Any]:
    """Run a command with logging.

    capture=True collects stdout/stderr and echoes them indented instead of
    letting them interleave with the script's own output. quiet=True suppresses
    the command echo for high-volume plumbing calls whose result is summarised
    by the caller instead.
    """
    display = cmd if isinstance(cmd, str) else shlex.join(cmd)
    if not quiet:
        log.command(display)

    started = time.monotonic()
    result = subprocess.run(
        cmd,
        check=False,
        env=env,
        timeout=timeout,
        capture_output=capture,
        text=True if capture else None,
        errors="replace" if capture else None,
    )
    duration = time.monotonic() - started

    if capture and show_output and not quiet:
        combined = (result.stdout or "") + (result.stderr or "")
        if combined.strip():
            log.output(combined, limit=output_limit)

    if report_duration and not quiet and duration >= slow_after:
        log.info(f"finished in {log.format_duration(duration)}")

    if check and result.returncode != 0:
        if capture:
            stderr = (result.stderr or "").strip()
            if stderr:
                log.error(stderr.splitlines()[-1])
        raise subprocess.CalledProcessError(
            result.returncode, cmd, result.stdout, result.stderr
        )
    return result


def capture(
    cmd: Sequence[str],
    *,
    env: dict[str, str] | None = None,
    quiet: bool = False,
    show_output: bool = True,
    output_limit: int = 10,
) -> str:
    """Run a command and return stripped stdout."""
    result = run(
        cmd,
        env=env,
        capture=True,
        quiet=quiet,
        show_output=show_output,
        output_limit=output_limit,
    )
    return str(result.stdout or "").strip()


def capture_all(
    cmd: Sequence[str], *, env: dict[str, str] | None = None, timeout: float | None = None,
    quiet: bool = False,
) -> tuple[int, str]:
    """Run a command and return (exit code, stdout and stderr together).

    Some llama.cpp binaries print version and device banners on stderr, so a
    stdout-only read would come back empty. Output is not echoed here; callers
    format it, which avoids printing the same block twice.
    """
    result = run(cmd, env=env, capture=True, check=False, show_output=False, timeout=timeout, quiet=quiet)
    return result.returncode, ((result.stdout or "") + (result.stderr or "")).strip()


def require_executable(command: str, *, env: dict[str, str] | None = None) -> str:
    """Resolve an executable or raise a clear preflight error."""
    search_path = env.get("PATH") if env is not None else None
    executable = shutil.which(command, path=search_path)
    if executable is None:
        raise RuntimeError(f"Required executable not found: {command}")
    return executable


def read_first_match(path: str, pattern: str) -> str | None:
    """Return the first regex group matched in a file, or None."""
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                match = re.search(pattern, line)
                if match is not None:
                    return match.group(1).strip()
    except OSError:
        return None
    return None


def free_disk_gib(path: str) -> float | None:
    """Free space at a path in GiB, or None if it cannot be read."""
    try:
        return shutil.disk_usage(path).free / (1024 ** 3)
    except OSError as error:
        log.info(f"could not read free space for {path}: {error}")
        return None


def host_inventory(*, free_gib: float | None, directory: str) -> dict[str, str]:
    """Collect host facts worth having in a build log."""
    facts: dict[str, str] = {}
    facts["os"] = read_first_match("/etc/os-release", r'^PRETTY_NAME="?([^"\n]+)') or "unknown"
    facts["kernel"] = os.uname().release
    facts["cpu"] = read_first_match("/proc/cpuinfo", r"^model name\s*:\s*(.+)") or "unknown"
    facts["cores"] = f"{os.cpu_count() or '?'} logical"

    mem_kib = read_first_match("/proc/meminfo", r"^MemTotal:\s*(\d+)")
    if mem_kib is not None:
        facts["memory"] = f"{int(mem_kib) / (1024 * 1024):.1f} GiB"

    if free_gib is not None:
        facts["free disk"] = f"{free_gib:.1f} GiB at {directory}"

    facts["python"] = sys.version.split()[0]
    return facts


def gpu_inventory(*, env: dict[str, str]) -> list[Gpu]:
    """Query the driver once for everything the build and the log need."""
    nvidia_smi = shutil.which("nvidia-smi", path=env.get("PATH"))
    if nvidia_smi is None:
        log.warning("nvidia-smi not found; cannot inventory GPUs or query compute capability.")
        return []

    result = run(
        [
            nvidia_smi,
            "--query-gpu=index,name,driver_version,memory.total,compute_cap",
            "--format=csv,noheader,nounits",
        ],
        check=False,
        capture=True,
        env=env,
        show_output=False,
    )
    if result.returncode != 0:
        log.warning("nvidia-smi failed; GPU details unavailable.")
        return []

    gpus: list[Gpu] = []
    for line in str(result.stdout or "").splitlines():
        fields = [field.strip() for field in line.split(",")]
        if len(fields) != 5:
            continue
        try:
            gpus.append(
                Gpu(
                    index=int(fields[0]),
                    name=fields[1],
                    driver=fields[2],
                    memory_mib=int(float(fields[3])),
                    compute_cap=fields[4],
                )
            )
        except ValueError:
            log.warning(f"Could not parse nvidia-smi row: {line!r}")
    return gpus


def cuda_architectures(gpus: Sequence[Gpu]) -> tuple[str, str]:
    """Return (CMAKE_CUDA_ARCHITECTURES value, how it was decided).

    Upstream defaults to -arch=native, which asks nvcc to detect the attached
    hardware and silently falls back to a default architecture when detection
    fails ("nvcc warning : Cannot find valid GPU for '-arch=native'"). The docs
    recommend listing compute capabilities explicitly, so the driver's own
    answer is used and "native" is only a fallback.

    Each entry is <N>-real: device code for the installed GPU only. A bare <N>
    also embeds PTX for that architecture, which these GPUs never use; it would
    only let a future GPU JIT-compile the kernels without a rebuild. Native
    detection resolves to <N>-real too.
    """
    architectures: list[str] = []
    for gpu in gpus:
        if re.fullmatch(r"\d+\.\d", gpu.compute_cap) and f"{gpu.arch}-real" not in architectures:
            architectures.append(f"{gpu.arch}-real")
    if not architectures:
        return "native", "fallback, no compute capability from the driver"
    return ";".join(architectures), "reported by the driver"


def cuda_release(nvcc: str, *, env: dict[str, str]) -> tuple[tuple[int, int], str]:
    """Return ((major, minor), full nvcc version line)."""
    output = capture([nvcc, "--version"], env=env, show_output=False)
    match = re.search(r"\brelease\s+(\d+)\.(\d+)\b", output)
    if match is None:
        raise RuntimeError(f"Could not determine the CUDA version from {nvcc} --version")
    line = next(
        (item.strip() for item in output.splitlines() if "release" in item),
        output.splitlines()[0] if output else "unknown",
    )
    return (int(match.group(1)), int(match.group(2))), line


def _managed_prefixes() -> list[str]:
    """Environment prefixes whose tools should be ignored.

    Deliberately not sys.prefix on its own: under the system interpreter that is
    /usr, which would flag every tool in /usr/bin and /usr/local/bin. Only an
    active venv (prefix differs from base_prefix) or conda's own CONDA_PREFIX
    identifies a real environment.
    """
    prefixes: list[str] = []
    if sys.prefix != sys.base_prefix:
        prefixes.append(sys.prefix)
    conda_prefix = os.environ.get("CONDA_PREFIX")
    if conda_prefix:
        prefixes.append(conda_prefix)
    return [os.path.realpath(prefix) for prefix in prefixes]


def _is_env_managed_tool(path: str) -> bool:
    """True if a tool lives inside a conda/venv prefix rather than the system.

    The build PATH inherits the caller's, and this script is typically launched
    from a conda base env, so a bare PATH search picks up whatever cmake or
    ninja that env ships. That makes the build depend on which env was sourced.
    """
    resolved = os.path.realpath(path)
    for prefix in _managed_prefixes():
        if resolved.startswith(prefix + os.sep):
            return True
    parts = set(resolved.split(os.sep))
    return bool(
        parts & {"conda", "miniconda3", "anaconda3", "miniforge3", "micromamba"}
    ) or ".venv" in parts


def _is_ccache_shim(executable: str) -> bool:
    """True if a compiler path is really a ccache wrapper.

    Ubuntu ships /usr/lib/ccache/gcc-N symlinks pointing at ccache itself. Using
    one as CMAKE_C_COMPILER while GGML_CCACHE=ON wraps it a second time.
    """
    if "ccache" in os.path.normpath(executable).split(os.sep):
        return True
    return os.path.basename(os.path.realpath(executable)) == "ccache"


def tool_version(executable: str, *, env: dict[str, str]) -> tuple[int, ...]:
    """Return a tool's version tuple from its --version output, or ()."""
    result = subprocess.run(
        [executable, "--version"], check=False, capture_output=True, text=True, env=env
    )
    if result.returncode != 0:
        return ()
    match = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", result.stdout)
    if match is None:
        return ()
    return tuple(int(part) for part in match.groups() if part is not None)


def plural(count: int, noun: str, plural_form: str | None = None) -> str:
    """Count with a correctly inflected noun: 1 warning, 2 warnings."""
    if count == 1:
        return f"{count} {noun}"
    return f"{count} {plural_form or noun + 's'}"


def version_text(version: tuple[int, ...]) -> str:
    return ".".join(str(part) for part in version) if version else "unknown"


def require_build_tool(
    command: str, *, env: dict[str, str]
) -> tuple[str, tuple[int, ...]]:
    """Resolve a build tool from SYSTEM_TOOL_DIRS, then PATH, skipping conda/venv copies."""
    candidates: list[str] = []
    for directory in (*SYSTEM_TOOL_DIRS, *env.get("PATH", os.defpath).split(os.pathsep)):
        candidate = os.path.abspath(os.path.join(directory or os.curdir, command))
        if candidate not in candidates and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            candidates.append(candidate)

    if not candidates:
        raise RuntimeError(f"Required executable not found: {command}")

    usable = [item for item in candidates if not _is_env_managed_tool(item)]
    skipped = [item for item in candidates if _is_env_managed_tool(item)]
    for item in skipped:
        log.info(f"ignoring environment-managed {command}: {item}")

    if usable:
        chosen = usable[0]
    else:
        chosen = candidates[0]
        log.warning(f"Only environment-managed copies of {command} found; using {chosen}.")
    return chosen, tool_version(chosen, env=env)


def _compiler_major(
    executable: str, family: CompilerFamily, *, env: dict[str, str]
) -> int:
    output = capture([executable, *family.version_flags], env=env, quiet=True)
    match = re.match(r"(\d+)", output)
    if match is None:
        raise RuntimeError(
            f"Could not determine the {family.name} version from {executable}"
        )
    return int(match.group(1))


def _compiler_version_string(executable: str, *, env: dict[str, str]) -> str:
    output = capture([executable, "--version"], env=env, quiet=True)
    return output.splitlines()[0].strip() if output else "unknown"


def _make_toolchain(
    family: CompilerFamily,
    cc: str,
    cxx: str,
    *,
    expected_major: int | None,
    env: dict[str, str],
    label: str,
) -> Toolchain | None:
    """Validate a compiler pair and return a toolchain, or None with a reason."""
    try:
        cc_major = _compiler_major(cc, family, env=env)
        cxx_major = _compiler_major(cxx, family, env=env)
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        log.info(f"skipping {label}: could not query version ({error})")
        return None

    if cc_major != cxx_major:
        log.info(
            f"skipping {label}: {family.cc} reports {cc_major} but "
            f"{family.cxx} reports {cxx_major}"
        )
        return None
    if expected_major is not None and cc_major != expected_major:
        log.info(f"skipping {label}: mislabeled, reports {cc_major}")
        return None

    return Toolchain(
        family=family.name,
        major=cc_major,
        cc=cc,
        cxx=cxx,
        version=_compiler_version_string(cc, env=env),
    )


def _which_compiler(command: str, search_path: str) -> str | None:
    """Find a real compiler, preferring non-conda/venv copies of the same name.

    Continue beyond ccache shims and environment-managed copies instead of
    letting them hide a usable system compiler of the same version.
    """
    managed: str | None = None
    for directory_name in search_path.split(os.pathsep):
        candidate = os.path.join(directory_name or os.curdir, command)
        if (
            os.path.isfile(candidate)
            and os.access(candidate, os.X_OK)
            and not _is_ccache_shim(candidate)
        ):
            candidate = os.path.abspath(candidate)
            if not _is_env_managed_tool(candidate):
                return candidate
            if managed is None:
                managed = candidate
    return managed


def installed_toolchains(
    family: CompilerFamily, *, env: dict[str, str]
) -> list[Toolchain]:
    """Find usable toolchains of one family, newest major version first."""
    search_path = env.get("PATH", os.defpath)
    version_pattern = re.compile(rf"^{re.escape(family.cc)}-(\d+)$")
    installed_majors: set[int] = set()

    for directory_name in search_path.split(os.pathsep):
        directory = directory_name or os.curdir
        try:
            entries = os.scandir(directory)
        except OSError:
            continue
        with entries:
            for entry in entries:
                match = version_pattern.match(entry.name)
                if match is not None:
                    installed_majors.add(int(match.group(1)))

    log.info(
        f"versioned {family.name} candidates on PATH: "
        + (
            ", ".join(
                f"{family.cc}-{major}"
                for major in sorted(installed_majors, reverse=True)
            )
            or "none"
        )
    )

    toolchains: list[Toolchain] = []
    for major in sorted(installed_majors, reverse=True):
        cc = _which_compiler(f"{family.cc}-{major}", search_path)
        cxx = _which_compiler(f"{family.cxx}-{major}", search_path)
        if cc is None or cxx is None:
            log.info(f"skipping {family.cc}-{major}: no matching {family.cxx}-{major}")
            continue
        toolchain = _make_toolchain(
            family,
            cc,
            cxx,
            expected_major=major,
            env=env,
            label=f"{family.cc}-{major} ({cc})",
        )
        if toolchain is not None:
            toolchains.append(toolchain)

    # Some installs expose only unversioned executables, which is how a
    # hand-built GCC under /usr/local shows up. It is also the OS default
    # (update-alternatives), which may be newer than any versioned name.
    cc = _which_compiler(family.cc, search_path)
    cxx = _which_compiler(family.cxx, search_path)
    if cc is not None and cxx is not None:
        toolchain = _make_toolchain(
            family,
            cc,
            cxx,
            expected_major=None,
            env=env,
            label=f"unversioned {family.cc} ({cc})",
        )
        if toolchain is not None and all(
            existing.major != toolchain.major for existing in toolchains
        ):
            toolchains.append(toolchain)

    return sorted(toolchains, key=lambda item: item.major, reverse=True)


def nvcc_probe(nvcc: str, flags: Sequence[str], *, env: dict[str, str]) -> tuple[bool, str]:
    """Compile an empty kernel with extra nvcc flags; return (accepted, reason)."""
    with tempfile.TemporaryDirectory(prefix="llama-cpp-nvcc-probe-") as temp_dir:
        source_path = os.path.join(temp_dir, "probe.cu")
        with open(source_path, "w", encoding="utf-8") as source_file:
            source_file.write('extern "C" __global__ void probe() {}\n')
        result = run(
            [nvcc, *flags, "-c", source_path, "-o", os.path.join(temp_dir, "probe.o")],
            check=False,
            capture=True,
            env=env,
            quiet=True,
        )

    if result.returncode == 0:
        return True, ""
    lines = ((result.stderr or "") + (result.stdout or "")).strip().splitlines()
    if not lines:
        return False, "nvcc exited without diagnostics"
    # clang ends with a "1 error generated." summary, so the last line is not
    # the reason.
    return False, next((line for line in lines if "error" in line), lines[-1]).strip()


def nvcc_rejects_architectures(
    nvcc: str, architectures: str, *, env: dict[str, str]
) -> list[str]:
    """Check nvcc's supported GPU codes without invoking any host compiler."""
    if architectures == "native":
        return []
    result = run([nvcc, "--list-gpu-code"], env=env, capture=True, check=False, quiet=True)
    supported = set(re.findall(r"\bsm_(\d+)\b", result.stdout or ""))
    if result.returncode or not supported:
        log.warning("nvcc could not list supported GPU architectures; CMake will validate them.")
        return []
    return [arch for arch in plain_architectures(architectures) if arch not in supported]


def plain_architectures(architectures: str) -> list[str]:
    """CMAKE_CUDA_ARCHITECTURES entries without their -real suffix (89-real -> 89)."""
    return [arch.removesuffix("-real") for arch in architectures.split(";") if arch]


def select_gcc_toolchain(nvcc: str, *, env: dict[str, str]) -> HostCompiler:
    """Select the newest installed GCC toolchain accepted by nvcc."""
    toolchains = installed_toolchains(GCC, env=env)
    if not toolchains:
        raise RuntimeError(
            "No usable GCC toolchain was found. Install matching gcc and g++ packages."
        )

    log.info(f"probing {plural(len(toolchains), 'toolchain')} against nvcc")
    rejected: list[str] = []
    for toolchain in toolchains:
        accepted, reason = nvcc_probe(nvcc, ["-ccbin", toolchain.cxx], env=env)
        if accepted:
            log.ok(f"selected {toolchain.version} ({toolchain.cc})")
            return HostCompiler(toolchain)
        log.info(f"GCC {toolchain.major} rejected by nvcc: {reason}")
        rejected.append(f"GCC {toolchain.major}: {reason}")

    details = "\n".join(f"  - {failure}" for failure in rejected)
    raise RuntimeError(
        f"nvcc rejected every installed GCC toolchain:\n{details}\n"
        "Install a host compiler supported by this CUDA toolkit."
    )


def select_clang_toolchain(
    nvcc: str, *, env: dict[str, str], allow_unsupported: bool = False
) -> HostCompiler:
    """Prefer the newest clang nvcc accepts; bypass its guard only by request."""
    toolchains = installed_toolchains(CLANG, env=env)
    if not toolchains:
        raise RuntimeError(
            "No usable clang toolchain was found on PATH. Install matching clang "
            "and clang++, or run without --clang to build with GCC."
        )
    rejected: list[str] = []
    for toolchain in toolchains:
        accepted, reason = nvcc_probe(nvcc, ["-ccbin", toolchain.cxx], env=env)
        if accepted:
            log.ok(f"selected {toolchain.version} ({toolchain.cc})")
            return HostCompiler(toolchain)
        log.info(f"Clang {toolchain.major} rejected by nvcc: {reason}")
        if allow_unsupported:
            override = ("-allow-unsupported-compiler",)
            accepted, override_reason = nvcc_probe(
                nvcc, [*override, "-ccbin", toolchain.cxx], env=env
            )
            if accepted:
                log.ok(f"selected {toolchain.version} ({toolchain.cc})")
                log.warning(
                    f"Clang {toolchain.major} requires {override[0]}. NVIDIA warns this "
                    "may cause compilation failure or incorrect run time execution."
                )
                return HostCompiler(toolchain, override)
            reason = f"{reason}; with override: {override_reason}"
        rejected.append(f"Clang {toolchain.major}: {reason}")
    details = "\n".join(f"  - {failure}" for failure in rejected)
    raise RuntimeError(
        f"nvcc rejected every installed clang toolchain:\n{details}\n"
        "Install a supported compiler or use GCC. To explicitly risk an unsupported "
        "clang version, add --allow-unsupported-compiler."
    )


def clang_openmp_runtime(toolchain: Toolchain, *, env: dict[str, str]) -> str | None:
    """Resolved path of the libomp clang links for -fopenmp, or None.

    clang links libomp from its own library directory but does not record that
    directory in the binary, so a clang built from source under /opt produces
    binaries the loader cannot start ("libomp.so: cannot open shared object
    file"). None means this clang ships no libomp, and ggml then builds without
    OpenMP.
    """
    reported = capture(
        [toolchain.cc, "-print-file-name=libomp.so"], env=env, quiet=True
    )
    if not os.path.isabs(reported) or not os.path.isfile(reported):
        return None
    return os.path.realpath(reported)


def elf_dynamic(readelf: str, path: str, tag: str, *, env: dict[str, str]) -> list[str]:
    """Values of one dynamic-section tag (NEEDED, SONAME, RUNPATH) of an ELF file.

    Matched on the "(TAG)" column and the bracketed value, not on readelf's
    descriptive text, which is translated under a non-English locale.
    """
    output = capture([readelf, "-d", path], env=env, quiet=True)
    return re.findall(rf"\({re.escape(tag)}\)[^\[]*\[([^\]]*)\]", output)


def reset_stale_cmake_cache(
    build_dir: str, compilers: dict[str, str], extra_args: Sequence[str],
    toolchain_identity: dict[str, list[str | int]],
) -> None:
    """Drop the CMake cache when it was configured with other compilers or --cmake-arg values.

    CMake identifies compilers, nvcc's host compiler included, only on a build
    tree's first configure, so a tree kept with --keep-source would otherwise
    switch between GCC and clang on stale detection results.
    """
    cache = os.path.join(build_dir, "CMakeCache.txt")
    try:
        with open(cache, encoding="utf-8", errors="replace") as handle:
            lines = handle.read().splitlines()
    except FileNotFoundError:
        lines = []
        if not os.path.exists(os.path.join(build_dir, ".ninja_log")):
            return

    cached: dict[str, str] = {}
    for line in lines:
        match = re.match(r"([A-Za-z0-9_]+):[A-Z]+=(.*)$", line)
        if match is not None and match.group(1) in compilers:
            cached[match.group(1)] = match.group(2)
    changed = [name for name, value in compilers.items() if cached.get(name) != value]
    compiler_changed = bool(changed)
    for key, expected in (("CMAKE_CACHEFILE_DIR", build_dir), ("CMAKE_HOME_DIRECTORY", os.path.dirname(build_dir))):
        if any(line.startswith(f"{key}:INTERNAL=") and os.path.realpath(line.partition("=")[2]) != os.path.realpath(expected)
               for line in lines):
            changed.append(key)
    if list(extra_args) != recorded_cmake_args(build_dir):
        changed.append("--cmake-arg values")
    try:
        previous_identity = read_json(os.path.join(build_dir, TOOLCHAIN_RECORD))
    except RuntimeError:
        previous_identity = None
    identity_changed = previous_identity != toolchain_identity
    if identity_changed:
        changed.append("toolchain identity")
    if not changed:
        return
    log.info(
        f"{', '.join(changed)} changed since the last configure; "
        "starting a fresh CMake cache"
    )
    remove_path(cache)
    remove_path(os.path.join(build_dir, "CMakeFiles"))
    # Ninja cannot detect a compiler upgraded in place if command lines did not
    # change. Without its build log, existing outputs must be rebuilt.
    if compiler_changed or identity_changed:
        remove_path(os.path.join(build_dir, ".ninja_log"))
        remove_path(os.path.join(build_dir, ".ninja_deps"))


def recorded_cmake_args(build_dir: str) -> list[str] | None:
    """--cmake-arg values of the build tree's last configure.

    [] when no record exists, which is also how a tree configured before the
    record existed reads. None when the record is unreadable, so the caller
    treats it as changed rather than as empty.
    """
    try:
        with open(os.path.join(build_dir, CMAKE_ARGS_RECORD), encoding="utf-8") as handle:
            recorded = json.load(handle)
    except FileNotFoundError:
        return []
    except (OSError, ValueError):
        return None
    if not isinstance(recorded, list) or not all(isinstance(arg, str) for arg in recorded):
        return None
    return recorded


def record_cmake_args(build_dir: str, extra_args: Sequence[str]) -> None:
    write_json(os.path.join(build_dir, CMAKE_ARGS_RECORD), list(extra_args))


def tool_identity(tools: dict[str, str]) -> dict[str, list[str | int]]:
    """Detect a symlink retarget or an executable replaced at the same path."""
    identities: dict[str, list[str | int]] = {}
    for name, path in tools.items():
        resolved = os.path.realpath(path)
        stat = os.stat(resolved)
        identities[name] = [resolved, stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns]
    return identities


def ccache_counters(*, env: dict[str, str]) -> dict[str, int]:
    """Snapshot ccache's cumulative counters, or {} if unavailable."""
    ccache = shutil.which("ccache", path=env.get("PATH"))
    if ccache is None:
        return {}
    result = run(
        [ccache, "--print-stats"], check=False, capture=True, env=env, quiet=True
    )
    if result.returncode != 0:
        return {}

    counters: dict[str, int] = {}
    for line in str(result.stdout or "").splitlines():
        fields = line.split()
        if len(fields) == 2 and fields[1].lstrip("-").isdigit():
            counters[fields[0]] = int(fields[1])
    return counters


def report_ccache_delta(before: dict[str, int], after: dict[str, int]) -> list[tuple[str, str]]:
    """Report how much of this compile came out of the cache.

    Counter names come from ccache's own --print-stats vocabulary
    (direct_cache_hit, preprocessed_cache_hit, cache_miss). The
    cache_hit_direct spelling belongs to third-party exporters, not to ccache,
    and reading those keys silently yields zero for every build.
    """
    if not before or not after:
        log.info("ccache statistics unavailable; skipping cache accounting")
        return []

    def delta(*keys: str) -> int:
        return sum(after.get(key, 0) - before.get(key, 0) for key in keys)

    hits = delta("direct_cache_hit", "preprocessed_cache_hit")
    misses = delta("cache_miss")
    total = hits + misses
    if total <= 0:
        log.info("ccache recorded no cacheable compilations for this build")
        return []
    return [
        ("ccache hits", f"{hits} of {total} cacheable calls ({hits / total:.0%})"),
        ("ccache misses", str(misses)),
    ]


def remove_path(path: str) -> bool:
    """Delete a file, symlink or directory tree; return whether anything was there."""
    if not os.path.lexists(path):
        return False
    if os.path.islink(path) or not os.path.isdir(path):
        os.remove(path)
    else:
        shutil.rmtree(path)
    return True


@contextmanager
def directory_lock(directory: str, *, purpose: str) -> Iterator[None]:
    """Lock an existing local directory for cooperating installer processes."""
    # Lock the directory inode rather than a removable lockfile. On Linux this
    # requires no write access to /usr/local/bin and leaves no stale lockfile.
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError(f"Another installer is {purpose}: {os.path.abspath(directory)}") from error
        yield
    finally:
        os.close(fd)


def owns_work_dir(path: str) -> bool:
    """Recognize an installer-created directory, never a symlink to one."""
    if os.path.islink(path) or not os.path.isdir(path):
        return False
    marker = os.path.join(path, WORK_OWNER_RECORD)
    if os.path.islink(marker):
        return False
    try:
        with open(marker, encoding="utf-8") as handle:
            return handle.read() == "llama-cpp-installer\n"
    except (OSError, UnicodeError):
        return False


def recognized_checkout(path: str, *, env: dict[str, str]) -> bool:
    """Accept our own checkout or the identifiable layout of the older installer."""
    if os.path.islink(path) or not os.path.isdir(os.path.join(path, ".git")):
        return False
    if owns_work_dir(path):
        return True
    if not os.path.isfile(os.path.join(path, "build", SOURCE_RECORD)):
        return False
    remotes = capture(["git", "-C", path, "remote"], env=env, quiet=True)
    return not remotes


def recognized_swap_cache(path: str) -> bool:
    if os.path.islink(path) or not os.path.isdir(path):
        return False
    if owns_work_dir(path):
        return True
    record = read_json(os.path.join(path, LLAMA_SWAP_RECORD))
    return (
        isinstance(record, dict)
        and valid_tag(record.get("tag")) is not None
        and valid_sha256(record.get("sha256")) is not None
    )


def clean_work_dirs(*, env: dict[str, str]) -> list[str]:
    """Validate every existing folder before deleting any of them."""
    for path, recognized in (
        (REPO_DIR, lambda: recognized_checkout(REPO_DIR, env=env)),
        (LLAMA_SWAP_DIR, lambda: recognized_swap_cache(LLAMA_SWAP_DIR)),
    ):
        if os.path.lexists(path) and not recognized():
            raise RuntimeError(f"Refusing to clean unrecognized path {os.path.abspath(path)}; move it aside or remove it yourself after inspection")
    if os.path.isdir(REPO_DIR):
        dirty = capture(["git", "-C", REPO_DIR, "status", "--porcelain", "--untracked-files=no"], env=env, quiet=True)
        if dirty:
            raise RuntimeError("Refusing to clean a checkout with tracked local changes; save your changes first")
    return [path for path in (REPO_DIR, LLAMA_SWAP_DIR) if remove_path(path)]


def remove_work_dirs(paths: Sequence[str]) -> list[str]:
    """Delete working folders after a successful install; return those left behind.

    Runs only once the binaries are installed and verified, so a folder that
    cannot be deleted is a warning, not a failed install.
    """
    remaining: list[str] = []
    for path in paths:
        location = os.path.abspath(path)
        if os.path.lexists(path) and not owns_work_dir(path):
            log.warning(f"preserving pre-existing folder {location}; inspect it before using --clean")
            remaining.append(path)
            continue
        try:
            removed = remove_path(path)
        except OSError as error:
            log.warning(f"could not remove {location}: {error}; run with --clean to retry")
            remaining.append(path)
            continue
        if removed:
            log.ok(f"removed {location}")
    return remaining


def describe_head(repo_dir: str, *, env: dict[str, str]) -> dict[str, str]:
    """Return identifying details for the checked-out commit."""
    separator = "\x1f"
    fields = capture(
        [
            "git",
            "-C",
            repo_dir,
            "log",
            "-1",
            f"--pretty=format:%H{separator}%h{separator}%s{separator}%an{separator}%aI",
        ],
        env=env,
        quiet=True,
    ).split(separator)
    keys = ("sha", "short_sha", "subject", "author", "authored")
    head = dict(zip(keys, fields, strict=False))
    for key in keys:
        head.setdefault(key, "unknown")
    return head


def sync_repo(
    repo_dir: str,
    repo_url: str,
    ref: str,
    local_branch: str,
    *,
    env: dict[str, str],
    offline: bool = False,
    refill: str = "",
) -> None:
    """Check out the newest commit of ref, reusing repo_dir when it exists.

    A shallow fetch into an existing checkout downloads only what changed and
    keeps the build tree, so ninja and ccache rebuild only what changed too.
    Offline, the local branch an earlier online run made for the same ref is
    checked out instead, with no fetch; refill names that online run.
    """
    if os.path.islink(repo_dir):
        raise RuntimeError(f"Refusing to use a symlink as a working checkout: {repo_dir}")
    if os.path.islink(os.path.join(repo_dir, "build")):
        raise RuntimeError(f"Refusing to use a symlink as the build directory: {repo_dir}/build")
    if offline and not os.path.isdir(os.path.join(repo_dir, ".git")):
        raise RuntimeError(
            f"no kept checkout at {os.path.abspath(repo_dir)}; run online first: {refill}"
        )
    if not os.path.lexists(repo_dir):
        run(["git", "init", "--quiet", repo_dir], env=env)
        atomic_write(os.path.join(repo_dir, WORK_OWNER_RECORD), b"llama-cpp-installer\n")
    elif not os.path.isdir(os.path.join(repo_dir, ".git")):
        raise RuntimeError(
            f"{os.path.abspath(repo_dir)} exists but is not a git checkout; "
            "move it aside or remove it after inspection"
        )
    else:
        if not recognized_checkout(repo_dir, env=env):
            raise RuntimeError(
                f"{os.path.abspath(repo_dir)} is not a recognized installer checkout; "
                "move it aside before running the installer"
            )
        log.info(f"reusing existing checkout at {os.path.abspath(repo_dir)}")
        # Tracked edits only: checkout -B would carry them onto the new commit or
        # refuse, and the ignored build/ tree must not count as a change.
        dirty = capture(
            ["git", "-C", repo_dir, "status", "--porcelain", "--untracked-files=no"],
            env=env,
            quiet=True,
        )
        if dirty:
            raise RuntimeError(
                f"{os.path.abspath(repo_dir)} has local changes to tracked files; "
                "save or discard them before running the installer"
            )

    if offline:
        branch_ref = f"refs/heads/{local_branch}"
        found = run(
            ["git", "-C", repo_dir, "show-ref", "--verify", "--quiet", branch_ref],
            env=env,
            check=False,
            quiet=True,
        )
        if found.returncode != 0:
            hint = ("; for an older master cache, use --offline --latest-commit"
                    if local_branch == "release" else "")
            raise RuntimeError(
                f"the kept checkout has no {local_branch} branch; run online first: {refill}{hint}"
            )
        if GIT_SHA_RE.fullmatch(ref):
            tip = capture(
                ["git", "-C", repo_dir, "rev-parse", "--verify", f"{branch_ref}^{{commit}}"],
                env=env,
                quiet=True,
            )
            if tip != ref:
                raise RuntimeError(f"branch {local_branch} is at {tip}, not the requested {ref}")
        run(["git", "-C", repo_dir, "checkout", "--quiet", "--no-overwrite-ignore", local_branch, "--"], env=env)
        return

    run(["git", "-C", repo_dir, "fetch", "--depth", "1", repo_url, ref], env=env)
    run(
        ["git", "-C", repo_dir, "checkout", "--quiet", "--no-overwrite-ignore", "-B", local_branch, "FETCH_HEAD"],
        env=env,
    )


def local_branch_tips(repo_dir: str, *, env: dict[str, str]) -> set[str]:
    """Commit SHAs at the tips of the checkout's local branches."""
    output = capture(
        ["git", "-C", repo_dir, "for-each-ref", "--format=%(objectname)", "refs/heads"],
        env=env,
        quiet=True,
    )
    return set(output.split())


def build_number_arg(build_number: int | None) -> str:
    """The CMake argument for the build number.

    Upstream derives LLAMA_BUILD_NUMBER only when it is not defined, and a kept
    cache would otherwise keep the number of whatever commit set it last.
    """
    if build_number is None:
        return "-ULLAMA_BUILD_NUMBER"
    return f"-DLLAMA_BUILD_NUMBER={build_number}"


def check_managed_cmake_args(extra_args: Sequence[str]) -> None:
    """Keep configure mode, output paths, and installer invariants under our control."""
    managed = {
        *MANAGED_UI_OPTIONS,
        "CMAKE_C_COMPILER", "CMAKE_CXX_COMPILER", "CMAKE_CUDA_COMPILER",
        "CMAKE_CUDA_HOST_COMPILER", "CMAKE_MAKE_PROGRAM", "CMAKE_GENERATOR",
        "CMAKE_HOME_DIRECTORY", "CMAKE_CACHEFILE_DIR", "CMAKE_TOOLCHAIN_FILE",
        "CUDAToolkit_ROOT", "CMAKE_EXECUTABLE_SUFFIX",
        "BUILD_SHARED_LIBS", "GGML_BACKEND_DL", "GGML_CUDA", "LLAMA_USE_SYSTEM_GGML",
        "FETCHCONTENT_FULLY_DISCONNECTED", "LLAMA_BUILD_NUMBER", "LLAMA_BUILD_COMMIT",
    }
    for arg in extra_args:
        match = re.match(r"-D([A-Za-z_][A-Za-z0-9_]*)(?::[A-Za-z]+)?=", arg)
        if match is not None and (match.group(1) in managed or
                                  re.fullmatch(r"CMAKE_RUNTIME_OUTPUT_DIRECTORY(?:_.*)?", match.group(1))):
            raise RuntimeError(f"--cmake-arg cannot set {match.group(1)}; it is managed by the installer")
        # A configure-only diagnostic flag is safe. Mode switches (-N, --build,
        # -P), path switches (-S/-B) and cache-unset globs are not: they can make
        # a successful CMake exit leave us building an older or different tree.
        if match is None and not re.fullmatch(
            r"(?:-W(?:no-)?(?:error=)?[A-Za-z0-9_-]+|--(?:trace(?:-expand)?|debug-(?:output|find|trycompile)|fresh|warn-uninitialized|no-warn-unused-cli|log-level=[A-Za-z]+))",
            arg,
        ):
            raise RuntimeError(f"Unsupported --cmake-arg {arg!r}; use KEY=VALUE or a supported configure diagnostic flag")


def online_command(args: argparse.Namespace) -> str:
    """The online run that fills the caches this offline run needs."""
    command = [sys.argv[0] or "llama_cpp_installer.py"]
    if args.beta is not None:
        command += ["--beta", str(args.beta)]
    elif args.ref_tag is not None:
        command += ["-r", args.ref_tag]
    elif args.latest_commit:
        command.append("--latest-commit")
    if not args.web_ui:
        command.append("--no-web-ui")
    return shlex.join(command)


def upstream_build_number(
    repo_dir: str, repo_url: str, *, env: dict[str, str]
) -> tuple[int | None, int | None]:
    """Return (build number for HEAD, newest b tag upstream has).

    llama.cpp derives LLAMA_BUILD_NUMBER from `git rev-list --count HEAD`, which
    a --depth 1 clone reports as 1. Upstream tags master commits as b<NUM> via
    its release workflow, so ask the remote which tag points at this exact
    commit and pass the real number through instead of shipping a binary that
    claims "build 1".
    """
    head = capture(["git", "-C", repo_dir, "rev-parse", "HEAD"], env=env, quiet=True)

    # Thousands of refs, so the listing is summarised rather than echoed.
    log.info("querying upstream b<NUM> tags for a build number")
    output = capture(
        ["git", "ls-remote", "--tags", repo_url, "refs/tags/b*"], env=env, quiet=True
    )

    matched: int | None = None
    newest: int | None = None
    tag_count = 0
    for line in output.splitlines():
        parts = line.split("\t")
        if len(parts) != 2:
            continue
        sha = parts[0].strip()
        # Annotated tags also list a dereferenced "<ref>^{}" line.
        ref = parts[1].strip().removesuffix("^{}")
        match = re.fullmatch(r"refs/tags/b(\d+)", ref)
        if match is None:
            continue
        tag_count += 1
        number = int(match.group(1))
        if newest is None or number > newest:
            newest = number
        if sha == head and (matched is None or number > matched):
            matched = number

    log.info(
        f"scanned {tag_count} build tags"
        + (f", newest is b{newest}" if newest is not None else "")
    )
    return matched, newest


def missing_packages(packages: Sequence[str]) -> list[str]:
    """The packages dpkg does not record as installed, in the order given."""
    # dpkg-query exits 1 when any name is unknown but still reports the rest.
    result = run(
        ["dpkg-query", "-W", "-f=${Package} ${db:Status-Status}\n", *packages],
        check=False,
        capture=True,
        quiet=True,
    )
    installed = {
        fields[0]
        for fields in (line.split() for line in str(result.stdout or "").splitlines())
        if len(fields) >= 2 and fields[1] == "installed"
    }
    return [package for package in packages if package not in installed]


def obsolete_cuda_packages(
    inventory: str, cuda_version: tuple[int, int], driver_branch: int
) -> list[str]:
    """Select older toolkit packages and driver packages with installed replacements.

    Keep architecture-qualified names for APT. Unversioned driver packages use
    their Debian version to establish the replacement branch. CUDA packages
    must be NVIDIA-maintained; Ubuntu's versioned driver packages also qualify.
    """
    records = [line.split("\t") for line in inventory.splitlines()]
    if any(len(record) != 5 for record in records):
        raise RuntimeError("Unexpected dpkg inventory; refusing CUDA cleanup")
    installed = [record for record in records if record[3] == "installed"]
    active_toolkit = f"cuda-toolkit-{cuda_version[0]}-{cuda_version[1]}"
    if not any(record[0].split(":")[0] == active_toolkit for record in installed):
        raise RuntimeError("Active CUDA toolkit is not APT-managed; refusing package cleanup")

    def driver_family(package: str) -> tuple[str, str]:
        name, _, arch = package.partition(":")
        name = re.sub(r"-\d+(?:-server)?(?:-open)?$", "", name)
        name = name.removesuffix("-open")
        if name in {"nvidia", "cuda-drivers"}:
            name = "nvidia-driver"
        return name, arch

    replacements = set()
    for package, version, _, _, _ in installed:
        if package.startswith(("nvidia-", "libnvidia-", "xserver-xorg-video-nvidia")):
            branch = re.match(r"(?:\d+:)?(\d+)\.", version)
            if branch and int(branch[1]) == driver_branch:
                replacements.add(driver_family(package))

    targets: set[str] = set()
    nsight_needed: set[str] = set()
    for package, _, maintainer, status, dependencies in records:
        if status not in {"installed", "config-files"}:
            continue
        name = package.split(":")[0]
        if re.fullmatch(r"cuda-nsight-(?:compute|systems)-\d+-\d+", name):
            series = tuple(map(int, name.rsplit("-", 2)[1:]))
            if series >= cuda_version and status == "installed":
                nsight_needed.update(re.findall(r"nsight-(?:compute|systems)-[\d.]+", dependencies))
        cuda_series = re.search(r"-(\d+)-(\d+)(?:-config-common|-local)?$", name)
        if (
            cuda_series
            and tuple(map(int, cuda_series.groups())) < cuda_version
            and re.search(r"@nvidia\.com>\s*$", maintainer)
            and name.startswith(("cuda-", "cccl-", "libcu", "libnv", "libnpp-", "gds-tools-"))
        ):
            targets.add(package)
        old_driver = re.search(r"-(\d+)(?:-server)?(?:-open)?$", name)
        if (
            name.startswith(("nvidia-", "libnvidia-", "xserver-xorg-video-nvidia"))
            and old_driver
            and int(old_driver[1]) < driver_branch
            and driver_family(package) in replacements
        ):
            targets.add(package)

    # Retire versioned Nsight tools only when the retained toolkit has a newer
    # counterpart. APT's preview below protects any other installed consumer.
    for package, _, _, status, _ in records:
        name = package.split(":")[0]
        tool = re.fullmatch(r"(nsight-(?:compute|systems))-([\d.]+)", name)
        if tool and status in {"installed", "config-files"}:
            nsight_version = tuple(map(int, tool[2].split(".")))
            if any(
                needed.startswith(tool[1] + "-")
                and tuple(map(int, needed.removeprefix(tool[1] + "-").split("."))) > nsight_version
                for needed in nsight_needed
            ):
                targets.add(package)
    return sorted(targets)


def cuda_cleanup_inventory() -> str:
    """Read package ownership/state without stripping empty dependency fields."""
    result = run(
        [
            "dpkg-query", "-W",
            "-f=${binary:Package}\t${Version}\t${Maintainer}\t${db:Status-Status}\t${Depends}\n",
        ],
        capture=True, quiet=True,
    )
    return str(result.stdout or "")


# Leave APT keyrings alone: package ownership plus a scan of default source
# files cannot prove a key is unused by custom APT configuration.


def cleanup_old_cuda(
    cuda_version: tuple[int, int], nvcc: str, *, env: dict[str, str]
) -> str:
    """Purge obsolete system packages only after the installed GPU build works.

    APT owns file removal and alternatives updates. Never autoremove, delete
    arbitrary toolkit trees, or accept a preview affecting unrelated packages.
    Package-manager failures remain fatal and leave the build tree for retry.
    """
    if cuda_release(nvcc, env=env)[0] != cuda_version:
        raise RuntimeError("Active CUDA changed during the build; refusing cleanup")
    driver_versions = capture(
        ["nvidia-smi", "--query-gpu=driver_version", "--format=csv,noheader"], quiet=True
    ).splitlines()
    if not driver_versions or any(not re.fullmatch(r"\d+(?:\.\d+)+", value) for value in driver_versions):
        raise RuntimeError("Could not verify the active NVIDIA driver; refusing cleanup")
    driver_branches = {int(value.split(".")[0]) for value in driver_versions}
    if len(driver_branches) != 1:
        raise RuntimeError("GPU driver branches differ; refusing cleanup")
    inventory = cuda_cleanup_inventory()
    targets = obsolete_cuda_packages(inventory, cuda_version, driver_branches.pop())
    if not targets:
        log.ok("no obsolete CUDA or replaced NVIDIA driver packages")
        return "nothing obsolete"

    ensure_sudo(reason="planning obsolete CUDA and NVIDIA driver package removal")
    native_arch = capture(["dpkg", "--print-architecture"], quiet=True)
    apt = ["sudo", "env", "LC_ALL=C", "apt", "-o", "APT::Get::AutomaticRemove=false",
           "-o", "APT::Get::Assume-Yes=false", "-o", "quiet=0"]
    # Simulate with the same privileges/options as the actual purge. APT does
    # not lock during simulation, so the real purge also requires confirmation.
    preview = capture([*apt, "-s", "purge", *targets], quiet=True)
    planned = {
        package.removesuffix(f":{native_arch}")
        for package in re.findall(r"^(?:Purg|Remv) (\S+)", preview, re.MULTILINE)
    }
    if planned != {package.removesuffix(f":{native_arch}") for package in targets} or re.search(r"^(?:Inst|Conf) ", preview, re.MULTILINE):
        raise RuntimeError("APT would change packages outside the cleanup list; nothing purged")
    if cuda_cleanup_inventory() != inventory:
        raise RuntimeError("Package inventory changed during cleanup planning; nothing purged")
    log.info(f"proposed obsolete CUDA/driver packages: {' '.join(targets)}")
    log.warning("Review APT's actual removal list before confirming; other applications may need an older CUDA toolkit.")
    run([*apt, "-o", "DPkg::Lock::Timeout=60", "purge", *targets])
    # Retain driver meta packages that older CUDA releases installed as automatic
    # dependencies, so a later user-initiated autoremove cannot retire the driver.
    automatic = capture(["apt-mark", "showauto"], quiet=True).splitlines()
    driver_roots = [name for name in automatic if name in {"nvidia-open", "cuda-drivers"}]
    if driver_roots:
        run(["sudo", "apt-mark", "manual", *driver_roots])
    run(["sudo", "apt", "check"])
    if cuda_release(nvcc, env=env)[0] != cuda_version:
        raise RuntimeError("CUDA toolkit verification failed after cleanup")
    run(["nvidia-smi"], capture=True, output_limit=4)
    remaining = cuda_cleanup_inventory()
    leftovers = {line.split("\t")[0] for line in remaining.splitlines() if "\tinstalled\t" in line or "\tconfig-files\t" in line}
    if leftovers.intersection(targets):
        raise RuntimeError("Some obsolete CUDA/driver packages remain after cleanup")
    log.ok(f"purged {plural(len(targets), 'obsolete CUDA/driver package')}")
    return f"purged {len(targets)} obsolete packages"


def nearest_existing(path: str) -> str:
    """The path itself if it exists, otherwise its closest existing ancestor."""
    while not os.path.lexists(path):
        parent = os.path.dirname(path)
        if parent == path:
            break
        path = parent
    return path


def needs_sudo(directory: str) -> bool:
    """Whether creating directory if missing and writing into it needs root."""
    return not os.access(nearest_existing(directory), os.W_OK | os.X_OK)


def check_install_dir(
    install_dir: str, *, work_dirs: Sequence[str], names: Collection[str], private_lib_dir: str | None = None,
) -> None:
    """Reject an install folder this run could not use, before anything is built."""
    existing = nearest_existing(install_dir)
    if not os.path.isdir(existing):
        raise RuntimeError(
            f"--install-dir {install_dir} cannot be used: {existing} exists and is not a folder"
        )
    for directory in (install_dir, private_lib_dir):
        if directory is None:
            continue
        ancestor = nearest_existing(directory)
        if not os.path.isdir(ancestor):
            raise RuntimeError(f"Installation path {directory} is blocked by non-directory {ancestor}")
        resolved = os.path.realpath(directory)
        for work_dir in work_dirs:
            work = os.path.realpath(work_dir)
            if os.path.commonpath([resolved, work]) == work:
                raise RuntimeError(f"install path {directory} is inside the {work} working folder")
    for name in names:
        target = os.path.join(install_dir, name)
        if any(os.path.abspath(target) == os.path.abspath(work) for work in work_dirs):
            raise RuntimeError(f"Installation target {target} collides with an installer working directory")
        if os.path.isdir(target) and not os.path.islink(target):
            raise RuntimeError(f"installation target {target} is a directory")


def ensure_dir(path: str, *, sudo: bool) -> None:
    """Create a folder, with sudo if needed; an existing one is left as it is."""
    if os.path.isdir(path):
        return
    run([*(["sudo"] if sudo else []), "install", "-d", "-m", "0755", path])


def ensure_sudo(*, reason: str) -> None:
    """Authenticate at the start of a privileged phase if necessary."""
    cached = subprocess.run(
        ["sudo", "-n", "true"], check=False, capture_output=True
    ).returncode == 0
    if cached:
        log.info(f"sudo credentials already cached ({reason})")
        return
    log.info(f"sudo authentication required ({reason})")
    run(["sudo", "-v"])


def install_atomically(source: str, target: str, *, sudo: bool) -> None:
    """Stage on the target filesystem, then replace exactly the target entry."""
    directory, name = os.path.split(target)
    prefix = ["sudo"] if sudo else []
    staging = capture([*prefix, "mktemp", "-d", "--", os.path.join(directory, f".{name}.XXXXXX")], quiet=True)
    staged = os.path.join(staging, name)
    try:
        run([*prefix, "install", "-m", "0755", "--", source, staged])
        # -T forbids accidentally moving the file inside an existing directory.
        run([*prefix, "mv", "-fT", "--", staged, target])
    finally:
        run([*prefix, "rm", "-f", "--", staged], check=False, quiet=True)
        run([*prefix, "rmdir", "--", staging], check=False, quiet=True)


def installed_file_matches(source: str, target: str, *, sudo: bool) -> bool:
    """Skip only regular files with the intended owner, mode and identical bytes."""
    try:
        info = os.lstat(target)
        if (not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o755
                or info.st_uid != (0 if sudo else os.geteuid())
                or info.st_size != os.path.getsize(source)):
            return False
        with open(source, "rb") as new, open(target, "rb") as old:
            while True:
                block = new.read(1 << 20)
                if block != old.read(1 << 20):
                    return False
                if not block:
                    return True
    except OSError:
        # If it cannot be compared, retain the normal replacement/rollback path.
        return False


def install_verified_set(
    files: Sequence[tuple[str, str, bool]], installed: Sequence[str], *,
    expected_commit: str, expected_build: int | None, expected_swap: str,
) -> dict[str, str]:
    """Replace the set and roll back on an installation or verification error.

    Backups are hard links on the destination filesystem, made before the first
    replacement. This preserves the old inode, ownership, permissions and even
    symbolic links without copying large binaries. Not a crash-proof transaction:
    a hard kill/power loss can leave partial updates and recovery directories.
    """
    backups: list[tuple[str, str | None, bool]] = []
    staged_backups: list[tuple[str, bool]] = []
    attempted = 0
    retain: set[str] = set()
    try:
        for _, target, sudo in files:
            prefix = ["sudo"] if sudo else []
            try:
                mode = os.lstat(target).st_mode
            except FileNotFoundError:
                backups.append((target, None, sudo))
                continue
            if not (stat.S_ISREG(mode) or stat.S_ISLNK(mode)):
                raise RuntimeError(f"Refusing to replace non-file installation target {target}")
            directory, name = os.path.split(target)
            staging = capture([*prefix, "mktemp", "-d", "--", os.path.join(directory, f".{name}.backup.XXXXXX")], quiet=True)
            backup_path = os.path.join(staging, name)
            staged_backups.append((backup_path, sudo))
            run([*prefix, "ln", "-P", "--", target, backup_path])
            backups.append((target, backup_path, sudo))
        for source, target, sudo in files:
            # Count before the call in case the rename succeeded but a later
            # cleanup command or Ctrl+C interrupted the function.
            attempted += 1
            install_atomically(source, target, sudo=sudo)
        return verify_binaries(installed, expected_commit=expected_commit,
                               expected_build=expected_build, expected_swap=expected_swap)
    except (Exception, KeyboardInterrupt):
        if attempted:
            log.warning("Installation did not complete; restoring previous files")
        for target, backup, sudo in reversed(backups[:attempted]):
            prefix = ["sudo"] if sudo else []
            try:
                if backup is None:
                    run([*prefix, "rm", "-f", "--", target])
                else:
                    # If the attempted install failed before replacing the old
                    # inode, mv would complain that these two names are the same.
                    current = run([*prefix, "stat", "-c", "%d:%i", "--", target], capture=True, check=False, quiet=True)
                    old = capture([*prefix, "stat", "-c", "%d:%i", "--", backup], quiet=True)
                    if current.returncode == 0 and current.stdout.strip() == old:
                        continue
                    run([*prefix, "mv", "-fT", "--", backup, target])
            except (Exception, KeyboardInterrupt):
                if backup is not None:
                    retain.add(os.path.dirname(backup))
                logging.getLogger(__name__).exception(
                    "Rollback failed for %s. Recovery backup: %s", target, backup or "none (target did not exist)"
                )
        raise
    finally:
        for backup, sudo in staged_backups:
            staging = os.path.dirname(backup)
            if staging in retain:
                continue
            prefix = ["sudo"] if sudo else []
            run([*prefix, "rm", "-f", "--", backup], check=False, quiet=True)
            result = run([*prefix, "rmdir", "--", staging], check=False, quiet=True)
            if result.returncode:
                log.warning(f"Could not remove installation backup directory {staging}")


def browser_user_agent() -> str:
    agent = os.environ.get("USER_AGENT") or capture(
        ["bash", "-ic", 'printf "%s" "$USER_AGENT"'], quiet=True
    )
    if not agent:
        raise RuntimeError("Set USER_AGENT in the environment or ~/.bashrc before downloading")
    return agent


def http_get(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": browser_user_agent()})
    try:
        with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT_SECONDS) as response:
            return response.read()
    except urllib.error.URLError as error:
        raise RuntimeError(f"download failed: {url}: {error}") from error


def atomic_write(path: str, data: bytes) -> None:
    """Replace path with data so a reader never sees a partial file."""
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    temporary = ""
    try:
        with tempfile.NamedTemporaryFile(dir=parent, prefix=".partial-", delete=False) as handle:
            temporary = handle.name
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
        temporary = ""
    finally:
        if temporary:
            remove_path(temporary)


class UpstreamDataError(RuntimeError):
    """A GitHub API answer that does not have the documented shape."""


def github_json(path: str) -> Any | None:
    """GET a GitHub REST API path; None only when GitHub answers 404."""
    url = f"https://api.github.com/{path}"
    try:
        payload = http_get(url)
    except RuntimeError as error:
        cause = error.__cause__
        if isinstance(cause, urllib.error.HTTPError) and cause.code == 404:
            return None
        raise
    try:
        value = json.loads(payload)
    except ValueError as error:
        raise RuntimeError(f"invalid JSON from {url}") from error
    if value is None:
        raise RuntimeError(f"empty JSON from {url}")
    return value


def github_asset_sha256(digest: object) -> str:
    """The hex SHA-256 from a release asset's "digest" field ("sha256:<hex>").

    GitHub computes it when the asset is uploaded and never changes it.
    """
    match = re.fullmatch(r"sha256:([0-9a-fA-F]{64})", digest) if isinstance(digest, str) else None
    if match is None:
        raise RuntimeError(f"release asset has no valid SHA-256 digest: {digest!r}")
    return match.group(1).lower()


def cached_download(url: str, path: str, expected_sha256: str) -> None:
    """Make path hold the file at url with this SHA-256, reusing a matching copy."""
    if os.path.isfile(path) and _sha256(path) == expected_sha256:
        log.info(f"reusing verified {path}")
        return
    log.command(f"GET {url}")
    data = http_get(url)
    actual = hashlib.sha256(data).hexdigest()
    name = os.path.basename(path)
    if actual != expected_sha256:
        raise RuntimeError(f"{name} checksum mismatch: expected {expected_sha256}, got {actual}")
    atomic_write(path, data)
    log.ok(f"downloaded {name} ({len(data) / (1024 ** 2):.1f} MiB), sha256 verified")


def read_json(path: str) -> object | None:
    """A JSON file's value, None when it does not exist."""
    try:
        with open(path, encoding="utf-8") as handle:
            value: object = json.load(handle)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        raise RuntimeError(f"cannot read {path}: {error}; delete it or run with --clean") from error
    return value


def write_json(path: str, value: object) -> None:
    atomic_write(path, (json.dumps(value, indent=2, sort_keys=True) + "\n").encode())


def valid_sha256(value: object) -> str | None:
    return value if isinstance(value, str) and SHA256_RE.fullmatch(value) else None


def valid_tag(value: object) -> str | None:
    return value if isinstance(value, str) and RELEASE_TAG_RE.fullmatch(value) else None


def ui_asset_name(tag: str) -> str:
    """Upstream's release-publish workflow names the UI tarball this way."""
    return f"llama-{tag}-ui.tar.gz"


@dataclass(frozen=True)
class UiRelease:
    """A llama.cpp release's web UI asset, identified by tag and SHA-256."""

    tag: str
    sha256: str

    @property
    def asset(self) -> str:
        return ui_asset_name(self.tag)


@dataclass(frozen=True)
class SourceRecord:
    """What an online run learned about one source commit."""

    build_number: int | None
    ui: UiRelease | None


def load_source_records(build_dir: str) -> dict[str, SourceRecord]:
    path = os.path.join(build_dir, SOURCE_RECORD)
    value = read_json(path)
    if value is None:
        return {}
    invalid = RuntimeError(f"{path} is not a valid source record; delete it or run with --clean")
    if not isinstance(value, dict):
        raise invalid
    records: dict[str, SourceRecord] = {}
    for sha, entry in value.items():
        if not isinstance(sha, str) or GIT_SHA_RE.fullmatch(sha) is None:
            raise invalid
        if not isinstance(entry, dict) or set(entry) != {"build_number", "ui"}:
            raise invalid
        number, ui = entry["build_number"], entry["ui"]
        if number is not None and (type(number) is not int or number <= 0):
            raise invalid
        release: UiRelease | None = None
        if ui is not None:
            if not isinstance(ui, dict) or set(ui) != {"tag", "sha256"}:
                raise invalid
            tag, digest = valid_tag(ui["tag"]), valid_sha256(ui["sha256"])
            if tag is None or digest is None:
                raise invalid
            release = UiRelease(tag, digest)
        records[sha] = SourceRecord(number, release)
    return records


def save_source_records(
    build_dir: str, records: dict[str, SourceRecord], *, keep: Collection[str]
) -> dict[str, SourceRecord]:
    """Write the records for the commits in keep; return what was written."""
    kept = {sha: record for sha, record in records.items() if sha in keep}
    write_json(
        os.path.join(build_dir, SOURCE_RECORD),
        {
            sha: {
                "build_number": record.build_number,
                "ui": (
                    None
                    if record.ui is None
                    else {"tag": record.ui.tag, "sha256": record.ui.sha256}
                ),
            }
            for sha, record in kept.items()
        },
    )
    return kept


def prune_web_ui_cache(cache_dir: str, records: dict[str, SourceRecord]) -> None:
    """Delete cached UI tarballs no source record refers to."""
    wanted = {record.ui.asset for record in records.values() if record.ui is not None}
    if not os.path.isdir(cache_dir):
        return
    for name in os.listdir(cache_dir):
        if name.startswith("llama-") and name.endswith("-ui.tar.gz") and name not in wanted:
            os.remove(os.path.join(cache_dir, name))


def release_ui_asset(release: object) -> tuple[UiRelease, str] | None:
    """(UI release, download URL) of a GitHub release object, None without a UI asset."""
    if not isinstance(release, dict):
        raise UpstreamDataError("unexpected GitHub release response")
    tag, assets = release.get("tag_name"), release.get("assets")
    if not isinstance(tag, str) or not isinstance(assets, list):
        raise UpstreamDataError("GitHub release response lacks tag_name or assets")
    if valid_tag(tag) is None:
        return None
    name = ui_asset_name(tag)
    for asset in assets:
        if isinstance(asset, dict) and asset.get("name") == name:
            if asset.get("state", "uploaded") != "uploaded":
                continue
            url = asset.get("browser_download_url")
            if not isinstance(url, str) or not url.startswith("https://"):
                raise RuntimeError(f"{name} has no HTTPS download URL")
            return UiRelease(tag, github_asset_sha256(asset.get("digest"))), url
    return None


def latest_llama_release(*, require_ui: bool) -> tuple[str, tuple[UiRelease, str] | None]:
    """Select a published b<N> build, including upstream's rolling prereleases.

    GitHub's /releases/latest endpoint excludes prereleases, which is not the
    release channel llama.cpp uses for its numbered builds. Query the release
    list directly; a newly published build may not have its UI uploaded yet.
    """
    def candidate(release: object) -> tuple[str, tuple[UiRelease, str] | None] | None:
        if not isinstance(release, dict):
            raise UpstreamDataError("unexpected GitHub release response")
        tag = release.get("tag_name")
        if not isinstance(tag, str):
            raise UpstreamDataError("GitHub release response lacks tag_name")
        if release.get("draft") or not re.fullmatch(r"b[1-9]\d*", tag):
            return None
        asset = release_ui_asset(release) if require_ui else None
        if require_ui and asset is None:
            return None
        return tag, asset

    scanned = 0
    for page in range(1, (UI_RELEASE_SCAN + UI_RELEASE_PAGE_SIZE - 1) // UI_RELEASE_PAGE_SIZE + 1):
        releases = github_json(
            f"repos/{UPSTREAM_REPO}/releases?per_page={UI_RELEASE_PAGE_SIZE}&page={page}"
        )
        if not isinstance(releases, list):
            raise UpstreamDataError("unexpected GitHub release list response")
        for release in releases:
            scanned += 1
            found = candidate(release)
            if found is not None:
                return found
        if len(releases) < UI_RELEASE_PAGE_SIZE:
            break
    hint = "; retry when the UI is published, pin a known release with --ref-tag, or use --no-web-ui" if require_ui else "; retry later or pin a known release with --ref-tag"
    raise RuntimeError(f"No published b<N> release{' with a web UI asset' if require_ui else ''} found among {scanned} recent releases{hint}")


def select_ui_release(wanted_tag: str | None, *, pinned: bool) -> tuple[UiRelease, str]:
    """Pick the web UI release for a source; return (release, download URL).

    The UI calls server routes that change between builds (the stream route
    moved from /v1/stream/:conv_id to /v1/stream?conv_id= after b10000), so a
    pinned tag or commit gets its own release's UI or none at all. Untagged
    master and pull requests get the newest b<N> release's, as upstream's own
    UI download falls back to "latest".
    """
    if wanted_tag is not None and valid_tag(wanted_tag) is not None:
        exact = github_json(
            f"repos/{UPSTREAM_REPO}/releases/tags/{urllib.parse.quote(wanted_tag, safe='')}"
        )
        found = None if exact is None else release_ui_asset(exact)
        if found is not None:
            if found[0].tag != wanted_tag:
                raise UpstreamDataError(f"GitHub returned release {found[0].tag} for {wanted_tag}")
            return found
    if pinned:
        what = wanted_tag if wanted_tag is not None else "this commit (no b tag points at it)"
        raise RuntimeError(
            f"no llama.cpp release with a web UI asset matches {what}; the UI must "
            "come from the same build. Pick a b<N> release tag or add --no-web-ui"
        )
    _, asset = latest_llama_release(require_ui=True)
    assert asset is not None  # require_ui guarantees the asset is present.
    return asset


def cached_web_ui(cache_dir: str, release: UiRelease, *, refill: str) -> str:
    """Path of the cached UI tarball after checking its SHA-256."""
    path = os.path.join(cache_dir, release.asset)
    if not os.path.isfile(path):
        raise RuntimeError(f"cached web UI {path} is missing; run online first: {refill}")
    if _sha256(path) != release.sha256:
        raise RuntimeError(f"cached web UI {path} fails its SHA-256 check; run online first: {refill}")
    log.ok(f"web UI {release.tag} verified from cache")
    return path


def validate_ui_archive(archive: tarfile.TarFile, tag: str) -> None:
    """Accept only directories and regular files under llama-<tag>/, with index.html.

    The data extraction filter would also refuse links leaving the folder, but
    the published archives contain none, so none are accepted at all.
    """
    root = f"llama-{tag}"
    found_index = False
    for member in archive.getmembers():
        parts = member.name.split("/")
        if parts[0] != root or ".." in parts or not (member.isdir() or member.isfile()):
            raise RuntimeError(f"unexpected member in the web UI archive: {member.name!r}")
        if member.name == f"{root}/index.html" and member.isfile():
            found_index = True
    if not found_index:
        raise RuntimeError(f"the web UI archive has no {root}/index.html")


def find_ui_dir(repo_dir: str) -> str | None:
    """The source's UI folder relative to repo_dir, None for an unsupported layout."""
    for ui_dir in UI_DIRS:
        if os.path.isfile(os.path.join(repo_dir, ui_dir, "ui.h.in")):
            return ui_dir
    return None


def place_web_ui(
    repo_dir: str, build_dir: str, ui_dir: str, tarball: str | None, tag: str | None
) -> None:
    """Install the UI as <ui_dir>/dist, or remove it when tarball is None.

    ui-assets.cmake embeds <ui_dir>/dist first and, with nothing provisioned,
    whatever an earlier build left in the build tree's own dist, so that one is
    always removed and a stale UI can never be embedded. The new tree is
    extracted and checked before the old one is replaced.
    """
    remove_path(os.path.join(build_dir, ui_dir, "dist"))
    dist = os.path.join(repo_dir, ui_dir, "dist")
    if tarball is None or tag is None:
        remove_path(dist)
        return
    with tempfile.TemporaryDirectory(dir=os.path.dirname(dist), prefix=".dist-") as staging:
        with tarfile.open(tarball, "r:gz") as archive:
            validate_ui_archive(archive, tag)
            archive.extractall(staging, filter="data")
        extracted = os.path.join(staging, f"llama-{tag}")
        if not os.path.isfile(os.path.join(extracted, "index.html")):
            raise RuntimeError(f"the web UI archive extracted without llama-{tag}/index.html")
        remove_path(dist)
        os.rename(extracted, dist)
    log.ok(f"web UI {tag} placed in {dist}")


def embedded_ui(build_dir: str, ui_dir: str) -> bool | None:
    """Whether the generated <ui_dir>/ui.h says assets were embedded; None if absent."""
    try:
        with open(os.path.join(build_dir, ui_dir, "ui.h"), encoding="utf-8") as handle:
            text = handle.read()
    except FileNotFoundError:
        return None
    return re.search(r"^\s*#\s*define\s+LLAMA_UI_HAS_ASSETS\b", text, re.MULTILINE) is not None


def llama_swap_asset(tag: str) -> str:
    machine = platform.machine()
    arch = LLAMA_SWAP_ARCHES.get(machine)
    if arch is None:
        raise RuntimeError(f"no llama-swap release build for this CPU: {machine}")
    return f"llama-swap_{tag.removeprefix('v')}_linux_{arch}.tar.gz"


@dataclass(frozen=True)
class SwapRelease:
    tag: str
    url: str
    sha256: str


def latest_swap_release() -> SwapRelease:
    """Resolve the release without touching the local cache."""
    release = github_json(f"repos/{LLAMA_SWAP_REPO}/releases/latest")
    if not isinstance(release, dict):
        raise UpstreamDataError(f"no latest llama-swap release found at {LLAMA_SWAP_REPO}")
    tag = valid_tag(release.get("tag_name"))
    if tag is None:
        raise RuntimeError(f"unexpected llama-swap release tag: {release.get('tag_name')!r}")
    entries = release.get("assets")
    if not isinstance(entries, list):
        raise UpstreamDataError("llama-swap release response lacks assets")
    assets = {asset["name"]: asset for asset in entries
              if isinstance(asset, dict) and isinstance(asset.get("name"), str)}

    def asset_url(name: str) -> str:
        url = assets.get(name, {}).get("browser_download_url")
        if not isinstance(url, str) or not url.startswith("https://"):
            raise RuntimeError(f"llama-swap {tag} has no HTTPS download URL for {name}")
        return url

    tarball_name = llama_swap_asset(tag)
    url = asset_url(tarball_name)
    digest = assets[tarball_name].get("digest")
    if digest is not None:
        expected = github_asset_sha256(digest)
    else:
        # Older releases may not have GitHub asset digests.
        checksums_name = f"llama-swap_{tag.removeprefix('v')}_checksums.txt"
        for line in http_get(asset_url(checksums_name)).decode().splitlines():
            fields = line.split()
            if len(fields) == 2 and fields[1].removeprefix("*") == tarball_name:
                checksum = valid_sha256(fields[0].lower())
                if checksum is not None:
                    expected = checksum
                    break
        else:
            raise RuntimeError(f"{checksums_name} lists no checksum for {tarball_name}")
    return SwapRelease(tag, url, expected)


def fetch_llama_swap(cache_dir: str, release: SwapRelease) -> tuple[str, str]:
    """Verify and extract the selected release and retain its archive for --offline."""
    if not os.path.lexists(cache_dir):
        os.mkdir(cache_dir)
        atomic_write(os.path.join(cache_dir, WORK_OWNER_RECORD), b"llama-cpp-installer\n")
    elif not recognized_swap_cache(cache_dir):
        raise RuntimeError(f"{cache_dir} is not a recognized installer cache; move it aside")
    tag, url, expected = release.tag, release.url, release.sha256
    tarball_name = llama_swap_asset(tag)
    tarball = os.path.join(cache_dir, tarball_name)
    cached_download(url, tarball, expected)
    # Record before pruning, so an interruption leaves a record whose tarball exists.
    write_json(os.path.join(cache_dir, LLAMA_SWAP_RECORD), {"tag": tag, "sha256": expected})
    for name in os.listdir(cache_dir):
        if name.startswith("llama-swap_") and name.endswith(".tar.gz") and name != tarball_name:
            os.remove(os.path.join(cache_dir, name))
    return extract_llama_swap(tarball, cache_dir), tag


def cached_llama_swap(cache_dir: str, *, refill: str) -> tuple[str, str]:
    """The llama-swap release an online run recorded, verified; return (binary path, tag)."""
    if os.path.islink(cache_dir):
        raise RuntimeError(f"Refusing to use a symlink as a working cache: {cache_dir}")
    path = os.path.join(cache_dir, LLAMA_SWAP_RECORD)
    value = read_json(path)
    if value is None:
        raise RuntimeError(f"no cached llama-swap release in {cache_dir}; run online first: {refill}")
    tag = valid_tag(value.get("tag")) if isinstance(value, dict) else None
    digest = valid_sha256(value.get("sha256")) if isinstance(value, dict) else None
    if tag is None or digest is None:
        raise RuntimeError(f"{path} is not a valid release record; run online first: {refill}")
    tarball = os.path.join(cache_dir, llama_swap_asset(tag))
    if not os.path.isfile(tarball) or _sha256(tarball) != digest:
        raise RuntimeError(f"cached {tarball} is missing or corrupt; run online first: {refill}")
    log.ok(f"llama-swap {tag} verified from cache")
    return extract_llama_swap(tarball, cache_dir), tag


def extract_llama_swap(tarball: str, cache_dir: str) -> str:
    binary = os.path.join(cache_dir, LLAMA_SWAP_BINARY)
    with tarfile.open(tarball, "r:gz") as archive:
        member = archive.getmember(LLAMA_SWAP_BINARY)
        source = archive.extractfile(member) if member.isfile() else None
        if source is None:
            raise RuntimeError(
                f"{os.path.basename(tarball)} has no regular file named {LLAMA_SWAP_BINARY}"
            )
        temporary = ""
        try:
            with source, tempfile.NamedTemporaryFile(dir=cache_dir, prefix=".swap-", delete=False) as handle:
                temporary = handle.name
                shutil.copyfileobj(source, handle)
                os.fchmod(handle.fileno(), 0o755)
            os.replace(temporary, binary)
            temporary = ""
        finally:
            if temporary:
                remove_path(temporary)
    return binary


def _sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def run_ninja(cmd: Sequence[str], *, env: dict[str, str], hide_ui_warning: bool) -> None:
    """Run ninja, dropping upstream's expected no-UI warning block from its output.

    Piping ninja's output to filter it turns off ninja's own one-line progress
    display, so on a terminal the progress line is redrawn here the same way.
    """
    log.command(shlex.join(cmd))
    interactive = sys.stdout.isatty()
    child_env = {**env, "NINJA_STATUS": "[%f/%t] "}
    if interactive:
        # ninja strips compiler colors when its stdout is not a terminal.
        child_env["CLICOLOR_FORCE"] = "1"

    progress_shown = False

    def emit(line: str) -> None:
        nonlocal progress_shown
        if interactive and NINJA_STATUS_RE.match(line):
            width = shutil.get_terminal_size().columns
            if len(line) >= width:
                line = line[: max(width - 4, 0)] + "..."
            sys.stdout.write(f"\r{line}\x1b[K")
            sys.stdout.flush()
            progress_shown = True
            return
        if progress_shown:
            sys.stdout.write("\n")
            progress_shown = False
        print(line, flush=True)

    # Lines of a "CMake Warning at .../ui-assets.cmake" block, held until its
    # closing blank line shows which warning it is.
    block: list[str] | None = None
    skip_reset = False
    with subprocess.Popen(
        cmd,
        env=child_env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    ) as process:
        assert process.stdout is not None
        try:
            for raw in process.stdout:
                line = raw.rstrip("\n")
                # CMake can color the whole warning and put its reset after the blank line.
                if skip_reset:
                    skip_reset = False
                    if line == "\x1b[0m":
                        continue
                if block is not None:
                    block.append(line)
                    if not CMAKE_COLOR.sub("", line).strip():
                        if any(UI_NO_ASSETS_WARNING in item for item in block):
                            skip_reset = line == "" and block[0].startswith("\x1b[")
                        else:
                            for item in block:
                                emit(item)
                        block = None
                elif hide_ui_warning and "ui-assets.cmake:" in line and CMAKE_COLOR.sub("", line).startswith("CMake Warning at "):
                    block = [line]
                else:
                    emit(line)
            for item in block or []:
                emit(item)
        finally:
            if progress_shown:
                sys.stdout.write("\n")
                sys.stdout.flush()
    if process.returncode != 0:
        raise subprocess.CalledProcessError(process.returncode, list(cmd))


def parse_devices(text: str) -> list[str]:
    """Extract unique device lines from `--list-devices` output.

    Upstream currently prints each device twice; the duplicates are collapsed
    here so the log states the real count.
    """
    devices: list[str] = []
    for line in text.splitlines():
        match = re.match(r"\s*([A-Za-z]+\d*):\s*(.+)", line.strip())
        if match is None:
            continue
        entry = f"{match.group(1)}: {match.group(2).strip()}"
        if entry not in devices:
            devices.append(entry)
    return devices


class Verification(TypedDict):
    expected_commit: str
    expected_build: int | None
    expected_swap: str


def verify_versions(
    paths: Sequence[str], *, expected_commit: str, expected_build: int | None,
    expected_swap: str, quiet: bool = False,
) -> dict[str, str]:
    """Check each executable's own build and commit, even on a cache hit."""
    versions: dict[str, str] = {}
    for path in paths:
        returncode, output = capture_all([path, "--version"], timeout=SMOKE_TEST_TIMEOUT_SECONDS, quiet=quiet)
        lines = [line.strip() for line in output.splitlines() if line.strip()]
        if returncode != 0 or not lines:
            last = lines[-1] if lines else "no output"
            raise RuntimeError(f"{path} --version exited {returncode}: {last}")
        name = os.path.basename(path)
        version_line = next((line for line in lines if line.lower().startswith("version:")), lines[0])
        version = re.sub(r"^version:\s*", "", version_line, flags=re.IGNORECASE)
        if name == LLAMA_SWAP_BINARY:
            if not re.match(rf"^{re.escape(expected_swap)}(?:\s|$)", version):
                raise RuntimeError(f"{path} reports {version!r}, expected llama-swap {expected_swap}")
        else:
            # Current version format, plus the older '1234 (abcd123)' format.
            match = re.search(r"\(build (\d+), commit ([0-9a-f]{7,40})\)", version, re.IGNORECASE)
            if match is None:
                match = re.match(r"(\d+)\s+\(([0-9a-f]{7,40})\)", version, re.IGNORECASE)
            if match is None or not expected_commit.lower().startswith(match[2].lower()):
                raise RuntimeError(f"{path} reports {version!r}, expected source commit {expected_commit}")
            if expected_build is not None and int(match[1]) != expected_build:
                raise RuntimeError(f"{path} reports build {match[1]}, expected b{expected_build}")
        versions[name] = version
        if not quiet:
            log.ok(f"{name}: {version}")
    return versions


def verify_binaries(
    paths: Sequence[str], *, expected_commit: str, expected_build: int | None,
    expected_swap: str,
) -> dict[str, str]:
    """Verify executable identity and require an enumerated CUDA device."""
    versions = verify_versions(
        paths, expected_commit=expected_commit, expected_build=expected_build, expected_swap=expected_swap
    )
    cli = next(path for path in paths if os.path.basename(path) == "llama-cli")
    status, output = capture_all([cli, "--list-devices"], timeout=SMOKE_TEST_TIMEOUT_SECONDS)
    devices = parse_devices(output)
    cuda_devices = [device for device in devices if re.match(r"CUDA\d+:", device)]
    log.table([("device", device) for device in devices])
    if status != 0 or not cuda_devices:
        log.output(output)
        raise RuntimeError(f"{cli} failed CUDA device verification")
    log.ok(f"{plural(len(cuda_devices), 'CUDA device')} visible")
    return versions


def verify_staged_binaries(
    sources: dict[str, str], build_dir: str, runtime_copy: tuple[str, str] | None,
    lib_subdir: str, *, expected_commit: str, expected_build: int | None, expected_swap: str,
) -> None:
    """Smoke-test the future layout without touching the currently installed binaries."""
    with tempfile.TemporaryDirectory(prefix=".verify-", dir=build_dir) as staging:
        bin_dir = os.path.join(staging, "bin")
        os.mkdir(bin_dir)
        if runtime_copy is not None:
            lib_dir = os.path.normpath(os.path.join(bin_dir, lib_subdir))
            os.makedirs(lib_dir, exist_ok=True)
            shutil.copy2(runtime_copy[0], os.path.join(lib_dir, os.path.basename(runtime_copy[1])))
        paths = []
        for name, source in sources.items():
            target = os.path.join(bin_dir, name)
            try:
                os.link(source, target)
            except OSError:
                shutil.copy2(source, target)
            paths.append(target)
        verify_binaries(paths, expected_commit=expected_commit,
                        expected_build=expected_build, expected_swap=expected_swap)


# ─── Help screen ─────────────────────────────────────────────────────────────
# The same block is pasted into each standalone script in this folder; keep the copies identical.

_HELP_MAX_WIDTH = 100
_HELP_FLAG_MAX_WIDTH = 28
_HELP_DEFAULT_RE = re.compile(r'\s*(\(default: [^)]*\))$')
_HELP_STYLES = {
    'heading': '\033[1m\033[96m',
    'flag': '\033[92m',
    'value': '\033[93m',
    'bold': '\033[1m',
    'dim': '\033[2m',
}


def _metavar(action: argparse.Action) -> str:
    """Display name for an action's value; argparse also allows a tuple metavar."""
    if isinstance(action.metavar, tuple):
        return ' '.join(action.metavar)
    return action.metavar or action.dest.upper()


def _help_color_enabled() -> bool:
    """Color help on a terminal unless NO_COLOR, TERM=dumb or --no-color opts out; FORCE_COLOR opts in."""
    if os.environ.get('NO_COLOR') or '--no-color' in sys.argv:
        return False
    if os.environ.get('FORCE_COLOR'):
        return True
    return sys.stdout.isatty() and os.environ.get('TERM') != 'dumb'


class HelpParser(argparse.ArgumentParser):
    """ArgumentParser with a short usage line and a grouped, colored help screen.

    Sections are the parser's argument groups, in order. ``examples`` holds
    ``(what it does, arguments after the program name)`` pairs. Automatic -h is
    off, so add ``-h/--help`` with ``action='help'`` to the group it belongs in.
    """

    def __init__(self, *, title: str, version: str = '',
                 examples: Sequence[tuple[str, str]] = (), **kwargs: Any) -> None:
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
            forms: dict[object, str] = {'?': f'[{name}]', '*': f'[{name} ...]', '+': f'{name} ...'}
            parts.append(forms.get(action.nargs, name))
        return parts

    def format_usage(self) -> str:
        return f"usage: {' '.join([self.prog, '[OPTIONS]', *self._positional_usage()])}\n"

    def error(self, message: str):
        self.print_usage(sys.stderr)
        self.exit(2, f"{self.prog}: error: {message}\nRun '{self.prog} --help' to see all options.\n")

    def format_help(self) -> str:
        use_color = _help_color_enabled()

        def paint(text: str, style: str) -> str:
            return f"{_HELP_STYLES[style]}{text}\033[0m" if use_color and text else text

        def help_text(action) -> str:
            text = action.help or ''
            return text % {**vars(action), 'prog': self.prog} if '%' in text else text

        width = min(shutil.get_terminal_size((_HELP_MAX_WIDTH, 24)).columns, _HELP_MAX_WIDTH)
        # Action groups are argparse's only record of section membership and order.
        sections = [
            (group.title or '', [a for a in group._group_actions
                           if a.option_strings and a.help != argparse.SUPPRESS])
            for group in self._action_groups
        ]
        sections = [(title, actions) for title, actions in sections if actions]
        all_options = [a for _, actions in sections for a in actions]

        def split_flags(action) -> tuple[str, str, str]:
            shorts = [o for o in action.option_strings if not o.startswith('--')]
            longs = [o for o in action.option_strings if o.startswith('--')]
            short = ', '.join(shorts) + (', ' if shorts and longs else '')
            metavar = ''
            if action.nargs != 0:
                metavar = _metavar(action)
                if action.nargs in ('+', '*'):
                    metavar += '...'
                elif action.nargs == '?':
                    metavar = f'[{metavar}]'
            return short, ', '.join(longs), metavar

        short_col = max((len(split_flags(a)[0]) for a in all_options), default=0)

        def flag_cell(action) -> tuple[str, str]:
            short, long, metavar = split_flags(action)
            plain = short.rjust(short_col) + long + (f" {metavar}" if metavar else '')
            colored = (' ' * (short_col - len(short)) + paint(short, 'flag')
                       + paint(long, 'flag')
                       + (f" {paint(metavar, 'value')}" if metavar else ''))
            return plain, colored

        flag_width = min(max((len(flag_cell(a)[0]) for a in all_options), default=0),
                         _HELP_FLAG_MAX_WIDTH)
        help_col = 2 + flag_width + 3
        # Too narrow for two columns: put each description under its flags.
        stacked = width - help_col < 24
        text_col = short_col + 4 if stacked else help_col
        text_width = max(width - text_col, 20)

        def row(plain: str, colored: str, text: str) -> list[str]:
            match = _HELP_DEFAULT_RE.search(text)
            body = text[:match.start()] if match else text
            lines = textwrap.wrap(body, text_width, break_on_hyphens=False) or ['']
            if match:
                default = match.group(1)
                if len(lines[-1]) + 1 + len(default) <= text_width:
                    lines[-1] = f"{lines[-1]} {paint(default, 'dim')}".lstrip()
                else:
                    lines.append(paint(default, 'dim'))
            indent = ' ' * text_col
            if stacked or len(plain) > flag_width:
                return [f"  {colored}"] + [indent + line for line in lines]
            first = f"  {colored}{' ' * (help_col - 2 - len(plain))}{lines[0]}"
            return [first] + [indent + line for line in lines[1:]]

        def heading(title: str) -> list[str]:
            return ['', paint(title.upper(), 'heading')]

        out = [paint(self.help_title, 'heading')
               + (paint(f" v{self.help_version}", 'dim') if self.help_version else '')]
        if self.description:
            out += textwrap.wrap(self.description, width, break_on_hyphens=False)

        out += heading("Usage")
        out.append(' '.join([f"  {paint(self.prog, 'bold')}", paint('[OPTIONS]', 'flag'),
                             *(paint(p, 'value') for p in self._positional_usage())]))
        for action in self._actions:
            if not action.option_strings and action.help != argparse.SUPPRESS:
                name = _metavar(action)
                out.append('')
                out += row(name, paint(name, 'value'), help_text(action))

        for title, actions in sections:
            out += heading(title)
            for action in actions:
                out += row(*flag_cell(action), help_text(action))

        if self.help_examples:
            out += heading("Examples")
            for what, cmd_args in self.help_examples:
                out.append(f"  {paint('# ' + what, 'dim')}")
                out.append(f"  {paint('$', 'dim')} {paint(self.prog, 'bold')} {cmd_args}".rstrip())
        out.append('')
        return '\n'.join(out)


def upstream_ref(value: str) -> str:
    """argparse type for --ref-tag: a tag name or a full commit SHA."""
    ref = value.strip().removeprefix("refs/tags/")
    if re.fullmatch(r"[0-9a-fA-F]{40}", ref):
        return ref.lower()
    # Numeric b<NUM> tags are valid even when they resemble short hex SHAs.
    if not re.fullmatch(r"b\d+", ref) and re.fullmatch(r"[0-9a-fA-F]{7,39}", ref):
        raise argparse.ArgumentTypeError(
            f"{value!r} looks like an abbreviated commit SHA; GitHub only serves "
            "full 40-character SHAs, which 'git rev-parse <sha>' prints"
        )
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]*", ref) or ".." in ref:
        raise argparse.ArgumentTypeError(f"{value!r} is not a valid tag name")
    return ref


def cmake_arg(value: str) -> str:
    """Normalize a cache definition; validate pass-through flags before work begins."""
    if value.startswith("-"):
        return value
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*(?::[A-Za-z]+)?=.*", value, flags=re.DOTALL):
        return f"-D{value}"
    raise argparse.ArgumentTypeError(
        f"expected KEY=VALUE or a CMake flag starting with '-', got {value!r}"
    )


def install_dir_path(value: str) -> str:
    """argparse type for --install-dir: an absolute path, taken from the current directory."""
    if not value.strip():
        raise argparse.ArgumentTypeError("the folder name is empty")
    # expanduser covers --install-dir=~/x, which the shell leaves unexpanded.
    return os.path.abspath(os.path.expanduser(value))


# (what it does, arguments after the program name)
HELP_EXAMPLES = [
    ("Build the latest published release with a matching UI and retained caches", ""),
    ("Build a local checkout and install beside it in ~/src/bin", "--source-dir ~/src/llama.cpp"),
    ("Build the newest upstream commit instead (UI may lag behind)", "--latest-commit"),
    ("Discard installer-owned working folders after a successful install", "--no-keep-source"),
    ("Rebuild with no APT activity", "--no-apt"),
    ("Force an APT refresh and build package installation", "--apt"),
    ("Roll back to a known-good upstream release", "-r b11399"),
    ("Try a pull request without replacing the installed binaries", "--beta 12345 -i ~/llama-pr"),
    (
        "Compile every flash-attention K/V cache type pair (much slower build)",
        "--cmake-arg GGML_CUDA_FA_QUANTS=all",
    ),
    ("Use 8 compile jobs to keep the machine responsive", "-j 8"),
    ("Leave out llama-server's built-in web UI", "--no-web-ui"),
    ("Rebuild using assets kept by an earlier online run", "--offline"),
    ("Compile with the newest nvcc-compatible clang instead of GCC", "--clang"),
    ("Opt in to reviewing and purging obsolete CUDA/driver packages", "--cleanup-cuda"),
    ("Delete recognized installer working folders, then exit", "--clean"),
]


def parse_args() -> argparse.Namespace:
    names = list(BUILD_TARGETS.values())
    parser = HelpParser(
        title="llama.cpp CUDA Installer",
        description=(
            f"Build llama.cpp with CUDA support and install {', '.join(names[:-1])} "
            f"and {names[-1]}, plus the latest llama-swap release, to {INSTALL_DIR} "
            "or the --install-dir folder. The latest published release with a matching "
            "UI (unless disabled) is built by default. Repeat runs skip build setup when "
            "both releases and the retained and installed files match. Use --offline "
            "to rebuild from cache. --latest-commit selects upstream "
            f"HEAD, and --ref-tag or --beta selects another source. The {REPO_DIR} and {LLAMA_SWAP_DIR} "
            "working folders are made in the current directory and retained by default "
            "for fast incremental and offline rebuilds. --no-keep-source removes "
            "installer-owned folders after success; legacy folders are preserved unless "
            "explicitly cleaned. APT runs automatically only when build packages are "
            "missing; --apt forces it and --no-apt disables it. Run as a normal user; "
            "sudo is needed only for apt or privileged installs. System-wide CUDA/driver "
            "cleanup is optional with --cleanup-cuda."
        ),
        examples=HELP_EXAMPLES,
    )

    source_group = parser.add_argument_group("Source")
    source = source_group.add_mutually_exclusive_group()
    source.add_argument(
        "-r",
        "--ref-tag",
        type=upstream_ref,
        metavar="REF",
        help=(
            "Build upstream release tag REF (such as b11399) or a full 40-character "
            "commit SHA instead of the latest published release, to pin or roll back to a "
            f"known-good build. Tags are listed at {REPO_URL}/tags. Cannot be "
            "combined with --beta"
        ),
    )
    source.add_argument(
        "--beta",
        type=int,
        metavar="PR",
        help=(
            "Build GitHub pull request number PR instead of the latest published "
            "release; a shallow untagged build normally reports build number 1. Add --install-dir to try "
            "it without replacing your installed binaries. Cannot be combined with "
            "--ref-tag"
        ),
    )
    source.add_argument(
        "--latest-commit", action="store_true",
        help="Build the newest upstream HEAD rather than a published release. Untagged commits may use an older web UI with a compatibility warning",
    )
    source.add_argument(
        "--source-dir", type=install_dir_path, metavar="DIR",
        help=(
            "Build DIR including local edits. Use DIR/build for output. Keep the checkout, "
            "skip downloads, APT, llama-swap and the web UI. Install to bin beside DIR "
            "unless --install-dir selects another folder outside the checkout."
        ),
    )
    source_group.add_argument(
        "--offline",
        action="store_true",
        help=(
            "Rebuild without installer network requests from caches retained by an earlier "
            "online run: the local branch for the same source choice (default release, "
            "--latest-commit, --ref-tag or --beta), its build number, the llama-swap release and, for --web-ui, "
            "the web UI release fetched for that commit. Skips git fetch, GitHub "
            "and all apt use, including CUDA/driver cleanup. Keeps caches unless "
            "--no-keep-source is explicitly given. Disables CMake FetchContent downloads; "
            "arbitrary build code is not network-sandboxed"
        ),
    )

    build = parser.add_argument_group("Build")
    build.add_argument(
        "-j",
        "--jobs",
        type=int,
        default=os.cpu_count() or 4,
        metavar="N",
        help=(
            "Parallel compile jobs, one per CPU thread by default. Lower it to keep "
            "the machine responsive or if the compile runs out of memory "
            "(default: %(default)s)"
        ),
    )
    build.add_argument(
        "--clang",
        action=argparse.BooleanOptionalAction,
        default=False,
        help=(
            "Compile with the newest clang that nvcc accepts rather than the default GCC. "
            "--no-clang selects GCC. "
            "If the binaries link clang's own OpenMP runtime, install a private "
            f"copy to {os.path.normpath(os.path.join(INSTALL_DIR, PRIVATE_LIB_SUBDIR))} "
            f"by default, or {CUSTOM_PRIVATE_LIB_SUBDIR} inside a custom install folder. "
            "The system loader configuration is not changed"
        ),
    )
    build.add_argument(
        "--allow-unsupported-compiler",
        action="store_true",
        help=("With --clang, explicitly permit nvcc's unsupported compiler override "
              "if a probe requires it. NVIDIA warns of possible incorrect execution"),
    )
    build.add_argument(
        "--web-ui",
        action=argparse.BooleanOptionalAction,
        default=None,
        help=(
            "Embed llama-server's built-in web UI (on by default; --no-web-ui leaves "
            "it out), taken from the llama.cpp release of the same build (a recent "
            "release for untagged --latest-commit and pull requests) and verified against "
            "GitHub's SHA-256 digest. A pinned --ref-tag with no such release fails, "
            "and so does a build that ends without the UI embedded"
        ),
    )
    build.add_argument(
        "--cmake-arg",
        type=cmake_arg,
        action="append",
        default=[],
        metavar="KEY=VALUE",
        help=(
            "Add a CMake configure setting; repeat for more. KEY=VALUE is passed "
            "as -DKEY=VALUE after this script's defaults (e.g. GGML_CCACHE=OFF), so it overrides "
            "them, except required installer settings such as compiler selection, static CUDA support, offline FetchContent, "
            "and the web UI settings (LLAMA_BUILD_UI, "
            "LLAMA_USE_PREBUILT_UI and their WEBUI forms), which --web-ui manages. "
            "Configure diagnostic flags such as --cmake-arg=-Wno-dev are accepted; "
            "mode switches, source/build path changes and cache-unset globs are rejected. "
            "A kept build tree is reconfigured from "
            "scratch when these change"
        ),
    )
    apt = build.add_mutually_exclusive_group()
    apt.add_argument(
        "--apt",
        action="store_true",
        help=(
            "Force APT update and installation of all build packages. By default, "
            "APT runs only when required packages are missing"
        ),
    )
    apt.add_argument(
        "--no-apt",
        "--skip-apt",
        dest="skip_apt",
        action="store_true",
        help=(
            f"Disable APT entirely; fail before building if required packages "
            f"({', '.join(SYSTEM_PACKAGES)}) are missing. --skip-apt is an alias"
        ),
    )

    install = parser.add_argument_group("Install and clean up")
    install.add_argument(
        "-i",
        "--install-dir",
        type=install_dir_path,
        metavar="DIR",
        help=(
            "Folder to install the llama.cpp binaries and llama-swap to, created "
            "if missing; a relative path is taken from the current directory. sudo "
            "is used only if you cannot write to it. A folder outside your PATH "
            "suits a side-by-side test build: run its binaries by full path "
            f"(default: {INSTALL_DIR}, or bin beside the checkout with --source-dir)"
        ),
    )
    install.add_argument(
        "-k",
        "--keep-source",
        action=argparse.BooleanOptionalAction,
        default=True,
        help=(
            f"Keep the {REPO_DIR} and {LLAMA_SWAP_DIR} folders after a successful "
            "install (default), for faster incremental builds and offline rebuilds. "
            "--no-keep-source discards installer-owned working folders after success"
        ),
    )
    install.add_argument(
        "--cleanup-cuda",
        action=argparse.BooleanOptionalAction,
        default=False,
        help=("After installation and verification, propose removal of older APT-managed CUDA "
              "toolkits and replaced driver packages. Off by default (--no-cleanup-cuda). "
              "Review APT's final removal list before confirming; other software may still "
              "use older toolkits. Incompatible with --no-apt and --offline"),
    )
    install.add_argument(
        "--clean",
        action="store_true",
        help=(
            f"Delete recognized {REPO_DIR} and {LLAMA_SWAP_DIR} installer folders, "
            "then exit. Refuses unrecognized paths or tracked local edits. Installed binaries are left alone"
        ),
    )

    general = parser.add_argument_group("General")
    general.add_argument("-h", "--help", action="help", help="Show this help and exit")
    for token in sys.argv[1:]:
        if re.match(r"^-k*[rij]=", token):
            parser.error(f"use {token.partition('=')[0]} VALUE without '='")
    return parser.parse_args()


def main() -> None:
    global active_repo
    args = parse_args()
    active_repo = args.source_dir or REPO_DIR
    if args.source_dir is not None:
        for flag in ("offline", "clean", "cleanup_cuda", "web_ui", "apt"):
            if getattr(args, flag):
                raise RuntimeError(f"--source-dir cannot be combined with --{flag.replace('_', '-')}")
        if any(re.match(r"-DLLAMA_(?:CONNECT|LLGUIDANCE)[:=]", arg) for arg in args.cmake_arg):
            raise RuntimeError("--source-dir manages LLAMA_CONNECT and LLAMA_LLGUIDANCE to prevent downloads")
        args.source_dir = os.path.realpath(args.source_dir)
        args.install_dir = args.install_dir or os.path.join(os.path.dirname(args.source_dir), "bin")
        if os.path.realpath(args.install_dir) == os.path.realpath(INSTALL_DIR):
            raise RuntimeError(f"--source-dir cannot install to {INSTALL_DIR}")
        args.skip_apt = True
        args.web_ui = False
    else:
        args.install_dir = args.install_dir or INSTALL_DIR
        if args.web_ui is None:
            args.web_ui = True

    if os.geteuid() == 0:
        raise RuntimeError("Run this script as a normal user, not with sudo or as root.")
    if args.jobs < 1:
        raise RuntimeError(f"--jobs must be at least 1, got {args.jobs}")
    if args.beta is not None and args.beta < 1:
        raise RuntimeError("--beta must be a positive pull request number")
    if args.allow_unsupported_compiler and not args.clang:
        raise RuntimeError("--allow-unsupported-compiler requires --clang")
    if args.offline and args.apt:
        raise RuntimeError("--apt cannot be combined with --offline")
    if args.cleanup_cuda and (args.offline or args.skip_apt):
        raise RuntimeError("--cleanup-cuda cannot be combined with --offline or --no-apt")
    check_managed_cmake_args(args.cmake_arg)
    # The online run that fills what an offline run reuses, for error messages.
    refill = online_command(args)
    if args.offline:
        # APT needs the network. Cache retention already defaults to on.
        args.skip_apt = True

    with ExitStack() as locks:
        locked_dir = args.source_dir or os.getcwd()
        locks.enter_context(directory_lock(locked_dir, purpose="using this working directory"))
        if args.source_dir is not None:
            # A regular run locks the parent before it can switch this checkout or remove it.
            if os.path.basename(args.source_dir) == REPO_DIR and recognized_checkout(args.source_dir, env=os.environ.copy()):
                locked_dir = os.path.dirname(args.source_dir)
                locks.enter_context(directory_lock(locked_dir, purpose="using this checkout"))
            git = ["git", "-C", args.source_dir]
            root = run([*git, "rev-parse", "--show-toplevel"], check=False, capture=True, quiet=True, timeout=30)
            if root.returncode or os.path.realpath(root.stdout.rstrip("\n")) != args.source_dir:
                raise RuntimeError("--source-dir must be the top of a Git checkout")
            if run([*git, "ls-files", "--", "build"], capture=True, quiet=True, timeout=30).stdout:
                raise RuntimeError("--source-dir requires an untracked build directory")
        run_installer(args, refill=refill, locked_dir=locked_dir)


def release_is_installed(
    install_dir: str, build_dir: str, tag: str, ui: UiRelease | None, swap: SwapRelease,
) -> bool:
    """Check the retained default build under the working and installation locks."""
    try:
        if read_json(os.path.join(LLAMA_SWAP_DIR, LLAMA_SWAP_RECORD)) != {
            "tag": swap.tag, "sha256": swap.sha256,
        }:
            return False
        if read_json(os.path.join(build_dir, CMAKE_ARGS_RECORD)) != []:
            return False
        cache = os.path.join(build_dir, "CMakeCache.txt")
        # Binaries built before the installer enabled LTO need one rebuild.
        if read_first_match(cache, r"^CMAKE_INTERPROCEDURAL_OPTIMIZATION:[^=]+=(.*)$") != "ON":
            return False
        paths = {}
        for key in ("C_COMPILER", "CXX_COMPILER", "CUDA_COMPILER", "CUDA_HOST_COMPILER", "MAKE_PROGRAM", "COMMAND"):
            path = read_first_match(cache, rf"^CMAKE_{key}:[^=]+=(.*)$")
            if not path:
                return False
            paths["cmake" if key == "COMMAND" else f"CMAKE_{key}"] = path
        if not re.fullmatch(r"g\+\+(?:-\d+)?", os.path.basename(paths["CMAKE_CXX_COMPILER"])):
            return False
        if tool_identity(paths) != read_json(os.path.join(build_dir, TOOLCHAIN_RECORD)):
            return False
        commit = capture(["git", "-C", REPO_DIR, "rev-parse", "--verify", "refs/heads/release"], quiet=True)
        record = load_source_records(build_dir).get(commit)
        if record is None or tag != f"b{record.build_number}":
            return False
        ui_dir = find_ui_dir(REPO_DIR)
        if ui_dir is None or embedded_ui(build_dir, ui_dir) != (ui is not None):
            return False
        if ui and (record.ui != ui or _sha256(os.path.join(build_dir, UI_CACHE, ui.asset)) != ui.sha256):
            return False
        if _sha256(os.path.join(LLAMA_SWAP_DIR, llama_swap_asset(swap.tag))) != swap.sha256:
            return False

        # Release records are saved before compilation. An interrupted build can
        # leave old binaries behind even when all the metadata looks current.
        sudo = needs_sudo(install_dir)
        installed = []
        for name in (*BUILD_TARGETS.values(), LLAMA_SWAP_BINARY):
            folder = LLAMA_SWAP_DIR if name == LLAMA_SWAP_BINARY else os.path.join(build_dir, "bin")
            target = os.path.join(install_dir, name)
            if not installed_file_matches(os.path.join(folder, name), target, sudo=sudo):
                return False
            installed.append(target)
        verify_versions(
            installed, expected_commit=commit, expected_build=record.build_number,
            expected_swap=swap.tag, quiet=True,
        )
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
        # Missing or unusable local evidence belongs on the normal install path.
        return False
    return True


def run_installer(args: argparse.Namespace, *, refill: str, locked_dir: str) -> None:
    if args.clean:
        removed = clean_work_dirs(env=os.environ.copy())
        for path in removed:
            log.ok(f"removed {os.path.abspath(path)}")
        log.result_banner(
            True,
            [f"removed {', '.join(removed)}" if removed else "nothing to remove"],
            verdict="CLEAN SUCCEEDED",
        )
        return

    # Build environment only. The installed binaries are verified under the
    # caller's own environment, which is what they will run under.
    env = os.environ.copy()
    env["PATH"] = os.pathsep.join(
        entry for entry in (f"{CUDA_HOME}/bin", env.get("PATH", "")) if entry
    )

    local = args.source_dir is not None
    repo_dir = args.source_dir or REPO_DIR
    work_dirs = (repo_dir,) if local else (REPO_DIR, LLAMA_SWAP_DIR)
    names = list(BUILD_TARGETS.values())
    if local:
        env["GIT_NO_LAZY_FETCH"] = "1"
    else:
        names.append(LLAMA_SWAP_BINARY)
    for work_dir in work_dirs:
        if os.path.islink(work_dir):
            raise RuntimeError(f"Refusing to use a symlink as an installer working folder: {work_dir}")

    build_dir = os.path.join(repo_dir, "build")
    if os.path.islink(build_dir):
        raise RuntimeError(f"Refusing to use a symlink as the build directory: {build_dir}")
    install_dir = os.path.realpath(args.install_dir)
    lib_subdir = PRIVATE_LIB_SUBDIR if install_dir == INSTALL_DIR else CUSTOM_PRIVATE_LIB_SUBDIR
    private_lib_dir = os.path.normpath(os.path.join(install_dir, lib_subdir))
    private_runpath = f"$ORIGIN/{lib_subdir}"
    check_install_dir(
        install_dir, work_dirs=work_dirs, names=names, private_lib_dir=private_lib_dir if args.clang else None,
    )
    if local:
        if not os.path.isfile(os.path.join(repo_dir, "CMakeLists.txt")):
            raise RuntimeError(f"No CMakeLists.txt at the root of {repo_dir}")
        if os.path.islink(os.path.join(build_dir, "bin")):
            raise RuntimeError("Refusing a symlink as the build output directory")
        # Upstream embeds an existing index.html even when both UI options are off.
        source_ui = find_ui_dir(repo_dir)
        if source_ui is None:
            raise RuntimeError("Unknown llama.cpp UI layout, cannot verify a --source-dir build without UI")
        ui_index = os.path.join(repo_dir, source_ui, "dist", "index.html")
        if os.path.exists(ui_index):
            raise RuntimeError(f"Move the prebuilt UI aside before using --source-dir: {ui_index}")

    # A custom destination can be the directory that main() already holds.
    def install_lock() -> AbstractContextManager[None]:
        if install_dir == locked_dir:
            return nullcontext()
        return directory_lock(install_dir, purpose="using this install directory")

    release_mode = not local and args.beta is None and args.ref_tag is None and not args.latest_commit
    selected_tag: str | None = None
    selected_ui: tuple[UiRelease, str] | None = None
    selected_swap: SwapRelease | None = None
    if not local and not args.offline:
        env["GIT_HTTP_USER_AGENT"] = browser_user_agent()
    if release_mode and not args.offline:
        log.checking_releases(install_dir)
        selected_tag, selected_ui = latest_llama_release(require_ui=args.web_ui)
        selected_swap = latest_swap_release()
        if (args.keep_source and not args.apt and not args.cleanup_cuda
                and not args.clang and not args.cmake_arg and os.path.isdir(install_dir)):
            with install_lock():
                if release_is_installed(
                    install_dir, build_dir, selected_tag, selected_ui[0] if selected_ui else None, selected_swap
                ):
                    log.up_to_date(selected_tag, selected_swap.tag)
                    return

    # ---------------------------------------------------------------- step 1
    log.step("Preflight: host, CUDA toolkit and GPU inventory")

    directory = args.source_dir or os.getcwd()
    free_gib = free_disk_gib(directory)
    log.table(list(host_inventory(free_gib=free_gib, directory=directory).items()))

    if free_gib is not None and free_gib < LOW_DISK_WARN_GIB:
        log.warning(
            f"Only {free_gib:.1f} GiB free here; a CUDA build plus ccache growth "
            "can need several GiB."
        )

    nvcc = require_executable(f"{CUDA_HOME}/bin/nvcc", env=env)
    cuda_version, nvcc_line = cuda_release(nvcc, env=env)
    gpus = gpu_inventory(env=env)

    hardware_rows = [
        ("nvcc", nvcc),
        ("CUDA toolkit", f"{cuda_version[0]}.{cuda_version[1]} ({nvcc_line})"),
    ]
    hardware_rows += [
        (
            f"GPU {gpu.index}",
            (
                f"{gpu.name}, compute {gpu.compute_cap}, "
                f"{gpu.memory_mib / 1024:.1f} GiB VRAM, driver {gpu.driver}"
            ),
        )
        for gpu in gpus
    ]
    log.table(hardware_rows)
    if not gpus:
        log.warning("No GPU inventory available; the build will fall back to -arch=native.")

    install_sudo = needs_sudo(install_dir)
    # Only known to be needed after the link, so check credentials up front.
    lib_sudo = args.clang and needs_sudo(private_lib_dir)
    log.table(
        [
            ("install folder", f"{install_dir} ({'sudo' if install_sudo else 'writable'})"),
            *(
                [("OpenMP copy", f"{private_lib_dir}, if the binaries link clang's libomp")]
                if args.clang
                else []
            ),
        ]
    )

    # APT is unnecessary on repeat builds with all dependencies installed.
    missing = missing_packages(SYSTEM_PACKAGES)
    if args.skip_apt and missing:
        if local:
            raise RuntimeError(f"--source-dir requires installed build packages: {' '.join(missing)}")
        flag = "--offline" if args.offline else "--no-apt"
        raise RuntimeError(
            f"{flag} was given but {plural(len(missing), 'build package')} "
            f"{'is' if len(missing) == 1 else 'are'} not installed: "
            f"{' '.join(missing)}. Run once online without {flag}."
        )
    apt_packages = [] if args.skip_apt else list(SYSTEM_PACKAGES) if args.apt else missing
    sudo_uses = ["apt"] if apt_packages else []
    if args.cleanup_cuda:
        sudo_uses.append("optional CUDA/driver cleanup")
    if install_sudo or lib_sudo:
        sudo_uses.append(f"installing to {install_dir}")
    if sudo_uses:
        ensure_sudo(reason=" and ".join(sudo_uses))
    else:
        log.info("sudo is not needed for this run")

    # ---------------------------------------------------------------- step 2
    log.step("System packages")

    if not apt_packages:
        reason = "offline" if args.offline else "--no-apt" if args.skip_apt else "automatic"
        log.ok(
            f"apt skipped ({reason}); all {plural(len(SYSTEM_PACKAGES), 'package')} installed: "
            f"{' '.join(SYSTEM_PACKAGES)}"
        )
    else:
        # Retries and per-connection timeouts so a syncing mirror cannot hang the
        # run. `update` is non-fatal because apt falls back to cached indexes; the
        # `install` below is the real gate and errors if a package is missing.
        apt_opts = [
            "-o", "Acquire::Retries=3",
            "-o", "Acquire::http::Timeout=30",
            "-o", "Acquire::https::Timeout=30",
        ]
        try:
            update = run(["sudo", "apt", *apt_opts, "update"], check=False, timeout=600)
            if update.returncode != 0:
                log.warning("apt update returned non-zero; using cached package indexes.")
        except subprocess.TimeoutExpired:
            log.warning("apt update exceeded its 10 minute timeout; using cached indexes.")

        log.info(
            f"ensuring {plural(len(apt_packages), 'package')}: "
            f"{' '.join(apt_packages)}"
        )
        run(["sudo", "apt", *apt_opts, "install", "--no-remove", "-y", *apt_packages])

    # ---------------------------------------------------------------- step 3
    omp_runtime: str | None = None
    if args.clang:
        log.step("Clang toolchain selection for C/C++ and nvcc")
        host = select_clang_toolchain(nvcc, env=env, allow_unsupported=args.allow_unsupported_compiler)
        omp_runtime = clang_openmp_runtime(host.toolchain, env=env)
        if omp_runtime is None:
            log.info("this clang ships no libomp; ggml will build without OpenMP")
        else:
            log.info(
                f"OpenMP runtime {omp_runtime}; binaries get RUNPATH "
                f"{private_lib_dir} for a private copy"
            )
    else:
        log.step("GCC toolchain selection for nvcc")
        host = select_gcc_toolchain(nvcc, env=env)
    toolchain = host.toolchain

    # ---------------------------------------------------------------- step 4
    log.step("Build tools and target architecture")

    cmake_bin, cmake_version = require_build_tool("cmake", env=env)
    ninja_bin, ninja_version = require_build_tool("ninja", env=env)
    tool_rows = [
        ("cmake", f"{cmake_bin} ({version_text(cmake_version)})"),
        ("ninja", f"{ninja_bin} ({version_text(ninja_version)})"),
    ]

    cuda_archs, arch_source = cuda_architectures(gpus)
    architecture_override = next((arg.split("=", 1)[1] for arg in reversed(args.cmake_arg)
                                  if re.match(r"-DCMAKE_CUDA_ARCHITECTURES(?::[A-Za-z]+)?=", arg)), None)
    if architecture_override is None:
        rejected_archs = nvcc_rejects_architectures(nvcc, cuda_archs, env=env)
        if rejected_archs:
            raise RuntimeError(
                f"nvcc {cuda_version[0]}.{cuda_version[1]} does not support "
                f"sm_{', sm_'.join(rejected_archs)}. Use a compatible CUDA toolkit "
                "or explicitly choose a compatible CMAKE_CUDA_ARCHITECTURES setting."
            )
    else:
        cuda_archs, arch_source = architecture_override, "explicit --cmake-arg"

    log.table(
        tool_rows
        + [
            ("CUDA architectures", f"{cuda_archs} ({arch_source})"),
            ("compile jobs", str(args.jobs)),
            ("web UI", "embedded" if args.web_ui else "disabled"),
        ]
    )

    # ---------------------------------------------------------------- step 5
    log.step("Source checkout")

    if args.offline:
        log.info("offline mode: using the kept checkout, no fetch")
    edits = ""
    if local:
        git = ["git", "-C", repo_dir]
        branch = capture([*git, "rev-parse", "--abbrev-ref", "HEAD"], env=env, quiet=True)
        if capture([*git, "status", "--porcelain", "--untracked-files=no"], env=env, quiet=True):
            edits = " with uncommitted edits"
        log.info(f"building in place in {repo_dir}{edits or ' (no tracked edits)'}")
    elif args.beta is not None:
        log.info(f"beta mode: building from PR #{args.beta}")
        branch = f"pr-{args.beta}"
        fetch_ref = f"refs/pull/{args.beta}/head"
    elif args.ref_tag is not None and GIT_SHA_RE.fullmatch(args.ref_tag):
        log.info(f"pinned mode: building commit {args.ref_tag}")
        branch = f"commit-{args.ref_tag[:12]}"
        fetch_ref = args.ref_tag
    elif args.ref_tag is not None:
        log.info(f"pinned mode: building tag {args.ref_tag}")
        branch = f"tag-{args.ref_tag}"
        fetch_ref = f"refs/tags/{args.ref_tag}"
        selected_tag = args.ref_tag
    elif args.latest_commit:
        branch = "master"
        fetch_ref = "HEAD"
        log.info("latest-commit mode: building upstream HEAD")
    else:
        branch = "release"
        if args.offline:
            fetch_ref = "HEAD"  # sync_repo checks out the kept branch, not this ref
        else:
            fetch_ref = f"refs/tags/{selected_tag}"
            log.info(f"release mode: building {selected_tag}")
    if not local:
        sync_repo(repo_dir, REPO_URL, fetch_ref, branch, env=env, offline=args.offline, refill=refill)

    head = describe_head(repo_dir, env=env)
    log.table(
        [
            ("branch", branch),
            ("commit", f"{head['short_sha']} ({head['sha']})"),
            ("subject", head["subject"]),
            ("authored", f"{head['authored']} by {head['author']}"),
        ]
    )

    if os.path.islink(build_dir):
        raise RuntimeError(f"Refusing to use a symlink as the build directory: {build_dir}")
    source_records = {} if local else load_source_records(build_dir)
    source_record = source_records.get(head["sha"])
    build_number: int | None = None
    newest_tag: int | None = None
    if args.beta is not None:
        # Avoid a tag scan for PRs, but retain a known number for an identical
        # commit that was already built as a release.
        build_number = source_record.build_number if source_record is not None else None
    elif selected_tag is not None and re.fullmatch(r"b[1-9]\d*", selected_tag):
        # A fetched b<N> tag identifies the build without listing thousands of tags.
        build_number = int(selected_tag[1:])
    elif args.offline:
        build_number = source_record.build_number if source_record is not None else None
    elif not local:
        build_number, newest_tag = upstream_build_number(repo_dir, REPO_URL, env=env)
    if release_mode and args.offline:
        if build_number is None:
            raise RuntimeError(f"No release build number recorded for this checkout; run online first: {refill}")
        selected_tag = f"b{build_number}"
    if build_number is not None:
        log.ok(f"upstream build number for this commit: b{build_number}")
    elif args.offline:
        log.info(
            "no build number recorded for this commit; upstream derives one from "
            "the local history (normally 1 for a depth-1 checkout)"
        )
    elif local:
        log.info("using the checkout history for the build number")
    elif args.beta is not None:
        log.info("No release number known for this PR; upstream derives one from the local history")
    else:
        # Routine when building master HEAD: upstream tags lag the push. Why a
        # tag is absent is not observable from here (not yet created, release
        # skipped, CI outcome), so state only the effect and stay at info so
        # the warning count keeps meaning something.
        newest = f"b{newest_tag}" if newest_tag is not None else "none found"
        log.info(
            f"commit is not covered by an upstream b tag (newest is {newest}), "
            "so upstream derives the build number from the local history"
        )

    # ---------------------------------------------------------------- step 6
    log.step("Local build without llama-swap or web UI" if local else "Release assets: llama-swap and web UI")
    swap_binary, swap_tag = "", ""
    if args.offline:
        swap_binary, swap_tag = cached_llama_swap(LLAMA_SWAP_DIR, refill=refill)
    elif not local:
        swap_binary, swap_tag = fetch_llama_swap(LLAMA_SWAP_DIR, selected_swap or latest_swap_release())
    if swap_binary:
        log.ok(f"llama-swap {swap_tag} ready at {swap_binary}")

    ui_dir = source_ui if local else find_ui_dir(repo_dir)
    ui_cache = os.path.join(build_dir, UI_CACHE)
    ui_release: UiRelease | None = None
    ui_tarball: str | None = None
    if args.web_ui:
        if ui_dir is None:
            raise RuntimeError(
                f"this llama.cpp source has no ui.h.in in {' or '.join(UI_DIRS)}; the web UI "
                "supports only b11000-era and newer sources. Add --no-web-ui"
            )
        if args.offline:
            ui_release = source_record.ui if source_record is not None else None
            if ui_release is None:
                raise RuntimeError(
                    f"no web UI was fetched for commit {head['short_sha']}; "
                    f"run online first: {refill}"
                )
            ui_tarball = cached_web_ui(ui_cache, ui_release, refill=refill)
            wanted = selected_tag or (f"b{build_number}" if build_number is not None else None)
            if ui_release.tag != wanted:
                if release_mode or args.ref_tag is not None:
                    raise RuntimeError(f"Cached web UI {ui_release.tag} does not match {wanted or 'the pinned commit'}; run online first: {refill}")
                log.warning(f"Cached web UI {ui_release.tag} may not match this source; server/API compatibility is not guaranteed")
        else:
            wanted = selected_tag or (f"b{build_number}" if build_number is not None else None)
            if selected_ui is not None:
                ui_release, ui_url = selected_ui
            else:
                ui_release, ui_url = select_ui_release(wanted, pinned=release_mode or args.ref_tag is not None)
            if ui_release.tag != wanted:
                log.warning(
                    f"commit {head['short_sha']} has no matching release UI; using "
                    f"{ui_release.tag}. Server/API compatibility is not guaranteed."
                )
            ui_tarball = os.path.join(ui_cache, ui_release.asset)
            cached_download(ui_url, ui_tarball, ui_release.sha256)

    if not local and not args.offline:
        # Recorded after the downloads, before pruning, so a record never names
        # a tarball that is gone. A --no-web-ui run keeps an earlier UI.
        previous_ui = source_record.ui if source_record is not None else None
        # A PR can point at an already tagged commit. Do not erase a known
        # release number needed by offline release builds of the same commit.
        recorded_number = build_number if build_number is not None else (
            source_record.build_number if source_record is not None else None
        )
        source_records[head["sha"]] = SourceRecord(recorded_number, ui_release or previous_ui)
        kept = save_source_records(
            build_dir, source_records, keep=local_branch_tips(REPO_DIR, env=env)
        )
        prune_web_ui_cache(ui_cache, kept)
    if local and ui_dir is not None:
        ui_build = os.path.join(build_dir, ui_dir)
        if os.path.realpath(ui_build) != ui_build:
            raise RuntimeError(f"Refusing a symlink in the UI build path: {ui_build}")
        remove_path(os.path.join(ui_build, "dist"))
    elif ui_dir is not None:
        place_web_ui(
            repo_dir,
            build_dir,
            ui_dir,
            ui_tarball,
            ui_release.tag if ui_release is not None else None,
        )

    # ---------------------------------------------------------------- step 7
    log.step("CMake configure")

    # GGML_NATIVE=ON supplies -march=native for the CPU backend, which covers
    # everything Zen 4 offers here (AVX-512 with VNNI and BF16). It is passed
    # even though it is usually the default because upstream turns the default
    # OFF whenever SOURCE_DATE_EPOCH is set in the environment.
    #
    # BUILD_SHARED_LIBS=OFF links libllama and libggml into each binary, so
    # copying the binaries alone into the install folder is a complete install.
    #
    # Both UI provisioning options are always OFF (MANAGED_UI_ARGS): CMake's npm
    # build and Hugging Face download only warn when they fail, so --web-ui
    # instead places the verified release UI in <ui dir>/dist above, which
    # ui-assets.cmake embeds first. LLAMA_USE_PREBUILT_UI defaults ON, so both
    # must be passed.
    #
    # CMAKE_INTERPROCEDURAL_OPTIMIZATION is link-time optimization (LTO) for the
    # work left on the CPU: layers that do not fit in VRAM, sampling, tokenizing.
    # It lengthens the link and does not reach CUDA kernels, which would need
    # CUDA_SEPARABLE_COMPILATION. GGML_LTO covers only ggml's own files and links
    # the binaries without -flto, which fails with clang and GNU ld. Clang builds
    # leave LTO off because it depends on a linker plugin a clang may lack.
    #
    # Explicitly enable the recommended acceleration/caching options below;
    # --cmake-arg KEY=OFF can opt out. Keep other tuning at upstream defaults:
    #   GGML_CUDA_FA_QUANTS ...... the upstream default K/V pairs. "all"
    #       compiles every combination and takes far longer.
    #   GGML_CUDA_COMPRESSION_MODE "size".
    #
    # LLAMA_ALL_WARNINGS=OFF drops upstream's developer lint set (-Wall -Wextra
    # -Wpedantic -Wmissing-noreturn ...; it also drives GGML_ALL_WARNINGS),
    # which buries real diagnostics under thousands of style hints such as
    # noreturn suggestions on nvcc's host stubs for device-only functions.
    # Compiler-default warnings and every error still print.
    #
    # CMAKE_CUDA_FLAGS and CMAKE_BUILD_RPATH are cached, so they are passed on
    # every run, empty when unused, or a kept build tree would carry a previous
    # --clang run's nvcc override and RUNPATH into a GCC build.
    #
    # Hardening flags reach C and C++ through CMAKE_<LANG>_FLAGS, which ggml's
    # own add_compile_options() flags add to rather than replace, and nvcc's
    # host compiler through -Xcompiler. Linker flags go only to executables,
    # since every library is static; nvcc splits -Xcompiler values on commas,
    # so -Wl,... could not go through it anyway.
    #
    # Allowed --cmake-arg settings follow the defaults and may override them.
    # Managed compiler, static-CUDA, source identity and UI settings are
    # protected by check_managed_cmake_args(), as is the FetchContent mode.
    # nvcc flags beyond hardening, shown in the summary.
    cuda_extra_flags = [
        *host.nvcc_flags,
        *(
            f"-Xcompiler={flag}"
            for flag in CUDA_HOST_WARNING_OPT_OUTS.get(toolchain.family, ())
        ),
    ]
    cuda_flags = [
        *cuda_extra_flags,
        *(f"-Xcompiler={flag}" for flag in HARDENING_COMPILE_FLAGS),
    ]
    hardening = " ".join(HARDENING_COMPILE_FLAGS)
    configure_args = [
        "-DBUILD_SHARED_LIBS=OFF",
        "-DGGML_BACKEND_DL=OFF",
        "-DLLAMA_USE_SYSTEM_GGML=OFF",
        "-DCMAKE_BUILD_TYPE=Release",
        "-DLLAMA_ALL_WARNINGS=OFF",
        f"-DCMAKE_C_COMPILER={toolchain.cc}",
        f"-DCMAKE_CXX_COMPILER={toolchain.cxx}",
        f"-DCMAKE_CUDA_COMPILER={nvcc}",
        f"-DCMAKE_CUDA_HOST_COMPILER={toolchain.cxx}",
        f"-DCMAKE_C_FLAGS={hardening}",
        f"-DCMAKE_CXX_FLAGS={hardening}",
        f"-DCMAKE_CUDA_FLAGS={' '.join(cuda_flags)}",
        f"-DCMAKE_EXE_LINKER_FLAGS={' '.join(HARDENING_LINK_FLAGS)}",
        f"-DCMAKE_BUILD_RPATH={private_runpath if omp_runtime else ''}",
        f"-DCMAKE_MAKE_PROGRAM={ninja_bin}",
        f"-DCUDAToolkit_ROOT={CUDA_HOME}",
        f"-DCMAKE_CUDA_ARCHITECTURES={cuda_archs}",
        "-DGGML_CUDA=ON",
        # Single GPU here, so the NVIDIA collectives library is dead weight.
        "-DGGML_CUDA_NCCL=OFF",
        "-DGGML_NATIVE=ON",
        f"-DCMAKE_INTERPROCEDURAL_OPTIMIZATION={'OFF' if args.clang else 'ON'}",
        "-DGGML_CUDA_FA=ON",
        "-DGGML_CUDA_GRAPHS=ON",
        "-DGGML_OPENMP=ON",
        "-DGGML_CCACHE=ON",
        "-DGGML_CPU_REPACK=ON",
        build_number_arg(build_number),
    ]
    if args.cmake_arg:
        log.table([("extra CMake args", shlex.join(args.cmake_arg))])
    configure_args += [*args.cmake_arg, *MANAGED_UI_ARGS]
    # llama.cpp loads FetchContent only for opt-in dependencies (a CCCL tag,
    # BoringSSL, LibreSSL), so a -D for its setting is usually never read and
    # CMake warns that it was unused. An initial-cache script sets it silently;
    # FORCE replaces the value a kept cache holds from the other mode.
    fetchcontent_script = os.path.abspath(os.path.join(build_dir, FETCHCONTENT_SCRIPT))
    disconnected = "ON" if local or args.offline else "OFF"
    # A local build and a release build can share a tree. Reset cached options on each mode switch.
    cache_args = args.cmake_arg
    if local:
        local_args = ["-DLLAMA_CONNECT=OFF", "-DLLAMA_LLGUIDANCE=OFF", "-ULLAMA_BUILD_COMMIT"]
        configure_args += local_args
        cache_args = [*args.cmake_arg, *local_args]
    script = f'set(FETCHCONTENT_FULLY_DISCONNECTED {disconnected} CACHE BOOL "Set by the installer" FORCE)\n'
    atomic_write(fetchcontent_script, script.encode())
    configure_args[:0] = ["-C", fetchcontent_script]

    compiler_paths = {
        "CMAKE_C_COMPILER": toolchain.cc,
        "CMAKE_CXX_COMPILER": toolchain.cxx,
        "CMAKE_CUDA_COMPILER": nvcc,
        "CMAKE_CUDA_HOST_COMPILER": toolchain.cxx,
        "CMAKE_MAKE_PROGRAM": ninja_bin,
    }
    identity = tool_identity({**compiler_paths, "cmake": cmake_bin})
    reset_stale_cmake_cache(build_dir, compiler_paths, cache_args, identity)
    remove_path(os.path.join(build_dir, TOOLCHAIN_RECORD))
    run(
        [cmake_bin, "-S", repo_dir, "-B", build_dir, *configure_args, "-G", "Ninja"],
        env=env,
        report_duration=False,
    )
    # Refuse configurations this binary-only installer cannot safely deploy.
    cache_path = os.path.join(build_dir, "CMakeCache.txt")
    # The host compiler was probed and the runtime handling depends on it.
    # CMake flags that silently replace it would invalidate those checks.
    for option, selected in compiler_paths.items():
        configured = read_first_match(cache_path, rf"^{option}:[^=]+=(.*)$")
        if configured is None or os.path.realpath(configured) != os.path.realpath(selected):
            raise RuntimeError(f"CMake did not use the selected {option} ({selected}); remove conflicting --cmake-arg settings")
    for option, required in (("BUILD_SHARED_LIBS", False), ("GGML_CUDA", True), ("GGML_BACKEND_DL", False), ("LLAMA_USE_SYSTEM_GGML", False)):
        value = read_first_match(cache_path, rf"^{option}:[^=]+=(.*)$")
        if value is not None:
            enabled = value.upper() not in {"", "0", "OFF", "NO", "FALSE", "N", "IGNORE", "NOTFOUND"} and not value.upper().endswith("-NOTFOUND")
            if enabled != required:
                raise RuntimeError(f"{option}={value} is incompatible with this static CUDA installer")
    cuda_archs = read_first_match(cache_path, r"^CMAKE_CUDA_ARCHITECTURES:[^=]+=(.*)$") or cuda_archs
    record_cmake_args(build_dir, cache_args)
    write_json(os.path.join(build_dir, TOOLCHAIN_RECORD), identity)

    # ---------------------------------------------------------------- step 8
    log.step(f"Compile: {', '.join(BUILD_TARGETS)}")

    ccache_before = ccache_counters(env=env)
    compile_started = time.monotonic()
    run_ninja(
        [ninja_bin, "-C", build_dir, f"-j{args.jobs}", *BUILD_TARGETS],
        env=env,
        hide_ui_warning=not args.web_ui,
    )
    compile_seconds = time.monotonic() - compile_started

    log.table(report_ccache_delta(ccache_before, ccache_counters(env=env)))
    if ui_dir is not None:
        has_ui = embedded_ui(build_dir, ui_dir)
        if has_ui is None:
            raise RuntimeError(
                f"the build did not generate {os.path.join(build_dir, ui_dir, 'ui.h')}; "
                "cannot confirm whether the web UI was embedded"
            )
        if has_ui != args.web_ui:
            raise RuntimeError(
                "the web UI was not embedded"
                if args.web_ui
                else "a web UI was embedded despite --no-web-ui"
            )
    if args.web_ui and ui_release is not None:
        log.ok(f"web UI {ui_release.tag} embedded in llama-server")
    elif local:
        log.info("web UI omitted (--source-dir)")
    else:
        log.info(
            "web UI not embedded (--no-web-ui); upstream's expected "
            f"'{UI_NO_ASSETS_WARNING}' build warning was hidden"
        )

    # ---------------------------------------------------------------- step 9
    log.step(f"Install to {install_dir} and verify")

    bin_dir = os.path.join(build_dir, "bin")
    built = {name: os.path.join(bin_dir, name) for name in BUILD_TARGETS.values()}
    missing = [path for path in built.values() if not os.path.isfile(path)]
    if missing:
        listing = "\n".join(f"  - {path}" for path in missing)
        raise RuntimeError(f"Cannot install missing build outputs:\n{listing}")

    log.info(f"build outputs in {bin_dir}")
    log.table(
        [
            (name, f"{os.path.getsize(path) / (1024 ** 2):.1f} MiB")
            for name, path in built.items()
        ]
    )

    # Ship the OpenMP runtime only if the link actually used it: CMake builds
    # without OpenMP when it cannot find a working one.
    # (source, destination) of the private OpenMP runtime copy.
    runtime_copy: tuple[str, str] | None = None
    if omp_runtime is not None:
        readelf = require_executable("readelf", env=env)
        sonames = elf_dynamic(readelf, omp_runtime, "SONAME", env=env)
        # The loader looks the runtime up by soname, so the copy is named by it.
        soname = sonames[0] if sonames else os.path.basename(omp_runtime)
        if not soname or soname in {".", ".."} or os.path.basename(soname) != soname:
            raise RuntimeError(f"invalid OpenMP SONAME: {soname!r}")
        users = [
            name
            for name, path in built.items()
            if soname in elf_dynamic(readelf, path, "NEEDED", env=env)
        ]
        if not users:
            log.info(f"no binary links {soname}; OpenMP was not used")
        else:
            for name in users:
                runpath = elf_dynamic(readelf, built[name], "RUNPATH", env=env)
                if private_runpath not in ":".join(runpath).split(":"):
                    raise RuntimeError(
                        f"{name} links {soname} but its RUNPATH {runpath} lacks "
                        f"{private_runpath}; it could not load the private runtime"
                    )
            runtime_copy = (omp_runtime, os.path.join(private_lib_dir, soname))

    if runtime_copy is not None and os.path.isdir(runtime_copy[1]):
        raise RuntimeError(f"invalid OpenMP installation target: {runtime_copy[1]}")
    verification: Verification = {
        "expected_commit": head["sha"], "expected_build": build_number, "expected_swap": swap_tag
    }
    if not os.path.isdir(install_dir):
        if install_sudo:
            ensure_sudo(reason="creating the installation directory")
        ensure_dir(install_dir, sudo=install_sudo)
    if swap_binary:
        built[LLAMA_SWAP_BINARY] = swap_binary
    installed = [os.path.join(install_dir, name) for name in built]
    # Prevent a different working directory from installing to the same target
    # concurrently. The working directory is already locked by main().
    with install_lock():
        files: list[tuple[str, str, bool]] = []
        if runtime_copy is not None:
            files.append((*runtime_copy, lib_sudo))
        files.extend((source, os.path.join(install_dir, name), install_sudo)
                     for name, source in built.items())
        changes = [(source, target, sudo) for source, target, sudo in files
                   if not installed_file_matches(source, target, sudo=sudo)]
        unchanged = len(files) - len(changes)
        if unchanged:
            log.info(f"{plural(unchanged, 'installed file')} already identical; not replacing")
        if changes:
            log.info("smoke-testing new binaries before replacing installed copies")
            verify_staged_binaries(built, build_dir,
                                   runtime_copy, lib_subdir, **verification)
            if any(sudo for _, _, sudo in changes):
                ensure_sudo(reason="installing changed files")
            if runtime_copy is not None:
                ensure_dir(private_lib_dir, sudo=lib_sudo)
            # Keep backups until the final layout passes verification.
            versions = install_verified_set(changes, installed, **verification)
        else:
            log.info("All installation files are up to date; verifying in place")
            versions = verify_binaries(installed, **verification)
        if runtime_copy is not None:
            log.ok(f"OpenMP runtime ready at {runtime_copy[1]}")
    log.ok(f"{len(installed)} installed binaries verified")

    # Shadowing check: a copy earlier in the interactive PATH would win over the
    # one just installed, which is easy to miss and confusing to debug. A
    # custom folder off PATH is the usual side-by-side test install, so that
    # case is a note rather than a warning per binary.
    interactive_path = os.environ.get("PATH", "")
    path_dirs = {os.path.realpath(entry) for entry in interactive_path.split(os.pathsep) if entry}
    if os.path.realpath(install_dir) in path_dirs:
        for name in built:
            resolved = shutil.which(name, path=interactive_path)
            expected = os.path.join(install_dir, name)
            if resolved is not None and os.path.realpath(resolved) != os.path.realpath(expected):
                log.warning(f"{name} resolves to {resolved}, shadowing {expected}.")
    elif install_dir == INSTALL_DIR:
        log.warning(f"{install_dir} is not on your interactive PATH.")
    else:
        log.info(
            f"{install_dir} is not on your PATH; run the binaries by full path, "
            f"such as {os.path.join(install_dir, 'llama')}"
        )

    if args.cleanup_cuda:
        cuda_cleanup = cleanup_old_cuda(cuda_version, nvcc, env=env)
        if cuda_cleanup != "nothing obsolete":
            verify_binaries(installed, **verification)
    else:
        reason = "offline" if args.offline else "--no-apt" if args.skip_apt else "disabled"
        cuda_cleanup = f"skipped ({reason})"
        log.info(f"obsolete CUDA/driver cleanup {cuda_cleanup}")

    if local:
        sources = f"built in place in {repo_dir}"
    elif args.keep_source:
        sources = f"kept in {REPO_DIR}, {LLAMA_SWAP_DIR}"
        log.info(
            f"sources kept in {os.path.abspath(REPO_DIR)} and "
            f"{os.path.abspath(LLAMA_SWAP_DIR)}; --clean removes them"
        )
    else:
        remaining = remove_work_dirs((REPO_DIR, LLAMA_SWAP_DIR))
        sources = f"left in place: {', '.join(remaining)}" if remaining else "removed"

    log.finish_step()

    # ------------------------------------------------------------------ recap
    log.heading("Build summary")
    summary = {
        "commit": f"{head['short_sha']} on {branch}{edits}",
        "build number": (
            f"b{build_number}" if build_number is not None else "derived from checkout (not a release number)"
        ),
        "version": versions[BUILD_TARGETS["llama-app"]],
        "llama-swap": versions.get(LLAMA_SWAP_BINARY, "not installed (--source-dir)"),
        "compiler": f"{toolchain.version} + CUDA {cuda_version[0]}.{cuda_version[1]}",
        "nvcc extra flags": " ".join(cuda_extra_flags) or "none",
        "hardening": ("custom compiler/linker flags; see extra CMake args"
                      if any(re.match(r"-DCMAKE_(?:C|CXX|CUDA|EXE_LINKER)_FLAGS(?:_|:|=)", arg)
                             for arg in args.cmake_arg)
                      else " ".join((*HARDENING_COMPILE_FLAGS, *HARDENING_LINK_FLAGS))),
        "OpenMP runtime": (
            f"{runtime_copy[1]} (private copy of {runtime_copy[0]})"
            if runtime_copy is not None
            else "not linked" if args.clang
            else "system"
        ),
        "cmake / ninja": f"{version_text(cmake_version)} / {version_text(ninja_version)}",
        "CUDA arch": cuda_archs,
        "web UI": (
            f"embedded ({ui_release.tag})"
            if args.web_ui and ui_release is not None
            else "disabled"
        ),
        "network": (
            "none (local source)" if local else "offline (kept checkout and caches)" if args.offline else "online"
        ),
        "extra CMake args": shlex.join(args.cmake_arg) or "none",
        "installed": ", ".join(installed),
        "sources": sources,
        "CUDA/driver cleanup": cuda_cleanup,
        "compile time": log.format_duration(compile_seconds),
        "total time": log.format_duration(log.elapsed),
    }
    log.table(list(summary.items()))

    if log.warnings:
        log.heading(f"{plural(len(log.warnings), 'warning')} raised")
        for index, warning in enumerate(log.warnings, start=1):
            log.bullet(f"{index}. {warning}")

    log.result_banner(
        True,
        [
            f"{plural(len(installed), 'binary', 'binaries')} in {install_dir}",
            head["short_sha"],
            log.format_duration(log.elapsed),
            plural(len(log.warnings), "warning") if log.warnings else "no warnings",
        ],
    )


def fail(message: str) -> None:
    """Log a fatal error, point at the leftovers, and stamp the verdict."""
    log.error(message)
    if os.path.isdir(active_repo):
        log.info(f"source and build tree left in place at {os.path.abspath(active_repo)}")
    # Multi-line reasons stay in the ERROR entry above; the banner takes the
    # first line so the verdict stays scannable.
    headline = message.strip().splitlines()[0] if message.strip() else "unknown error"
    log.result_banner(
        False, [headline, f"failed after {log.format_duration(log.elapsed)}"]
    )


def _verdict_excepthook(
    exc_type: type[BaseException],
    exc: BaseException,
    tb: TracebackType | None,
) -> None:
    """Stamp the verdict on an exception no handler below anticipated.

    Nothing is caught here, so no handler is broadened to satisfy the guarantee
    that the banner is the final output. Python's own hook prints the traceback
    to stderr first, then the banner goes to stdout and the interpreter still
    exits non-zero on its own.
    """
    sys.__excepthook__(exc_type, exc, tb)
    fail(f"unhandled {exc_type.__name__}: {exc}")


if __name__ == "__main__":
    # Anything the handlers below do not name propagates normally and is
    # reported by the hook. SystemExit and the handled types never reach it.
    sys.excepthook = _verdict_excepthook
    try:
        main()
    except KeyboardInterrupt:
        fail("interrupted by user")
        sys.exit(130)
    except subprocess.CalledProcessError as failure:
        command = (
            failure.cmd if isinstance(failure.cmd, str) else shlex.join(failure.cmd)
        )
        fail(f"exit code {failure.returncode} from: {command}")
        sys.exit(failure.returncode or 1)
    except (RuntimeError, OSError, subprocess.SubprocessError) as failure:
        fail(str(failure) or failure.__class__.__name__)
        sys.exit(1)
