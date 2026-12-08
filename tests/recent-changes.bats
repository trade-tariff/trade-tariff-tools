#!/usr/bin/env bats

load test_helper

setup() {
  tmpdir="$(mktemp -d)"
  setup_stub_path

  STUB="$tmpdir/stub"
  mkdir -p "$STUB/gh" "$STUB/aws/deployments" "$STUB/aws/cloudtrail"
  : > "$STUB/gh-calls.txt"
  : > "$STUB/aws-calls.txt"
  export STUB

  # Fake gh. "gh api <path>" prints $STUB/gh/repos.json for the organisation
  # and $STUB/gh/<repo>/<workflow file>.json for workflow runs. A missing
  # runs file acts as a repository with no such workflow (HTTP 404). A file
  # named <workflow file>.error acts as any other API error.
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

if [[ "$1 $2" == "auth status" ]]; then
  exit "${GH_AUTH_EXIT:-0}"
fi
[[ "$1 $2" == 'api --method=GET' ]] || { echo 'unexpected gh call' >&2; exit 1; }

path=""
slurp=""
for arg in "${@:2}"; do
  [[ "$arg" == "--slurp" ]] && slurp=1
  [[ "$arg" == --* ]] || path="$arg"
done
printf '%s\n' "$path" >> "$STUB/gh-calls.txt"

if [[ "$path" == orgs/* ]]; then
  [[ ! -f "$STUB/gh/repos.error" ]] || { echo 'discovery denied' >&2; exit 1; }
  if [[ -n "$slurp" ]]; then printf '['; cat "$STUB/gh/repos.json"; printf ']'; else cat "$STUB/gh/repos.json"; fi
  exit 0
fi

# repos/trade-tariff/<repo>/actions/workflows?per_page=100
if [[ "$path" == */actions/workflows\?* ]]; then
  IFS=/ read -r _ _ repo _ _ <<< "$path"
  if [[ -f "$STUB/gh/$repo/workflows.denied" ]]; then
    echo 'gh: Not Found (HTTP 404)' >&2
    exit 1
  fi
  shopt -s nullglob
  files=("$STUB/gh/$repo/"*.yml.json "$STUB/gh/$repo/"*.yml.listed)
  printf '[{"total_count":%s,"workflows":[' "${#files[@]}"
  sep=''
  for fixture in "${files[@]}"; do
    name="${fixture##*/}"
    printf '%s{"path":".github/workflows/%s"}' "$sep" "${name%.*}"
    sep=,
  done
  printf ']}]'
  exit 0
fi

# repos/trade-tariff/<repo>/actions/workflows/<file>/runs?...
IFS=/ read -r _ _ repo _ _ file _ <<< "$path"
if [[ -f "$STUB/gh/$repo/$file.error" ]]; then
  echo "gh: Server Error (HTTP 500)" >&2
  exit 1
fi
if [[ ! -f "$STUB/gh/$repo/$file.json" ]]; then
  echo "gh: Not Found (HTTP 404)" >&2
  exit 1
fi
if [[ -n "$slurp" ]]; then
  printf '['; cat "$STUB/gh/$repo/$file.json"; printf ']'
else
  cat "$STUB/gh/$repo/$file.json"
  if [[ -f "$STUB/gh/$repo/$file.page-2.json" ]]; then
    cat "$STUB/gh/$repo/$file.page-2.json"
  fi
  if [[ -f "$STUB/gh/$repo/$file.next-hang" ]]; then
    printf '\n{"workflow_runs":['
    exec /bin/sleep 60
  fi
fi
STUB
  chmod +x "$stub_bin/gh"

  # Fake aws. It records each call and prints the fixture for the operation.
  # STUB_AWS_ACCOUNT is the account of the session. If it is empty, the
  # credentials act as expired.
  cat > "$stub_bin/aws" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" >> "$STUB/aws-calls.txt"

value_of() {
  local name="$1"
  shift
  while [[ "$#" -gt 0 ]]; do
    if [[ "$1" == "$name" ]]; then
      printf '%s' "$2"
      return
    fi
    shift
  done
}

fixture() {
  if [[ -f "$1" ]]; then cat "$1"; else printf '%s' "$2"; fi
}

# A file named <service>-<operation>.error makes the call fail. Like the real
# AWS CLI, the error output starts with an empty line.
if [[ -f "$STUB/aws/$1-$2.error" ]]; then
  printf '\n%s\n' "$(cat "$STUB/aws/$1-$2.error")" >&2
  exit 254
fi

case "$1 $2" in
  "sts get-caller-identity")
    if [[ -z "${STUB_AWS_ACCOUNT:-}" ]]; then
      printf '\n%s\n' "An error occurred (ExpiredToken): The security token included in the request is expired" >&2
      exit 255
    fi
    echo "$STUB_AWS_ACCOUNT"
    ;;
  "ecs list-services")
    fixture "$STUB/aws/services.json" '{"serviceArns":[]}'
    ;;
  "ecs list-service-deployments")
    # The page for --next-token TOKEN is deployments/<service>.TOKEN.json.
    # If there is no such file, the first page shows again.
    service="$(value_of --service "$@")"
    token="$(value_of --next-token "$@")"
    if [[ -n "$token" && -f "$STUB/aws/deployments/${service##*/}.$token.json" ]]; then
      cat "$STUB/aws/deployments/${service##*/}.$token.json"
    else
      fixture "$STUB/aws/deployments/${service##*/}.json" '{"serviceDeployments":[]}'
    fi
    ;;
  "ecs describe-service-deployments")
    fixture "$STUB/aws/deployment-details.json" '{"serviceDeployments":[]}'
    ;;
  "ecs describe-service-revisions")
    # Like AWS, reject revisions of more than one service. The service is the
    # part of the ARN before the last "/".
    services="$(for arg in "${@:3}"; do if [[ "$arg" == arn:* ]]; then dirname "$arg"; fi; done | sort -u | wc -l)"
    if [[ "$services" -gt 1 ]]; then
      printf '\n%s\n' "An error occurred (InvalidParameterException): All requested service revisions must be for a single service" >&2
      exit 254
    fi
    fixture "$STUB/aws/revisions.json" '{"serviceRevisions":[]}'
    ;;
  "cloudtrail lookup-events")
    # The fixture is cloudtrail/<region>-<event name>.json. A file named
    # cloudtrail/<region>-<event name>.error makes this lookup fail.
    name="$(value_of --lookup-attributes "$@")"
    lookup="$STUB/aws/cloudtrail/$(value_of --region "$@")-${name##*AttributeValue=}"
    if [[ -f "$lookup.hang" ]]; then
      /bin/sleep 60 &
      wait "$!"
    fi
    if [[ -f "$lookup.error" ]]; then
      printf '\n%s\n' "$(cat "$lookup.error")" >&2
      exit 254
    fi
    fixture "$lookup.json" '{"Events":[]}'
    ;;
  *)
    echo "unexpected aws call: $*" >&2
    exit 1
    ;;
esac
STUB
  chmod +x "$stub_bin/aws"

  printf '%s' '[{"name":"trade-tariff-backend","archived":false},{"name":"trade-tariff-frontend","archived":false},{"name":"old-repo","archived":true}]' \
    > "$STUB/gh/repos.json"

  # Fake date. The command and the tests read the same "now", so a test does
  # not fail when the second changes between them.
  FAKE_NOW="$(date -u +%s)"
  export FAKE_NOW
  cat > "$stub_bin/date" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == "-u +%s" ]]; then
  echo "$FAKE_NOW"
else
  exec /bin/date "$@"
fi
STUB
  chmod +x "$stub_bin/date"

  export STUB_AWS_ACCOUNT=""
  export GH_AUTH_EXIT=0
  base="$FAKE_NOW"
}

teardown() {
  rm -rf "$tmpdir"
}

# A UTC timestamp in GitHub format, a number of minutes ago.
iso_ago() {
  jq -nr --argjson t "$((base - $1 * 60))" '$t | todate'
}

# The same moment in AWS CLI format, with a fraction and a +01:00 offset.
aws_ago() {
  jq -nr --argjson t "$((base - $1 * 60 + 3600))" '$t | strftime("%Y-%m-%dT%H:%M:%S.123000+01:00")'
}

# How the table shows a time a number of minutes ago.
shown_ago() {
  jq -nr --argjson t "$((base - $1 * 60))" '$t | strftime("%Y-%m-%d %H:%M")'
}

# A completed run. It started a number of minutes ago and took one minute.
# A re-run passes the minutes since the first attempt was created, and the
# attempt number.
github_run() {
  local minutes="$1" conclusion="$2" sha="$3" created="${4:-$1}" attempt="${5:-1}"
  printf '{"name":"Deploy to production","created_at":"%s","run_started_at":"%s","updated_at":"%s","run_attempt":%s,"status":"completed","conclusion":%s,"head_sha":"%s","triggering_actor":{"login":"alice"},"html_url":"https://github.com/trade-tariff/backend/actions/runs/1234"}' \
    "$(iso_ago "$created")" "$(iso_ago "$minutes")" "$(iso_ago "$((minutes - 1))")" "$attempt" "$conclusion" "$sha"
}

stub_github_runs() {
  local repo="$1" file="$2"
  shift 2
  mkdir -p "$STUB/gh/$repo"
  local IFS=,
  printf '{"total_count":%s,"workflow_runs":[%s]}' "${STUB_TOTAL_COUNT:-$#}" "$*" > "$STUB/gh/$repo/$file.json"
}

# One CloudTrail write event: minutes ago, service, event name, user,
# resource, and an optional CloudTrailEvent JSON string.
cloudtrail_event() {
  local event="${6:-}"
  # Bash 3.2 and Bash 5 expand "${6:-{\}}" differently, so set the default here.
  [[ -n "$event" ]] || event='{}'
  printf '{"EventName":"%s","EventSource":"%s.amazonaws.com","ReadOnly":"false","EventTime":"%s","Username":"%s","Resources":[{"ResourceName":"%s"}],"CloudTrailEvent":"%s"}' \
    "$3" "$2" "$(aws_ago "$1")" "$4" "$5" "$event"
}

stub_aws_sources() {
  printf '%s' '{"serviceArns":["arn:aws:ecs:eu-west-2:382373577178:service/trade-tariff-cluster-production/backend-uk","arn:aws:ecs:eu-west-2:382373577178:service/trade-tariff-cluster-production/frontend"]}' \
    > "$STUB/aws/services.json"
  printf '{"serviceDeployments":[{"serviceDeploymentArn":"arn:deployment/backend","serviceArn":"arn:aws:ecs:eu-west-2:382373577178:service/trade-tariff-cluster-production/backend-uk","createdAt":"%s","status":"ROLLBACK_SUCCESSFUL","statusReason":"Circuit breaker detected a failure","targetServiceRevisionArn":"arn:rev/1"}]}' \
    "$(aws_ago 20)" > "$STUB/aws/deployments/backend-uk.json"
  printf '{"serviceDeployments":[{"serviceDeploymentArn":"arn:deployment/backend","updatedAt":"%s"},{"serviceDeploymentArn":"arn:deployment/frontend","updatedAt":"%s"},{"serviceDeploymentArn":"arn:deployment/stopped","stoppedAt":"%s"}]}' \
    "$(aws_ago 18)" "$(aws_ago 85)" "$(aws_ago 200)" > "$STUB/aws/deployment-details.json"
  printf '%s' '{"serviceRevisions":[{"serviceRevisionArn":"arn:rev/1","taskDefinition":"arn:aws:ecs:eu-west-2:382373577178:task-definition/backend-uk:811"}]}' \
    > "$STUB/aws/revisions.json"
  printf '{"Events":[%s]}' \
    "$(cloudtrail_event 40 rds ModifyDBCluster bob@example.com arn:aws:rds:eu-west-2:1:cluster:postgres-aurora-production '{\"errorCode\":\"AccessDenied\"}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-ModifyDBCluster.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 50 ecs UpdateService carol@example.com arn:aws:ecs:eu-west-2:1:service/trade-tariff-cluster-production/backend-uk)" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 60 iam PutRolePolicy dave@example.com E123)" \
    > "$STUB/aws/cloudtrail/us-east-1-PutRolePolicy.json"
  printf '{"Events":[%s,%s]}' \
    "$(cloudtrail_event 65 route53 ChangeResourceRecordSets ecs-service-discovery-provisioning Z111)" \
    "$(cloudtrail_event 70 route53 ChangeResourceRecordSets erin@example.com Z222)" \
    > "$STUB/aws/cloudtrail/us-east-1-ChangeResourceRecordSets.json"
}

@test "recent-changes keeps GitHub and AWS skip reasons separate" {
  export STUB_AWS_ACCOUNT=451934005581 GH_AUTH_EXIT=1
  # Let STS report the mismatch before GitHub records its auth failure.
  mv "$stub_bin/gh" "$stub_bin/gh-original"
  printf '%s\n' '#!/usr/bin/env bash' '/bin/sleep 1' 'exec "$0-original" "$@"' > "$stub_bin/gh"
  chmod +x "$stub_bin/gh"

  run "$repo_root/bin/recent-changes"

  [ "$status" -eq 1 ]
  assert_contains "$(grep '^  github ' <<< "$output")" 'github: skipped. gh is not logged in'
  for source in ecs cloudtrail; do
    assert_contains "$(grep "^  $source " <<< "$output")" 'AWS credentials are for account 451934005581'
  done
}

@test "recent-changes summaries expose skipped sources even with an empty timeline" {
  export GH_AUTH_EXIT=1
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  for source in github ecs cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s 0 events' "$source" skipped)"
  done
  assert_contains "$output" "No matching changes were found in the available sources."
  assert_contains "$output" "AWS credentials do not work"
  assert_contains "$output" "Incident+Triage+Playbook"
}

@test "recent-changes keeps good records on either side of a rejected record" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  jq '.serviceDeployments = [.serviceDeployments[0], {createdAt:"invalid"}, (.serviceDeployments[0] | .serviceArn = "arn:x/extra-service")]' \
    "$STUB/aws/deployments/backend-uk.json" > "$STUB/aws/deployments/frontend.json"
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 10 '"success"' aaa1111)" '{"created_at":"invalid"}' "$(github_run 11 '"success"' bbb2222)"
  printf '{"Events":[%s,%s,%s]}' \
    "$(cloudtrail_event 20 ecs UpdateService alice first-service)" \
    "$(cloudtrail_event 25 ecs UpdateService alice misreported-service null)" \
    "$(cloudtrail_event 21 ecs UpdateService alice last-service | jq '.Resources += [{ResourceType:"AWS::ECS::Service"}]')" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"

  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  for source in github ecs cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s' "$source" partial)"
    assert_contains "$output" "${source}: "
  done
  for expected in sha=aaa1111 sha=bbb2222 first-service last-service extra-service; do
    assert_contains "$output" "$expected"
  done
  assert_not_contains "$output" 'misreported-service'
  [ "$(grep -Ec '^(github|ecs|cloudtrail): .*: rejected 1 malformed record\(s\)$' <<< "$output")" -eq 3 ]
}

@test "recent-changes enforces a shared budget and reports work already collected" {
  export STUB_AWS_ACCOUNT=382373577178 RECENT_CHANGES_TIMEOUT=5 GH_AUTH_EXIT=1
  stub_aws_sources
  touch "$STUB/aws/cloudtrail/eu-west-2-AuthorizeSecurityGroupIngress.hang"
  # Fail fast against implementations that still start a fresh 30s timer.
  cat > "$stub_bin/sleep" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == 30 ]]; then exec /bin/sleep 6; fi
exec /bin/sleep "$@"
STUB
  chmod +x "$stub_bin/sleep"

  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 2 events' cloudtrail partial)"
  assert_contains "$output" 'could not look up AuthorizeSecurityGroupIngress in eu-west-2: collection deadline reached'
  assert_contains "$output" 'Collecting recent changes for production (up to 5 seconds for requests)'
  assert_contains "$output" 'rds ModifyDBCluster'
  assert_not_contains "$(cat "$STUB/aws-calls.txt")" 'AttributeValue=RevokeSecurityGroupIngress'
  [ "$(grep -c '^Timeline ' <<< "$output")" -eq 1 ]
}

@test "recent-changes retains completed GitHub pages when the next page times out" {
  export RECENT_CHANGES_TIMEOUT=10 STUB_TOTAL_COUNT=3
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' aaa1111)"
  stub_github_runs trade-tariff-backend deploy-to-production.yml.page-2 "$(github_run 11 '"success"' bbb2222)"
  touch "$STUB/gh/trade-tariff-backend/deploy-to-production.yml.next-hang"
  # Accelerate the watchdog, not GitHub's simulated hung page.
  cat > "$stub_bin/sleep" <<'STUB'
#!/usr/bin/env bash
exec /bin/sleep 1
STUB
  chmod +x "$stub_bin/sleep"

  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 2 events' github partial)"
  assert_contains "$output" 'could not finish reading trade-tariff-backend/deploy-to-production.yml: collection deadline reached'
  assert_contains "$output" 'trade-tariff-backend/deploy-to-production.yml: incomplete or malformed page'
  assert_contains "$output" 'sha=aaa1111'
  assert_contains "$output" 'sha=bbb2222'
}

@test "recent-changes uses one end time and filters future events from every source" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run -10 '"success"' futuregithub)" "$(github_run 10 '"success"' presentgithub)"
  printf '{"serviceDeployments":[{"serviceArn":"arn:x/futureecs","createdAt":"%s","status":"IN_PROGRESS"}]}' \
    "$(aws_ago -10)" > "$STUB/aws/deployments/frontend.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event -10 ecs UpdateService alice futurecloudtrail)" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  for future in sha=futureg futureecs futurecloudtrail; do
    assert_not_contains "$output" "$future"
  done
  assert_contains "$output" sha=present
  assert_contains "$output" "from $(shown_ago 120) to $(shown_ago 0) UTC"
  assert_contains "$(cat "$STUB/gh-calls.txt")" "..$(iso_ago 0)"
  [ "$(grep -c -- "--end-time $(iso_ago 0)" "$STUB/aws-calls.txt")" -eq 8 ]
}

@test "recent-changes retains GitHub deployments updated after cutoff without claiming historical outcomes" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 10 '"failure"' latefailure | jq --arg updated "$(iso_ago -1)" '.updated_at = $updated')" \
    "$(github_run 150 '"success"' latesuccess | jq --arg updated "$(iso_ago -1)" '.updated_at = $updated')"

  run "$repo_root/bin/recent-changes" --verbose

  [ "$status" -eq 0 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 2 events' github complete)"
  local row sha
  for sha in latefai latesuc; do
    row="$(printf '%s\n' "$output" | grep "sha=$sha")"
    assert_contains "$row" "activity=$(iso_ago -1) (after cutoff)"
    assert_contains "$row" "status observed after cutoff; historical status unavailable"
  done
  assert_contains "$output" "$(shown_ago 150)  github"
  assert_contains "$output" "failure"
  assert_contains "$output" "success"
}

@test "recent-changes retains ECS deployments finished after cutoff without claiming historical outcomes" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '%s' '{"serviceArns":["arn:x/frontend"]}' > "$STUB/aws/services.json"
  printf '{"serviceDeployments":[{"serviceArn":"arn:x/frontend","createdAt":"%s","startedAt":"%s","finishedAt":"%s","status":"ROLLBACK_SUCCESSFUL","serviceDeploymentArn":"arn:deployment/frontend","targetServiceRevisionArn":"arn:rev/1"},{"serviceArn":"arn:x/frontend","createdAt":"%s","finishedAt":"%s","status":"SUCCESSFUL","targetServiceRevisionArn":"arn:rev/2"}]}' \
    "$(aws_ago 150)" "$(aws_ago 150)" "$(aws_ago -1)" "$(aws_ago 10)" "$(aws_ago -1)" \
    > "$STUB/aws/deployments/frontend.json"
  printf '{"serviceDeployments":[{"serviceDeploymentArn":"arn:deployment/frontend","updatedAt":"%s"}]}' \
    "$(aws_ago -1)" > "$STUB/aws/deployment-details.json"
  printf '%s' '{"serviceRevisions":[{"serviceRevisionArn":"arn:rev/1","taskDefinition":"arn:task/frontend:1"},{"serviceRevisionArn":"arn:rev/2","taskDefinition":"arn:task/frontend:2"}]}' \
    > "$STUB/aws/revisions.json"

  run "$repo_root/bin/recent-changes" --verbose

  [ "$status" -eq 0 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 2 events' ecs complete)"
  local row revision
  for revision in 1 2; do
    row="$(printf '%s\n' "$output" | grep "frontend:$revision")"
    assert_contains "$row" "finished=$(iso_ago -1) (after cutoff)"
    assert_contains "$row" "status observed after cutoff; historical status unavailable"
  done
  assert_contains "$output" "started=$(iso_ago 150)"
  assert_contains "$output" "ROLLBACK_SUCCESSFUL"
  assert_contains "$output" "SUCCESSFUL"
}

@test "recent-changes marks a timed out CloudTrail lookup partial and keeps other events" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  touch "$STUB/aws/cloudtrail/eu-west-2-AuthorizeSecurityGroupIngress.hang"
  cat > "$stub_bin/sleep" <<'STUB'
#!/usr/bin/env bash
exec /bin/sleep 1
STUB
  chmod +x "$stub_bin/sleep"
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s' cloudtrail partial)"
  assert_contains "$output" 'request timed out after 30 seconds'
  assert_contains "$output" 'AccessDenied'
  assert_contains "$output" 'ecs UpdateService'
}

@test "recent-changes shows help" {
  run "$repo_root/bin/recent-changes" --help

  [ "$status" -eq 0 ]
  assert_contains "$output" "Usage: bin/recent-changes"
  assert_contains "$output" "Exit codes:"
  [ ! -s "$STUB/gh-calls.txt" ]
  [ ! -s "$STUB/aws-calls.txt" ]
}

@test "recent-changes rejects a bad duration or argument with exit 2" {
  run "$repo_root/bin/recent-changes" --since 5x
  [ "$status" -eq 2 ]
  assert_contains "$output" "--since needs a duration"

  run "$repo_root/bin/recent-changes" --since 15d
  [ "$status" -eq 2 ]
  assert_contains "$output" "--since must be 14d or less"

  run "$repo_root/bin/recent-changes" --since 0h
  [ "$status" -eq 2 ]

  # Bash would read 08 as a bad octal number.
  run "$repo_root/bin/recent-changes" --since 08h
  [ "$status" -eq 2 ]
  assert_contains "$output" "--since needs a duration"

  run "$repo_root/bin/recent-changes" qa
  [ "$status" -eq 2 ]
  assert_contains "$output" "Unknown argument"

  run "$repo_root/bin/recent-changes" --since 307445734561825861m
  [ "$status" -eq 2 ]
  assert_contains "$output" "--since must be 14d or less"
}

@test "recent-changes shows GitHub deploys and warns when AWS credentials are expired" {
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 10 '"success"' abc1234aaaa)" \
    "$(github_run 5 '"skipped"' skip123aaaa)" \
    "$(github_run 300 '"success"' old1234aaaa)"
  stub_github_runs trade-tariff-frontend deploy-to-production.yml \
    "$(github_run 3 '"failure"' def5678aaaa)"

  run "$repo_root/bin/recent-changes" production --since 2h --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "Changes to production from"
  assert_contains "$output" "$(shown_ago 10)  github      success / backend"
  assert_contains "$output" "sha=abc1234"
  assert_contains "$output" "https://github.com/trade-tariff/backend/actions/runs/1234"
  assert_contains "$output" "frontend"
  assert_contains "$output" "failure"
  assert_not_contains "$output" "skip123"
  assert_not_contains "$output" "old1234"
  assert_contains "$output" "ecs, cloudtrail: skipped. AWS credentials do not work (expired or invalid credentials). Check AWS_PROFILE, or run: aws sso login"

  # Newest first: the frontend deploy is 3 minutes ago, the backend 10.
  [[ "$output" == *def5678*abc1234* ]]

  # Archived repositories are not checked.
  assert_not_contains "$(cat "$STUB/gh-calls.txt")" "old-repo"

  # No AWS source runs without a working session.
  [ "$(cat "$STUB/aws-calls.txt")" = "sts get-caller-identity --region eu-west-2 --query Account --output text" ]
}

@test "recent-changes shows all sources as one timeline in UTC" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' abc1234aaaa)"
  stub_aws_sources

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 0 ]
  assert_contains "$output" "$(shown_ago 20)  ecs         ROLLBACK_SUCCESSFUL / backend-uk"
  assert_contains "$output" "ROLLBACK_SUCCESSFUL"
  assert_contains "$output" "attempted=backend-uk:811 - Circuit breaker"
  [[ "$output" == *abc1234*ROLLBACK_SUCCESSFUL*ModifyDBCluster*UpdateService*PutRolePolicy* ]]
  assert_contains "$output" "$(shown_ago 40)  cloudtrail  AccessDenied / rds ModifyDBCluster"
  assert_contains "$output" "AccessDenied"
  # An ARN shows as its resource only.
  assert_contains "$output" "AccessDenied / rds ModifyDBCluster"
  assert_contains "$output" "ecs UpdateService"
  assert_contains "$output" "backend-uk region="
  assert_contains "$output" "iam PutRolePolicy"

  # A DNS change by a person shows. ECS Cloud Map registrations do not.
  assert_contains "$output" "Z222 region="
  assert_not_contains "$output" "Z111"


  # Newest first across all sources.

  calls="$(cat "$STUB/aws-calls.txt")"
  assert_contains "$calls" "ecs list-services --cluster trade-tariff-cluster-production --region eu-west-2"
  assert_contains "$calls" "--service-revision-arns arn:rev/1"

  # ECS deployments are found from 7 days before the window.
  assert_contains "$calls" "--created-at {\"after\":\"$(iso_ago $((120 + 7 * 1440)))\",\"before\":\"$(iso_ago 0)\"}"

  # CloudTrail: one single-page lookup for each event name, in its region.
  [ "$(grep -c 'cloudtrail lookup-events' <<< "$calls")" -eq 8 ]
  [ "$(grep -c 'cloudtrail lookup-events.*--max-items 50 ' <<< "$calls")" -eq 8 ]
  assert_not_contains "$calls" 'rds describe-events'
  assert_not_contains "$calls" 'AttributeValue=RegisterTargets'
  assert_contains "$calls" "AttributeValue=ModifyDBCluster --start-time $(iso_ago 120) --max-items 50 --end-time $(iso_ago 0) --region eu-west-2"
  assert_contains "$calls" "AttributeValue=ChangeResourceRecordSets --start-time $(iso_ago 120) --max-items 50 --end-time $(iso_ago 0) --region us-east-1"
}

@test "recent-changes skips AWS sources when the account does not match the environment" {
  export STUB_AWS_ACCOUNT=451934005581
  stub_aws_sources

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "AWS credentials are for account 451934005581, but production is account 382373577178"
  assert_not_contains "$output" "ROLLBACK_SUCCESSFUL"
  [ "$(cat "$STUB/aws-calls.txt")" = 'sts get-caller-identity --region eu-west-2 --query Account --output text' ]
}

@test "recent-changes skips missing CLIs instead of aborting the report" {
  mkdir "$tmpdir/no-clis"
  local tool
  for tool in bash jq date mktemp grep wc tr cat awk ps sleep sort rm; do
    ln -s "$(command -v "$tool")" "$tmpdir/no-clis/$tool"
  done

  PATH="$tmpdir/no-clis" run "$repo_root/bin/recent-changes" --verbose

  [ "$status" -eq 1 ]
  for source in github ecs cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s 0 events' "$source" skipped)"
  done
  assert_contains "$output" 'Install the GitHub CLI'
  assert_contains "$output" 'Install the AWS CLI'
}

@test "recent-changes verifies a workflow is absent before treating HTTP 404 as complete" {
  export STUB_AWS_ACCOUNT=382373577178
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 0 events' github complete)"

  mkdir -p "$STUB/gh/trade-tariff-backend" "$STUB/gh/trade-tariff-frontend"
  touch "$STUB/gh/trade-tariff-backend/deploy-to-production.yml.listed" "$STUB/gh/trade-tariff-frontend/workflows.denied"
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" 'deploy-to-production.yml exists but its runs returned HTTP 404; check Actions access'
  assert_contains "$output" 'deploy-to-production.yml returned HTTP 404; could not verify workflow access'
  assert_not_contains "$output" "$(printf '  %-10s %-11s' github complete)"
}

@test "recent-changes says when there are no changes" {
  export STUB_AWS_ACCOUNT=382373577178

  run "$repo_root/bin/recent-changes" production --since 30m

  [ "$status" -eq 0 ]
  assert_contains "$output" "(last 30m)"
  assert_contains "$output" "No matching changes were found in the available sources."
  for source in github ecs cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s 0 events' "$source" complete)"
  done
}

@test "recent-changes warns when a CloudTrail event has more events than it reads" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '{"Events":[%s,%s],"NextToken":"more"}' \
    "$(cloudtrail_event 15 rds RevokeSecurityGroupIngress bob@example.com postgres-1)" \
    "$(cloudtrail_event 25 rds RevokeSecurityGroupIngress bob@example.com postgres-2)" \
    > "$STUB/aws/cloudtrail/eu-west-2-RevokeSecurityGroupIngress.json"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "RevokeSecurityGroupIngress"
  assert_contains "$output" "cloudtrail: more than 50 RevokeSecurityGroupIngress events. Showing the events after $(shown_ago 25) UTC only."
}

@test "recent-changes shows a GitHub re-run that started in the window" {
  # Created 3 hours ago, re-run 15 minutes ago.
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 15 '"failure"' rerun12aaaa 180 2)"

  run "$repo_root/bin/recent-changes" production --since 30m

  assert_contains "$output" "$(shown_ago 15)  github      failure / backend"
  assert_contains "$output" "sha=rerun12 attempt 2"

  # GitHub is asked for runs created up to 30 days before the window,
  # because GitHub allows a re-run for 30 days.
  assert_contains "$(cat "$STUB/gh-calls.txt")" "created=$(iso_ago $((30 + 30 * 1440)))..$(iso_ago 0)"
}

@test "recent-changes warns when GitHub has more runs than it returns" {
  export STUB_TOTAL_COUNT=1500
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' abc1234aaaa)"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "abc1234"
  assert_contains "$output" "github: trade-tariff-backend/deploy-to-production.yml has more runs than GitHub returns. Deploys created before the window can be missing"
}

@test "recent-changes still looks up the other CloudTrail events when one lookup fails" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  echo "An error occurred (ThrottlingException) when calling the LookupEvents operation: Rate exceeded" \
    > "$STUB/aws/cloudtrail/eu-west-2-ModifyDBCluster.error"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "cloudtrail: could not look up ModifyDBCluster in eu-west-2: rate limited"
  assert_not_contains "$output" "cloudtrail: failed"
  # The lookups after the failed one still run and show.
  [ "$(grep -c 'cloudtrail lookup-events' "$STUB/aws-calls.txt")" -eq 8 ]
  assert_contains "$output" "ecs UpdateService"
  assert_contains "$output" "Z222 region="
}

@test "recent-changes shows ECS deployments that were active in the window" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  # Started before the 2 hour window and rolled back in it.
  printf '{"serviceDeployments":[{"serviceArn":"arn:x/frontend","createdAt":"%s","startedAt":"%s","finishedAt":"%s","status":"ROLLBACK_SUCCESSFUL","serviceDeploymentArn":"arn:deployment/frontend","targetServiceRevisionArn":"arn:rev/2"},{"serviceArn":"arn:x/frontend","createdAt":"%s","finishedAt":"%s","status":"SUCCESSFUL","targetServiceRevisionArn":"arn:rev/3"}]}' \
    "$(aws_ago 150)" "$(aws_ago 150)" "$(aws_ago 100)" "$(aws_ago 300)" "$(aws_ago 290)" \
    > "$STUB/aws/deployments/frontend.json"
  # Unfinished, created before the window: one still in progress shows, and
  # one stopped with no finishedAt does not.
  printf '{"serviceDeployments":[{"serviceArn":"arn:x/admin","createdAt":"%s","status":"IN_PROGRESS","targetServiceRevisionArn":"arn:rev/4"},{"serviceArn":"arn:x/admin","createdAt":"%s","status":"STOPPED","serviceDeploymentArn":"arn:deployment/stopped","targetServiceRevisionArn":"arn:rev/5"}]}' \
    "$(aws_ago 130)" "$(aws_ago $((6 * 1440)))" > "$STUB/aws/deployments/admin.json"
  printf '%s' '{"serviceArns":["arn:x/backend-uk","arn:x/frontend","arn:x/admin"]}' > "$STUB/aws/services.json"
  jq '.serviceRevisions += [{serviceRevisionArn:"arn:rev/2",taskDefinition:"arn:task/frontend:2"},
    {serviceRevisionArn:"arn:rev/4",taskDefinition:"arn:task/admin:4"}]' \
    "$STUB/aws/revisions.json" > "$tmpdir/active-revisions.json"
  mv "$tmpdir/active-revisions.json" "$STUB/aws/revisions.json"

  run "$repo_root/bin/recent-changes" production

  [ "$status" -eq 0 ]
  assert_contains "$output" "$(shown_ago 150)  ecs         ROLLBACK_SUCCESSFUL / frontend"
  # Finished before the window.
  assert_not_contains "$output" "$(shown_ago 300)"
  assert_contains "$output" "$(shown_ago 130)  ecs         IN_PROGRESS / admin"
  assert_not_contains "$output" "STOPPED"
}

@test "recent-changes keeps later ECS deployments after an invalid enrichment key" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '%s' '{"serviceArns":["arn:x/frontend"]}' > "$STUB/aws/services.json"
  jq -n --arg t "$(aws_ago 10)" '{serviceDeployments:[
    {serviceArn:"arn:x/first-valid", createdAt:$t, status:"SUCCESSFUL"},
    {serviceArn:"arn:x/invalid-key", serviceDeploymentArn:123, createdAt:$t, status:"SUCCESSFUL"},
    {serviceArn:"arn:x/last-valid", createdAt:$t, status:"SUCCESSFUL"}
  ]}' > "$STUB/aws/deployments/frontend.json"

  run "$repo_root/bin/recent-changes"

  [ "$status" -eq 1 ]
  assert_contains "$output" 'first-valid'
  assert_contains "$output" 'last-valid'
  assert_not_contains "$output" 'invalid-key'
  assert_contains "$output" 'ecs: deployments: rejected 1 malformed record(s)'
}

@test "recent-changes uses stopped and rollback timestamps to explain ECS window coverage" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '%s' '{"serviceArns":["arn:x/frontend"]}' > "$STUB/aws/services.json"
  jq -n --arg old "$(aws_ago 150)" --arg recent "$(aws_ago 20)" '
    {serviceDeployments:[
      {serviceArn:"arn:x/stopped-in-window", serviceDeploymentArn:"arn:deployment/stopped", createdAt:$old, status:"STOPPED"},
      {serviceArn:"arn:x/stopped-before-window", serviceDeploymentArn:"arn:deployment/old", createdAt:$old, status:"STOPPED"},
      {serviceArn:"arn:x/rollback-later", serviceDeploymentArn:"arn:deployment/rollback", createdAt:$old, finishedAt:$recent, status:"ROLLBACK_IN_PROGRESS"}
    ]}' > "$STUB/aws/deployments/frontend.json"
  jq -n --arg recent "$(aws_ago 10)" --arg old "$(aws_ago 130)" --arg later "$(aws_ago -1)" '
    {serviceDeployments:[
      {serviceDeploymentArn:"arn:deployment/stopped", stoppedAt:$recent},
      {serviceDeploymentArn:"arn:deployment/old", stoppedAt:$old},
      {serviceDeploymentArn:"arn:deployment/rollback", updatedAt:$later, rollback:{startedAt:$later}}
    ]}' > "$STUB/aws/deployment-details.json"

  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  assert_contains "$output" 'stopped-in-window'
  assert_not_contains "$output" 'stopped-before-window'
  assert_contains "$(grep -A1 'rollback-later' <<< "$output")" '[after cutoff*]'

  echo 'AccessDeniedException' > "$STUB/aws/ecs-describe-service-deployments.error"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" 'could not read deployment timestamps for frontend: AccessDenied'
  assert_contains "$(grep -A1 'stopped-in-window' <<< "$output")" '[timing unknown]'
  assert_contains "$(grep -A1 'rollback-later' <<< "$output")" '[timing unknown]'

  rm "$STUB/aws/ecs-describe-service-deployments.error"
  printf '%s' '{"serviceDeployments":[{"serviceDeploymentArn":"arn:deployment/stopped","stoppedAt":"invalid"}]}' \
    >| "$STUB/aws/deployment-details.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" 'AWS returned incomplete deployment timestamps for frontend'
  assert_contains "$(grep -A1 'stopped-in-window' <<< "$output")" '[timing unknown]'
}

@test "recent-changes reads the next page of ECS deployments" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  printf '{"serviceDeployments":[{"serviceArn":"arn:x/frontend","createdAt":"%s","status":"SUCCESSFUL","targetServiceRevisionArn":"arn:rev/6"}],"nextToken":"page2"}' \
    "$(aws_ago 10)" > "$STUB/aws/deployments/frontend.json"
  printf '{"serviceDeployments":[{"serviceArn":"arn:x/frontend","createdAt":"%s","status":"ROLLBACK_FAILED","serviceDeploymentArn":"arn:deployment/frontend","targetServiceRevisionArn":"arn:rev/7"}]}' \
    "$(aws_ago 90)" > "$STUB/aws/deployments/frontend.page2.json"
  jq '.serviceRevisions += [{serviceRevisionArn:"arn:rev/6",taskDefinition:"arn:task/frontend:6"},
    {serviceRevisionArn:"arn:rev/7",taskDefinition:"arn:task/frontend:7"}]' \
    "$STUB/aws/revisions.json" > "$tmpdir/paged-revisions.json"
  mv "$tmpdir/paged-revisions.json" "$STUB/aws/revisions.json"

  run "$repo_root/bin/recent-changes" production

  [ "$status" -eq 0 ]
  assert_contains "$output" "ROLLBACK_FAILED"
  assert_contains "$(cat "$STUB/aws-calls.txt")" "--next-token page2"
}

@test "recent-changes stops after 5 pages of ECS deployments and warns" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  # Every page has a nextToken.
  printf '{"serviceDeployments":[],"nextToken":"again"}' > "$STUB/aws/deployments/frontend.json"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  [ "$(grep -c 'list-service-deployments.*service/trade-tariff-cluster-production/frontend' "$STUB/aws-calls.txt")" -eq 5 ]
  assert_contains "$output" "ecs: frontend has more deployments than the command reads (5 pages)."
}

@test "recent-changes still shows ECS deployments when task definitions cannot be read" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  echo "An error occurred (AccessDeniedException) when calling DescribeServiceRevisions" \
    > "$STUB/aws/ecs-describe-service-revisions.error"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "task definition unknown - Circuit breaker"
  assert_contains "$output" "ecs: could not read task definitions: AccessDenied"
}

@test "recent-changes flags missing ECS revisions without dropping known task definitions" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  jq '.serviceDeployments += [(.serviceDeployments[0] | .targetServiceRevisionArn = "arn:rev/2")]' \
    "$STUB/aws/deployments/backend-uk.json" > "$tmpdir/extra-revision.json"
  mv "$tmpdir/extra-revision.json" "$STUB/aws/deployments/backend-uk.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 2 events' ecs partial)"
  assert_contains "$output" '1 of 2 requested revisions missing usable task definitions; AWS reported 0 failures'
  assert_contains "$output" 'backend-uk:811'
  assert_contains "$output" 'task definition unknown'
}

@test "recent-changes reads task definitions 20 revisions at a time" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  {
    printf '{"serviceDeployments":['
    for i in $(seq 1 25); do
      [ "$i" -gt 1 ] && printf ','
      printf '{"serviceArn":"arn:x/backend-uk","createdAt":"%s","status":"SUCCESSFUL","targetServiceRevisionArn":"arn:rev/%s"}' "$(aws_ago 20)" "$i"
    done
    printf ']}'
  } > "$STUB/aws/deployments/backend-uk.json"

  run "$repo_root/bin/recent-changes" production

  # Both batches run even though the fixture returns only one revision.
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 25 events' ecs partial)"
  assert_not_contains "$output" "could not read task definitions"
  [ "$(grep -c 'ecs describe-service-revisions' "$STUB/aws-calls.txt")" -eq 2 ]
}

@test "recent-changes preserves distinct Parameter Store resource paths" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '{"Events":[%s,%s,%s]}' \
    "$(cloudtrail_event 15 ssm PutParameter alice 'arn:aws:ssm:eu-west-2:382373577178:parameter/backend/timeout')" \
    "$(cloudtrail_event 16 ssm PutParameter alice '' \
      '{\"requestParameters\":{\"name\":\"/frontend/timeout\",\"value\":\"PRIVATE-VALUE\"}}' | jq 'del(.Resources)')" \
    "$(cloudtrail_event 17 ssm PutParameter alice '/private@example.com/timeout')" \
    > "$STUB/aws/cloudtrail/eu-west-2-PutParameter.json"

  run "$repo_root/bin/recent-changes"

  [ "$status" -eq 0 ]
  assert_contains "$output" '/backend/timeout'
  assert_contains "$output" '/frontend/timeout'
  assert_not_contains "$output" '382373577178'
  assert_not_contains "$output" 'private@example.com'
  assert_not_contains "$output" 'PRIVATE-VALUE'
}

@test "recent-changes keeps private details out of both report modes and trace output" {
  export STUB_AWS_ACCOUNT=382373577178 TRACE=1
  stub_aws_sources
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 20 '"success"' def5678aaaa 20 2 | jq '.head_commit = {message: "PRIVATE-TITLE", author: {name: "PRIVATE-AUTHOR"}} | .triggering_actor.login = "PRIVATE-LOGIN" | .html_url = "https://github.com.example.test/unsafe"')"
  printf 'AccessDenied for PRIVATE-USER with token PRIVATE-TOKEN\n' > "$STUB/aws/cloudtrail/eu-west-2-PutParameter.error"
  printf '{"Events":[%s]}' "$(cloudtrail_event 15 lambda UpdateFunctionCode20150331v2 alice private@example.com \
    '{\"requestParameters\":{\"payload\":\"PRIVATE-PAYLOAD\"},\"eventID\":\"event-lambda-123\"}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateFunctionCode20150331v2.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" 'sha=def5678 attempt 2'
  assert_not_contains "$output" 'PRIVATE-'
  assert_not_contains "$output" '@example.com'

  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" 'sha=def5678 attempt 2'
  assert_contains "$output" 'could not look up PutParameter in eu-west-2: AccessDenied'
  assert_contains "$output" 'accepted / lambda UpdateFunctionCode20150331v2'
  assert_contains "$output" 'eventID=event-lambda-123'
  assert_contains "$(< "$STUB/aws-calls.txt")" 'AttributeValue=UpdateFunctionCode20150331v2 '
  assert_contains "$output" 'https://console.aws.amazon.com/cloudtrailv2/home?region=eu-west-2#/events'
  assert_contains "$output" 'Evidence unavailable'
  assert_not_contains "$output" 'https://github.com.example.test/'
  assert_not_contains "$output" 'PRIVATE-'
  assert_not_contains "$output" '@example.com'
}
