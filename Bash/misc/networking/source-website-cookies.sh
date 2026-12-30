#!/usr/bin/env bash
# Log in to a website in a real browser and save its cookies for aria2, curl and wget.
set -euo pipefail
umask 077

die() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

usage_error() {
    printf 'Error: %s\nRun "%s --help" for the options.\n' "$1" "$prog" >&2
    exit 2
}

[[ $EUID -ne 0 ]] || die "Do not run this script as root or with sudo."

prog=${0##*/}

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user-agent-lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user-agent-lookup.sh
    fi
}

usage() {
    local bold cyan green reset
    bold=""
    cyan=""
    green=""
    reset=""
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        bold=$'\e[1m'
        cyan=$'\e[1;36m'
        green=$'\e[32m'
        reset=$'\e[0m'
    fi
    cat <<EOF
${bold}$prog${reset}
Log in to a website in a real browser and save its cookies for aria2, curl and wget.

${cyan}USAGE${reset}
  ${green}$prog -u USER -o FILE -w URL [OPTIONS]${reset}

${cyan}REQUIRED${reset}
  ${green}-u, --user USER${reset}        Login username or email address.
  ${green}-o, --output FILE${reset}      Cookies file to create or update.
  ${green}-w, --url URL${reset}          The login page itself, starting with http:// or https://.

${cyan}OPTIONS${reset}
  ${green}-p, --pass PASS${reset}        Login password. Other users can see it in the process
                         list, and it stays in your shell history. Leave it out
                         to be asked for it, or pipe it in on standard input.
  ${green}    --timeout SECONDS${reset}  How long to wait for the login. The default is 300, or
                         30 with --headless.
  ${green}    --headless${reset}         Show no window. Only for sites that ask for nothing
                         beyond the username and password.
  ${green}-h, --help${reset}             Show this help.

${cyan}HOW IT WORKS${reset}
  1. A browser window opens on the login page with your details filled in.
  2. You solve the CAPTCHA, if there is one, and log in.
  3. When the login form is gone, the cookies are saved and the window closes.
     If it stays open after you have logged in, close it yourself to save them.

  Cookies for other sites already in FILE are kept. If the login is not
  completed, FILE is not changed.

${cyan}EXAMPLES${reset}
  Log in and be asked for the password:
    ${green}$prog -u myuser -o ~/.aria2/cookies.txt \\
        -w https://www.example.com/login.php${reset}

  Read the password from a file, with no window:
    ${green}$prog -u myuser -o cookies.txt \\
        -w https://www.example.com/login --headless < password.txt${reset}

  Use the saved cookies:
    ${green}aria2c --load-cookies=cookies.txt URL
    curl --cookie cookies.txt URL
    wget --load-cookies=cookies.txt URL${reset}

${cyan}ENVIRONMENT${reset}
  ${green}USER_AGENT${reset}             Browser User-Agent to send. When it is unset, the current
                         Chrome one is looked up.
  ${green}SOURCE_COOKIES_VENV${reset}    Folder for the private Python environment. The default
                         is ~/.cache/source_cookies/venv.

${cyan}EXIT STATUS${reset}
  0    The cookies were saved.
  1    Setup, browser or file error.
  2    Wrong or missing arguments.
  3    The login was not completed.
  130  Stopped with Ctrl-C.
EOF
}

site_user=""
site_pass=""
have_pass=0
cookies_file=""
login_url=""
timeout_seconds=""
headless=0

while (( $# > 0 )); do
    option=$1
    case $1 in
        --user=*|--pass=*|--output=*|--url=*|--timeout=*)
            option=${1%%=*}
            value=${1#*=}
            shift
            ;;
        -p|--pass)
            (( $# >= 2 )) || usage_error "$1 needs a value."
            value=$2
            shift 2
            ;;
        -u|--user|-o|--output|-w|--url|--timeout)
            (( $# >= 2 )) || usage_error "$1 needs a value."
            [[ $2 != -* ]] || usage_error "$1 needs a value, but the next argument is $2."
            value=$2
            shift 2
            ;;
        --headless)
            headless=1
            shift
            continue
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --headless=*|--help=*|-h=*)
            usage_error "${1%%=*} does not take a value."
            ;;
        -[upow]=*)
            usage_error "Put a space after ${1%%=*} instead of an equals sign."
            ;;
        *)
            usage_error "Unknown argument: ${1%%=*}"
            ;;
    esac
    case $option in
        -u|--user)   site_user=$value ;;
        -p|--pass)   site_pass=$value; have_pass=1 ;;
        -o|--output) cookies_file=$value ;;
        -w|--url)    login_url=$value ;;
        --timeout)   timeout_seconds=$value ;;
    esac
done

missing=()
[[ -n $site_user ]] || missing+=("--user")
[[ -n $cookies_file ]] || missing+=("--output")
[[ -n $login_url ]] || missing+=("--url")
(( ${#missing[@]} == 0 )) || usage_error "Missing: ${missing[*]}"

[[ $login_url =~ ^[Hh][Tt][Tt][Pp][Ss]?://[^/?#[:space:]]+ ]] ||
    usage_error "--url must be a full address starting with http:// or https:// (got: $login_url)"

if [[ -z $timeout_seconds ]]; then
    timeout_seconds=300
    (( headless == 0 )) || timeout_seconds=30
fi
[[ $timeout_seconds =~ ^[1-9][0-9]{0,4}$ ]] ||
    usage_error "--timeout must be a whole number of seconds from 1 to 99999 (got: $timeout_seconds)"

if (( headless == 0 )) && [[ $(uname -s) == Linux && -z ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
    die "There is no display to open a browser window on. Run this from a desktop session, or add --headless if the site has no CAPTCHA."
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required."

user_agent=${USER_AGENT:-}
if [[ -z $user_agent ]]; then
    user_agent=$(chrome_user_agent) || user_agent=""
    [[ -n $user_agent ]] || echo "Could not look up a User-Agent, so the browser will send its own." >&2
fi
if [[ -n $user_agent && ( ! $user_agent =~ ^[[:print:]]{8,512}$ || $user_agent == *[![:ascii:]]* ) ]]; then
    die "USER_AGENT is not one line of 8 to 512 printable ASCII characters. Set it to a browser User-Agent string, or unset it to look one up, then run this again."
fi

if (( have_pass == 0 )); then
    if [[ -t 0 ]]; then
        IFS= read -rsp "Password for $site_user: " site_pass || true
        echo >&2
    else
        IFS= read -r site_pass || true
    fi
fi
[[ -n $site_pass ]] || usage_error "The password is empty."

venv_dir=${SOURCE_COOKIES_VENV:-$HOME/.cache/source_cookies/venv}
venv_python=$venv_dir/bin/python

# A Python upgrade leaves the old packages where the new Python cannot see them, so an
# environment that cannot import Playwright is rebuilt instead of repaired.
if ! "$venv_python" -I -c 'import playwright.sync_api' >/dev/null 2>&1; then
    if [[ -e $venv_dir && ! -f $venv_dir/pyvenv.cfg && -n $(ls -A -- "$venv_dir") ]]; then
        die "$venv_dir is not a Python environment and is not empty, so it was left alone."
    fi
    echo "[+] Setting up Playwright in $venv_dir"
    python3 -m venv --clear -- "$venv_dir" || die "Could not create the Python environment in $venv_dir."
    "$venv_python" -m pip install --quiet --disable-pip-version-check playwright ||
        die "Could not install Playwright."
fi

browser_channel=""
for chrome_path in /opt/google/chrome/chrome '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'; do
    [[ ! -x $chrome_path ]] || browser_channel=chrome
done
if [[ -z $browser_channel ]]; then
    echo "[+] Google Chrome is not installed, so Playwright's Chromium will be used"
    "$venv_python" -I -m playwright install chromium || die "Could not install Chromium."
fi

SITE_USER=$site_user SITE_PASS=$site_pass COOKIES_FILE=$cookies_file LOGIN_URL=$login_url \
LOGIN_TIMEOUT=$timeout_seconds HEADLESS=$headless BROWSER_CHANNEL=$browser_channel \
BROWSER_USER_AGENT=$user_agent "$venv_python" -I - <<'PYEOF'
from __future__ import annotations

import os
import sys
import tempfile
import time
from pathlib import Path
from typing import NoReturn
from urllib.parse import urlsplit

from playwright.sync_api import (
    BrowserContext,
    Cookie,
    Frame,
    Locator,
    Page,
    Playwright,
    sync_playwright,
)
from playwright.sync_api import Error as PlaywrightError

SITE_USER = os.environ.pop("SITE_USER")
# Removed from the environment so the browser does not inherit it.
SITE_PASS = os.environ.pop("SITE_PASS")
LOGIN_URL = os.environ["LOGIN_URL"]
LOGIN_TIMEOUT = int(os.environ["LOGIN_TIMEOUT"])
HEADLESS = os.environ["HEADLESS"] == "1"
BROWSER_CHANNEL = os.environ["BROWSER_CHANNEL"]
BROWSER_USER_AGENT = os.environ["BROWSER_USER_AGENT"]

EXIT_ERROR = 1
EXIT_USAGE = 2
EXIT_NOT_LOGGED_IN = 3
EXIT_INTERRUPTED = 130

FILE_HEADER = "# Netscape HTTP Cookie File"
# curl marks HttpOnly cookies with this prefix. Lines that have it are kept, but it is
# never written: aria2 skips every line that starts with "#".
HTTP_ONLY_PREFIX = "#HttpOnly_"
# The value may be missing, because aria2 accepts and curl writes lines without one.
MIN_COOKIE_FIELDS = 6

PASSWORD_FIELD = 'input[type="password" i]:visible'
CODE_FIELD = 'input[autocomplete~="one-time-code" i]:visible'
TEXT_FIELD = ", ".join(
    f"{field}:visible"
    for field in (
        "input:not([type])",
        'input[type="text" i]',
        'input[type="email" i]',
        'input[type="tel" i]',
    )
)
USERNAME_FIELD = ", ".join(
    (
        'input[autocomplete~="username" i]',
        'input[type="email" i]',
        'input[name*="user" i]',
        'input[name*="login" i]',
        'input[name*="email" i]',
        'input[id*="user" i]',
        'input[id*="login" i]',
        'input[id*="email" i]',
    )
)
CHECK_INTERVAL_MS = 1000
FIELD_TIMEOUT_MS = 2000
CLEAR_CHECKS_NEEDED = 2
# A failed login often reloads the same page with "?error=1", and some pages take a few
# seconds to draw the form again.
CLEAR_CHECKS_SAME_PAGE = 6


def say(message: str) -> None:
    print(f"[+] {message}", flush=True)


def fail(message: str, status: int = EXIT_ERROR) -> NoReturn:
    print(f"Error: {message}", file=sys.stderr, flush=True)
    sys.exit(status)


def reason(error: Exception) -> str:
    return str(error).strip().split("\n", 1)[0]


def host_of(url: str) -> str:
    return (urlsplit(url).hostname or "").lower()


def cookie_key(line: str) -> tuple[str, str, str] | None:
    """Return the domain, path and name in a cookies.txt line, or None if it holds no cookie."""
    fields = line.removeprefix(HTTP_ONLY_PREFIX).split("\t")
    is_comment = line.startswith("#") and not line.startswith(HTTP_ONLY_PREFIX)
    if is_comment or len(fields) < MIN_COOKIE_FIELDS or fields[0].strip(".") == "":
        return None
    return fields[0].lower().lstrip("."), fields[2], fields[5]


def covers(domain: str, hosts: set[str]) -> bool:
    return domain != "" and any(host == domain or host.endswith(f".{domain}") for host in hosts)


def read_cookie_lines(path: Path) -> list[str]:
    """
    Return the lines of an existing cookies file, without its header and blank lines.

    Stops the program when the file holds anything else, so that a mistyped --output
    cannot destroy an unrelated file.
    """
    try:
        text = path.read_text(encoding="utf-8", errors="surrogateescape")
    except FileNotFoundError:
        return []
    except OSError as error:
        fail(f"Could not read {path}: {error.strerror}")
    lines = [line for line in text.replace("\r\n", "\n").split("\n") if line.strip() != ""]
    if any(not line.startswith("#") and cookie_key(line) is None for line in lines):
        fail(f"{path} is not a cookies file, so it was left alone.")
    if lines and lines[0].startswith("#!"):
        fail(f"{path} is a script, so it was left alone.")
    return [line for line in lines if line != FILE_HEADER]


def cookie_line(cookie: Cookie) -> str:
    domain = cookie.get("domain", "")
    # Playwright reports -1 for a session cookie. The file format uses 0.
    expires = max(0, int(cookie.get("expires", 0)))
    return "\t".join(
        (
            domain,
            "TRUE" if domain.startswith(".") else "FALSE",
            cookie.get("path", "/"),
            "TRUE" if cookie.get("secure", False) else "FALSE",
            str(expires),
            cookie.get("name", ""),
            cookie.get("value", ""),
        )
    )


def save_cookies(path: Path, cookies: list[Cookie], hosts: set[str]) -> int:
    """
    Add the cookies to the file and return how many saved ones were kept.

    Only old cookies of these exact hosts, and ones the site has just sent again, are
    replaced. A parent domain is shared: a ".example.com" cookie may belong to a login on
    another subdomain, so it is kept unless this login has a new value for it.
    """
    new_lines = [cookie_line(cookie) for cookie in cookies]
    new_keys = {cookie_key(line) for line in new_lines}
    kept = []
    kept_cookies = 0
    for line in read_cookie_lines(path):
        key = cookie_key(line)
        if key is not None:
            if key in new_keys or key[0] in hosts:
                continue
            kept_cookies += 1
        kept.append(line)
    lines = [FILE_HEADER, *kept, *new_lines]
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            "w",
            encoding="utf-8",
            errors="surrogateescape",
            newline="\n",
            dir=path.parent,
            prefix=f".{path.name}.",
            delete=False,
        ) as file:
            temporary = Path(file.name)
            file.write("\n".join(lines) + "\n")
        temporary.replace(path)
    except OSError as error:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
        fail(f"Could not write {path}: {error.strerror}")
    return kept_cookies


class LoginForm:
    """Fills in the login form, once for each page the browser loads."""

    def __init__(self, page: Page) -> None:
        self.page = page
        self.filled_username = False
        self.filled_password = False
        self.submitted_username = False
        self.submitted_password = False
        self.warned = False
        page.on("framenavigated", self.on_navigated)

    def on_navigated(self, frame: Frame) -> None:
        if frame == self.page.main_frame:
            self.filled_username = False
            self.filled_password = False

    def on_login_site(self) -> bool:
        """Tell whether the page is on the site in --url. No other site gets the password."""
        url = self.page.url
        same_host = host_of(url).removeprefix("www.") == host_of(LOGIN_URL).removeprefix("www.")
        downgraded = LOGIN_URL.lower().startswith("https:") and not url.startswith("https:")
        return same_host and not downgraded

    def fill(self) -> None:
        password = self.page.locator(PASSWORD_FIELD).first
        has_password = password.count() > 0
        if not has_password and self.page.locator(CODE_FIELD).count() > 0:
            return
        if has_password and not self.on_login_site():
            if not self.warned:
                say(f"This form is on {host_of(self.page.url)}, so fill it in yourself.")
                self.warned = True
            return
        if not self.on_login_site():
            return
        if has_password:
            self.fill_password_form(password)
        else:
            self.fill_username_step()

    def fill_password_form(self, password: Locator) -> None:
        # Submitting twice could lock the account, so a headless run tries once.
        if self.filled_password or self.submitted_password:
            return
        form = password.locator("xpath=ancestor::form[1]")
        if form.count() > 0:
            text_fields = form.locator(TEXT_FIELD)
        else:
            text_fields = self.page.locator(TEXT_FIELD).and_(self.page.locator(USERNAME_FIELD))
        if text_fields.count() > 0:
            self.fill_if_empty(text_fields.first, SITE_USER)
        self.fill_if_empty(password, SITE_PASS)
        self.filled_password = True
        say("Filled in the login form.")
        if HEADLESS:
            self.submitted_password = True
            password.press("Enter", timeout=FIELD_TIMEOUT_MS)
        elif text_fields.count() > 1 and text_fields.nth(1).input_value() == "":
            # Usually the CAPTCHA answer.
            text_fields.nth(1).focus(timeout=FIELD_TIMEOUT_MS)

    def fill_username_step(self) -> None:
        if self.filled_username or self.submitted_username or self.submitted_password:
            return
        username = self.page.locator(TEXT_FIELD).and_(self.page.locator(USERNAME_FIELD)).first
        if username.count() == 0:
            return
        self.fill_if_empty(username, SITE_USER)
        self.filled_username = True
        say("Filled in the username.")
        if HEADLESS:
            self.submitted_username = True
            username.press("Enter", timeout=FIELD_TIMEOUT_MS)

    @staticmethod
    def fill_if_empty(field: Locator, value: str) -> None:
        if field.input_value(timeout=FIELD_TIMEOUT_MS) == "":
            field.fill(value, timeout=FIELD_TIMEOUT_MS)


def page_of(url: str) -> str:
    """Return the address without its query and fragment."""
    return urlsplit(url)._replace(query="", fragment="").geturl()


def cookie_state(cookies: list[Cookie]) -> set[tuple[str, str, str]]:
    return {(c.get("domain", ""), c.get("name", ""), c.get("value", "")) for c in cookies}


def wait_for_login(context: BrowserContext, page: Page) -> tuple[list[Cookie], str]:
    """
    Wait until the login form is gone, and return the cookies and the final address.

    The form can also disappear while the site is still checking the password, so the
    address or the cookies must have changed since it was last on screen.
    """
    form = LoginForm(page)
    deadline = time.monotonic() + LOGIN_TIMEOUT
    cookies = context.cookies()
    url = page.url
    form_url = url
    form_cookies = cookies
    form_seen = False
    form_showing = False
    clear_checks = 0

    while time.monotonic() < deadline:
        try:
            password_showing = page.locator(PASSWORD_FIELD).count() > 0
            form_showing = password_showing or page.locator(CODE_FIELD).count() > 0
            loaded = page.evaluate("document.readyState") == "complete"
            url = page.url
            cookies = context.cookies()
            if form_showing:
                form_seen = form_seen or password_showing
                form_url = url
                form_cookies = cookies
            new_cookies = cookie_state(cookies) != cookie_state(form_cookies)
            if form_seen and loaded and not form_showing and (new_cookies or url != form_url):
                clear_checks += 1
                moved_on = new_cookies or page_of(url) != page_of(form_url)
                if clear_checks >= (CLEAR_CHECKS_NEEDED if moved_on else CLEAR_CHECKS_SAME_PAGE):
                    return cookies, url
            else:
                clear_checks = 0
                form.fill()
            page.wait_for_timeout(CHECK_INTERVAL_MS)
        except PlaywrightError:
            if page.is_closed():
                break
            # The page changed while it was being read. Look again shortly.
            clear_checks = 0
            time.sleep(CHECK_INTERVAL_MS / 1000)

    if not page.is_closed():
        fail(
            f"The login was not completed within {LOGIN_TIMEOUT} seconds. No cookies were saved.",
            EXIT_NOT_LOGGED_IN,
        )
    if form_showing or not (form_seen or url != form_url):
        fail(
            "The window was closed before the login was completed. No cookies were saved.",
            EXIT_NOT_LOGGED_IN,
        )
    return cookies, url


def collect_cookies(playwright: Playwright) -> tuple[list[Cookie], set[str], str]:
    """Run the browser and return the site's cookies, its hosts and the User-Agent sent."""
    try:
        # Bundled Chromium keeps Playwright's default of no sandbox, because Ubuntu's
        # AppArmor rules stop it from starting with one.
        browser = playwright.chromium.launch(
            channel=BROWSER_CHANNEL or None,
            headless=HEADLESS,
            chromium_sandbox=BROWSER_CHANNEL != "",
        )
    except PlaywrightError as error:
        fail(f"The browser did not start: {reason(error)}")
    context = browser.new_context(user_agent=BROWSER_USER_AGENT or None, no_viewport=not HEADLESS)
    page = context.new_page()

    say(f"Opening {LOGIN_URL}")
    try:
        page.goto(LOGIN_URL, wait_until="domcontentloaded")
        user_agent = str(page.evaluate("navigator.userAgent"))
    except PlaywrightError as error:
        fail(f"The login page did not open: {reason(error)}")
    if not HEADLESS:
        say(f"Log in in the browser window. You have {LOGIN_TIMEOUT} seconds.")

    cookies, final_url = wait_for_login(context, page)
    hosts = {host for host in (host_of(LOGIN_URL), host_of(final_url)) if host != ""}
    site_cookies = [c for c in cookies if covers(c.get("domain", "").lower().lstrip("."), hosts)]
    return site_cookies, hosts, user_agent


def main() -> None:
    try:
        path = Path(os.environ["COOKIES_FILE"]).expanduser().resolve()
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    except (OSError, RuntimeError) as error:
        fail(f"Could not use {os.environ['COOKIES_FILE']}: {error}")
    if path.exists() and not path.is_file():
        fail(f"{path} is not a regular file.", EXIT_USAGE)
    if not os.access(path.parent, os.W_OK):
        fail(f"You cannot write to {path.parent}.")
    # Checked before the login so that a wrong file does not waste it.
    read_cookie_lines(path)

    if LOGIN_URL.lower().startswith("http:"):
        say("This address is http://, so the password is sent unencrypted.")

    with sync_playwright() as playwright:
        cookies, hosts, user_agent = collect_cookies(playwright)
    if not cookies:
        fail(f"The site set no cookies for {', '.join(sorted(hosts))}.", EXIT_NOT_LOGGED_IN)
    kept = save_cookies(path, cookies, hosts)

    say(f"Saved {len(cookies)} cookie(s) to {path} and kept {kept} from other sites")
    for cookie in cookies:
        print(f"    {cookie.get('domain')}  {cookie.get('name')}")
    say("Some sites accept the cookies only with the same User-Agent:")
    print(f"    {user_agent}")


try:
    main()
except KeyboardInterrupt:
    print("\nStopped. No cookies were saved.", file=sys.stderr, flush=True)
    # The browser is already closed. A normal exit would print Playwright's unfinished
    # requests as errors.
    os._exit(EXIT_INTERRUPTED)
except PlaywrightError as error:
    fail(f"The browser stopped responding: {reason(error)}")
PYEOF
