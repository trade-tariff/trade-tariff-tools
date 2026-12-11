#!/usr/bin/env bats

load test_helper

setup() {
  tmpdir="$(mktemp -d)"
  setup_stub_path
  export GITHUB_OUTPUT="$tmpdir/github_output"
  touch "$GITHUB_OUTPUT"
}

teardown() {
  rm -rf "$tmpdir"
}

make_gh_stub() {
  local response="$1"
  cat > "$stub_bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' '${response}'
STUB
  chmod +x "$stub_bin/gh"
}

run_script() {
  run env \
    DEPLOY_SHA="${DEPLOY_SHA:-abc1234}" \
    PR_NUMBER="${PR_NUMBER:-}" \
    REPO="trade-tariff/example" \
    SHA="${SHA:-abc1234}" \
    TRIGGER_SHA="${TRIGGER_SHA:-}" \
    ENVIRONMENT="production" \
    RESULT="success" \
    SUMMARY="${SUMMARY:-}" \
    GITHUB_OUTPUT="$GITHUB_OUTPUT" \
    "$repo_root/scripts/deploy-pr-info.sh"
}

@test "outputs a plain fallback message when the API returns no PR" {
  make_gh_stub ""

  run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "Deploy to production success"
}

@test "uses the supplied deployment summary" {
  make_gh_stub ""

  SUMMARY="Deploy to staging failed during build" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "Deploy to staging failed during build"
}

@test "uses an explicit pull request number when the triggering event provides one" {
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "api" && "$2" == "repos/trade-tariff/example/pulls/123" ]]; then
  printf '%s\n' '{"number":123,"title":"Triggered PR","html_url":"https://github.com/trade-tariff/example/pull/123","labels":[]}'
fi
STUB
  chmod +x "$stub_bin/gh"

  PR_NUMBER="123" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "#123 — Triggered PR"
}

@test "uses the trigger commit title before the deployed app commit" {
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" != "api" ]]; then
  exit 1
fi

case "$2" in
  repos/trade-tariff/example/commits/trigger-sha)
    printf '%s\n' 'Merge pull request #456 from trade-tariff/HMRC-456-real-change'
    ;;
  repos/trade-tariff/example/pulls/456)
    printf '%s\n' '{"number":456,"title":"Real triggering PR","html_url":"https://github.com/trade-tariff/example/pull/456","labels":[]}'
    ;;
  repos/trade-tariff/example/commits/deploy-sha)
    printf '%s\n' 'Merge pull request #232 from trade-tariff/dependabot/faraday'
    ;;
  repos/trade-tariff/example/pulls/232)
    printf '%s\n' '{"number":232,"title":"Bump faraday from 2.14.2 to 2.14.3","html_url":"https://github.com/trade-tariff/example/pull/232","labels":[]}'
    ;;
esac
STUB
  chmod +x "$stub_bin/gh"

  TRIGGER_SHA="trigger-sha" DEPLOY_SHA="deploy-sha" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "#456 — Real triggering PR"
  assert_not_contains "$output_content" "#232"
}

@test "parses merge commit titles to fetch the pull request by number" {
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" != "api" ]]; then
  exit 1
fi

case "$2" in
  repos/trade-tariff/example/commits/merge-sha)
    printf '%s\n' 'Merge pull request #232 from trade-tariff/dependabot/faraday'
    ;;
  repos/trade-tariff/example/pulls/232)
    printf '%s\n' '{"number":232,"title":"Bump faraday from 2.14.2 to 2.14.3","html_url":"https://github.com/trade-tariff/example/pull/232","labels":[{"name":"low-risk"}]}'
    ;;
esac
STUB
  chmod +x "$stub_bin/gh"

  SHA="merge-sha" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "#232 — Bump faraday from 2.14.2 to 2.14.3"
  assert_contains "$output_content" "Risk: :large_green_circle: low-risk"
}

@test "parses squash merge commit titles to fetch the pull request by number" {
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" != "api" ]]; then
  exit 1
fi

case "$2" in
  repos/trade-tariff/example/commits/squash-sha)
    printf '%s\n' 'Add new deployment signal (#789)'
    ;;
  repos/trade-tariff/example/pulls/789)
    printf '%s\n' '{"number":789,"title":"Add new deployment signal","html_url":"https://github.com/trade-tariff/example/pull/789","labels":[]}'
    ;;
esac
STUB
  chmod +x "$stub_bin/gh"

  SHA="squash-sha" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "#789 — Add new deployment signal"
}

@test "falls back to the associated pull request endpoint for non-merge commits" {
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" != "api" ]]; then
  exit 1
fi

case "$2" in
  repos/trade-tariff/example/commits/head-sha)
    printf '%s\n' 'Feature branch commit'
    ;;
  repos/trade-tariff/example/commits/head-sha/pulls)
    printf '%s\n' '{"number":321,"title":"Associated branch PR","html_url":"https://github.com/trade-tariff/example/pull/321","labels":[]}'
    ;;
esac
STUB
  chmod +x "$stub_bin/gh"

  SHA="head-sha" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "#321 — Associated branch PR"
}

@test "outputs PR title and link when a PR is found" {
  make_gh_stub '{"number":99,"title":"My great change","html_url":"https://github.com/trade-tariff/example/pull/99","labels":[]}'

  run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "#99 — My great change"
  assert_contains "$output_content" "https://github.com/trade-tariff/example/pull/99"
}

@test "omits the risk line when the PR has no risk label" {
  make_gh_stub '{"number":99,"title":"My great change","html_url":"https://github.com/trade-tariff/example/pull/99","labels":[{"name":"bug"}]}'

  run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_not_contains "$output_content" "Risk:"
}

@test "includes a green circle for low-risk PRs" {
  make_gh_stub '{"number":1,"title":"Tiny fix","html_url":"https://github.com/trade-tariff/example/pull/1","labels":[{"name":"low-risk"}]}'

  run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" ":large_green_circle:"
  assert_contains "$output_content" "low-risk"
}

@test "includes a yellow circle for medium-risk PRs" {
  make_gh_stub '{"number":2,"title":"Bigger change","html_url":"https://github.com/trade-tariff/example/pull/2","labels":[{"name":"medium-risk"}]}'

  run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" ":large_yellow_circle:"
  assert_contains "$output_content" "medium-risk"
}

@test "includes a red circle for high-risk PRs" {
  make_gh_stub '{"number":3,"title":"Dangerous change","html_url":"https://github.com/trade-tariff/example/pull/3","labels":[{"name":"high-risk"}]}'

  run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" ":red_circle:"
  assert_contains "$output_content" "high-risk"
}

@test "deploy-ecs pr-info step has continue-on-error set" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "continue-on-error: true" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs pr-info step runs the shared script" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "run: .trade-tariff-tools/scripts/deploy-pr-info.sh" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs derives notification results with the shared script" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "BUILD_RESULT: \${{ needs.configure.result == 'failure' && 'failure' || needs.build.result }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F ".trade-tariff-tools/scripts/deploy-result.sh" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "SUMMARY: \${{ steps.result.outputs.summary }}" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs checks out the reusable workflow source for the shared pr-info script" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "JOB_CONTEXT: \${{ toJson(job) }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "repository: \${{ steps.workflow-source.outputs.repository }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "ref: \${{ steps.workflow-source.outputs.sha }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "path: .trade-tariff-tools" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs sends caller repository and triggering sha to pr-info" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "REPO: \${{ github.repository }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "TRIGGER_SHA: \${{ github.event.workflow_run.head_sha || github.event.pull_request.merge_commit_sha || github.event.pull_request.head.sha || github.sha }}" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs checks out the workflow_run head sha when production follows staging" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "ACTUAL_REF=\"\${{ github.event.workflow_run.head_sha || github.event.pull_request.head.sha || github.sha }}\"" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs slack-notify message falls back when pr-info produces no output" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "steps.pr-info.outputs.message ||" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs preserves multiline notification messages in step output" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "BASE: \${{ steps.pr-info.outputs.message ||" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "ROLLBACK: \${{ steps.result.outputs.rollback_message }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "echo 'message<<NOTIFY_EOF'" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "printf '%s\\n' \"\$message\"" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "echo 'NOTIFY_EOF'" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs superseded step runs the shared script with its environment" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "run: .trade-tariff-tools/scripts/deploy-run-superseded.sh" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "GH_TOKEN: \${{ github.token }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "RESULT: \${{ steps.result.outputs.result }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "RUN_NUMBER: \${{ github.run_number }}" "$workflow"
  [ "$status" -eq 0 ]

  run grep -F "WORKFLOW_REF: \${{ github.workflow_ref }}" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs does not notify for a superseded run" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F -A1 "uses: trade-tariff/trade-tariff-tools/.github/actions/slack-notify@main" "$workflow"
  [ "$status" -eq 0 ]
  assert_contains "$output" "if: steps.superseded.outputs.superseded != 'true'"
}

@test "deploy-ecs chooses a deployment channel when configure sets none" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -F "channel: \${{ needs.configure.outputs.slack_channel || (inputs.environment == 'production' && 'production-deployments' || 'deployments') }}" "$workflow"
  [ "$status" -eq 0 ]
}

@test "deploy-ecs does not request actions permission that callers do not grant" {
  workflow="$repo_root/.github/workflows/deploy-ecs.yml"

  run grep -E "^[[:space:]]+actions:[[:space:]]+(read|write)" "$workflow"
  [ "$status" -eq 1 ]
}

@test "outputs only the fallback message when the API call fails with an error body" {
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' '{"message":"Resource not accessible by integration","status":"403"}'
exit 1
STUB
  chmod +x "$stub_bin/gh"

  PR_NUMBER="123" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "Deploy to production success"
  assert_not_contains "$output_content" "#"
  assert_not_contains "$output_content" "Resource not accessible"
}

@test "outputs the pull request without a risk line when the pull request has no labels" {
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "api" && "$2" == "repos/trade-tariff/example/pulls/123" ]]; then
  printf '%s\n' '{"number":123,"title":"Unlabelled PR","html_url":"https://github.com/trade-tariff/example/pull/123"}'
fi
STUB
  chmod +x "$stub_bin/gh"

  PR_NUMBER="123" run_script

  [ "$status" -eq 0 ]
  output_content="$(cat "$GITHUB_OUTPUT")"
  assert_contains "$output_content" "<https://github.com/trade-tariff/example/pull/123|#123 — Unlabelled PR>"
  assert_not_contains "$output_content" "Risk:"
}

@test "deploy workflows report a configure failure as a build failure" {
  for workflow in deploy-ecs.yml deploy-ecs-v2.yml; do
    run ruby -ryaml -e '
      steps = YAML.load_file(ARGV.fetch(0)).fetch("jobs").fetch("notify").fetch("steps")
      result = steps.find { |s| s["id"] == "result" }
      expected = "${{ needs.configure.result == #{39.chr}failure#{39.chr} && #{39.chr}failure#{39.chr} || needs.build.result }}"
      abort "BUILD_RESULT must include the configure result" unless result.dig("env", "BUILD_RESULT") == expected
    ' "$repo_root/.github/workflows/$workflow"

    [ "$status" -eq 0 ] || fail "$output"
  done

  for script in deploy-result.sh deploy-result-v2.sh; do
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output-$script"
    run env BUILD_RESULT=failure DEPLOY_RESULT=skipped TARIFF_TEST_RESULT=skipped FPO_TEST_RESULT=skipped E2E_TEST_RESULT=skipped \
      TEST_FLAVOUR=tariff TEST_PROJECTS="" ENVIRONMENT=development "$repo_root/scripts/$script"

    [ "$status" -eq 0 ] || fail "$output"
    assert_contains "$(cat "$GITHUB_OUTPUT")" "Deploy to development failed during build"
  done
}

@test "deploy workflows skip the PR token step without the app key" {
  for workflow in deploy-ecs.yml deploy-ecs-v2.yml; do
    run ruby -ryaml -e '
      notify = YAML.load_file(ARGV.fetch(0)).fetch("jobs").fetch("notify")
      flag = "${{ secrets.checkout-app-private-key != #{39.chr}#{39.chr} }}"
      abort "notify must set HAS_CHECKOUT_APP_KEY from the secret" unless notify.dig("env", "HAS_CHECKOUT_APP_KEY") == flag
      step = notify.fetch("steps").find { |s| s["id"] == "pr-token" }
      condition = step.fetch("if", "").delete_prefix("${{ ").delete_suffix(" }}")
      abort "pr-token must run only with the pr-bot key" unless condition == "env.HAS_CHECKOUT_APP_KEY == #{39.chr}true#{39.chr} && inputs.app-client-id == #{39.chr}#{39.chr}"
      abort "pr-token must stay optional" unless step["continue-on-error"] == true
      pr_info = notify.fetch("steps").find { |s| s["id"] == "pr-info" }
      abort "pr-info must fall back to github.token" unless pr_info.dig("env", "GH_TOKEN") == "${{ steps.pr-token.outputs.token || github.token }}"
    ' "$repo_root/.github/workflows/$workflow"

    [ "$status" -eq 0 ] || fail "$output"
  done
}
