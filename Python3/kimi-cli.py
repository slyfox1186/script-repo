#!/usr/bin/env python3
"""
Ask Kimi K3.1 Pro a question, with files attached, through the Kimi API.

Built for LLM agents: the answer goes to stdout and everything else to stderr.
Run `kimi-cli.py -h` for the full help screen.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
from pathlib import Path
from typing import NamedTuple, NoReturn, TextIO

import httpx
import openai
from openai import OpenAI

PROG = "kimi-cli.py"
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
EFFORTS = ("low", "high", "max")
DEFAULT_EFFORT = "high"

EXIT_OK = 0
EXIT_FAILED = 1
EXIT_USAGE = 2
EXIT_INCOMPLETE = 3
EXIT_INTERRUPTED = 130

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

USAGE = f'{PROG} -q "QUESTION" [-f FILE ...] [-e low|high|max]'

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
<title>{PROG}</>   Ask Kimi K3.1 Pro a question, with files attached.

<head>USAGE</>
  <cmd>{USAGE}</>

<head>OPTIONS</>
  <flag>-q</>, <flag>--query</> <arg>TEXT</>      The question to ask. Required.
                        With <cmd>-q -</> the question is read from stdin.
  <flag>-f</>, <flag>--file</> <arg>FILE ...</>   Files to attach. List several, or repeat -f.
  <flag>-e</>, <flag>--effort</> <arg>LEVEL</>    How hard Kimi thinks: low, high or max. Default: {DEFAULT_EFFORT}.
  <flag>-h</>, <flag>--help</>            Show this help.

<head>EXAMPLES</>
  <dim>Ask a question:</>
    <cmd>{PROG} -q "What does HTTP status 429 mean?"</>

  <dim>Review code:</>
    <cmd>{PROG} -q "Find bugs in the retry logic." -f src/http.py src/retry.py</>

  <dim>Check a screenshot against a spec, thinking as hard as possible:</>
    <cmd>{PROG} -e max -q "Does the page match the spec?" -f page.png spec.md</>

  <dim>Send a long question, or one full of quotes, on stdin:</>
    <cmd>{PROG} -q - -f plan.md < question.txt</>

<head>FILES YOU CAN ATTACH</>
  <arg>Text and code</>    Any UTF-8 file. Sent with line numbers.
  <arg>Images</>           jpg, png, gif, webp, bmp, heic, heif.
  <arg>Documents</>        pdf, docx, xlsx, pptx and similar, with a Kimi API Platform
                   key only. With a subscription key, convert them to text.

<head>OUTPUT</>
  <arg>stdout</>           Kimi's answer and nothing else.
  <arg>stderr</>           Progress, token usage and errors.

<head>EXIT CODES</>
  <good>0</>   The answer is complete.
  <bad>1</>   The request failed: network, rate limit, or a missing or rejected key.
  <bad>2</>   Bad arguments, or a file this run cannot use: unreadable, or a
      document with a subscription key.
  <bad>3</>   The answer was cut off. The partial answer is on stdout.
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
    parser.add_argument(
        "-f", "--file", dest="files", action="extend", nargs="+", type=Path, default=[]
    )
    parser.add_argument("-e", "--effort", choices=EFFORTS, default=DEFAULT_EFFORT)
    parser.add_argument("-h", "--help", action=HelpAction, nargs=0)
    args = parser.parse_args(argv)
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
    uploaded = client.files.create(file=file.path, purpose="file-extract")
    try:
        extracted = client.files.content(uploaded.id).text
    finally:
        # The extracted text is all the question needs; the upload would otherwise
        # stay on the account and count against its file quota.
        try:
            client.files.delete(uploaded.id)
        except openai.APIError:
            note(f"could not delete uploaded file ({file.label}); check your Kimi account file storage")
    return (
        f"===== DOCUMENT: {file.label} (text extracted by Kimi) =====\n"
        f"{extracted}\n"
        f"===== END OF DOCUMENT: {file.label} ====="
    )


def build_content(
    client: OpenAI, query: str, files: list[Attachment]
) -> str | list[dict[str, object]]:
    """Build the user message: attached text first, then the question."""
    texts: list[str] = []
    images: list[dict[str, object]] = []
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
    text = "\n\n".join([named, *texts, query])
    # With images the API requires content to be an array of parts, never a string.
    return [*images, {"type": "text", "text": text}]


def api_said(error: openai.APIError) -> list[str]:
    """The reason the API gave for an error, as lines to print under it."""
    lines: list[str] = []
    body = error.body
    # Kimi answers with {"type": ..., "message": ...}. A gateway timeout answers
    # with an HTML page instead, which has no reason worth printing.
    if isinstance(body, dict) and isinstance(body.get("message"), str):
        reason = " ".join(body["message"].split())
        kind = body.get("type")
        lines.append(f"Kimi said: {kind}: {reason}" if isinstance(kind, str) else f"Kimi said: {reason}")
    if isinstance(error, openai.APIStatusError):
        wait = error.response.headers.get("retry-after")
        if wait is not None:
            lines.append(f"Retry-After: {wait}")
    return lines


def ask(
    client: OpenAI, model: str, content: str | list[dict[str, object]], effort: str
) -> int:
    """Stream the answer to stdout and return the exit code."""
    # Streaming is what the Kimi docs prescribe for thinking models: a reply that
    # reasons for minutes would otherwise sit on an idle connection and time out.
    stream = client.chat.completions.create(
        model=model,
        messages=[{"role": "user", "content": content}],
        reasoning_effort=effort,
        stream=True,
        stream_options={"include_usage": True},
    )
    finish_reason = None
    usage = None
    last = "\n"
    try:
        for chunk in stream:
            if chunk.usage is not None:
                usage = chunk.usage
            if len(chunk.choices) == 0:
                continue
            choice = chunk.choices[0]
            if choice.delta.content:
                sys.stdout.write(choice.delta.content)
                sys.stdout.flush()
                last = choice.delta.content[-1]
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
        return EXIT_OK
    if finish_reason == "length":
        reason = "Kimi reached its output limit"
    elif finish_reason is None:
        reason = "the stream ended before Kimi finished"
    else:
        reason = f"Kimi stopped with finish_reason={finish_reason}"
    label = render("<bad>INCOMPLETE</>", sys.stderr)
    print(f"{label}  The answer was cut off: {reason}.", file=sys.stderr)
    return EXIT_INCOMPLETE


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
    documents = [str(file.path) for file in files if is_document(file.path, file.data)]
    if len(documents) > 0 and not service.extracts_documents:
        die(
            f"the {service.name} cannot read documents: {', '.join(documents)}",
            EXIT_USAGE,
            "Convert them to UTF-8 text first (for a PDF: pdftotext FILE FILE.txt), "
            "or use a Kimi API Platform key.",
        )
    client = OpenAI(api_key=key, base_url=service.base_url, max_retries=0)
    try:
        content = build_content(client, args.query, files)
        attached = ", ".join(file.label for file in files)
        note(
            f"asking {service.model} on the {service.name} at {args.effort} effort"
            + (f" with {len(files)} file(s): {attached}" if len(files) > 0 else "")
        )
        return ask(client, service.model, content, args.effort)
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
