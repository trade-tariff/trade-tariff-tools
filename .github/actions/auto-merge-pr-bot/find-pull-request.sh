#!/usr/bin/env bash

[[ "${TRACE:-}" ]] && set -o xtrace
set -o errexit
set -o nounset
set -o pipefail

usage() {
  cat <<'EOF_USAGE'
Usage: find-pull-request.sh

Write the pull request number for the current event to GITHUB_OUTPUT as
number=<n>. Write number= when auto-merge must skip the event.

For a workflow_run event, an open pull request must match the head branch,
the head commit and the head repository of the run. Forks can use the same
branch name, so the script skips the event unless exactly one pull request
matches.

Environment:
  GITHUB_OUTPUT   (required) File for step outputs.
  EVENT_NAME      (required) pull_request_target or workflow_run.
  REPOSITORY      (required) owner/name of the repository.
  PR_NUMBER       Pull request number of a pull_request_target event.
  RUN_CONCLUSION  Conclusion of the workflow run of a workflow_run event.
  HEAD_BRANCH     Head branch of the workflow run of a workflow_run event.
  HEAD_SHA        Head commit of the workflow run of a workflow_run event.
  HEAD_REPOSITORY owner/name of the head repository of the workflow run.
  GH_TOKEN        Token for gh. Needed for a workflow_run event.

Exit codes:
  0  The number, or an empty number, is in GITHUB_OUTPUT.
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

for name in GITHUB_OUTPUT EVENT_NAME REPOSITORY; do
  if [[ -z "${!name:-}" ]]; then
    echo "Missing required environment variable: $name" >&2
    exit 2
  fi
done

number=""

case "$EVENT_NAME" in
  pull_request_target)
    number="${PR_NUMBER:-}"
    ;;
  workflow_run)
    if [[ "${RUN_CONCLUSION:-}" == "success" && -n "${HEAD_BRANCH:-}" && -n "${HEAD_SHA:-}" && -n "${HEAD_REPOSITORY:-}" ]]; then
      pulls="$(gh pr list \
        --repo "$REPOSITORY" \
        --head "$HEAD_BRANCH" \
        --state open \
        --json number,headRefOid,headRepository,headRepositoryOwner)" || pulls="[]"
      matches="$(jq -r \
        --arg sha "$HEAD_SHA" \
        --arg repo "$HEAD_REPOSITORY" \
        '[.[] | select(.headRefOid == $sha and (.headRepositoryOwner.login + "/" + .headRepository.name) == $repo) | .number | tostring] | join(" ")' \
        <<< "$pulls")"
      read -ra numbers <<< "$matches"
      if [[ "${#numbers[@]}" -eq 1 ]]; then
        number="${numbers[0]}"
      elif [[ "${#numbers[@]}" -gt 1 ]]; then
        echo "::warning::More than one open pull request matches $HEAD_REPOSITORY $HEAD_BRANCH $HEAD_SHA. Auto-merge skips the event."
      fi
    fi
    ;;
  *)
    echo "::notice::auto-merge-pr-bot does not handle the $EVENT_NAME event."
    ;;
esac

echo "number=$number" >> "$GITHUB_OUTPUT"
