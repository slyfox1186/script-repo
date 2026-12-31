#!/usr/bin/env python3
"""
Print the latest user agent string for Chrome, Edge, Firefox, or Safari.

The string comes from the whatismybrowser.com API. If there is no API key, or
the account's plan does not include version numbers, it comes from the public
list at https://github.com/jnrbsn/user-agents instead.

Requires: requests (python3 -m pip install requests)
API key:  https://developers.whatismybrowser.com/api/
"""

import argparse
import os
import re
import requests
import sys

# -- paste your API key between the quotes, or export WHATISMYBROWSER_API_KEY
WHATISMYBROWSER_API_KEY = "" or os.environ.get("WHATISMYBROWSER_API_KEY")
API_URL = "https://api.whatismybrowser.com/api/v2/software_version_numbers/"
BACKUP_URL = "https://raw.githubusercontent.com/jnrbsn/user-agents/gh-pages/user-agents.json"
BROWSERS = {"chrome": "X11; Linux x86_64.*Safari/537.36$", "edge": "Edg/", "firefox": "X11; Linux x86_64.*Firefox/", "safari": "Macintosh.*Version/"}

BOLD, CYAN, GREEN, YELLOW, RESET = "\033[1m", "\033[36m", "\033[32m", "\033[33m", "\033[0m"
HELP = f"""
{BOLD}Print the latest user agent string for a browser.{RESET}

{YELLOW}Usage:{RESET}
  {GREEN}whatismybrowser_user_agent.py{RESET} {CYAN}[browser]{RESET}

{YELLOW}Browsers:{RESET}
  {CYAN}chrome{RESET}       Chrome on Linux (default)
  {CYAN}edge{RESET}         Microsoft Edge
  {CYAN}firefox{RESET}      Firefox on Linux
  {CYAN}safari{RESET}       Safari on macOS

{YELLOW}Options:{RESET}
  {CYAN}-h, --help{RESET}   Show this help menu

{YELLOW}Examples:{RESET}
  Print the latest Chrome user agent:
    {GREEN}./whatismybrowser_user_agent.py{RESET}

  Print the latest Firefox user agent:
    {GREEN}./whatismybrowser_user_agent.py{RESET} {CYAN}firefox{RESET}

  Save the Edge user agent to a variable:
    {GREEN}USER_AGENT=$(./whatismybrowser_user_agent.py{RESET} {CYAN}edge{RESET}{GREEN}){RESET}

  Send a request as Safari:
    {GREEN}curl -A "$(./whatismybrowser_user_agent.py{RESET} {CYAN}safari{RESET}{GREEN})" https://example.com{RESET}

"""
if not sys.stdout.isatty() or os.environ.get("NO_COLOR"):
    HELP = re.sub(r"\033\[\d+m", "", HELP)

parser = argparse.ArgumentParser()
parser.format_help = lambda: HELP
parser.add_argument("browser", choices=BROWSERS, nargs="?", default="chrome")
browser = parser.parse_args().browser


def get_agents(url, headers=None):
    text = requests.get(url, headers=headers, timeout=15).text
    return [agent for agent in re.findall('"(Mozilla/[^"]+)"', text) if re.search(BROWSERS[browser], agent)]


print((get_agents(API_URL + browser, {"X-API-KEY": WHATISMYBROWSER_API_KEY}) or get_agents(BACKUP_URL))[-1])
