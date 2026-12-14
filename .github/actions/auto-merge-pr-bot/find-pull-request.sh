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

Environment:
  GITHUB_OUTPUT   (required) File for step outputs.
  EVENT_NAME      (required) pull_request_target or workflow_run.
  REPOSITORY      (required) owner/name of the repository.
  PR_NUMBER       Pull request number of a pull_request_target event.
  RUN_CONCLUSION  Conclusion of the workflow run of a workflow_run event.
  HEAD_BRANCH     Head branch of the workflow run of a workflow_run event.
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
    if [[ "${RUN_CONCLUSION:-}" == "success" && -n "${HEAD_BRANCH:-}" ]]; then
      number="$(gh pr list \
        --repo "$REPOSITORY" \
        --head "$HEAD_BRANCH" \
        --state open \
        --json number \
        -q '.[0].number' || true)"
      [[ "$number" == "null" ]] && number=""
    fi
    ;;
  *)
    echo "::notice::auto-merge-pr-bot does not handle the $EVENT_NAME event."
    ;;
esac

echo "number=$number" >> "$GITHUB_OUTPUT"
