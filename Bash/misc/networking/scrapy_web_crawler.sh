#!/usr/bin/env bash

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user_agent_lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user_agent_lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user_agent_lookup.sh
    fi
}

# GitHub:
# Purpose: Crawl webpages and output to results.txt
# Updated: 06.22.24

set -euo pipefail

prompt() {
    local prompt_text default_value user_input
    prompt_text=$1
    default_value=${2-}

    if [[ -n "$default_value" ]]; then
        read -r -p "$prompt_text ($default_value): " user_input
        printf '%s' "${user_input:-$default_value}"
    else
        read -r -p "$prompt_text: " user_input
        printf '%s' "$user_input"
    fi
}

project_name=$(prompt "Enter the Scrapy project name (letters, numbers, and underscores only)")
start_url=$(prompt "Enter the initial URL to start scraping (e.g., http://example.com)")
output_file=$(prompt "Enter the output file name (e.g., results.json)" "results.json")

[[ -n "$project_name" ]] || { echo "Project name is required." >&2; exit 1; }
[[ "$project_name" =~ ^[A-Za-z0-9_]+$ ]] || { echo "Project name must contain only letters, numbers, and underscores." >&2; exit 1; }
[[ -n "$start_url" ]] || { echo "Start URL is required." >&2; exit 1; }
[[ "$start_url" =~ ^https?://[^[:space:]\'\"]+$ ]] || { echo "Start URL must begin with http:// or https:// and contain no whitespace or quotes." >&2; exit 1; }
[[ -n "$output_file" ]] || { echo "Output file name is required." >&2; exit 1; }

user_agent=$(chrome_user_agent) || exit 1
# These values are data inside single-quoted Python literals.
start_url=${start_url//\\/\\\\}
output_literal=${output_file//\\/\\\\}
output_literal=${output_literal//\'/\\\'}
user_agent=${user_agent//\\/\\\\}
user_agent=${user_agent//\'/\\\'}
cat > info_spider.py <<EOL
import scrapy
from scrapy.crawler import CrawlerProcess

class InfoSpider(scrapy.Spider):
    name = 'info_spider'
    start_urls = ['${start_url}']

    user_agent = '${user_agent}'

    custom_settings = {
        'USER_AGENT': user_agent,
        'ROBOTSTXT_OBEY': False,
        'DOWNLOAD_DELAY': 5,
        'CONCURRENT_REQUESTS': 1,
        'RETRY_TIMES': 3,
        'RETRY_HTTP_CODES': [401, 403, 429, 500, 502, 503, 504],
    }

    def start_requests(self):
        for url in self.start_urls:
            yield scrapy.Request(url,
                                 callback=self.parse,
                                 headers={
                                     'User-Agent': self.user_agent,
                                     'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8',
                                     'Accept-Language': 'en-US,en;q=0.5',
                                     'Referer': 'https://www.google.com/',
                                 },
                                 dont_filter=True
                                )

    def parse(self, response):
        if response.status == 401:
            self.logger.error(f"Received 401 Unauthorized for {response.url}")
            return
        page_title = response.xpath('//title/text()').get()
        headings = response.xpath('//h1/text() | //h2/text() | //h3/text()').getall()
        links = response.xpath('//a/@href').getall()
        yield {
            'url': response.url,
            'title': page_title,
            'headings': headings,
            'links': links
        }
        for link in links:
            if link.startswith('http'):
                yield response.follow(link,
                                      self.parse,
                                      headers={'User-Agent': self.user_agent}
                                     )

if __name__ == "__main__":
    process = CrawlerProcess(settings={
        'FEEDS': {
            '${output_literal}': {
                'format': 'json',
                'encoding': 'utf8',
                'store_empty': False,
                'indent': 4,
            },
        },
    })
    process.crawl(InfoSpider)
    process.start()
EOL

echo "info_spider.py has been created with the specified content."
echo "Project name: $project_name"
echo "Start URL: $start_url"
echo "Output file: $output_file"
