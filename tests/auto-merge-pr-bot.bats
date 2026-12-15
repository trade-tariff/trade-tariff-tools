#!/usr/bin/env bats

load test_helper

setup() {
  tmpdir="$(mktemp -d)"
  setup_stub_path
  script="$repo_root/.github/actions/auto-merge-pr-bot/find-pull-request.sh"
  action="$repo_root/.github/actions/auto-merge-pr-bot/action.yml"
  export GITHUB_OUTPUT="$tmpdir/output"
  export GH_ARGS="$tmpdir/gh-args"
  export REPOSITORY=trade-tariff/example
  export GH_PULLS_JSON='[{"number":42,"headRefOid":"abc123","headRepository":{"name":"example"},"headRepositoryOwner":{"login":"trade-tariff"}}]'

  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$GH_ARGS"
[[ -n "${GH_FAIL:-}" ]] && exit 1
printf '%s\n' "$GH_PULLS_JSON"
STUB
  chmod +x "$stub_bin/gh"
}

teardown() {
  rm -rf "$tmpdir"
}

step_value() {
  ruby -ryaml -e '
    steps = YAML.load_file(ARGV[0]).fetch("runs").fetch("steps")
    step = steps.find { |s| s["id"] == ARGV[1] || s["name"] == ARGV[1] } or abort "no step #{ARGV[1]}"
    puts ARGV[2].split(".").reduce(step) { |node, key| node.fetch(key) }
  ' "$action" "$1" "$2"
}

@test "pull_request_target uses the event pull request number" {
  run env EVENT_NAME=pull_request_target PR_NUMBER=7 "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=7" ]
  [ ! -e "$GH_ARGS" ]
}

@test "a successful workflow_run finds the open pull request of the run head" {
  run env EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH='feature/$(echo INJECTED)' HEAD_SHA=abc123 HEAD_REPOSITORY=trade-tariff/example "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=42" ]
  [ "$(cat "$GH_ARGS")" = "$(printf '%s\n' pr list --repo trade-tariff/example --head 'feature/$(echo INJECTED)' --state open --json number,headRefOid,headRepository,headRepositoryOwner)" ]
}

@test "a fork pull request with the same branch name does not match" {
  export GH_PULLS_JSON='[{"number":7,"headRefOid":"abc123","headRepository":{"name":"example"},"headRepositoryOwner":{"login":"someone"}},{"number":42,"headRefOid":"abc123","headRepository":{"name":"example"},"headRepositoryOwner":{"login":"trade-tariff"}}]'
  run env EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH=feature HEAD_SHA=abc123 HEAD_REPOSITORY=trade-tariff/example "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=42" ]
}

@test "a pull request with a different head commit does not match" {
  run env EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH=feature HEAD_SHA=def456 HEAD_REPOSITORY=trade-tariff/example "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]
}

@test "more than one matching pull request skips the event" {
  export GH_PULLS_JSON='[{"number":7,"headRefOid":"abc123","headRepository":{"name":"example"},"headRepositoryOwner":{"login":"trade-tariff"}},{"number":42,"headRefOid":"abc123","headRepository":{"name":"example"},"headRepositoryOwner":{"login":"trade-tariff"}}]'
  run env EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH=feature HEAD_SHA=abc123 HEAD_REPOSITORY=trade-tariff/example "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]
  assert_contains "$output" "More than one open pull request matches"
}

@test "a workflow_run without the head commit or repository skips the lookup" {
  run env EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH=feature HEAD_REPOSITORY=trade-tariff/example "$script"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]

  : > "$GITHUB_OUTPUT"
  run env EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH=feature HEAD_SHA=abc123 "$script"
  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]
  [ ! -e "$GH_ARGS" ]
}

@test "an unsuccessful workflow_run skips the lookup" {
  run env EVENT_NAME=workflow_run RUN_CONCLUSION=failure HEAD_BRANCH=feature HEAD_SHA=abc123 HEAD_REPOSITORY=trade-tariff/example "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]
  [ ! -e "$GH_ARGS" ]
}

@test "a workflow_run without an open pull request gives an empty number" {
  GH_PULLS_JSON='[]' run env EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH=feature HEAD_SHA=abc123 HEAD_REPOSITORY=trade-tariff/example "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]
}

@test "a failed pull request lookup gives an empty number" {
  run env GH_FAIL=1 EVENT_NAME=workflow_run RUN_CONCLUSION=success HEAD_BRANCH=feature HEAD_SHA=abc123 HEAD_REPOSITORY=trade-tariff/example "$script"

  [ "$status" -eq 0 ]
  [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]
}

@test "the action passes the run head commit and repository to the script" {
  [ "$(step_value pr env.HEAD_SHA)" = '${{ github.event.workflow_run.head_sha }}' ]
  [ "$(step_value pr env.HEAD_REPOSITORY)" = '${{ github.event.workflow_run.head_repository.full_name }}' ]
}

@test "pull_request and pull_request_review events give an empty number" {
  for event in pull_request pull_request_review; do
    : > "$GITHUB_OUTPUT"
    run env EVENT_NAME="$event" PR_NUMBER=7 "$script"

    [ "$status" -eq 0 ]
    [ "$(cat "$GITHUB_OUTPUT")" = "number=" ]
  done
}

@test "requires GITHUB_OUTPUT, EVENT_NAME and REPOSITORY" {
  for name in GITHUB_OUTPUT EVENT_NAME REPOSITORY; do
    run env EVENT_NAME=pull_request_target "$name=" "$script"

    [ "$status" -eq 2 ]
    assert_contains "$output" "Missing required environment variable: $name"
  done
}

@test "help describes the script" {
  run "$script" --help

  [ "$status" -eq 0 ]
  assert_contains "$output" "Usage: find-pull-request.sh"
}

@test "the action skips Dependabot events other than workflow_run and draft pull requests" {
  run step_value event run
  [ "$status" -eq 0 ]
  assert_contains "$output" '"$EVENT_NAME" != "workflow_run" && "$ACTOR" == "dependabot[bot]"'
  assert_contains "$output" '"$EVENT_NAME" == "pull_request_target" && "$DRAFT" == "true"'
}

@test "the action fails when the key or client ID is empty" {
  run step_value "Fail fast when the key or client ID is empty" if
  [ "$status" -eq 0 ]
  [ "$output" = "steps.event.outputs.skip != 'true' && (inputs.private-key == '' || inputs.client-id == '')" ]
}

@test "the action mints a token from its inputs with the auto-merge permissions" {
  [ "$(step_value app-token with.client-id)" = '${{ inputs.client-id }}' ]
  [ "$(step_value app-token with.private-key)" = '${{ inputs.private-key }}' ]
  [ "$(step_value app-token with.permission-actions)" = read ]
  [ "$(step_value app-token with.permission-checks)" = read ]
  [ "$(step_value app-token with.permission-contents)" = write ]
  [ "$(step_value app-token with.permission-pull-requests)" = write ]

  run grep -E '^ +repositories:' "$action"
  [ "$status" -ne 0 ]
}

@test "the action passes only the App token to auto-merge-low-risk" {
  [ "$(step_value "Auto-merge when requirements are met" uses)" = "trade-tariff/trade-tariff-tools/.github/actions/auto-merge-low-risk@main" ]
  [ "$(step_value "Auto-merge when requirements are met" with.github-app-token)" = '${{ steps.app-token.outputs.token }}' ]

  run grep -E 'github\.token|secrets\.' "$action"
  [ "$status" -ne 0 ]
}
