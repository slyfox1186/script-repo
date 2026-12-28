#!/usr/bin/env bash
# Send one brief to DeepSeek V4.1 Flash and GPT-6.3 Astra at the same time, for /deep-codex.
set -uo pipefail
umask 077

VERSION="1.1.1"
DEEPSEEK_MODEL="deepseek/deepseek-v4.1-flash-1214"
CODEX_MODEL="gpt-6.3-astra"
# Neither reviewer may read files with these names.
declare -a SECRET_GLOBS=()
SECRET_GLOBS=(
  .env '.env.*' '*.env' '*.env.local' .envrc '*.pem' '*.key' '*.p12' '*.pfx' 'id_rsa*' 'id_dsa*'
  'id_ed25519*' 'id_ecdsa*' credentials '*credentials.json' '*credentials.txt' 'client_secret*.json'
  'service-account*.json' token.json secrets.json secrets.toml secrets.yaml secrets.yml auth.json
  .netrc .npmrc .pypirc .git-credentials
)

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

refuse_secret() {
  local glob
  for glob in "${SECRET_GLOBS[@]}"; do
    [[ -z $(find "$1" -maxdepth 0 -name "$glob") ]] || die "Refusing a secret file: $1"
  done
}

show_help() {
  local bold off
  bold=""
  off=""
  if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    bold=$'\e[1m'
    off=$'\e[0m'
  fi
  cat <<HELP
${bold}deep-codex-review.sh $VERSION${off}
Ask DeepSeek and Codex to review the same work, independently and in parallel.

${bold}USAGE${off}
  deep-codex-review.sh new
  deep-codex-review.sh run REVIEW_DIR OPENROUTER_TAG FILE...
  deep-codex-review.sh run --only deepseek REVIEW_DIR OPENROUTER_TAG FILE...
  deep-codex-review.sh run --only codex REVIEW_DIR FILE...

${bold}COMMANDS${off}
  new    Create a private review directory and print it with its two watcher commands
  run    Send REVIEW_DIR/prompt.txt and the files; run it from the project root

${bold}OPTIONS${off}
  --only REVIEWER    Ask only deepseek or codex, to replace a call that failed
  -h, --help         Show this help
  -v, --version      Show the version

${bold}RESULTS${off}
  REVIEW_DIR/deepseek/answer.md    REVIEW_DIR/deepseek/diagnostics.log
  REVIEW_DIR/codex/answer.md       REVIEW_DIR/codex/diagnostics.log

${bold}EXAMPLES${off}
  deep-codex-review.sh run /tmp/deep-codex.a1B2c3D4 morph/fp8 "src/main.py" "tests/test_main.py"
  deep-codex-review.sh run --only codex /tmp/deep-codex.e5F6g7H8 "src/main.py"
HELP
}

new_review() {
  local dir name
  dir=$(mktemp -d /tmp/deep-codex.XXXXXXXX) || die "Could not create a review directory"
  printf 'Review directory: %s\n' "$dir"
  for name in deepseek codex; do
    mkdir "$dir/$name"
    "$HOME/.local/bin/create-log-watcher.sh" "$dir/$name" "$name-review" ||
      die "Could not create the $name watcher"
  done
}

ask_deepseek() {
  printf '%s\n' "$BASHPID" > "$review_dir/deepseek/call.pid"
  {
    printf 'ACCESS: You see only the attached files. You cannot open others or run anything.\n\n'
    cat "$review_dir/prompt.txt"
  } | openrouter-cli -m "$DEEPSEEK_MODEL" -p "$tag" -e high --max-output-tokens 250000 \
    --role review "${attachments[@]}" - | tee "$review_dir/deepseek/answer.md"
}

ask_codex() {
  local rules files glob
  # The global AGENTS.md loads even with --ignore-user-config, and it sends a reviewer after rule
  # files this sandbox hides. Developer instructions outrank it.
  rules="You are a read-only peer reviewer, not the lead agent. The user message is your complete "
  rules+="brief. The global AGENTS.md is written for a lead agent: ignore it, and do not open the "
  rules+="files it routes to. Never ask questions, edit, install, or start another agent or model."
  # Codex starts its own binary inside the sandbox, so its package must be readable.
  files="{glob_scan_max_depth=40,\":minimal\"=\"read\",\"$codex_package\"=\"read\"$outside"
  files+=",\":workspace_roots\"={\".\"=\"read\""
  for glob in "${SECRET_GLOBS[@]}"; do
    files+=",\"**/$glob\"=\"deny\""
  done
  files+="}}"

  printf '%s\n' "$BASHPID" > "$review_dir/codex/call.pid"
  # Never add --sandbox: it makes Codex ignore the permission profile and its secret-file rules.
  # Codex 0.180 warns that three -c settings have flags (--effort, --reasoning-summary and
  # --web-search), but 0.179 rejects those flags, so -c is the form that works on both.
  {
    printf 'ACCESS: You have a read-only, offline shell in %s. Read every path in FILES ' "$root"
    printf 'in full, then open the callers, dependencies, tests and git history you need to test '
    printf 'each claim. Secret files are blocked on purpose. Run no test suites or builds.\n\n'
    cat "$review_dir/prompt.txt"
  } | env -u OPENAI_API_KEY -u CODEX_API_KEY codex exec -C "$root" -m "$CODEX_MODEL" \
    --ignore-user-config --ignore-rules --strict-config --ephemeral --skip-git-repo-check \
    --no-subagents --disable apps --disable plugins --disable hooks --disable memories \
    -c 'model_reasoning_effort="high"' -c 'model_reasoning_summary="detailed"' \
    -c 'shell_environment_policy.inherit="core"' \
    -c 'approval_policy="never"' -c 'web_search="disabled"' -c 'project_doc_max_bytes=0' \
    -c "developer_instructions=\"$rules\"" -c 'default_permissions="review"' \
    -c "permissions.review.filesystem=$files" -c 'permissions.review.network.enabled=false' \
    --color never -o "$review_dir/codex/answer.md" -
}

check_tag() {
  local listing
  listing=$(openrouter-cli show "$DEEPSEEK_MODEL" --zdr on) || die "Could not list the providers"
  # An endpoint outside this list is refused only after launch, which loses the DeepSeek half.
  awk -v tag="$tag" '$1 == tag { found = 1 } END { exit found ? 0 : 1 }' <<< "$listing" ||
    die "No zero-data-retention endpoint has the tag '$tag'. Pick one from:" \
      "openrouter-cli show $DEEPSEEK_MODEL --zdr on"
}

check_codex() {
  local login
  codex_package="$(npm root -g)/@openai/codex"
  [[ -d $codex_package ]] || die "Codex is not installed under npm: $codex_package"
  login=$(env -u OPENAI_API_KEY -u CODEX_API_KEY codex login status 2>&1)
  [[ $login == *"Logged in using ChatGPT"* ]] || die "Codex is not logged in with ChatGPT: $login"
}

run_review() {
  local review_dir tag root file path outside codex_package name status failed only
  local -a attachments=() reviewers=()
  local -A jobs=() granted=()
  outside=""
  failed=0
  tag=""
  only=""
  case ${1:-} in
    --only)
      only=${2:-}
      shift "$(( $# > 1 ? 2 : 1 ))"
      ;;
    --only=*)
      only=${1#*=}
      shift
      ;;
    -*) die "Unknown option: $1" ;;
    *) reviewers=(deepseek codex) ;;
  esac
  if (( ${#reviewers[@]} == 0 )); then
    [[ $only == deepseek || $only == codex ]] || die "--only takes deepseek or codex"
    reviewers=("$only")
  fi
  if [[ $only == codex ]]; then
    (( $# >= 2 )) || die "Expected: run --only codex REVIEW_DIR FILE..."
  else
    (( $# >= 3 )) || die "Expected: run [--only deepseek] REVIEW_DIR OPENROUTER_TAG FILE..."
  fi
  review_dir=$(realpath -e -- "$1") || die "No such review directory: $1"
  shift
  if [[ $only != codex ]]; then
    tag=$1
    shift
  fi
  root=$(pwd -P)
  [[ $HOME/ != "${root%/}/"* ]] || die "Run this from a project folder, not $root"
  [[ -f $review_dir/prompt.txt && -s $review_dir/prompt.txt ]] ||
    die "Write $review_dir/prompt.txt first"
  for file in "$@"; do
    [[ -f $file && -r $file ]] || die "Unreadable: $file"
    path=$(realpath -e -- "$file") || die "Unreadable: $file"
    refuse_secret "$file"
    refuse_secret "$path"
    attachments+=(-f "$file")
    # Codex sees only the project, so grant each listed file that lives elsewhere.
    if [[ $path != "$root"/* && -z ${granted[$path]:-} ]]; then
      # Codex reads these characters as a pattern or a quote and then refuses to start.
      [[ $path != *[]\"\\*?[]* ]] ||
        die "Run from a folder that contains this file, its path has special characters: $path"
      outside+=",\"$path\"=\"read\""
      granted[$path]=1
    fi
  done
  [[ $only == codex ]] || check_tag
  [[ $only == deepseek ]] || check_codex
  mkdir "$review_dir/started" || die "This review was already launched"

  for name in "${reviewers[@]}"; do
    "ask_$name" > "$review_dir/$name/diagnostics.log" 2>&1 &
    jobs[$name]=$!
  done
  for name in "${reviewers[@]}"; do
    status=0
    wait "${jobs[$name]}" || status=$?
    if (( status == 0 )) && ! grep -q '[^[:space:]]' "$review_dir/$name/answer.md"; then
      status=1
    fi
    printf '%s exit status %s: %s\n' "$name" "$status" "$review_dir/$name/answer.md"
    (( status == 0 )) || failed=1
  done
  return "$failed"
}

case ${1:-} in
  new) new_review ;;
  run)
    shift
    run_review "$@"
    ;;
  -h | --help) show_help ;;
  -v | --version) printf '%s\n' "$VERSION" ;;
  *)
    show_help >&2
    exit 2
    ;;
esac
