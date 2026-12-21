#!/home/jman/miniconda3/envs/nvidia-noca/bin/python -I
"""Browse the installed NOCA Lite action catalog on a terminal."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import termios
import textwrap
import tty

DOMAINS = ("Browser", "Computer", "Terminal")
NOTES = (
    "Start a session, then use get_state to find element indexes. Use target_id for a tab and download_id for a download.",
    "Take a screenshot first. Use its state_id for actions, then capture the screen again after it changes. Examples show pixel, keyboard and accessibility targets.",
    "Use run_command for short commands. For longer jobs, use run_command_async and keep the operation_id to check progress or cancel.",
)
PURPOSE = {
    "init_session": "Start a browser session",
    "navigate": "Open a web address",
    "go_back": "Return to the previous page",
    "click": "Click a target",
    "input_text": "Enter text in a field",
    "scroll": "Scroll the view",
    "scroll_to_text": "Find text on the page",
    "get_content": "Read page content",
    "get_state": "Inspect visible elements",
    "get_dropdown_options": "List choices in a menu",
    "select_dropdown": "Select a menu option",
    "create_new_tab": "Open a tab",
    "switch_tab": "Activate another tab",
    "close_tab": "Close a tab",
    "copy_element_text": "Copy the text of an element",
    "paste_text": "Paste into a field",
    "get_clipboard": "Read the clipboard",
    "clear_clipboard": "Clear the clipboard",
    "get_download_status": "Check a download",
    "get_download_progress": "Check how much has transferred",
    "get_all_downloads": "List tracked downloads",
    "cleanup": "End the browser session",
    "screenshot": "Capture the current desktop",
    "screen": "Inspect the screen",
    "move_to": "Position the pointer",
    "drag": "Drag between two points",
    "type": "Type into the focused window",
    "key_press": "Press a key",
    "hotkey": "Use a keyboard shortcut",
    "key_down_up": "Hold a key, then release it",
    "actions": "Run a sequence of actions",
    "accessibility_snapshot": "Find accessible elements",
    "accessibility_action": "Act on an element by reference",
    "run_command": "Run a command and wait",
    "run_command_async": "Start a background command",
    "get_working_directory": "Show the current folder",
    "set_working_directory": "Change the current folder",
    "read_file": "Read a file",
    "write_file": "Write content to a file",
    "exists": "Check whether a path exists",
    "is_directory": "Check whether a path is a folder",
    "get_operation_status": "Check a background job",
    "get_active_operations": "List running jobs",
    "cancel_operation": "Cancel a job",
    "health_check": "Check terminal availability",
}
COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ and os.getenv("TERM") != "dumb"


def color(text, code):
    return f"\033[1;{code}m{text}\033[0m" if COLOR else text


def catalog(text):
    groups = {}
    # The heading above the launch commands is separated from them by a blank line.
    for group in text.strip().replace("domains:\n\n", "domains:\n", 1).split("\n\n"):
        title, _, content = group.partition("\n")
        groups[title.rstrip(":")] = content
    for title in DOMAINS:
        if " | " not in groups[title] or not groups[f"Direct {title.lower()} calls"]:
            raise ValueError("Unknown action format")
    return groups


def lines(groups, section, examples, width):
    result = []

    def prose(text, indent=2, style=0):
        pad = " " * indent
        for row in textwrap.wrap(text.replace("`", ""), width=width - indent, break_on_hyphens=False):
            result.append(pad + (color(row, style) if style else row))

    def heading(text):
        result.append("  " + color(text.upper(), 96))

    if section == 3:
        heading("Start a Lite session")
        prose(
            "Use a Lite sandbox for direct service calls. For autonomous tasks on a regular sandbox, use Run task or controls.py."
        )
        result.append("")
        commands = re.findall(r"`(noca [^`]+)`", groups["Supported Lite action domains"])
        for prefix in ("noca task session", "noca sandbox tools", "noca task send"):
            for command in commands:
                if command.startswith(prefix):
                    prose(command, 4, 92)
        for title in ("Direct service call format", "Recommended workflow"):
            result.append("")
            heading(title)
            for i, item in enumerate(groups[title].splitlines(), 1):
                prose(f"{i}. {item.removeprefix('- ')}")
        return result

    domain = DOMAINS[section]
    intro, _, syntax = groups[domain].rpartition("\n")
    if not examples:
        prose(NOTES[section])
        result.append("")
        actions = syntax.strip("`").split(" | ")
        label_width = max(len(a.split()[0]) for a in actions) + 3
        param_width = max(len(a.partition(" ")[2]) for a in actions) + 3
        wide = width >= 2 + label_width + param_width + 32
        result.append(
            "  "
            + color("ACTION".ljust(label_width), 96)
            + color("ARGUMENTS".ljust(param_width) + "PURPOSE" if wide else "ARGUMENTS", 96)
        )
        for action in actions:
            name, _, params = action.partition(" ")
            label = "  " + color(name.ljust(label_width), 92)
            if wide:
                result.append(label + color(params.ljust(param_width), 93) + PURPOSE.get(name, ""))
                continue
            values = textwrap.wrap(params, width=max(12, width - label_width - 2)) or [""]
            if label_width + 2 + len(values[0]) > width:
                result.append(label)
                prose(params, 5, 93)
            else:
                result.append(label + color(values[0], 93))
                result.extend(" " * (label_width + 2) + color(v, 93) for v in values[1:])
        result.append("")
        prose("<value> required     [value] optional", style=36)
        return result

    heading(f"{domain} requests")
    prose(intro)
    result.append("")
    for item in groups[f"Direct {domain.lower()} calls"].splitlines():
        match = re.fullmatch(r"- `(GET|POST|DELETE) ([^`]+)`(.*)", item)
        if not match:
            prose(item)
            continue
        verb, route, extra = match.groups()
        method = color(verb.ljust(8), {"GET": 96, "POST": 92, "DELETE": 91}[verb])
        wrapped = textwrap.wrap(route, width=width - 10, break_on_hyphens=False)
        result.append("  " + method + color(wrapped[0], 97))
        result.extend(" " * 10 + color(row, 97) for row in wrapped[1:])
        payload = re.fullmatch(r" with `([^`]+)`(.*)", extra)
        if payload:
            value, note = payload.groups()
            prose(json.dumps(json.loads(value)), 10, 93)
            if note.strip():
                prose(note.strip(), 10)
        elif extra:
            prose(extra.strip(), 10)
        result.append("")
    return result


def display(groups):
    section, examples, page = 0, False, 0
    saved = termios.tcgetattr(sys.stdin)
    try:
        tty.setcbreak(sys.stdin)
        print("\033[?1049h\033[?25l", end="")
        while True:
            cols, rows = shutil.get_terminal_size()
            width = min(112, cols - 2)
            if width < 44 or rows < 14:
                print("\033[H\033[2JPlease enlarge the terminal. Press Q to close.", end="", flush=True)
                if sys.stdin.read(1).lower() in {"", "q"}:
                    return
                continue
            body = lines(groups, section, examples, width)
            per_page = rows - 10
            pages = max(1, (len(body) + per_page - 1) // per_page)
            page = min(page, pages - 1)
            tabs = []
            for i, name in enumerate((*DOMAINS, "Guide")):
                tab = f"[{i + 1}] {name}" if width >= 55 else f"{i + 1} {name}"
                tabs.append(
                    color(tab, "30;106")
                    if section == i and COLOR
                    else (tab.upper() if section == i else tab)
                )
            top = "  " + color("NVIDIA NOCA", 92) + "    " + color("Lite actions", 97)
            counter = f"{page + 1} / {pages}"
            top += " " * max(1, width - 29 - len(counter)) + color(counter, 96)
            rule = "  " + color("-" * (width - 2), 34)
            view = body[page * per_page : (page + 1) * per_page]
            footer = []
            if section != 3:
                footer.append(color("[E]", 93) + (" Actions" if examples else " Examples"))
            if pages > 1:
                footer.extend((color("[P]", 96) + " Prev", color("[N]", 96) + " Next"))
            footer.append(color("[Q]", 96) + " Quit")
            screen = [top, "", "  " + ("    " if width >= 55 else " ").join(tabs), rule, "", *view]
            screen.extend([""] * (per_page - len(view)))
            screen += [rule, "  " + "  ".join(footer)]
            print("\033[H\033[2J" + "\n".join(screen), end="", flush=True)
            key = sys.stdin.read(1).lower()
            if key in {"q", "", "\x1b", "\x04"}:
                break
            if key in "1234":
                section, page, examples = int(key) - 1, 0, False
            elif key == "e" and section != 3:
                examples, page = not examples, 0
            elif key in {"n", " ", "\n"}:
                page = min(pages - 1, page + 1)
            elif key == "p":
                page = max(0, page - 1)
    finally:
        termios.tcsetattr(sys.stdin, termios.TCSADRAIN, saved)
        print("\033[?25h\033[?1049l", end="", flush=True)


def main():
    binary = Path(__file__).resolve().parent / "bin/noca"
    data = subprocess.run([binary, "actions"], stdout=subprocess.PIPE, text=True, timeout=15, check=True)
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        print(data.stdout, end="")
        return
    try:
        display(catalog(data.stdout))
    except (ValueError, KeyError):
        print(data.stdout, end="")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
