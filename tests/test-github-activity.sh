#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
helper="$script_dir/../github-triage/scripts/github-activity.sh"
bash_path=$(command -v bash)
jq_path=$(command -v jq)
tr_path=$(command -v tr)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/github-activity-test.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

ln -s "$jq_path" "$tmp/jq"
ln -s "$tr_path" "$tmp/tr"
{
  printf '#!%s\n' "$bash_path"
  cat <<'MOCK'
set -euo pipefail
printf '%s\n' "$*" >> "$GH_CALLS"
[[ $1 == api ]] || exit 2
expected_login=
case $MOCK_SCENARIO in
  app-bot) expected_login='dependabot[bot]' ;;
  managed-user) expected_login=mona-cat_octo ;;
esac
case ${2:-} in
  users/*)
    [[ -z $expected_login || $2 == "users/$expected_login" ]] || exit 2
    case $MOCK_SCENARIO in
      user-error) exit 1 ;;
      missing-type) printf '%s\n' '{"created_at":"2011-01-25T18:44:36Z"}' ;;
      bot|app-bot) printf '%s\n' '{"created_at":"2011-01-25T18:44:36Z","type":"Bot"}' ;;
      *) printf '%s\n' '{"created_at":"2011-01-25T18:44:36Z","type":"User"}' ;;
    esac
    ;;
  --method)
    [[ $3 == GET && $4 == search/issues && $5 == -f && $7 == -f && $8 == per_page=1 ]] || exit 2
    [[ -z $expected_login || $6 == *" author:$expected_login" || $6 == "q=author:$expected_login "* ]] || exit 2
    case $6 in
      'q=repo:'*' type:pr author:'*) count=2 ;;
      'q=repo:'*' type:issue author:'*) count=1 ;;
      'q=author:'*' type:pr') count=7 ;;
      'q=author:'*' type:issue') count=4 ;;
      *) exit 2 ;;
    esac
    incomplete=false
    case $MOCK_SCENARIO in
      search-error) exit 1 ;;
      null-count) count=null ;;
      text-count) count='"not a number"' ;;
      negative-count) count=-1 ;;
      fractional-count) count=1.5 ;;
      incomplete) incomplete=true ;;
      zero-activity) count=0 ;;
      global-activity) [[ $6 != q=repo:* ]] || count=0 ;;
    esac
    printf '{"total_count":%s,"incomplete_results":%s}\n' "$count" "$incomplete"
    ;;
  *) exit 2 ;;
esac
MOCK
} > "$tmp/gh"
chmod +x "$tmp/gh"

run() {
  local scenario="$1"
  shift
  : > "$tmp/calls"
  status=0
  output=$(PATH="$tmp" GH_CALLS="$tmp/calls" MOCK_SCENARIO="$scenario" \
    "$bash_path" "$helper" "$@" 2>&1) || status=$?
}

expect() {
  local label="$1" expected_status="$2" expected_text="$3"
  if [[ $status -ne $expected_status || $output != *"$expected_text"* ]]; then
    printf 'FAIL: %s (exit %s; expected %s and %s)\n%s\n' \
      "$label" "$status" "$expected_status" "$expected_text" "$output" >&2
    exit 1
  fi
  printf 'PASS: %s\n' "$label"
}

expect_no_calls() {
  if [[ -s "$tmp/calls" ]]; then
    printf 'FAIL: GitHub API called before validation or dependency checks\n' >&2
    exit 1
  fi
}

expect_no_trust() {
  if [[ $output == *Trust:* ]]; then
    printf 'FAIL: emitted a trust summary after an API error\n%s\n' "$output" >&2
    exit 1
  fi
}

args=(--repo example/project --user octocat)
run valid "${args[@]}"
expect 'REST creation date and activity counts' 0 'acct 2011-01-25; repo 2 PRs/1 issues; GitHub 7 PRs/4 issues; signal: known contributor.'

run valid --repo OctoCat/project --user octocat
expect 'case-insensitive owner' 0 'signal: owner.'

run bot --repo example/project --user 'example-bot[bot]'
expect 'bot login and account type' 0 'signal: bot.'

run app-bot --repo example/project --user app/dependabot
expect 'GitHub App login normalized for REST and search' 0 'signal: bot.'

run managed-user --repo example/project --user mona-cat_octo
expect 'Enterprise Managed User login preserved for REST and search' 0 'signal: known contributor.'

run zero-activity --repo example/project --global octocat
expect 'zero activity and legacy --global' 0 'repo 0 PRs/0 issues; GitHub 0 PRs/0 issues; signal: new or low-signal.'

run global-activity "${args[@]}"
expect 'global activity without repository contributions' 0 'signal: active GitHub user.'

run user-error --repo octocat/project --user octocat
expect 'failed user lookup is not treated as owner' 1 'GitHub user lookup failed'
expect_no_trust

run missing-type "${args[@]}"
expect 'missing account type is not inferred' 1 'GitHub user lookup returned invalid account data'
expect_no_trust

run search-error "${args[@]}"
expect 'failed search is not treated as zero activity' 1 'GitHub search failed (repository PRs)'
expect_no_trust

for scenario in null-count text-count negative-count fractional-count; do
  run "$scenario" "${args[@]}"
  expect "$scenario is rejected" 1 'GitHub search returned an invalid count'
  expect_no_trust
done

run incomplete "${args[@]}"
expect 'incomplete search is flagged' 0 'Warning: GitHub search results may be incomplete'

for flag in -h --help; do
  run valid "$flag"
  expect "$flag shows usage" 0 'Usage: github-activity.sh --repo owner/repo --user login'
  expect_no_calls
done

run valid --repo
expect 'missing repo value' 1 '--repo requires a value'
expect_no_calls

run valid --repo example/project --user
expect 'missing user value' 1 '--user requires a value'
expect_no_calls

run valid --repo --user octocat
expect 'next option is not a repo value' 1 '--repo requires a value'
expect_no_calls

run valid --repo example/project --user 'octocat?unexpected'
expect 'invalid user path characters' 1 '--user must be a GitHub login'
expect_no_calls

run valid --repo example/project --user 'app/invalid_slug'
expect 'invalid GitHub App slug' 1 '--user must be a GitHub login'
expect_no_calls

run valid --repo 'example/project unexpected' --user octocat
expect 'invalid repo query characters' 1 '--repo must be an owner/repo name'
expect_no_calls

rm "$tmp/jq"
run valid "${args[@]}"
expect 'missing jq' 1 'jq is required but was not found in PATH'
expect_no_calls
rm "$tmp/gh"
run valid "${args[@]}"
expect 'missing gh' 1 'gh is required but was not found in PATH'
expect_no_calls

printf 'All GitHub activity tests passed.\n'
