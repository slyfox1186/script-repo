#!/usr/bin/env python3
"""
Ask Kimi K3.1 Pro a question, with files attached, through the Kimi API.

Built for LLM agents: the answer goes to stdout and everything else to stderr.
Run `kimi-cli -h` for the full help screen.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import json
import os
import re
import sys
import tempfile
from pathlib import Path
from typing import Literal, NamedTuple, NoReturn, TextIO

import httpx
import openai
from openai import OpenAI, omit
from openai.types import FileObject
from openai.types.chat import (
    ChatCompletionAssistantMessageParam,
    ChatCompletionContentPartImageParam,
    ChatCompletionContentPartParam,
    ChatCompletionContentPartTextParam,
    ChatCompletionMessageParam,
    ChatCompletionUserMessageParam,
)

PROG = "kimi-cli"
KEY_VAR = "MOONSHOT_API_KEY"


class Service(NamedTuple):
    name: str
    base_url: str
    model: str
    extracts_documents: bool


class Attachment(NamedTuple):
    path: Path
    label: str
    data: bytes


class KimiReply(ChatCompletionAssistantMessageParam, total=False):
    """Kimi's answer as it goes back in a follow-up: the SDK's message plus Kimi's thinking."""

    reasoning_content: str


# Kimi K3.1 Pro is sold two ways. Each service accepts only its own keys (the other
# answers 401) and uses its own ID for the model, so the key decides both.
# The subscription address accepts uploads but has no endpoint that returns a
# document's extracted text (404, checked 2026-11-18), so only the platform can
# read PDFs and Office files.
SUBSCRIPTION = Service(
    "Kimi Code subscription", "https://api.kimi.com/coding/v1", "k3.1-pro", False
)
PLATFORM = Service(
    "Kimi API Platform", "https://api.moonshot.ai/v1", "kimi-k3.1-pro", True
)
SUBSCRIPTION_KEY_PREFIX = "sk-kimi-"
# Kimi's model list gives every model the same "created" date and no upgrade field
# (subscription, checked 2026-11-26), so only the version in a model's ID ("k3.1-pro",
# "kimi-k3.1-pro") or display name ("K3.1 Pro") tells a newer model from an older one.
MODEL_VERSION = re.compile(r"(?:kimi-)?k(\d+(?:\.\d+)*)\b", re.IGNORECASE)
MODEL_LIST_TIMEOUT = 20
Effort = Literal["low", "high", "max"]
EFFORTS: tuple[Effort, ...] = ("low", "high", "max")
DEFAULT_EFFORT: Effort = "high"

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_USAGE = 2
EXIT_INCOMPLETE = 3
EXIT_UNSAVED = 4
EXIT_INTERRUPTED = 130

# A session name becomes a file name and part of the cache key sent to Kimi.
# 55 keeps "kimi-cli-NAME" within 64 characters. Kimi documents no limit for
# that key, so 64 is a precaution; the subscription accepted a 64-character
# key on 2026-11-22, and longer ones are untried.
SESSION_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
MAX_SESSION_NAME = 55

# The image types the Kimi vision guide accepts. SVG is absent on purpose: the API
# rejects it as an image, and as a UTF-8 file it is sent as text instead.
IMAGE_TYPES = {
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".png": "image/png",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".bmp": "image/bmp",
    ".heic": "image/heic",
    ".heif": "image/heif",
}

USAGE = f'{PROG} -q "QUESTION" [-m MODEL] [-f FILE ...] [-e low|high|max] [--session NAME]'

STYLES = {
    "title": "1",
    "head": "1;33",
    "flag": "32",
    "arg": "36",
    "cmd": "97",
    "dim": "2",
    "good": "32",
    "bad": "31",
}
TAG = re.compile(r"<(\w+)>(.*?)</>")

HELP = f"""\
<title>{PROG}</>   Ask Kimi a question, with files attached.

<head>USAGE</>
  <cmd>{USAGE}</>

<head>OPTIONS</>
  <flag>-q</>, <flag>--query</> <arg>TEXT</>      The question to ask. Required.
                        With <cmd>-q -</> the question is read from stdin.
  <flag>-m</>, <flag>--model</> <arg>MODEL</>     Model ID. Defaults to K3.1 Pro. Either K3.1 Pro ID
                        ({SUBSCRIPTION.model} or {PLATFORM.model}) selects the ID for
                        your key. Other model IDs are sent as entered.
  <flag>-f</>, <flag>--file</> <arg>FILE ...</>   Files to attach. List several, or repeat -f.
  <flag>-e</>, <flag>--effort</> <arg>LEVEL</>    How hard Kimi thinks: low, high or max. Default: {DEFAULT_EFFORT}.
      <flag>--session</> <arg>NAME</>    Keep the conversation under NAME, so a later run with
                        the same NAME can follow up. See FOLLOW-UP QUESTIONS.
  <flag>-h</>, <flag>--help</>            Show this help.

<head>EXAMPLES</>
  <dim>Ask a question:</>
    <cmd>{PROG} -q "What does HTTP status 429 mean?"</>

  <dim>Review code:</>
    <cmd>{PROG} -q "Find bugs in the retry logic." -f src/http.py src/retry.py</>

  <dim>Check a screenshot against a spec, thinking as hard as possible:</>
    <cmd>{PROG} -m {SUBSCRIPTION.model} -e max -q "Does the page match the spec?" -f page.png spec.md</>

  <dim>Send a long question, or one full of quotes, on stdin:</>
    <cmd>{PROG} -q - -f plan.md < question.txt</>

  <dim>Ask, then follow up in the same conversation:</>
    <cmd>{PROG} --session retry-bugs -q "Find bugs in the retry logic." -f src/retry.py</>
    <cmd>{PROG} --session retry-bugs -q "Is the second one real if retries are capped?"</>

<head>FILES YOU CAN ATTACH</>
  <arg>Text and code</>    Any UTF-8 file. Sent with line numbers.
  <arg>Images</>           jpg, png, gif, webp, bmp, heic, heif.
  <arg>Documents</>        pdf, docx, xlsx, pptx and similar, with a Kimi API Platform
                   key only. With a subscription key, convert them to text.

<head>FOLLOW-UP QUESTIONS</>
  Kimi remembers nothing between runs. With <cmd>--session NAME</> the question, the
  attached files, Kimi's answer and its thinking are saved, and the next run
  with the same NAME sends them all again ahead of the new question.
  <arg>NAME</>             Letters, digits, dot, underscore and dash, starting with a
                   letter or digit, {MAX_SESSION_NAME} characters at most. Names are shared
                   by everything on this PC, so pick one specific to the task.
  <arg>Saved in</>         ~/.local/state/kimi-cli/sessions/NAME.json (under
                   $XDG_STATE_HOME when that is set), readable only by you.
                   Delete the file to forget the conversation.
  <arg>What is saved</>    Complete answers only. After a failed or cut-off run the
                   session is unchanged, so the question can be asked again.
  <arg>Quota</>            Every follow-up resends the whole conversation, so each
                   round uses more quota than the one before.
  <arg>One at a time</>    Two runs on one session at the same moment lose a turn
                   without warning.
  <arg>Too large</>        If Kimi refuses a session as too large, start a new NAME.

<head>OUTPUT</>
  <arg>stdout</>           Kimi's answer and nothing else.
  <arg>stderr</>           Progress, token usage and errors, and a NEWER MODEL line
                   when Kimi lists a model newer than K3.1 Pro.

<head>EXIT CODES</>
  <good>0</>   The answer is complete.
  <bad>1</>   The request failed: network, rate limit, or a missing or rejected key.
  <bad>2</>   Bad arguments, or a file this run cannot use: unreadable, a
      document with a subscription key, or a damaged session file.
  <bad>3</>   The answer was cut off. The partial answer is on stdout.
  <bad>4</>   The answer is complete and on stdout, but the session could not be
      saved, so a follow-up will not include this turn.
  <bad>130</> Interrupted with Ctrl+C.

<head>YOUR KIMI KEY</>
  The key is read from the {KEY_VAR} environment variable.
  The kind of key picks the service, with nothing to configure:
  <arg>{SUBSCRIPTION_KEY_PREFIX}...</>      Kimi Code subscription. Uses your subscription quota.
  <arg>Any other key</>    Kimi API Platform. Billed per token.

<head>GOOD TO KNOW</>
  - Kimi receives your question and the contents of attached files.
    Do not attach credentials, private keys or confidential files unless
    you are authorized to share them with the provider.
  - Each run first reads Kimi's model list, which is free. If it names a
    newer version than the selected model, stderr says so. The question
    still goes to the selected model.
  - NEVER use a highspeed model (k3.1-pro-highspeed, kimi-k3.1-pro-highspeed
    or any newer one) unless the user specifically tells you to. The Kimi
    Code subscription lists it as "2x Usage Cost".
  - A reply can take several minutes. Agents: run this in the background
    or with a long timeout.
  - Kimi is told each file's name, images included. Two attached files
    with the same name are told apart by their paths as you typed them.
  - A question that starts with a dash is read as an option. Send it on
    stdin with <cmd>-q -</>, or write <cmd>--query="-your question"</>.
"""


def render(text: str, stream: TextIO) -> str:
    """Turn <style>...</> markup into ANSI color for a terminal, or strip it."""
    # Captured output stays plain so an agent never has to read escape codes.
    colored = stream.isatty() and os.environ.get("NO_COLOR", "") == ""

    def paint(match: re.Match[str]) -> str:
        if colored:
            return f"\033[{STYLES[match.group(1)]}m{match.group(2)}\033[0m"
        return match.group(2)

    return TAG.sub(paint, text)


def note(message: str) -> None:
    print(f"{PROG}: {message}", file=sys.stderr, flush=True)


def die(message: str, code: int, *hints: str) -> NoReturn:
    print(f"{render('<bad>ERROR</>', sys.stderr)}  {message}", file=sys.stderr)
    for hint in hints:
        print(f"       {hint}", file=sys.stderr)
    sys.exit(code)


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        die(message, EXIT_USAGE, f"Usage: {USAGE}", f"Run {PROG} -h for help.")


class HelpAction(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None) -> NoReturn:
        sys.stdout.write(render(HELP, sys.stdout))
        sys.exit(EXIT_OK)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = Parser(prog=PROG, add_help=False, allow_abbrev=False)
    parser.add_argument("-q", "--query", required=True)
    parser.add_argument("-m", "--model")
    parser.add_argument(
        "-f", "--file", dest="files", action="extend", nargs="+", type=Path, default=[]
    )
    parser.add_argument("-e", "--effort", choices=EFFORTS, default=DEFAULT_EFFORT)
    parser.add_argument("--session")
    parser.add_argument("-h", "--help", action=HelpAction, nargs=0)
    args = parser.parse_args(argv)
    if args.model is not None and (not args.model or any(c.isspace() for c in args.model)):
        parser.error("-m/--model takes a nonempty model ID without whitespace")
    if args.session is not None and (
        len(args.session) > MAX_SESSION_NAME
        or SESSION_NAME.fullmatch(args.session) is None
    ):
        parser.error(
            "--session takes a name of letters, digits, '.', '_' and '-' that starts "
            f"with a letter or digit, {MAX_SESSION_NAME} characters at most"
        )
    # Stdin carries what an argument cannot: a question that starts with a dash,
    # or one longer than the 128 KB Linux allows a single argument.
    if args.query == "-":
        try:
            args.query = sys.stdin.buffer.read().decode("utf-8")
        except UnicodeDecodeError:
            parser.error("the question on stdin is not UTF-8 text")
    if args.query.strip() == "":
        parser.error("the question given to -q/--query is empty")
    return args


def service_for(key: str) -> Service:
    return SUBSCRIPTION if key.startswith(SUBSCRIPTION_KEY_PREFIX) else PLATFORM


def read_file(path: Path) -> bytes:
    try:
        return path.read_bytes()
    except OSError as error:
        die(f"cannot read {path}: {error.strerror}", EXIT_USAGE)


def session_path(name: str) -> Path:
    # XDG Base Directory rule: a state home that is unset, empty or relative is ignored.
    state = Path(os.environ.get("XDG_STATE_HOME", ""))
    if not state.is_absolute():
        state = Path.home() / ".local" / "state"
    return state / "kimi-cli" / "sessions" / f"{name}.json"


def is_text_part(part: object) -> bool:
    return (
        isinstance(part, dict)
        and part.keys() == {"type", "text"}
        and part["type"] == "text"
        and isinstance(part["text"], str)
    )


def is_image_part(part: object) -> bool:
    if not isinstance(part, dict) or part.keys() != {"type", "image_url"}:
        return False
    image = part["image_url"]
    return (
        part["type"] == "image_url"
        and isinstance(image, dict)
        and image.keys() == {"url"}
        and isinstance(image["url"], str)
    )


def is_user_content(content: object) -> bool:
    """True for what build_content returns: text, or image parts and then one text part."""
    if isinstance(content, str):
        return True
    if not isinstance(content, list) or len(content) < 2:
        return False
    *images, text = content
    return is_text_part(text) and all(is_image_part(part) for part in images)


def is_message(message: object, role: str) -> bool:
    """True for a message exactly as this tool saves it, with no other field."""
    # A field this tool never writes would be sent to Kimi as it stands, and one
    # that cannot be encoded (a number like 1e400) would fail only after a
    # document had been uploaded.
    if not isinstance(message, dict) or message.get("role") != role:
        return False
    if role == "user":
        return message.keys() == {"role", "content"} and is_user_content(
            message["content"]
        )
    return (
        message.keys() - {"reasoning_content"} == {"role", "content"}
        and isinstance(message["content"], str)
        and isinstance(message.get("reasoning_content", ""), str)
    )


def session_messages(raw: bytes) -> list[ChatCompletionMessageParam] | None:
    """The messages in a session file, or None if this tool could not have written it."""
    try:
        data = json.loads(raw.decode("utf-8"))
    except ValueError:
        return None
    messages = data.get("messages") if isinstance(data, dict) else None
    # Saved turns are whole: a question, then its answer.
    if not isinstance(messages, list) or len(messages) == 0 or len(messages) % 2 != 0:
        return None
    roles = ("user", "assistant")
    if not all(is_message(message, roles[n % 2]) for n, message in enumerate(messages)):
        return None
    # An unpaired surrogate written as an escape ("\ud800") is valid JSON, but the
    # request that carries it cannot be encoded, so it is refused here, before
    # anything is uploaded or sent.
    try:
        json.dumps(messages, ensure_ascii=False).encode("utf-8")
    except UnicodeEncodeError:
        return None
    return messages


def load_session(path: Path) -> list[ChatCompletionMessageParam]:
    """The conversation saved under a session name; empty when the name is new."""
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return []
    except OSError as error:
        die(f"cannot read the session file {path}: {error.strerror}", EXIT_USAGE)
    messages = session_messages(raw)
    if messages is None:
        die(
            f"{path} is not a kimi-cli session file.",
            EXIT_USAGE,
            "Delete it, or use another --session name.",
        )
    return messages


def save_session(path: Path, messages: list[ChatCompletionMessageParam]) -> None:
    """Replace the session file in one step, so a failed write leaves the old one whole."""
    # The file holds the text of every attached file: owner-only folder and file.
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=path.parent, prefix=f"{path.name}.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump({"messages": messages}, handle, ensure_ascii=False)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(temp)
        raise


def labels(paths: list[Path]) -> list[str]:
    """Name each file for Kimi: its bare name, or its path as typed when names repeat."""
    names = [path.name for path in paths]
    return [path.name if names.count(path.name) == 1 else str(path) for path in paths]


def is_document(path: Path, data: bytes) -> bool:
    """True for a file whose text Kimi must extract: a PDF, Office or other binary file."""
    if path.suffix.lower() in IMAGE_TYPES:
        return False
    # A PDF with no compressed streams is plain ASCII and would otherwise be
    # sent as raw PDF source instead of its extracted text.
    if data.startswith(b"%PDF-"):
        return True
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        return True
    return False


def numbered(label: str, text: str) -> str:
    # Split on newlines only. str.splitlines() also breaks at form feeds and
    # U+2028, which would put the numbers out of step with editors and grep.
    lines = text.replace("\r\n", "\n").split("\n")
    if lines[-1] == "":
        lines.pop()
    width = len(str(len(lines)))
    body = "\n".join(f"{n:>{width}}| {line}" for n, line in enumerate(lines, 1))
    return (
        f"===== FILE: {label} (each line starts with its line number) =====\n"
        f"{body}\n"
        f"===== END OF FILE: {label} ====="
    )


def extract_document(client: OpenAI, file: Attachment) -> str:
    """Have Kimi extract the text of a PDF, Office file or other binary document."""
    note(f"extracting text from {file.label}")
    # "file-extract" is Kimi's own upload purpose, which the SDK's files.create
    # does not list, so the upload goes through the SDK's general request method.
    uploaded = client.post(
        "/files",
        cast_to=FileObject,
        body={"purpose": "file-extract"},
        # The bytes already read and checked are sent: given the path, the SDK would read
        # the file again, which sends a changed file, or nothing from a pipe like <(cmd).
        files={"file": (file.path.name, file.data)},
        options={"headers": {"Content-Type": "multipart/form-data"}},
    )
    try:
        extracted = client.files.content(uploaded.id).text
    finally:
        # The extracted text is all the question needs; the upload would otherwise
        # stay on the account and count against its file quota.
        try:
            client.files.delete(uploaded.id)
        except openai.APIError:
            note(
                f"could not delete uploaded file ({file.label}); check your Kimi account file storage"
            )
    return (
        f"===== DOCUMENT: {file.label} (text extracted by Kimi) =====\n"
        f"{extracted}\n"
        f"===== END OF DOCUMENT: {file.label} ====="
    )


def build_content(
    client: OpenAI, query: str, files: list[Attachment]
) -> str | list[ChatCompletionContentPartParam]:
    """Build the user message: attached text first, then the question."""
    texts: list[str] = []
    images: list[ChatCompletionContentPartImageParam] = []
    image_labels: list[str] = []
    for file in files:
        mime = IMAGE_TYPES.get(file.path.suffix.lower())
        if mime is not None:
            encoded = base64.b64encode(file.data).decode("ascii")
            url = f"data:{mime};base64,{encoded}"
            images.append({"type": "image_url", "image_url": {"url": url}})
            image_labels.append(file.label)
            continue
        if is_document(file.path, file.data):
            texts.append(extract_document(client, file))
        else:
            texts.append(numbered(file.label, file.data.decode("utf-8")))
    if len(images) == 0:
        return "\n\n".join([*texts, query])
    # An image part carries no file name, so a question that names an image
    # could not be matched to it without this line.
    named = f"===== IMAGES, in the order attached: {', '.join(image_labels)} ====="
    question: ChatCompletionContentPartTextParam = {
        "type": "text",
        "text": "\n\n".join([named, *texts, query]),
    }
    # With images the API requires content to be an array of parts, never a string.
    return [*images, question]


def version_of(name: str) -> tuple[int, ...] | None:
    """The Kimi version a model ID or display name carries: (3, 1) for "k3.1-pro"."""
    found = MODEL_VERSION.match(name)
    if found is None:
        return None
    return tuple(int(part) for part in found.group(1).split("."))


def newer_models(client: OpenAI, model: str) -> list[str] | None:
    """The models Kimi lists with a higher version than this one, as "ID (display name)".

    None when the reply is not a model list.
    """
    # The SDK's models.list builds its objects without validating them, so a malformed
    # reply would surface as a TypeError far from here. The raw JSON is checked instead.
    reply = client.get(
        "/models", cast_to=object, options={"timeout": MODEL_LIST_TIMEOUT}
    )
    listed = reply.get("data") if isinstance(reply, dict) else None
    if not isinstance(listed, list):
        return None
    current = version_of(model)
    newer: list[str] = []
    for entry in listed:
        model_id = entry.get("id") if isinstance(entry, dict) else None
        if not isinstance(model_id, str):
            continue
        # The subscription sends a display name ("K2.8 Preview" for "kimi-for-coding");
        # the platform documents none.
        shown = entry.get("display_name")
        names = [model_id, shown] if isinstance(shown, str) else [model_id]
        versions = [v for v in map(version_of, names) if v is not None]
        if current is None or len(versions) == 0 or max(versions) <= current:
            continue
        newer.append(f"{model_id} ({shown})" if isinstance(shown, str) else model_id)
    return newer


def warn_if_newer(client: OpenAI, model: str) -> None:
    """Tell the caller when Kimi offers a newer model than the one this tool uses."""
    # A failed check must never cost the question its answer. ValueError is a reply
    # that claims to be JSON and is not.
    try:
        newer = newer_models(client, model)
    except (openai.APIError, httpx.HTTPError, ValueError) as error:
        note(f"could not check for a newer Kimi model: {type(error).__name__}")
        return
    if newer is None:
        note("could not check for a newer Kimi model: the reply was not a model list")
        return
    if len(newer) > 0:
        label = render("<head>NEWER MODEL</>", sys.stderr)
        print(
            f"{label}  Kimi lists {', '.join(newer)}, newer than {model} used by "
            f"{PROG}. Use --model to select a different model. NEVER choose a "
            "highspeed model unless the user specifically asks for one.",
            file=sys.stderr,
            flush=True,
        )


def api_said(error: openai.APIError) -> list[str]:
    """The reason the API gave for an error, as lines to print under it."""
    lines: list[str] = []
    body = error.body
    # Kimi answers with {"type": ..., "message": ...}. A gateway timeout answers
    # with an HTML page instead, which has no reason worth printing.
    if isinstance(body, dict) and isinstance(body.get("message"), str):
        reason = " ".join(body["message"].split())
        kind = body.get("type")
        lines.append(
            f"Kimi said: {kind}: {reason}"
            if isinstance(kind, str)
            else f"Kimi said: {reason}"
        )
    if isinstance(error, openai.APIStatusError):
        wait = error.response.headers.get("retry-after")
        if wait is not None:
            lines.append(f"Retry-After: {wait}")
    return lines


def ask(
    client: OpenAI,
    model: str,
    messages: list[ChatCompletionMessageParam],
    effort: Effort,
    cache_key: str | None,
) -> KimiReply | None:
    """Stream the answer to stdout. Return Kimi's message, or None if it was cut off."""
    # Streaming is what the Kimi docs prescribe for thinking models: a reply that
    # reasons for minutes would otherwise sit on an idle connection and time out.
    stream = client.chat.completions.create(
        model=model,
        messages=messages,
        reasoning_effort=effort,
        stream=True,
        stream_options={"include_usage": True},
        # The Kimi API schema asks multi-turn callers for a key that stays the same
        # across a session, and calls it required for cache hits on a subscription.
        # A run without a session sends no key at all.
        prompt_cache_key=omit if cache_key is None else cache_key,
    )
    finish_reason = None
    usage = None
    last = "\n"
    answer: list[str] = []
    reasoning: list[str] = []
    try:
        for chunk in stream:
            if chunk.usage is not None:
                usage = chunk.usage
            if len(chunk.choices) == 0:
                continue
            choice = chunk.choices[0]
            # Kimi's thinking is a field the SDK has no name for. It is null or
            # absent on the chunks that carry the answer.
            thought = getattr(choice.delta, "reasoning_content", None)
            if isinstance(thought, str):
                reasoning.append(thought)
            if choice.delta.content:
                sys.stdout.write(choice.delta.content)
                sys.stdout.flush()
                last = choice.delta.content[-1]
                answer.append(choice.delta.content)
            if choice.finish_reason is not None:
                finish_reason = choice.finish_reason
    finally:
        if last != "\n":
            sys.stdout.write("\n")
            sys.stdout.flush()

    if usage is not None:
        note(f"usage {json.dumps(usage.model_dump(exclude_none=True))}")
    if finish_reason == "stop":
        note("done: the answer is complete")
        # Kimi K3.1 Pro expects its earlier replies back whole in a follow-up,
        # thinking included, so the thinking is kept with the answer.
        reply: KimiReply = {"role": "assistant", "content": "".join(answer)}
        if len(reasoning) > 0:
            reply["reasoning_content"] = "".join(reasoning)
        return reply
    if finish_reason == "length":
        reason = "Kimi reached its output limit"
    elif finish_reason is None:
        reason = "the stream ended before Kimi finished"
    else:
        reason = f"Kimi stopped with finish_reason={finish_reason}"
    label = render("<bad>INCOMPLETE</>", sys.stderr)
    print(f"{label}  The answer was cut off: {reason}.", file=sys.stderr)
    return None


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    files = [
        Attachment(path, label, read_file(path))
        for path, label in zip(args.files, labels(args.files))
    ]

    key = os.environ.get(KEY_VAR, "").strip()
    if key == "":
        die(
            f"{KEY_VAR} is not set in this shell.",
            EXIT_FAILED,
            f"Set {KEY_VAR} in your environment before running.",
        )
    # The HTTP library rejects such a key with an error that quotes the whole
    # Authorization header, so it must never get that far.
    if not (key.isascii() and key.isprintable()) or " " in key:
        die(
            f"{KEY_VAR} contains a space, a control character or a non-ASCII character.",
            EXIT_FAILED,
            f"Check that {KEY_VAR} contains a valid API key.",
        )

    # No automatic retries: a call that failed part-way must never be silently
    # sent, and billed, a second time. The caller decides whether to retry.
    service = service_for(key)
    model = service.model if args.model in (None, SUBSCRIPTION.model, PLATFORM.model) else args.model
    documents = [str(file.path) for file in files if is_document(file.path, file.data)]
    if len(documents) > 0 and not service.extracts_documents:
        die(
            f"the {service.name} cannot read documents: {', '.join(documents)}",
            EXIT_USAGE,
            "Convert them to UTF-8 text first (for a PDF: pdftotext FILE FILE.txt), "
            "or use a Kimi API Platform key.",
        )
    # A session that cannot be used is refused here, before a document is uploaded.
    session = None if args.session is None else session_path(args.session)
    history: list[ChatCompletionMessageParam] = []
    if session is not None:
        history = load_session(session)
    client = OpenAI(api_key=key, base_url=service.base_url, max_retries=0)
    warn_if_newer(client, model)
    try:
        content = build_content(client, args.query, files)
        question: ChatCompletionUserMessageParam = {"role": "user", "content": content}
        messages: list[ChatCompletionMessageParam] = [*history, question]
        attached = ", ".join(file.label for file in files)
        earlier = len(history) // 2
        plural = "" if earlier == 1 else "s"
        note(
            f"asking {model} on the {service.name} at {args.effort} effort"
            + (f" with {len(files)} file(s): {attached}" if len(files) > 0 else "")
            + (
                f", session {args.session} ({earlier} earlier turn{plural})"
                if session is not None
                else ""
            )
        )
        cache_key = None if session is None else f"{PROG}-{args.session}"
        reply = ask(client, model, messages, args.effort, cache_key)
    except openai.AuthenticationError:
        die(
            f"the Kimi API rejected the key in {KEY_VAR}.",
            EXIT_FAILED,
            f"It was sent to the {service.name} ({service.base_url}): keys starting "
            f"with {SUBSCRIPTION_KEY_PREFIX} go to the subscription, all others to the platform.",
        )
    except openai.APIStatusError as error:
        die(
            f"the Kimi API refused the request (HTTP {error.status_code}).",
            EXIT_FAILED,
            *api_said(error),
        )
    except openai.APIConnectionError:
        die(
            f"could not reach {service.base_url} (connection or timeout error)",
            EXIT_FAILED,
        )
    except openai.APIError as error:
        # An error the API sends inside an already-started stream has no HTTP status.
        die(
            "the Kimi API reported an error.",
            EXIT_FAILED,
            *api_said(error),
            "Any answer text already printed is incomplete.",
        )
    except httpx.HTTPError:
        # openai 2.45.0 wraps connection errors only until the response starts; a drop
        # or timeout while the answer is streaming arrives as the raw httpx error.
        die(
            f"the connection to {service.base_url} failed.",
            EXIT_FAILED,
            "Any answer text already printed is incomplete.",
        )
    if reply is None:
        return EXIT_INCOMPLETE
    if session is None:
        return EXIT_OK
    # Only the save is guarded: a closed stdout is an OSError too, and it must
    # keep its own exit path in cli().
    try:
        save_session(session, [*messages, reply])
    except (OSError, UnicodeEncodeError) as error:
        # Text Kimi sent as an unpaired surrogate escape cannot be stored as UTF-8.
        die(
            f"the answer is complete, but session {args.session} was not saved: {error}",
            EXIT_UNSAVED,
            "A follow-up in this session will not include this turn.",
        )
    note(f"session {args.session} saved")
    return EXIT_OK


def cli() -> NoReturn:
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        die("interrupted", EXIT_INTERRUPTED)
    except BrokenPipeError:
        # The reader closed the pipe (for example `| head`). Point stdout at
        # /dev/null so Python's flush at exit does not fail a second time.
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        sys.exit(EXIT_FAILED)


if __name__ == "__main__":
    cli()
