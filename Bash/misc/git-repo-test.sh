#!/usr/bin/env bash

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

url="https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/misc/source-git-repo-version.sh"

# Finish the download before executing it so a failed transfer cannot run a partial script.
user_agent=$(chrome_user_agent) || exit 1
if ! helper=$(curl -q --fail --silent --show-error --location \
    --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 30 \
    --max-redirs 5 --retry 2 --retry-max-time 30 --user-agent "$user_agent" "$url"); then
    printf 'git-repo-test.sh: Could not download the version helper.\n' >&2
    exit 1
fi
if [[ $helper != '#!/usr/bin/env bash'* ]]; then
    echo 'Invalid GitHub version helper.' >&2
    exit 1
fi

# Load the version functions once and share a single browser lookup across repositories.
# shellcheck source=Bash/misc/source-git-repo-version.sh
source /dev/stdin <<< "$helper" || exit 1
status=0
while read -r label repo; do
    printf '%s: ' "$label"
    get_latest_release_version "https://github.com/$repo" "$user_agent" || status=1
done <<'REPOSITORIES'
ansible ansible/ansible
beats elastic/beats
cassandra apache/cassandra
chef chef/chef
consul consul/consul
cpython python/cpython
curl curl/curl
docker-ce docker/docker-ce
drill apache/drill
elasticsearch elastic/elasticsearch
flink apache/flink
gcc gcc-mirror/gcc
git git/git
go golang/go
grafana grafana/grafana
hadoop apache/hadoop
hbase apache/hbase
hive apache/hive
httpd apache/httpd
influxdb influxdata/influxdb
kafka apache/kafka
kubernetes kubernetes/kubernetes
libpng pnggroup/libpng
linux torvalds/linux
llvm llvm/llvm-project
logstash elastic/logstash
lucene apache/lucene
moby moby/moby
mongodb mongodb/mongo
nginx nginx/nginx
nifi apache/nifi
node nodejs/node
openssl openssl/openssl
php php/php-src
postgres postgres/postgres
prometheus prometheus/prometheus
puppet puppetlabs/puppet
redis redis/redis
ruby ruby/ruby
rust rust-lang/rust
salt saltstack/salt
spark apache/spark
sqlite sqlite/sqlite
terraform-provider-aws terraform-providers/terraform-provider-aws
vault hashicorp/vault
vim vim/vim
zookeeper apache/zookeeper
REPOSITORIES
exit "$status"
