#!/home/jman/miniconda3/bin/python
"""Ask Codex through its app server, which sends text while the model writes it."""

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from collections.abc import Iterator
from contextlib import contextmanager, suppress
from pathlib import Path
from types import FrameType
from typing import Any, NoReturn

VERSION = "1.0.0"
SANDBOXES = {
    "read-only": "readOnly",
    "workspace-write": "workspaceWrite",
    "danger-full-access": "dangerFullAccess",
}
SOURCES = ["cli", "vscode", "exec", "appServer", "unknown"]
INITIALIZE, START, TURN, LAST = range(4)


class CodexError(Exception):
    """Codex could not finish the request."""


class Stopped(Exception):
    """A signal or the time limit ended the run."""

    def __init__(self, signum: int):
        super().__init__(signum)
        self.signum = signum


def stop(signum: int, frame: FrameType | None) -> NoReturn:
    raise Stopped(signum)


def parse_arguments() -> argparse.Namespace:
    color = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
    bold, off = ("\033[1m", "\033[0m") if color else ("", "")
    parser = argparse.ArgumentParser(
        prog="codex-stream.py",
        allow_abbrev=False,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description="Ask Codex and show its thinking, commands and answer while they are written.",
        epilog=f"""{bold}OUTPUT{off}
  The answer goes to stdout. Thinking, commands and token use go to stderr. When stdout is not a
  terminal, the answer streams to stderr and stdout gets it once, complete, at the end.

{bold}EXAMPLES{off}
  codex-stream.py "What does src/main.py do?"
  git diff | codex-stream.py "Review this diff."
  codex-stream.py -C ./project -o answer.md - < brief.txt

{bold}EXIT STATUS{off}
  0 finished, 1 Codex failed, 2 wrong arguments, 124 time limit, 127 no codex, 128+N signal N""",
    )
    parser.add_argument("prompt", nargs="?", default="-", help="the question; - or nothing reads stdin")
    parser.add_argument("-m", "--model", help="model to use")
    parser.add_argument("-e", "--effort", help="reasoning effort")
    parser.add_argument("-C", "--cd", type=Path, default=Path(), help="project folder")
    access = parser.add_mutually_exclusive_group()
    access.add_argument("-s", "--sandbox", choices=SANDBOXES, default="read-only", help="default: read-only")
    access.add_argument("--permissions", metavar="PROFILE", help="permission profile that -c settings define")
    parser.add_argument("-c", "--config", action="append", default=[], metavar="KEY=VALUE", help="Codex setting")
    parser.add_argument("--enable", action="append", default=[], metavar="FEATURE")
    parser.add_argument("--disable", action="append", default=[], metavar="FEATURE")
    parser.add_argument("-i", "--image", action="append", default=[], type=Path, help="attach an image")
    parser.add_argument("--developer", metavar="TEXT", help="developer instructions")
    parser.add_argument("--isolated", action="store_true", help="hide config.toml and saved command rules")
    parser.add_argument("--ephemeral", action="store_true", help="do not save the conversation")
    history = parser.add_mutually_exclusive_group()
    history.add_argument("--resume", metavar="ID", help="continue a conversation; 'last' is this folder's newest")
    history.add_argument("--fork", metavar="ID", help="branch from a conversation; 'last' works here too")
    parser.add_argument("-o", "--output", type=Path, metavar="FILE", help="also save the final answer")
    parser.add_argument("--timeout", type=int, default=0, metavar="SECONDS", help="stop after this long")
    parser.add_argument("-v", "--version", action="version", version=VERSION)
    args = parser.parse_args()
    if not args.cd.is_dir():
        parser.error(f"not a folder: {args.cd}")
    for image in args.image:
        if not image.is_file():
            parser.error(f"not a file: {image}")
    if not 0 <= args.timeout <= 2**31 - 1:
        parser.error("--timeout needs a number of seconds")
    return args


def read_prompt(prompt: str) -> str:
    """Join a question and piped text the way codex exec does."""
    if prompt == "-":
        text = sys.stdin.buffer.read().decode("utf-8-sig")
    else:
        text = prompt
        if not sys.stdin.isatty():
            piped = sys.stdin.buffer.read().decode("utf-8-sig")
            if piped.strip():
                text += f"\n\n<stdin>\n{piped}\n</stdin>"
    if not text.strip():
        sys.exit("codex-stream.py: the question is empty")
    return text


@contextmanager
def isolation(enabled: bool) -> Iterator[list[str]]:
    """Give the server empty personal settings and rules. Its login stays in place and can refresh."""
    if not enabled:
        yield []
        return
    if shutil.which("bwrap") is None:
        raise CodexError("--isolated needs bwrap")
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex").resolve()
    with tempfile.NamedTemporaryFile(prefix="codex-stream-") as empty:
        command = ["bwrap", "--dev-bind", "/", "/", "--die-with-parent"]
        if (home / "config.toml").exists():
            command += ["--ro-bind", empty.name, str(home / "config.toml")]
        if (home / "rules").is_dir():
            command += ["--tmpfs", str(home / "rules")]
        yield command


class Session:
    """One question to one app server."""

    def __init__(self, args: argparse.Namespace, server: subprocess.Popen[str], text: str):
        self.args = args
        self.server = server
        self.text = text
        self.thread = self.turn = self.answer = ""
        self.tokens: int | None = None
        self.fresh_line = True
        self.streamed: set[str] = set()
        self.live = sys.stdout if sys.stdout.isatty() else sys.stderr

    def send(self, method: str, params: dict[str, Any], number: int | None = None) -> None:
        message: dict[str, Any] = {"method": method, "params": params}
        if number is not None:
            message["id"] = number
        self.write(message)

    def write(self, message: dict[str, Any]) -> None:
        assert self.server.stdin is not None
        try:
            self.server.stdin.write(json.dumps(message) + "\n")
            self.server.stdin.flush()
        except BrokenPipeError as error:
            raise CodexError("Codex stopped before it answered") from error

    def show(self, text: str, answer: bool = False) -> None:
        if text:
            print(text, end="", file=self.live if answer else sys.stderr, flush=True)
            self.fresh_line = text.endswith("\n")

    def note(self, text: str) -> None:
        self.show(("" if self.fresh_line else "\n") + text + "\n")

    def run(self) -> str:
        client = {"name": "codex-stream", "version": VERSION}
        self.send("initialize", {"clientInfo": client, "capabilities": {"experimentalApi": True}}, INITIALIZE)
        assert self.server.stdout is not None
        for line in self.server.stdout:
            message = json.loads(line)
            method = message.get("method")
            if method is None:
                self.reply(message)
            elif "id" in message:
                # Approvals are off, so nothing here may be granted.
                self.write({"id": message["id"], "error": {"code": -32601, "message": "not supported"}})
                self.note(f"[refused a request from Codex: {method}]")
            elif self.event(method, message.get("params") or {}):
                return self.answer
        raise CodexError("Codex stopped before it answered")

    def reply(self, message: dict[str, Any]) -> None:
        if "error" in message:
            raise CodexError(message["error"].get("message", "unknown error"))
        result = message["result"]
        number = message["id"]
        if number == INITIALIZE:
            self.send("initialized", {})
            self.open_thread()
        elif number == LAST:
            if not result["data"]:
                raise CodexError(f"no saved conversation in {self.args.cd.resolve()}")
            self.open_thread(result["data"][0]["id"])
        elif number == START:
            self.check_access(result)
            self.thread = result["thread"]["id"]
            effort = self.args.effort or result.get("reasoningEffort")
            self.note(f"model: {result['model']}  effort: {effort}  access: {self.access(result)}")
            self.note(f"folder: {result['cwd']}  conversation: {self.thread}\n")
            content: list[dict[str, Any]] = [{"type": "text", "text": self.text}]
            content += [{"type": "localImage", "path": str(image.resolve())} for image in self.args.image]
            turn = {"threadId": self.thread, "input": content, "summary": "detailed"}
            if self.args.effort:
                turn["effort"] = self.args.effort
            self.send("turn/start", turn, TURN)
        elif number == TURN:
            self.turn = result["turn"]["id"]

    def open_thread(self, found: str = "") -> None:
        args = self.args
        folder = str(args.cd.resolve())
        source = args.resume or args.fork
        if source == "last" and not found:
            query = {"limit": 1, "cwd": folder, "sourceKinds": SOURCES, "sortKey": "updated_at"}
            self.send("thread/list", query, LAST)
            return
        params: dict[str, Any] = {"cwd": folder, "approvalPolicy": "never"}
        if args.permissions:
            params |= {"permissions": args.permissions, "runtimeWorkspaceRoots": [folder]}
        else:
            params["sandbox"] = args.sandbox
        if args.model:
            params["model"] = args.model
        if args.developer:
            params["developerInstructions"] = args.developer
        if source:
            params["threadId"] = found or source
        else:
            params["ephemeral"] = args.ephemeral
        self.send("thread/resume" if args.resume else "thread/fork" if args.fork else "thread/start", params, START)

    def access(self, result: dict[str, Any]) -> str:
        profile = (result.get("activePermissionProfile") or {}).get("id")
        return str(self.args.permissions and profile or (result.get("sandbox") or {}).get("type"))

    def check_access(self, result: dict[str, Any]) -> None:
        """Personal settings can grant full access, so confirm what Codex actually applied."""
        expected = self.args.permissions or SANDBOXES[self.args.sandbox]
        if self.access(result) != expected or result.get("approvalPolicy") != "never":
            raise CodexError(f"Codex applied {self.access(result)} access instead of {expected}")
        if self.args.model and result["model"] != self.args.model:
            raise CodexError(f"Codex chose {result['model']} instead of {self.args.model}")

    def event(self, method: str, params: dict[str, Any]) -> bool:
        if params.get("threadId", self.thread) != self.thread:
            return False
        if method in ("item/reasoning/summaryTextDelta", "item/reasoning/textDelta"):
            self.show(params["delta"])
        elif method == "item/reasoning/summaryPartAdded":
            self.note("")
        elif method == "item/agentMessage/delta":
            if params["itemId"] not in self.streamed:
                self.streamed.add(params["itemId"])
                self.note("")
            self.show(params["delta"], answer=True)
        elif method in ("item/started", "item/completed"):
            self.item(params["item"], done=method == "item/completed")
        elif method == "thread/tokenUsage/updated":
            self.tokens = params["tokenUsage"]["total"]["totalTokens"]
        elif method == "error":
            retry = " Trying again." if params.get("willRetry") else ""
            self.note(f"[error: {params['error']['message']}{retry}]")
        elif method == "model/rerouted":
            self.note(f"[warning: {params['fromModel']} was replaced by {params['toModel']}]")
        elif method in ("warning", "configWarning"):
            self.note(f"[warning: {params.get('message') or params.get('summary')}]")
        elif method == "turn/completed" and params["turn"]["id"] == (self.turn or params["turn"]["id"]):
            self.finish(params["turn"])
            return True
        return False

    def item(self, item: dict[str, Any], done: bool) -> None:
        kind = item["type"]
        if kind == "commandExecution":
            if not done:
                self.note(f"\n$ {item['command']}")
                return
            seconds = (item.get("durationMs") or 0) / 1000
            lines = len((item.get("aggregatedOutput") or "").splitlines())
            self.note(f"  exit {item.get('exitCode')}, {lines} lines, {seconds:.1f} s")
        elif kind == "agentMessage" and done:
            # Some models leave the phase out, so the last message that is not commentary is the answer.
            if item["id"] not in self.streamed:
                self.note("")
                self.show(item["text"], answer=True)
            self.note("")
            if item.get("phase") != "commentary":
                self.answer = item["text"]
        elif kind == "webSearch" and done:
            self.note(f"\n[web search: {item.get('query')}]")
        elif kind == "fileChange" and done:
            self.note("\n[changed: " + ", ".join(change["path"] for change in item["changes"]) + "]")
        elif kind == "mcpToolCall" and not done:
            self.note(f"\n[tool: {item['server']} {item['tool']}]")

    def finish(self, turn: dict[str, Any]) -> None:
        if self.tokens is not None:
            self.note(f"\ntokens used: {self.tokens:,}")
        if turn["status"] != "completed":
            reason = (turn.get("error") or {}).get("message") or turn["status"]
            raise CodexError(f"the answer did not finish: {reason}")
        if not self.answer.strip():
            raise CodexError("Codex returned no answer")


def close(server: subprocess.Popen[str]) -> None:
    """End the server and any command it still runs."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        with suppress(ProcessLookupError):
            os.killpg(server.pid, sig)
        with suppress(subprocess.TimeoutExpired):
            server.wait(timeout=5)
            return


def ask(args: argparse.Namespace, text: str) -> str:
    # A stored API key would bill the request instead of using the ChatGPT login.
    environment = {k: v for k, v in os.environ.items() if k not in ("OPENAI_API_KEY", "CODEX_API_KEY")}
    with isolation(args.isolated) as command:
        command += ["codex", "app-server"]
        if args.isolated:
            command.append("--strict-config")
        for name in ("enable", "disable"):
            for feature in getattr(args, name):
                command += [f"--{name}", feature]
        for setting in args.config:
            command += ["-c", setting]
        with subprocess.Popen(
            command,
            cwd=args.cd,
            env=environment,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            encoding="utf-8",
            start_new_session=True,
        ) as server:
            try:
                return Session(args, server, text).run()
            finally:
                close(server)


def main() -> int:
    args = parse_arguments()
    text = read_prompt(args.prompt)
    for sig in (signal.SIGALRM, signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, stop)
    signal.alarm(args.timeout)
    try:
        answer = ask(args, text)
    except Stopped as stopped:
        timed_out = stopped.signum == signal.SIGALRM
        print("\ncodex-stream.py: " + ("time limit reached" if timed_out else "stopped"), file=sys.stderr)
        return 124 if timed_out else 128 + stopped.signum
    except FileNotFoundError as error:
        print(f"codex-stream.py: cannot start Codex: {error}", file=sys.stderr)
        return 127
    except CodexError as error:
        print(f"\ncodex-stream.py: {error}", file=sys.stderr)
        return 1
    if args.output:
        args.output.write_text(answer + "\n", encoding="utf-8")
    if not sys.stdout.isatty():
        print(answer)
    return 0


if __name__ == "__main__":
    sys.exit(main())
