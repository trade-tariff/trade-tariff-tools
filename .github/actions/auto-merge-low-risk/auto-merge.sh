#!/usr/bin/env bash
# Orchestrate current-head review, pull-request state, approval, and merge gates.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: auto-merge.sh --repo <owner/name> --pr <number> --label <label> \
  --merge-method <merge|squash|rebase> --required-workflow <workflow> \
  [--event-action <action>] [--event-label <label>]
EOF
}

repo=""
pr=""
label=""
merge_method=""
required_workflow=""
event_action=""
event_label=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) repo="$2"; shift 2 ;;
    --pr) pr="$2"; shift 2 ;;
    --label) label="$2"; shift 2 ;;
    --merge-method) merge_method="$2"; shift 2 ;;
    --required-workflow) required_workflow="$2"; shift 2 ;;
    --event-action) event_action="$2"; shift 2 ;;
    --event-label) event_label="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$repo" || -z "$pr" || -z "$label" || -z "$merge_method" || -z "$required_workflow" ]]; then
  echo "Missing required arguments." >&2
  usage >&2
  exit 2
fi

# Dependabot-triggered runs cannot access repository secrets, so the caller
# workflow resolves an empty App token in that case. Every later gh call
# would fail outright rather than reporting a review-gate result, so skip
# gracefully here instead of erroring the whole job.
if [[ -z "${GITHUB_TOKEN:-}" && -z "${GH_TOKEN:-}" ]]; then
  echo "::warning::No GitHub token available for PR #$pr (commonly happens on Dependabot-triggered runs); skipping auto-merge."
  exit 0
fi

case "$merge_method" in
  merge|squash|rebase) ;;
  *)
    echo "::error::Invalid merge-method: $merge_method (expected merge, squash, or rebase)" >&2
    exit 1
    ;;
esac

action_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
approval_script="$action_path/approve-pull-request.sh"
dependabot_script="$action_path/check-dependabot-pull-request.sh"
disable_script="$action_path/disable-auto-merge.sh"
gate_script="$action_path/check-copilot-review-gate.sh"
state_gate_script="$action_path/check-pull-request-state-gate.sh"
request_script="$action_path/request-copilot-review.sh"

for helper in "$approval_script" "$dependabot_script" "$disable_script" "$gate_script" "$state_gate_script" "$request_script"; do
  if [[ ! -f "$helper" ]]; then
    echo "::error::Missing ${helper}" >&2
    exit 1
  fi
  chmod +x "$helper"
done

set +e
"$disable_script" --repo "$repo" --pr "$pr" --merge-method "$merge_method"
disable_status=$?
set -e

if [[ "$disable_status" -ne 0 ]]; then
  echo "::warning::Unable to disable any existing auto-merge request for PR #$pr (exit $disable_status); skipping auto-merge."
  exit 0
fi

# Label removal only needs to disarm any legacy auto-merge request.
if [[ "$event_action" == "unlabeled" && "$event_label" == "$label" ]]; then
  exit 0
fi

labels="$(gh pr view "$pr" --repo "$repo" --json labels -q '.labels[].name')"
if ! grep -Fqx "$label" <<< "$labels"; then
  echo "PR #$pr does not have the ${label} label; skipping."
  exit 0
fi

# A person adds one of these labels to stop a merge. The match ignores case.
blocking_labels=("do not merge" "do-not-merge" "wip")
while IFS= read -r pr_label; do
  for blocking_label in "${blocking_labels[@]}"; do
    if [[ "$(tr '[:upper:]' '[:lower:]' <<< "$pr_label")" == "$blocking_label" ]]; then
      echo "PR #$pr has the ${pr_label} label; skipping."
      exit 0
    fi
  done
done <<< "$labels"

expected_head="$(gh pr view "$pr" --repo "$repo" --json headRefOid -q '.headRefOid')"

# Copilot does not review Dependabot pull requests, so the Copilot gate would
# block them forever. A pull request where Dependabot authored every commit
# skips only that gate. Any other result (including a failed GitHub read)
# keeps the Copilot gate.
set +e
"$dependabot_script" --repo "$repo" --pr "$pr" --head "$expected_head"
dependabot_status=$?
set -e

if [[ "$dependabot_status" -eq 0 ]]; then
  echo "Dependabot authored every commit on PR #$pr; skipping the Copilot review gate."
else
  set +e
  "$gate_script" --repo "$repo" --pr "$pr" --head "$expected_head"
  gate_status=$?
  set -e

  if [[ "$gate_status" -eq 2 ]]; then
    set +e
    "$request_script" --repo "$repo" --pr "$pr"
    request_status=$?
    set -e
    if [[ "$request_status" -ne 0 ]]; then
      echo "::warning::Unable to request Copilot review for PR #$pr (exit $request_status); Copilot may not be enabled for this repository. Skipping auto-merge."
      exit 0
    fi
    echo "Waiting for Copilot to review PR #$pr; auto-merge will be retried on the next workflow run."
    exit 0
  fi
  if [[ "$gate_status" -ne 0 ]]; then
    echo "Copilot review requirements not met for PR #$pr; skipping auto-merge."
    exit 0
  fi
fi

set +e
"$state_gate_script" \
  --repo "$repo" \
  --pr "$pr" \
  --workflow "$required_workflow" \
  --head "$expected_head"
state_gate_status=$?
set -e

if [[ "$state_gate_status" -ne 0 ]]; then
  echo "Pull request state or workflow requirements not met for PR #$pr; skipping auto-merge."
  exit 0
fi

"$approval_script" --repo "$repo" --pr "$pr" --head "$expected_head"

# Let GitHub evaluate the App's configured bypass instead of rejecting a
# BLOCKED merge state in the CLI preflight. This grants no server permissions.
echo "Merging PR #$pr at $expected_head (${merge_method})"
gh pr merge "$pr" \
  --repo "$repo" \
  "--${merge_method}" \
  --admin \
  --match-head-commit "$expected_head"
