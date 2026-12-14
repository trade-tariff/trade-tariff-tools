#!/usr/bin/env bats

load test_helper

workflow="$repo_root/.github/workflows/auto-merge-low-risk.yml"

job_value() {
  ruby -ryaml -e '
    job = YAML.load_file(ARGV[0]).fetch("jobs").fetch("auto-merge")
    value = ARGV[1].split(".").reduce(job) { |node, key| node.is_a?(Array) ? node.find { |step| step["id"] == key || step["name"] == key } : node.fetch(key) }
    puts value
  ' "$workflow" "$1"
}

@test "the environment input is optional and empty by default" {
  run ruby -ryaml -e '
    input = YAML.load_file(ARGV[0]).fetch(true).fetch("workflow_call").fetch("inputs").fetch("environment")
    abort "environment must be optional" if input.fetch("required")
    abort "environment must default to empty" unless input.fetch("default") == ""
  ' "$workflow"
  [ "$status" -eq 0 ]
}

@test "the job runs in the environment input" {
  run job_value environment
  [ "$status" -eq 0 ]
  [ "$output" = '${{ inputs.environment }}' ]
}

@test "with an environment, only the environment secret counts as configured" {
  run job_value env.PR_BOT_APP_CONFIGURED
  [ "$status" -eq 0 ]
  assert_contains "$output" "inputs.environment != '' && secrets.TRADE_TARIFF_PR_BOT_GITHUB_APP_PRIVATE_KEY != ''"
  assert_contains "$output" "inputs.environment == '' && secrets['pr-bot-app-private-key'] != ''"
}

@test "the token uses the environment secret when the environment is set" {
  run job_value "steps.app-token.with.private-key"
  [ "$status" -eq 0 ]
  [ "$output" = "\${{ inputs.environment != '' && secrets.TRADE_TARIFF_PR_BOT_GITHUB_APP_PRIVATE_KEY || secrets['pr-bot-app-private-key'] }}" ]
}

@test "draft pull_request_target events are skipped" {
  run job_value if
  [ "$status" -eq 0 ]
  assert_contains "$output" "github.event_name != 'pull_request_target'"
}
