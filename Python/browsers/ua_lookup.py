#!/usr/bin/env python3
"""
Print the latest user agent string for Chrome, Edge, Firefox, or Safari.

The string comes from the official whatismybrowser.com API. This needs an API
key on a plan that includes version numbers.

Requires: requests (python3 -m pip install requests)
API key:  https://developers.whatismybrowser.com/api/
"""

import argparse
import os
import re
import requests
import sys

# -- paste your API key between the quotes, or export WHATISMYBROWSER_API_KEY
WHATISMYBROWSER_API_KEY = "" or os.environ["WHATISMYBROWSER_API_KEY"]
API_URL = "https://api.whatismybrowser.com/api/v2/software_version_numbers/"
BROWSERS = {"chrome": "X11; Linux x86_64.*Safari/537.36$", "edge": "Edg/", "firefox": "X11; Linux x86_64.*Firefox/", "safari": "Macintosh.*Version/"}

BOLD, CYAN, GREEN, YELLOW, RESET = "\033[1m", "\033[36m", "\033[32m", "\033[33m", "\033[0m"
HELP = f"""
{BOLD}Print the latest user agent string for a browser.{RESET}

{YELLOW}Usage:{RESET}
  {GREEN}ua_lookup.py{RESET} {CYAN}[browser]{RESET}

{YELLOW}Browsers:{RESET}
  {CYAN}chrome{RESET}       Chrome on Linux (default)
  {CYAN}edge{RESET}         Microsoft Edge
  {CYAN}firefox{RESET}      Firefox on Linux
  {CYAN}safari{RESET}       Safari on macOS

{YELLOW}Options:{RESET}
  {CYAN}-h, --help{RESET}   Show this help menu

{YELLOW}Examples:{RESET}
  Print the latest Chrome user agent:
    {GREEN}./ua_lookup.py{RESET}

  Print the latest Firefox user agent:
    {GREEN}./ua_lookup.py{RESET} {CYAN}firefox{RESET}

  Save the Edge user agent to a variable:
    {GREEN}USER_AGENT=$(./ua_lookup.py{RESET} {CYAN}edge{RESET}{GREEN}){RESET}

  Send a request as Safari:
    {GREEN}curl -A "$(./ua_lookup.py{RESET} {CYAN}safari{RESET}{GREEN})" https://example.com{RESET}

"""
if not sys.stdout.isatty() or os.environ.get("NO_COLOR"):
    HELP = re.sub(r"\033\[\d+m", "", HELP)

parser = argparse.ArgumentParser()
parser.format_help = lambda: HELP
parser.add_argument("browser", choices=BROWSERS, nargs="?", default="chrome")
browser = parser.parse_args().browser

response = requests.get(API_URL + browser, headers={"X-API-KEY": WHATISMYBROWSER_API_KEY}, timeout=15)
agents = [agent for agent in re.findall('"(Mozilla/[^"]+)"', response.text) if re.search(BROWSERS[browser], agent)]
if not agents:
    sys.exit(f"The API returned no user agent: {response.text[:300]}")
print(agents[-1])
