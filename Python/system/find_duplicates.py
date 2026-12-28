#!/usr/bin/env python3
"""Find exact duplicate files and optionally identical directory trees. Python 3.10+."""

import argparse
import hashlib
import os
import stat
import sys
import textwrap
from collections import defaultdict
from concurrent.futures import (
    FIRST_COMPLETED,
    ThreadPoolExecutor,
    wait,
)
from dataclasses import dataclass
from threading import Event
from time import monotonic
from typing import NamedTuple

CHUNK = 1024 * 1024
SAMPLE = 64 * 1024
IS_JUNCTION = getattr(os.path, "isjunction", lambda path: False)


def human_size(size):
    for unit in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
        if size < 1024 or unit == "PiB":
            value = f"{size:,.2f}".rstrip("0").rstrip(".")
            return f"{value} {unit}"
        size /= 1024


def count(n, noun, plural=None):
    return f"{n:,} {noun if n == 1 else plural or noun + 's'}"


def safe(text):
    # Keep newlines, terminal escapes and invisible formatting out of file listings.
    return text if text.isprintable() and text == text.strip() and "\\" not in text else repr(text)


def terminal(stream):
    if not stream.isatty() or os.environ.get("TERM") == "dumb":
        return False
    if os.name == "nt":
        return any(k in os.environ for k in ("WT_SESSION", "ANSICON", "TERM"))
    return True


def width(stream):
    try:
        columns = os.get_terminal_size(stream.fileno()).columns
    except (OSError, AttributeError, ValueError):
        columns = 0
    return min(88, (columns or 80) - 1)


class Console:
    """Keep live status on stderr and the report on stdout."""
    styles = dict(title="1;36", accent="36", strong="1", muted="2",
                  ok="1;32", warn="1;33", danger="1;31", group="1;35")

    def __init__(self, color="auto", verbose=False, progress=True):
        self.verbose = verbose
        self.live = progress and terminal(sys.stderr)
        self.colors = {
            stream: color == "always" or (
                color == "auto" and terminal(stream) and not os.getenv("NO_COLOR")
            ) for stream in (sys.stdout, sys.stderr)
        }
        self.unicode = all("utf" in (s.encoding or "").lower() for s in (sys.stdout, sys.stderr))
        self.sep = "  ·  " if self.unicode else "  |  "
        self.tick = "✓" if self.unicode else "OK"
        self.active = False
        self.relative = False
        self.started = monotonic()

    def paint(self, style, text, stream=sys.stdout):
        if self.colors.get(stream):
            return f"\033[{self.styles[style]}m{text}\033[0m"
        return str(text)

    def log(self, style, text):
        self.clear_line()
        print("  " + self.paint(style, text, sys.stderr), file=sys.stderr, flush=True)

    def rule(self, stream):
        line = ("─" if self.unicode else "-") * (width(stream) - 2)
        print("  " + self.paint("muted", line, stream), file=stream)

    def header(self, root, args, extensions):
        self.root = root
        self.relative = sys.stdout.isatty() and sys.stderr.isatty() and not args.delete
        self.started = monotonic()
        if not args.no_clear and terminal(sys.stderr) and sys.stdout.isatty():
            print("\033[2J\033[H", end="", file=sys.stderr)
        mode = "DELETION REVIEW" if args.delete else "REPORT ONLY"
        title = self.paint("title", "DUPLICATE FINDER", sys.stderr)
        badge = self.paint("warn" if args.delete else "ok", mode, sys.stderr)
        gap = "   " if width(sys.stderr) >= 21 + len(mode) else "\n  "
        print(f"\n  {title}{gap}{badge}", file=sys.stderr)
        self.log("strong", safe(root))
        if self.verbose:
            scope = ", ".join(sorted(extensions)) or "All files"
            if "folder" in (s.casefold() for s in args.file_types):
                scope = scope + " + folders" if extensions else "Folders"
            settings = [safe(scope), count(args.workers, "worker")]
            if width(sys.stderr) >= 39:
                settings.append("SHA-256")
            self.log("muted", self.sep.join(settings))
        self.rule(sys.stderr)

    def clear_line(self):
        if self.active:
            erase = "\033[2K" if self.colors.get(sys.stderr) else " " * width(sys.stderr) + "\r"
            print("\r" + erase, file=sys.stderr, end="", flush=True)
            self.active = False

    def begin(self, label, total=None):
        self.label, self.total = label, total
        self.completed = 0
        self.phase_start = monotonic()
        self.next_update = 0
        self.update(0)

    def update(self, n):
        self.completed = n
        if not self.live or (now := monotonic()) < self.next_update:
            return
        self.next_update = now + 0.1
        columns = width(sys.stderr) - 2
        elapsed = f"{now - self.phase_start:.1f}s"
        label = f"{self.label:<10}"
        if self.total:
            ratio = n / self.total
            detail = f"{ratio:4.0%}  {n:,}/{self.total:,}"
            cells = min(32, columns - len(label + detail + elapsed) - 6)
            if cells >= 8:
                fill, track = ("━", "─") if self.unicode else ("#", "-")
                used = int(cells * ratio)
                label += fill * used + track * (cells - used) + "  "
        else:
            detail = f"{n:,} files"
        line = label + detail
        if len(line) + len(elapsed) + 2 <= columns:
            line += "  " + elapsed
        line = self.paint("accent", line[:max(0, columns)], sys.stderr)
        self.clear_line()
        print("\r  " + line, end="", file=sys.stderr, flush=True)
        self.active = True

    def end(self, n, noun="file", errors=0):
        self.clear_line()
        if self.verbose:
            elapsed = f"{monotonic() - self.phase_start:.2f}s"
            mark = self.paint("warn" if errors else "ok", "!" if errors else self.tick, sys.stderr)
            detail = count(n, noun) + (f", {errors} failed" if errors else "")
            row = f"{self.label:<11}{detail}"
            pad = max(2, width(sys.stderr) - 4 - len(row + elapsed))
            print(f"  {mark} {row}{' ' * pad}{elapsed}", file=sys.stderr)

    def complete(self, scanner):
        self.clear_line()
        if scanner.skipped or scanner.aliases:
            self.log("muted", f"Skipped {scanner.skipped:,} links/special entries"
                     + self.sep + f"{scanner.aliases:,} hard-link aliases")
        status = "Incomplete" if scanner.errors else "Scanned"
        self.log("warn" if scanner.errors else "ok",
                 f"{status} {count(scanner.count, 'file')} in {monotonic() - self.started:.2f}s")

    def path(self, number, path, linked=False):
        if self.relative:
            path = os.path.relpath(path, self.root)
        name = os.path.basename(path)
        if safe(path) == path and safe(name) == name:
            prefix = path[:-len(name)] if name else ""
            display = self.paint("muted", prefix) + self.paint("strong", name)
        else:
            display = self.paint("strong", repr(path))
        note = self.paint("warn", "  [hard link]") if linked else ""
        print(f"    {self.paint('accent', number)}  {display}{note}")

    def row(self, *parts):
        # Wrap at column boundaries, never clip report data or filenames.
        used = 0
        line = "  "
        for style, value in parts:
            if used and used + len(self.sep + value) > width(sys.stdout) - 2:
                print(line)
                line, used = "  ", 0
            sep = self.sep if used else ""
            line += sep + self.paint(style, value)
            used += len(sep + value)
        print(line)

    def group(self, kind, index, total, *details):
        title = f"{kind} {index:0{len(str(total))}d}/{total}"
        print()
        self.row(("group", title), *details)

    def prompt(self, text, style="accent"):
        return input(self.paint(style, "  " + text + " ")).strip().lower()


class Snapshot(NamedTuple):
    device: int
    inode: int
    size: int
    mtime: int
    ctime: int
    links: int


def snapshot(st):
    return Snapshot(
        st.st_dev,
        st.st_ino,
        st.st_size,
        st.st_mtime_ns,
        st.st_ctime_ns,
        st.st_nlink,
    )


@dataclass(eq=False, slots=True)
class File:
    path: str
    stamp: Snapshot

    @property
    def size(self):
        return self.stamp.size

    def check(self, stream=None):
        st = os.lstat(self.path) if stream is None else os.fstat(stream.fileno())
        if not stat.S_ISREG(st.st_mode) or snapshot(st) != self.stamp:
            raise OSError(f"File changed since indexing: {self.path!r}")


def open_regular(path, flags):
    # Avoid following a replaced final symlink or blocking on a newly created FIFO.
    return os.open(path, flags | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))


def digest(file, sample, stop):
    h = hashlib.sha256()
    with open(file.path, "rb", opener=open_regular) as stream:
        file.check(stream)
        if sample:
            for offset in (0, (file.size - SAMPLE) // 2, file.size - SAMPLE):
                stream.seek(offset)
                block = stream.read(SAMPLE)
                if len(block) != SAMPLE:
                    raise OSError(f"Short read: {file.path!r}")
                h.update(block)
        else:
            remaining = file.size
            while remaining:
                if stop.is_set():
                    return None
                block = stream.read(min(CHUNK, remaining))
                if not block:
                    raise OSError(f"Unexpected EOF: {file.path!r}")
                h.update(block)
                remaining -= len(block)
        file.check(stream)
    file.check()
    return h.digest()


def repeated(groups):
    return [items for items in groups.values() if len(items) > 1]


class Scanner:
    def __init__(self, extensions=(), folders=False, workers=4, ui=None):
        self.extensions = tuple(extensions)
        self.folders = folders
        if workers < 1:
            raise ValueError("workers must be positive")
        self.workers = workers
        self.ui = ui or Console(progress=False)

    def reset(self):
        self.errors = self.skipped = self.aliases = self.count = 0
        self.trees = {}
        self.failed = set()
        self.stop = Event()

    def warn(self, error):
        self.errors += 1
        self.ui.log("warn", f"Warning  {safe(str(error))}")

    def matches(self, name):
        if self.extensions:
            return name.casefold().endswith(self.extensions)
        return not self.folders  # 'folder' alone requests only directory results.

    def add_file(self, entry, sizes, links):
        # DirEntry.stat on some Windows versions omits inode and link information.
        st = (os.lstat(entry.path) if os.name == "nt" else entry.stat(follow_symlinks=False))
        if not stat.S_ISREG(st.st_mode):
            raise OSError(f"Entry changed: {entry.path!r}")
        self.count += 1
        self.ui.update(self.count)
        file = File(entry.path, snapshot(st))
        if st.st_nlink > 1 and st.st_ino:
            first = links.setdefault(file.stamp, file)
            if first is not file:
                self.aliases += 1
                # Prefer a name matching the filter when comparing full trees too.
                if self.matches(entry.name) and (
                    not self.matches(os.path.basename(first.path)) or file.path < first.path
                ):
                    first.path = file.path
                return first
        sizes[st.st_size].append(file)
        return file

    def index(self, root):
        sizes = defaultdict(list)
        links = {}
        stack = [root]
        while stack:
            path = stack.pop()
            children = {}
            valid = True
            try:
                if not stat.S_ISDIR(os.lstat(path).st_mode) or IS_JUNCTION(path):
                    raise OSError(f"Directory changed: {path!r}")
                with os.scandir(path) as entries:
                    for entry in entries:
                        try:
                            if entry.is_dir(follow_symlinks=False) and not IS_JUNCTION(entry.path):
                                stack.append(entry.path)
                                child = None
                            elif not entry.is_file(follow_symlinks=False):
                                self.skipped += 1
                                valid = False
                                continue
                            elif self.folders or self.matches(entry.name):
                                child = self.add_file(entry, sizes, links)
                            else:
                                continue
                            if self.folders:
                                children[entry.name] = child
                        except OSError as exc:
                            self.warn(exc)
                            valid = False
            except OSError as exc:
                self.warn(exc)
                valid = False
            if self.folders and valid:
                self.trees[path] = children
        return repeated(sizes)

    def parallel_results(self, pool, todo, sample):
        """Bound queued work and associate every completion with its actual input."""
        pending = {}
        while True:
            while len(pending) < 2 * self.workers:
                file = next(todo, None)
                if file is None:
                    break
                pending[pool.submit(digest, file, sample, self.stop)] = file
            if not pending:
                return
            ready, _ = wait(pending, timeout=0.2 if self.ui.live else None, return_when=FIRST_COMPLETED)
            if not ready:
                self.ui.update(self.ui.completed)
            for future in ready:
                yield pending.pop(future), future

    def hash_groups(self, pool, groups, sample=False):
        total = sum(map(len, groups))
        todo = (file for group in groups for file in group)
        if self.workers == 1 and not self.ui.live:
            results = ((file, None) for file in todo)
        else:
            results = self.parallel_results(pool, todo, sample)
        buckets = defaultdict(list)
        if not total:
            return []
        errors = self.errors
        self.ui.begin("Sampling" if sample else "Hashing", total)
        for done, (file, future) in enumerate(results, 1):
            try:
                key = future.result() if future else digest(file, sample, self.stop)
                buckets[file.size, key].append(file)
            except OSError as exc:
                self.failed.add(file)
                self.warn(exc)
            self.ui.update(done)
        self.ui.end(total, errors=self.errors - errors)
        return repeated(buckets)

    def folder_groups(self, groups):
        # Intern trees bottom-up. Unique files retain their own object identity.
        content = {file: group[0] for group in groups for file in group}
        ids = {}
        buckets = defaultdict(list)
        for i, (path, children) in enumerate(reversed(self.trees.items()), 1):
            self.ui.update(i)
            key = []
            for name, file in sorted(children.items()):
                if file is None:
                    child = os.path.join(path, name)
                    if child not in ids:
                        break  # Incomplete subtree, including skipped links.
                    key.append((name, ids[child]))
                elif file in self.failed:
                    break
                else:
                    key.append((name, content.get(file, file)))
            else:
                bucket = buckets[tuple(key)]
                bucket.append(path)
                ids[path] = bucket[0]  # Canonical path for this subtree.
        return sorted(sorted(group) for group in repeated(buckets))

    def scan(self, root):
        self.reset()
        self.ui.begin("Indexing")
        candidates = self.index(os.fspath(root))
        self.ui.end(self.count, errors=self.errors)
        if self.ui.verbose:
            unique = self.count - self.aliases - sum(map(len, candidates))
            if unique:
                self.ui.log("muted", f"  Unique sizes: {unique:,} skipped")
        small = [group for group in candidates if group[0].size <= CHUNK]
        large = [group for group in candidates if group[0].size > CHUNK]
        with ThreadPoolExecutor(max_workers=self.workers) as pool:
            try:
                small.extend(self.hash_groups(pool, large, sample=True))
                groups = self.hash_groups(pool, small)
            finally:
                self.stop.set()  # Active workers stop at the next block on Ctrl+C.
        del candidates, small, large
        folders = []
        if self.folders:
            self.ui.begin("Comparing", len(self.trees))
            folders = self.folder_groups(groups)
            self.ui.end(len(self.trees), "folder")
        self.trees.clear()
        files = []
        for group in groups:
            matches = [f for f in group if self.matches(os.path.basename(f.path))]
            if len(matches) > 1:
                files.append(sorted(matches, key=lambda f: f.path))
        files.sort(key=lambda group: (-group[0].size * (len(group) - 1), group[0].path))
        return files, folders


def remove_copy(keep, copy):
    """Revalidate both files and compare every byte immediately before unlinking."""
    if keep.stamp[:2] == copy.stamp[:2]:
        raise OSError("Cannot establish distinct file identities")
    with open(keep.path, "rb", opener=open_regular) as a, open(copy.path, "rb", opener=open_regular) as b:
        keep.check(a)
        copy.check(b)
        remaining = keep.size
        while remaining:
            block = a.read(min(CHUNK, remaining))
            if not block or block != b.read(len(block)):
                raise OSError("Contents differ or a file was truncated")
            remaining -= len(block)
        if a.read(1) or b.read(1):
            raise OSError("File size changed")
        keep.check(a)
        copy.check(b)
    for file in (keep, copy):
        if os.path.realpath(file.path, strict=True) != file.path:
            raise OSError(f"Path redirected: {file.path!r}")
        file.check()
    os.unlink(copy.path)


def review(group, scanner):
    ui = scanner.ui
    choice = ui.prompt("Keep which number?  [Enter skips, q stops]")
    if choice == "q":
        return False
    if choice in ("", "skip", "s"):
        return True
    try:
        index = int(choice) - 1
        if not 0 <= index < len(group):
            raise ValueError
    except ValueError:
        ui.log("warn", "Invalid choice. Skipping this group.")
        return True
    keep = group[index]
    print(ui.paint("ok", f"  KEEP    {index + 1}.  {safe(keep.path)}"))
    prompt = f"Permanently delete {count(len(group) - 1, 'other file')}? [y/N]"
    if ui.prompt(prompt, "danger") == "y":
        for file in group:
            if file is keep:
                continue
            try:
                remove_copy(keep, file)
            except OSError as exc:
                scanner.warn(f"Skipped {file.path!r}: {exc}")
            else:
                print(ui.paint("danger", f"  DELETED    {safe(file.path)}"))
    return True


def command_line(argv):
    parser = argparse.ArgumentParser(add_help=False, usage="%(prog)s -d DIR [options]")
    add = parser.add_argument
    workers = min(4, os.cpu_count() or 1)
    scan = [
        add("-d", "--dir", metavar="DIR", help="Required. Scan DIR and all subdirectories."),
        add("-f", "--file-types", nargs="+", default=[], metavar="TYPE...",
            help="Extensions like jpg .PNG or the keyword folder."),
        add("-j", "--workers", type=int, default=workers, metavar="N",
            help=f"Parallel readers (default {workers}). Try 1 on HDDs."),
    ]
    display = [
        add("-v", "--verbose", action="store_true", help="Show settings, counts and time per stage."),
        add("--color", choices=("auto", "always", "never"), default="auto", metavar="MODE",
            help="Choose auto (default), always or never."),
        add("--no-color", dest="color", action="store_const", const="never", help="Disable colors."),
        add("--no-progress", action="store_true", help="Hide live progress bars."),
        add("--no-clear", action="store_true", help="Keep the current screen when starting."),
        add("-h", "--help", action="store_true", help="Show this guide and exit."),
        add("--help-all", action="store_true", help="Include matching rules and exit codes."),
    ]
    review = [
        add("--delete", action="store_true", help="Keep one file and confirm permanent deletion."),
    ]
    args = parser.parse_args(argv)
    if args.help or args.help_all:
        show_help(args, parser.prog, scan, display, review)
        return parser, None
    if not args.dir:
        parser.error("Specify a directory with -d DIR. Try -d . for the current directory or -h for help.")
    return parser, args


def show_help(args, program, scan, display, review):
    """Lay out plain text first. ANSI sequences never count toward column widths."""
    ui = Console(args.color, progress=False)
    out = sys.stdout
    cols = max(20, width(out))
    command = "python3 " + safe(program)
    if not args.no_clear and terminal(out):
        print("\033[2J\033[H", end="")

    def paint(style, text):
        return ui.paint(style, text, out)

    def paragraph(text, indent=4, style=""):
        for line in textwrap.wrap(text, cols - indent, break_on_hyphens=False):
            print(" " * indent + (paint(style, line) if style else line))

    def section(title):
        print("\n  " + paint("group", title))

    def row(label, styled, description):
        # Stack compact screens. On wide screens every description starts at column 31.
        column = 30
        if cols < 62 or len(label) + 6 > column:
            print("    " + styled)
            paragraph(description, 6)
            return
        lines = textwrap.wrap(description, cols - column, break_on_hyphens=False)
        prefix = "    " + styled + " " * (column - 4 - len(label))
        for line in lines:
            print(prefix + line)
            prefix = " " * column

    def options(title, actions):
        section(title)
        for action in actions:
            names = ", ".join(action.option_strings)
            if len(action.option_strings) == 1 and cols >= 62:
                names = "    " + names
            value = " " + action.metavar if action.metavar else ""
            style = "warn" if action.dest == "delete" else "title"
            label = paint(style, names) + (paint("strong", value) if value else "")
            row(names + value, label, action.help)

    title = "DUPLICATE FINDER"
    mode = "Report only by default"
    gap = "   " if cols >= 5 + len(title + mode) else "\n  "
    print("  " + paint("title", title) + gap + paint("ok", mode))
    paragraph("Find byte-identical files and matching folder trees.", 2)
    ui.rule(out)
    syntax = f"{command} -d DIR [options]"
    if len(syntax) + 11 <= cols:
        print("  " + paint("group", "USAGE") + "    " + paint("strong", syntax))
    else:
        print("  " + paint("group", "USAGE"))
        paragraph(syntax, 4, "strong")

    section("EXAMPLES")
    for label, flags in (
        ("Current directory", "-d ."),
        ("Photos with timings", "-d . -f jpg png -v"),
        ("Compare folders", "-d /data -f folder"),
        ("Review duplicates", "-d /data --delete"),
    ):
        example = f"{command} {flags}"
        caption = paint("warn" if "--delete" in flags else "accent", label)
        if len(example) + 30 <= cols:
            print("    " + caption + " " * (26 - len(label)) + paint("muted", command)
                  + " " + paint("strong", flags))
        else:
            print("    " + caption)
            lines = textwrap.wrap(example, cols - 6, break_on_hyphens=False)
            for i, line in enumerate(lines):
                continuation = " \\" if i < len(lines) - 1 else ""
                print("    " + paint("strong", line + continuation))

    options("SCAN", scan)
    options("DISPLAY & HELP", display)
    options("DELETION REVIEW", review)
    paragraph("Folders are report only. Review files in a trusted, idle directory.")
    ui.rule(out)
    controls = (("1-N", "keep file"), ("Enter", "skip group"), ("q", "quit review"), ("Ctrl+C", "stop"))
    if cols >= 71:
        print("  " + ui.sep.join(paint("title", key) + " " + action for key, action in controls))
    else:
        for key, action in controls:
            print("    " + paint("title", key.ljust(9)) + action)

    if args.help_all:
        section("MATCHING RULES")
        for label, note in (
            ("Files", "Scan all files by default. Filters ignore case and accept a leading dot."),
            ("Contents", "Compare sizes, sample large candidates, then hash all remaining bytes with SHA-256."),
            ("Folders", "Match names, contents and empty subdirectories. Ignore timestamps and permissions."),
            ("Mixed filters", "With -f pdf folder, list duplicate PDFs and compare folders using all files."),
            ("Links", "Count hard links once. Skip symlinks and special files, excluding incomplete trees."),
            ("Paths", "Interactive reports use relative paths. Deletion review and saved reports use full paths."),
            ("Color", "Auto respects NO_COLOR and turns colors off for redirected output."),
            ("Deletion", "Each copy is rechecked byte for byte. A change just before removal is still possible."),
            ("Interrupts", "Ctrl+C stops the run. Files already deleted cannot be restored by this script."),
        ):
            row(label, paint("accent", label), note)
        section("EXIT CODES")
        for code, meaning in (("0", "Success"), ("1", "Incomplete run"), ("2", "Invalid arguments"),
                              ("130", "Interrupted")):
            print("    " + paint("title", code.ljust(6)) + meaning)
    print()


def main(argv=None):
    parser, args = command_line(argv)
    if args is None:
        return 0
    try:
        root = os.path.realpath(os.path.expanduser(args.dir), strict=True)
    except OSError as exc:
        parser.error(str(exc))
    if not os.path.isdir(root):
        parser.error(f"Not a directory: {root!r}")
    if args.workers < 1:
        parser.error("--workers must be positive")
    types = {t.casefold() for t in args.file_types}
    folders = "folder" in types
    extensions = tuple("." + t.lstrip(".") for t in types - {"folder"})
    if "." in extensions:
        parser.error("Expected a nonempty file extension")
    if args.delete and folders and not extensions:
        parser.error("Folder-only mode is report only")
    ui = Console(args.color, args.verbose, not args.no_progress)
    scanner = Scanner(extensions, folders, args.workers, ui)
    ui.header(root, args, extensions)
    try:
        files, trees = scanner.scan(root)
        ui.complete(scanner)
        report(scanner, files, trees, args.delete)
    except (KeyboardInterrupt, EOFError) as exc:
        ui.clear_line()
        interrupted = isinstance(exc, KeyboardInterrupt)
        ui.log("warn", "Interrupted." if interrupted else "Input closed. Review stopped.")
        return 130 if interrupted else 1
    if scanner.errors:
        ui.log("warn", f"Finished with {count(scanner.errors, 'warning')}. Results may be incomplete.")
        return 1
    return 0


def report(scanner, files, trees, delete):
    ui = scanner.ui
    show_files = scanner.extensions or not scanner.folders
    if scanner.folders:
        ui.rule(sys.stdout)
        print("  " + ui.paint("strong", count(len(trees), "folder group")) + ui.sep + "Report only")
        for i, paths in enumerate(trees, 1):
            ui.group("Folder", i, len(trees), ("strong", count(len(paths), "folder")))
            for j, path in enumerate(paths, 1):
                ui.path(f"{j:>{len(str(len(paths)))}}.", path)
    if show_files:
        extra = sum(len(g) - 1 for g in files)
        size = sum((len(g) - 1) * g[0].size for g in files)
        ui.rule(sys.stdout)
        if files:
            ui.row(("strong", count(len(files), "file group")),
                   ("strong", count(extra, "extra copy", "extra copies")),
                   ("title", human_size(size) + " duplicate data"))
        else:
            print("  " + ui.paint("strong", "No duplicate files found."))
        for i, group in enumerate(files, 1):
            each = group[0].size
            ui.group("File", i, len(files),
                     ("strong", count(len(group), "copy", "copies")),
                     ("muted", human_size(each) + " each"),
                     ("accent", human_size(each * (len(group) - 1)) + " extra"))
            for j, file in enumerate(group, 1):
                ui.path(f"{j:>{len(str(len(group)))}}.", file.path, file.stamp.links > 1)
            if delete and not review(group, scanner):
                break
    if files or trees:
        ui.rule(sys.stdout)
        if delete:
            print("  " + ui.paint("strong", "Review ended."))
        elif files:
            footer = "No files changed. Use --delete to review copies."
            if width(sys.stdout) < len(footer) + 2:
                footer = "No files changed."
            print("  " + ui.paint("muted", footer))
        print()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
