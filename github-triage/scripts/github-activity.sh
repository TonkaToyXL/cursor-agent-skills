#!/usr/bin/env bash
# Author trust summary via gh API.
set -euo pipefail
export LC_ALL=C

usage() {
  printf 'Usage: %s --repo owner/repo --user login\n' "${0##*/}"
}

usage_error() {
  printf 'Error: %s\n' "$1" >&2
  usage >&2
  exit 1
}

fail() {
  printf 'Error: %s\n' "$1" >&2
  exit 1
}

repo=""
login=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --repo)
      [[ -n ${2:-} && $2 != -* ]] || usage_error "--repo requires a value"
      repo="$2"
      shift 2
      ;;
    --user|--global)
      [[ -n ${2:-} && $2 != -* ]] || usage_error "$1 requires a value"
      login="$2"
      shift 2
      ;;
    *)
      usage_error "Unknown option: $1"
      ;;
  esac
done

repo_pattern='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
login_pattern='^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\[bot\])?$'
app_pattern='^app/[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$'
[[ $repo =~ $repo_pattern ]] || usage_error "--repo must be an owner/repo name"
if [[ $login =~ $app_pattern ]]; then
  account_login="${login#app/}[bot]"
elif [[ $login =~ $login_pattern ]]; then
  account_login="$login"
else
  usage_error "--user must be a GitHub login"
fi

for dependency in gh jq; do
  command -v "$dependency" >/dev/null 2>&1 || fail "$dependency is required but was not found in PATH"
done

owner="${repo%%/*}"
owner_lower=$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')
login_lower=$(printf '%s' "$login" | tr '[:upper:]' '[:lower:]')

user_json=$(gh api "users/${account_login}") || fail "GitHub user lookup failed"
user_fields=$(jq -er '
  select(.created_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T"))
  | select(.type == "User" or .type == "Bot" or .type == "Organization")
  | [.created_at[0:10], .type] | @tsv
' <<< "$user_json") || fail "GitHub user lookup returned invalid account data"
IFS=$'\t' read -r created acct_type <<< "$user_fields"

search_count() {
  local scope="$1" query="$2" response fields count incomplete
  response=$(gh api --method GET search/issues -f "q=$query" -f per_page=1) ||
    fail "GitHub search failed ($scope)"
  fields=$(jq -er '
    . as $result
    | .total_count
    | select(type == "number" and . >= 0 and floor == .)
    | tostring
    | select(test("^[0-9]+$"))
    | [., ($result.incomplete_results == true)] | @tsv
  ' <<< "$response") || fail "GitHub search returned an invalid count ($scope)"
  IFS=$'\t' read -r count incomplete <<< "$fields"
  if [[ "$incomplete" == "true" ]]; then
    printf 'Warning: GitHub search results may be incomplete (%s).\n' "$scope" >&2
  fi
  printf '%s\n' "$count"
}

repo_prs=$(search_count "repository PRs" "repo:$repo type:pr author:$account_login")
repo_issues=$(search_count "repository issues" "repo:$repo type:issue author:$account_login")
global_prs=$(search_count "global PRs" "author:$account_login type:pr")
global_issues=$(search_count "global issues" "author:$account_login type:issue")

signal="unknown"
if [[ "$acct_type" == "Bot" ]]; then
  signal="bot"
elif [[ "$login_lower" == "$owner_lower" ]]; then
  signal="owner"
elif [[ "$repo_prs" != 0 || "$repo_issues" != 0 ]]; then
  signal="known contributor"
elif [[ ${#global_prs} -gt 1 || "$global_prs" == [6-9] ||
        ${#global_issues} -gt 1 || "$global_issues" == [4-9] ]]; then
  signal="active GitHub user"
else
  signal="new or low-signal"
fi

printf 'Trust: @%s; acct %s; repo %s PRs/%s issues; GitHub %s PRs/%s issues; signal: %s.\n' \
  "$login" "$created" "$repo_prs" "$repo_issues" "$global_prs" "$global_issues" "$signal"
