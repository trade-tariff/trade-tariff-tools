#!/usr/bin/env bash

[[ "${TRACE:-}" ]] && set -o xtrace
set -o errexit
set -o nounset
set -o pipefail

usage() {
  cat <<'EOF_USAGE'
Usage: list-pull-requests.sh

Write the open, non-draft pull requests that have the auto-merge label to
GITHUB_OUTPUT as numbers=<n> <n> .... Write at most MAX_PULL_REQUESTS
numbers. When more pull requests match, each run starts at a random place in
the oldest-first list, so every pull request gets a check. Other events of the
caller workflow do not change which pull requests a run selects.
Write numbers= when no pull request matches or the lookup fails.

Environment:
  GITHUB_OUTPUT      (required) File for step outputs.
  REPOSITORY         (required) owner/name of the repository.
  LABEL              (required) Pull request label that enables auto-merge.
  MAX_PULL_REQUESTS  (required) Positive whole number.
  ROTATION_SEED      Whole number that sets the start place. Default $RANDOM.
  GH_TOKEN           Token for gh.

Exit codes:
  0  The numbers, or no numbers, are in GITHUB_OUTPUT.
  2  Usage error.
EOF_USAGE
}

case "${1:-}" in
  "")
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    echo "Unknown argument: $1" >&2
    usage >&2
    exit 2
    ;;
esac

for name in GITHUB_OUTPUT REPOSITORY LABEL MAX_PULL_REQUESTS; do
  if [[ -z "${!name:-}" ]]; then
    echo "Missing required environment variable: $name" >&2
    exit 2
  fi
done

if [[ ! "$MAX_PULL_REQUESTS" =~ ^[1-9][0-9]*$ ]]; then
  echo "MAX_PULL_REQUESTS must be a positive whole number: $MAX_PULL_REQUESTS" >&2
  exit 2
fi

seed="${ROTATION_SEED:-$RANDOM}"
if [[ ! "$seed" =~ ^[0-9]+$ ]]; then
  echo "ROTATION_SEED must be a whole number: $seed" >&2
  exit 2
fi

if ! pulls="$(gh pr list \
  --repo "$REPOSITORY" \
  --state open \
  --label "$LABEL" \
  --search "draft:false sort:created-asc" \
  --limit 100 \
  --json number,isDraft)"; then
  echo "::warning::Unable to list open pull requests with the $LABEL label."
  pulls="[]"
fi

numbers="$(jq -r \
  --argjson max "$MAX_PULL_REQUESTS" \
  --argjson seed "$seed" \
  '[.[] | select(.isDraft | not) | .number] | sort
   | if length > $max then (($seed % length) as $start | .[$start:] + .[:$start]) else . end
   | .[:$max] | map(tostring) | join(" ")' \
  <<< "$pulls")"

if [[ -z "$numbers" ]]; then
  echo "No open pull requests with the $LABEL label."
else
  echo "Pull requests to check: $numbers"
fi

echo "numbers=$numbers" >> "$GITHUB_OUTPUT"
