#!/usr/bin/env python3

"""Download every linked image (.jpg/.jpeg/.png) on a single web page."""

import argparse
import functools
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from urllib.parse import urljoin, urlparse

import requests
from bs4 import BeautifulSoup

IMAGE_EXTENSIONS_RE = re.compile(r"\.(jpg|jpeg|png)$", re.IGNORECASE)
INVALID_NAME_RE = re.compile(r'[<>:"/\\|?*\x00-\x1f]')
COLLAPSE_UNDERSCORES_RE = re.compile(r"_{2,}")


# The current Chrome User-Agent comes from this repository's lookup script.
UA_LOOKUP_URL = (
    "https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/"
    "user-agent-lookup.sh"
)
# Printable ASCII on one line: anything else could break or inject an HTTP header.
USER_AGENT_RE = re.compile(r"[\x20-\x7e]{8,512}")


@functools.cache
def browser_user_agent() -> str:
    """
    Return $USER_AGENT when it is set, otherwise the current Chrome User-Agent
    from user-agent-lookup.sh. Raise RuntimeError saying what went wrong and
    what to do when neither is available.
    """
    agent = os.environ.get("USER_AGENT", "").strip()
    if agent:
        if not USER_AGENT_RE.fullmatch(agent):
            raise RuntimeError(
                "USER_AGENT is set but is not a single line of printable text. "
                "Set it to a browser User-Agent string, or unset it to look one up."
            )
        return agent
    missing = [tool for tool in ("bash", "curl") if shutil.which(tool) is None]
    if missing:
        raise RuntimeError(
            f"Cannot look up a browser User-Agent because {' and '.join(missing)} is not installed. "
            "Install it, or set USER_AGENT to a browser User-Agent string, then run this again."
        )
    pipeline = 'set -o pipefail; curl -qfsS --connect-timeout 5 --max-time 20 -- "$1" | bash'
    try:
        result = subprocess.run(
            ["bash", "-c", pipeline, "user-agent-lookup", UA_LOOKUP_URL],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
    except subprocess.TimeoutExpired:
        raise RuntimeError(
            "Looking up a browser User-Agent took longer than 60 seconds. "
            "Check the internet connection, then run this again."
        ) from None
    lines = result.stdout.strip().splitlines()
    if result.returncode == 0:
        if lines and USER_AGENT_RE.fullmatch(lines[-1]):
            return lines[-1]
        raise RuntimeError(
            "The User-Agent lookup finished but printed no valid User-Agent, so its download "
            "may have been cut short. Run this again, or set USER_AGENT to a browser User-Agent string."
        )
    reason = result.stderr.strip() or f"the lookup exited with status {result.returncode}"
    if reason.startswith("curl:"):
        raise RuntimeError(
            f"Could not download user-agent-lookup.sh from GitHub ({re.sub(r'^curl: (\(\d+\) )?', '', reason)}). "
            "Check the internet connection, then run this again, "
            "or set USER_AGENT to a browser User-Agent string."
        )
    raise RuntimeError(f"{reason}\nOr set USER_AGENT to a browser User-Agent string.")


def sanitize_filename(filename: str) -> str:
    cleaned = INVALID_NAME_RE.sub("", filename)
    cleaned = COLLAPSE_UNDERSCORES_RE.sub("_", cleaned).strip("_")
    return cleaned or "image.jpg"


def download_image(session: requests.Session, url: str, folder: Path) -> bool:
    name = os.path.basename(urlparse(url).path) or "image.jpg"
    target = folder / sanitize_filename(name)
    # Written beside the target and renamed only when complete, so a failure
    # never leaves a truncated image or replaces an earlier good copy.
    partial = target.with_name(target.name + ".part")
    try:
        with session.get(url, stream=True, timeout=30) as response:
            response.raise_for_status()
            with partial.open("wb") as fh:
                for chunk in response.iter_content(8192):
                    fh.write(chunk)
        partial.replace(target)
    except requests.RequestException as exc:
        partial.unlink(missing_ok=True)
        print(
            f"Could not download {url}: {exc}. Check the link and the internet connection, "
            "then run this again; the other images continue.",
            file=sys.stderr,
        )
        return False
    except OSError as exc:
        partial.unlink(missing_ok=True)
        print(
            f"Could not save {target}: {exc}. Check that the folder is writable and has free space, "
            "then run this again; the other images continue.",
            file=sys.stderr,
        )
        return False
    print(f"Downloaded: {target.name}")
    return True


def extract_image_links(session: requests.Session, page_url: str) -> "list[str] | None":
    """Return the page's image links, or None when the page could not be fetched."""
    try:
        response = session.get(page_url, timeout=30)
        response.raise_for_status()
    except requests.RequestException as exc:
        print(
            f"Could not fetch {page_url}: {exc}. Check the URL and the internet connection, "
            "then run this again.",
            file=sys.stderr,
        )
        return None

    soup = BeautifulSoup(response.text, "html.parser")
    urls: list[str] = []
    for a in soup.find_all("a", href=True):
        href = a["href"]
        if a.find("img") and IMAGE_EXTENSIONS_RE.search(href):
            urls.append(urljoin(page_url, href))
    return urls


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("url", nargs="?", help="Page URL to scan.")
    parser.add_argument(
        "-o",
        "--output",
        type=Path,
        default=Path("output_pics"),
        help="Folder to save images into (default: ./output_pics).",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    url = args.url or input("Enter the URL of the website to scan: ").strip()
    if not url.startswith(("http://", "https://")):
        print("URL must start with http:// or https://", file=sys.stderr)
        return 1

    try:
        user_agent = browser_user_agent()
    except RuntimeError as exc:
        print(exc, file=sys.stderr)
        return 1

    args.output.mkdir(parents=True, exist_ok=True)

    with requests.Session() as session:
        session.headers["User-Agent"] = user_agent
        print("Extracting image links...")
        links = extract_image_links(session, url)
        if links is None:
            return 1
        if not links:
            print("No images found.")
            return 0
        print(f"Found {len(links)} image link(s); downloading...")
        succeeded = sum(download_image(session, u, args.output) for u in links)
    print(f"Done. {succeeded}/{len(links)} downloaded into {args.output}.")
    return 0 if succeeded == len(links) else 1


if __name__ == "__main__":
    sys.exit(main())
