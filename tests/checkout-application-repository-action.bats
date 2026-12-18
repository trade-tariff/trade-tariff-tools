#!/usr/bin/env bats

load test_helper

setup() {
  action="$repo_root/.github/actions/checkout-application-repository/action.yml"
  workflows="$repo_root/.github/workflows"
  new_action='trade-tariff/trade-tariff-tools/.github/actions/checkout-application-repository@main'
}

@test "the token is minted only with app credentials and only for another repo" {
  run grep -Fx "      if: \${{ inputs.client-id != '' && inputs.private-key != '' && inputs.repository != github.repository }}" "$action"
  [ "$status" -eq 0 ]
}

@test "the token can only read the one repo that is checked out" {
  run grep -Fx '        owner: ${{ steps.target.outputs.owner }}' "$action"
  [ "$status" -eq 0 ]
  run grep -Fx '        repositories: ${{ steps.target.outputs.name }}' "$action"
  [ "$status" -eq 0 ]
  run grep -Fx '        permission-contents: read' "$action"
  [ "$status" -eq 0 ]

  # No other permission may be requested.
  run grep -E '^[[:space:]]+permission-' "$action"
  [ "$output" = '        permission-contents: read' ]
}

@test "checkout uses the app token when there is one and the default token otherwise" {
  run grep -Fx '        token: ${{ steps.token.outputs.token || github.token }}' "$action"
  [ "$status" -eq 0 ]
}

@test "the optional inputs default to a plain checkout of the repo" {
  local input
  for input in ref client-id private-key; do
    run grep -Fx -A 3 "  ${input}:" "$action"
    assert_contains "$output" '    required: false'
    assert_contains "$output" "    default: ''"
  done
  run grep -c -E '^  app-id:' "$action"
  [ "$output" -eq 0 ]
  run grep -Fx -A 3 '  fetch-depth:' "$action"
  assert_contains "$output" "    default: '1'"
}

@test "the repository is split into owner and name" {
  local script outputs
  script="$(mktemp)"
  outputs="$(mktemp)"

  awk '/^      run: \|/ {found=1; next} found && /^        / {sub(/^        /, ""); print; next} found {exit}' "$action" > "$script"
  [ -s "$script" ]

  REPOSITORY=trade-tariff/trade-tariff-backend GITHUB_OUTPUT="$outputs" bash "$script"
  [ "$(cat "$outputs")" = "$(printf 'owner=trade-tariff\nname=trade-tariff-backend')" ]

  rm -f "$script" "$outputs"
}

@test "deploy-ecs, deploy-ecs-v2 and destroy-ecs never use the default token for an app repo" {
  local name file
  for name in deploy-ecs deploy-ecs-v2 destroy-ecs; do
    file="$workflows/$name.yml"
    run awk '/uses: "?actions\/checkout@/ {getline a; getline b; getline c; if ((b c) ~ /actual_repo|checkout-repo/) print}' "$file"
    [ -z "$output" ] || fail "$name still checks out an app repo with the default token"
  done
}

@test "every app repo checkout gets the client ID input and the key secret" {
  local name file
  for name in deploy-ecs deploy-ecs-v2; do
    file="$workflows/$name.yml"
    # Six app repo checkouts.
    run grep -c -F "$new_action" "$file"
    [ "$output" -eq 6 ]
    # Count only the client-id inputs of the checkout action steps, not the
    # one that goes to the Terraform modules action.
    run awk -v action="$new_action" 'index($0, action) {n = 6; next} n > 0 {n--; if ($0 ~ /client-id: .*inputs\.app-client-id/) c++} END {print c + 0}' "$file"
    [ "$output" -eq 6 ]
    # One more for the PR lookup token in the notify job.
    run grep -c -E '^[[:space:]]+private-key: .*secrets\.checkout-app-private-key' "$file"
    [ "$output" -eq 7 ]
  done

  file="$workflows/destroy-ecs.yml"
  run grep -c -F "$new_action" "$file"
  [ "$output" -eq 1 ]
  run awk -v action="$new_action" 'index($0, action) {n = 6; next} n > 0 {n--; if ($0 ~ /client-id: .*inputs\.app-client-id/) c++} END {print c + 0}' "$file"
  [ "$output" -eq 1 ]
  run grep -c -F 'secrets.checkout-app-private-key' "$file"
  [ "$output" -eq 1 ]
}

@test "the notify job gets the tools scripts without a token, so it works when tools is internal" {
  local name file
  for name in deploy-ecs deploy-ecs-v2; do
    file="$workflows/$name.yml"
    run grep -c 'actions/checkout@' "$file"
    [ "$output" -eq 0 ]
    run grep -c -E '^[[:space:]]+path: "?\.trade-tariff-tools"?$' "$file"
    [ "$output" -eq 0 ]
    run grep -c -F 'trade-tariff/trade-tariff-tools/.github/actions/copy-deploy-scripts@main' "$file"
    [ "$output" -eq 1 ]
  done
}

@test "every App client ID in the shared workflows can come from the caller" {
  local name file
  for name in deploy-ecs deploy-ecs-v2 deploy-multi-ecs deploy-multi-ecs-v2 destroy-ecs e2e-tests e2e-tests-v2; do
    file="$workflows/$name.yml"
    run grep -Fx -A 3 '      app-client-id:' "$file"
    assert_contains "$output" 'required: false'
    # No fallback to the trade-tariff-pr-bot App: its key is only in the
    # pr-bot environment, which deploys do not use.
    run grep -E 'PR_BOT|trade-tariff-pr-bot' "$file"
    [ "$status" -ne 0 ] || fail "$name still refers to trade-tariff-pr-bot: $output"
  done
}

@test "the multi-app and deploy workflows forward app-client-id to the workflows they call" {
  local name file
  for name in deploy-ecs deploy-ecs-v2 deploy-multi-ecs deploy-multi-ecs-v2; do
    file="$workflows/$name.yml"
    run grep -c -E '^      app-client-id: "?\$\{\{ inputs\.app-client-id \}\}"?$' "$file"
    [ "$output" -ge 1 ] || fail "$name does not forward app-client-id"
  done
}

@test "the workflows declare the checkout secrets as optional" {
  local name file
  for name in deploy-ecs deploy-ecs-v2 destroy-ecs deploy-multi-ecs deploy-multi-ecs-v2; do
    file="$workflows/$name.yml"
    run grep -Fx -A 2 '      checkout-app-private-key:' "$file"
    assert_contains "$output" 'required: false'
  done
}

@test "the multi-app workflows forward both key secrets to the deploy workflow" {
  local name file secret
  for name in deploy-multi-ecs deploy-multi-ecs-v2; do
    file="$workflows/$name.yml"
    for secret in modules-app-private-key checkout-app-private-key; do
      run grep -E "^      ${secret}: \"?\\\$\{\{ secrets\.${secret} \}\}\"?$" "$file"
      [ "$status" -eq 0 ] || fail "$name does not forward $secret"
    done
  done
}

@test "a private key without a client ID fails before the token step" {
  run grep -Fx "      if: \${{ inputs.client-id == '' && inputs.private-key != '' && inputs.repository != github.repository }}" "$action"
  [ "$status" -eq 0 ]
  run grep -F '::error::A private key was given but the client ID is empty.' "$action"
  [ "$status" -eq 0 ]
}

@test "the shared workflows no longer accept the app ID secrets" {
  local name
  for name in deploy-ecs deploy-ecs-v2 deploy-multi-ecs deploy-multi-ecs-v2 destroy-ecs e2e-tests e2e-tests-v2; do
    run grep -c -E '(checkout|modules)-app-id' "$workflows/$name.yml"
    [ "$output" -eq 0 ] || fail "$name still names an app ID secret"
  done
}

@test "the token actions explain a failed token request" {
  local action
  for action in checkout-application-repository setup-private-terraform-modules; do
    run grep -F "if: \${{ failure() && steps.token.outcome == 'failure' }}" "$repo_root/.github/actions/$action/action.yml"
    [ "$status" -eq 0 ] || fail "$action does not explain a failed token request"
    run grep -F 'must belong to the same GitHub App' "$repo_root/.github/actions/$action/action.yml"
    [ "$status" -eq 0 ] || fail "$action does not name the cause"
  done
}
