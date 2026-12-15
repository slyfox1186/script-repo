#!/usr/bin/env python3

import argparse
import csv
import functools
import json
import logging
import multiprocessing
import os
import requests
import shutil
import subprocess
import sys
import time
import warnings
import re
from bs4 import BeautifulSoup, XMLParsedAsHTMLWarning
from concurrent.futures import ThreadPoolExecutor, as_completed
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry
from urllib.parse import urljoin

# Suppress XMLParsedAsHTMLWarning
warnings.filterwarnings("ignore", category=XMLParsedAsHTMLWarning)

# Configure logging
logging.basicConfig(level=logging.INFO, format='%(levelname)s - %(name)s - %(message)s')
logger = logging.getLogger(__name__)

DEFAULT_POOL_SIZE = 100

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


def create_session(user_agent, pool_size):
    session = requests.Session()
    retries = Retry(total=3, backoff_factor=0.5, status_forcelist=[500, 502, 503, 504])
    adapter = HTTPAdapter(max_retries=retries, pool_connections=pool_size, pool_maxsize=pool_size)
    session.mount('http://', adapter)
    session.mount('https://', adapter)
    session.headers.update({'User-Agent': user_agent})
    return session

def fetch_url(session, url):
    try:
        response = session.get(url, timeout=10)
        response.raise_for_status()
        return response.content, url
    except requests.RequestException as e:
        logger.error(f"Error fetching {url}: {e}")
        return None, url

def extract_main_content(content, url):
    soup = BeautifulSoup(content, 'lxml')
    
    # Remove unwanted elements
    for element in soup(['script', 'style', 'nav', 'header', 'footer']):
        element.decompose()
    
    # Try to find the main content
    main_content = soup.find('main') or soup.find('article') or soup.find('div', class_='content')
    
    if not main_content:
        # If no specific content container is found, use the body
        main_content = soup.body
    
    if main_content:
        # Extract text and links
        text = main_content.get_text(strip=True)
        # Remove '\r' characters and normalize line endings
        text = re.sub(r'\r\n?', '\n', text)
        links = [{'text': a.get_text(strip=True), 'href': urljoin(url, a.get('href'))} 
                 for a in main_content.find_all('a', href=True)]
        
        # Limit text to 1000 characters
        text = text[:1000] + '...' if len(text) > 1000 else text
        
        return {
            'url': url,
            'title': soup.title.string if soup.title else 'No title',
            'content': text,
            'links': links[:10]  # Limit to 10 links
        }
    else:
        return {
            'url': url,
            'title': 'Failed to extract content',
            'content': '',
            'links': []
        }

def scrape_websites(urls, max_workers, user_agent, pool_size):
    session = create_session(user_agent, pool_size)
    results = []
    with ThreadPoolExecutor(max_workers=max_workers) as executor:
        future_to_url = {executor.submit(fetch_url, session, url): url for url in urls}
        for future in as_completed(future_to_url):
            url = future_to_url[future]
            try:
                content, _ = future.result()
                if content:
                    result = extract_main_content(content, url)
                    results.append(result)
            except Exception as e:
                logger.error(f"Error processing {url}: {e}")
    return results

def save_results_json(results, filename, minimize=False):
    with open(filename, 'w', encoding='utf-8') as f:
        if minimize:
            json.dump(results, f, ensure_ascii=False, separators=(',', ':'))
        else:
            json.dump(results, f, ensure_ascii=False, indent=2)

def save_results_csv(results, filename, minimize=False):
    with open(filename, 'w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f)
        writer.writerow(['URL', 'Title', 'Content', 'Links'])
        for result in results:
            links = json.dumps(result['links'], ensure_ascii=False, separators=(',', ':')) if minimize else json.dumps(result['links'])
            writer.writerow([
                result['url'],
                result['title'],
                result['content'],
                links
            ])

def read_urls_from_file(file_path):
    with open(file_path, 'r') as f:
        return [line.strip() for line in f if line.strip()]

def main():
    default_max_workers = max(multiprocessing.cpu_count() * 2, 5)

    parser = argparse.ArgumentParser(description="Scrape the main content from multiple websites in parallel.",
                                     formatter_class=argparse.RawDescriptionHelpFormatter,
                                     epilog='''
Examples:
  python script.py https://www.example1.com https://www.example2.com
  python script.py --output results.json --format json https://www.example.com
  python script.py --max-workers 5 --verbose https://www.example1.com https://www.example2.com
  python script.py --input-file urls.txt
  python script.py --output results.json --format json --minimize https://www.example.com
''')
    
    parser.add_argument('urls', nargs='*', help='URLs of the websites to scrape')
    parser.add_argument('-i', '--input-file', help='Path to a file containing URLs to scrape (one per line)')
    parser.add_argument('-o', '--output', help='Output file to save results')
    parser.add_argument('-f', '--format', choices=['json', 'csv'], default='json', help='Output format (default: json)')
    parser.add_argument('-w', '--max-workers', type=int, default=default_max_workers, 
                        help=f'Maximum number of worker threads (default: {default_max_workers})')
    parser.add_argument('-v', '--verbose', action='store_true', help='Increase output verbosity')
    parser.add_argument('--user-agent', help='User-Agent string (default: $USER_AGENT, else the current Chrome one)')
    parser.add_argument('--pool-size', type=int, default=DEFAULT_POOL_SIZE, help='Connection pool size')
    parser.add_argument('-m', '--minimize', action='store_true', help='Minimize output file size')
    
    args = parser.parse_args()

    if args.verbose:
        logger.setLevel(logging.DEBUG)

    if args.input_file:
        urls = read_urls_from_file(args.input_file)
    elif args.urls:
        urls = args.urls
    else:
        parser.error("Either provide URLs as arguments or use the --input-file option.")

    if args.user_agent and not USER_AGENT_RE.fullmatch(args.user_agent):
        parser.error("--user-agent must be one line of 8 to 512 printable ASCII characters. "
                     "Omit it to use USER_AGENT or look one up.")
    if not args.user_agent:
        try:
            args.user_agent = browser_user_agent()
        except RuntimeError as exc:
            print(f"{exc}\nOr pass one with --user-agent.", file=sys.stderr)
            sys.exit(1)

    start_time = time.time()
    results = scrape_websites(urls, args.max_workers, args.user_agent, args.pool_size)
    
    if args.output:
        if args.format == 'json':
            save_results_json(results, args.output, args.minimize)
        elif args.format == 'csv':
            save_results_csv(results, args.output, args.minimize)
        logger.info(f"Results saved to {args.output}")
    else:
        if args.minimize:
            print(json.dumps(results, ensure_ascii=False, separators=(',', ':')))
        else:
            print(json.dumps(results, ensure_ascii=False, indent=2))
    
    end_time = time.time()
    logger.info(f"Scraping completed in {end_time - start_time:.2f} seconds")

if __name__ == "__main__":
    main()
