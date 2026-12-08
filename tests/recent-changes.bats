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
  "rds describe-events")
    fixture "$STUB/aws/rds-events.json" '{"Events":[]}'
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
  printf '{"Events":[{"SourceIdentifier":"postgres-aurora-production","SourceType":"db-cluster","Message":"DB cluster restarted\\n","EventCategories":["notification"],"Date":"%s"},{"SourceIdentifier":"postgres-aurora-production-1","SourceType":"db-instance","Message":"The contents of postgresql.log have exceeded the specified log_rotation_size.","Date":"%s"},{"SourceIdentifier":"rds:daily","SourceType":"db-cluster-snapshot","Message":"Automated snapshot created","EventCategories":["backup"],"Date":"%s"}]}' \
    "$(aws_ago 30)" "$(aws_ago 32)" "$(aws_ago 31)" > "$STUB/aws/rds-events.json"
  printf '{"Events":[%s]}' \
    "$(cloudtrail_event 40 rds ModifyDBCluster bob@example.com arn:aws:rds:eu-west-2:1:cluster:postgres-aurora-production '{\"errorCode\":\"AccessDenied\"}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-ModifyDBCluster.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 50 ecs UpdateService carol@example.com arn:aws:ecs:eu-west-2:1:service/trade-tariff-cluster-production/backend-uk)" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 60 cloudfront CreateInvalidation dave@example.com E123)" \
    > "$STUB/aws/cloudtrail/us-east-1-CreateInvalidation.json"
  printf '{"Events":[%s,%s]}' \
    "$(cloudtrail_event 65 route53 ChangeResourceRecordSets ecs-service-discovery-provisioning Z111)" \
    "$(cloudtrail_event 70 route53 ChangeResourceRecordSets erin@example.com Z222)" \
    > "$STUB/aws/cloudtrail/us-east-1-ChangeResourceRecordSets.json"
}

@test "recent-changes summaries expose skipped sources even with an empty timeline" {
  export GH_AUTH_EXIT=1
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  for source in github ecs rds cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s 0 events' "$source" skipped)"
  done
  assert_contains "$output" "No matching changes were found in the available sources."
  assert_contains "$output" "AWS credentials do not work"
  assert_contains "$output" "Manual checks"
  assert_contains "$output" "Sidekiq and tariff sync"
  assert_contains "$output" "SQL/query changes"
  assert_contains "$output" "unrecognised workflow names"
  assert_contains "$output" "21"
  assert_contains "$output" "Incident+Triage+Playbook"
}

@test "recent-changes reports failed discovery without hiding independent sources" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  touch "$STUB/gh/repos.error"
  echo denied > "$STUB/aws/ecs-list-services.error"
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 0 events' github unavailable)"
  assert_contains "$output" "repository discovery failed"
  assert_contains "$output" "$(printf '  %-10s %-11s 0 events' ecs unavailable)"
  assert_contains "$output" "service discovery failed"
  assert_contains "$output" "$(printf '  %-10s %-11s 1 events' rds complete)"
  assert_contains "$output" "Restart or reboot"
}

@test "recent-changes rejects malformed discovery responses" {
  export STUB_AWS_ACCOUNT=382373577178
  printf 'null' > "$STUB/gh/repos.json"
  printf '{}' > "$STUB/aws/services.json"
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  for source in github ecs; do
    assert_contains "$output" "$(printf '  %-10s %-11s 0 events' "$source" unavailable)"
    assert_contains "$output" "$source: malformed response or parse failure"
  done
}

@test "recent-changes reports malformed source data and preserves other results" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  mkdir -p "$STUB/gh/trade-tariff-backend"
  printf '{}' > "$STUB/gh/trade-tariff-backend/deploy-to-production.yml.json"
  printf 'not json' > "$STUB/aws/deployments/frontend.json"
  printf '{}' > "$STUB/aws/rds-events.json"
  printf '{"Events":[{"CloudTrailEvent":"not json"}]}' > "$STUB/aws/cloudtrail/eu-west-2-ModifyDBCluster.json"
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  for source in github ecs cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s' "$source" partial)"
  done
  assert_contains "$output" 'github: malformed response or parse failure'
  assert_contains "$output" 'ecs: malformed response or parse failure'
  assert_contains "$output" 'cloudtrail: ModifyDBCluster in eu-west-2: rejected 1 malformed record(s)'
  assert_contains "$output" "$(printf '  %-10s %-11s' rds unavailable)"
  assert_contains "$output" "ROLLBACK_SUCCESSFUL"
  assert_contains "$output" "ecs UpdateService"
}

@test "recent-changes keeps good records on either side of a rejected record" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  jq '.serviceDeployments = [.serviceDeployments[0], {createdAt:"invalid"}, (.serviceDeployments[0] | .serviceArn = "arn:x/extra-service")]' \
    "$STUB/aws/deployments/backend-uk.json" > "$STUB/aws/deployments/frontend.json"
  jq '.Events = [.Events[0], {Date:"invalid", Message:"test"}, (.Events[0] | .SourceIdentifier = "extra-database")]' \
    "$STUB/aws/rds-events.json" > "$tmpdir/rds-mixed.json"
  mv "$tmpdir/rds-mixed.json" "$STUB/aws/rds-events.json"
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 10 '"success"' aaa1111)" '{"created_at":"invalid"}' "$(github_run 11 '"success"' bbb2222)"
  printf '{"Events":[%s,%s,%s]}' \
    "$(cloudtrail_event 20 ecs UpdateService alice first-service)" \
    "$(cloudtrail_event 25 ecs UpdateService alice misreported-service null)" \
    "$(cloudtrail_event 21 ecs UpdateService alice last-service | jq '.Resources += [{ResourceType:"AWS::ECS::Service"}]')" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"

  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  for source in github ecs rds cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s' "$source" partial)"
    assert_contains "$output" "${source}: "
  done
  for expected in sha=aaa1111 sha=bbb2222 first-service last-service extra-service extra-database; do
    assert_contains "$output" "$expected"
  done
  assert_not_contains "$output" 'misreported-service'
  [ "$(grep -Ec '^(github|ecs|rds|cloudtrail): .*: rejected 1 malformed record\(s\)$' <<< "$output")" -eq 4 ]
}

@test "recent-changes enforces a shared budget and reports work already collected" {
  export STUB_AWS_ACCOUNT=382373577178 RECENT_CHANGES_TIMEOUT=5 GH_AUTH_EXIT=1
  stub_aws_sources
  touch "$STUB/aws/cloudtrail/eu-west-2-ModifyDBInstance.hang"
  # Fail fast against implementations that still start a fresh 30s timer.
  cat > "$stub_bin/sleep" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == 30 ]]; then exec /bin/sleep 6; fi
exec /bin/sleep "$@"
STUB
  chmod +x "$stub_bin/sleep"

  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 1 events' cloudtrail partial)"
  assert_contains "$output" 'could not look up ModifyDBInstance in eu-west-2: collection deadline reached'
  assert_contains "$output" 'Collecting recent changes for production (up to 5 seconds for requests)'
  assert_contains "$output" 'rds ModifyDBCluster'
  assert_not_contains "$(cat "$STUB/aws-calls.txt")" 'AttributeValue=RebootDBInstance'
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
  printf '{"Events":[{"SourceIdentifier":"futuredatabase","Message":"future","Date":"%s"}]}' \
    "$(aws_ago -10)" > "$STUB/aws/rds-events.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event -10 ecs UpdateService alice futurecloudtrail)" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  for future in sha=futureg futureecs futuredatabase futurecloudtrail; do
    assert_not_contains "$output" "$future"
  done
  assert_contains "$output" sha=present
  assert_contains "$output" "from $(shown_ago 120) to $(shown_ago 0) UTC"
  assert_contains "$(cat "$STUB/gh-calls.txt")" "..$(iso_ago 0)"
  [ "$(grep -c -- "--end-time $(iso_ago 0)" "$STUB/aws-calls.txt")" -eq 22 ]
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

@test "recent-changes only prints allowlisted request details" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '{"Events":[%s]}' "$(cloudtrail_event 10 ecs UpdateService alice backend \
    '{\"eventName\":\"UpdateService\",\"requestParameters\":{\"taskDefinition\":\"backend:123\",\"desiredCount\":0,\"forceNewDeployment\":true,\"command\":\"SECRET-COMMAND\",\"environment\":{\"PASSWORD\":\"SECRET-ENV\"}}}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 20 rds ModifyDBCluster alice database \
    '{\"eventName\":\"ModifyDBCluster\",\"requestParameters\":{\"applyImmediately\":false,\"masterUserPassword\":\"SECRET-PASSWORD\",\"allocatedStorage\":\"SECRET-INVALID-TYPE\",\"dBClusterIdentifier\":\"owner@example.com\",\"serverlessV2ScalingConfiguration\":{\"minCapacity\":0.5,\"maxCapacity\":4}}}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-ModifyDBCluster.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 30 cloudfront CreateInvalidation alice distribution \
    '{\"eventName\":\"CreateInvalidation\",\"requestParameters\":{\"invalidationBatch\":{\"paths\":{\"items\":[\"/*\",\"/news\"]},\"callerReference\":\"SECRET-REFERENCE\"}}}')" \
    > "$STUB/aws/cloudtrail/us-east-1-CreateInvalidation.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 40 ecs ExecuteCommand alice backend \
    '{\"eventName\":\"ExecuteCommand\",\"requestParameters\":{\"command\":\"SECRET-EXEC\"}}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-ExecuteCommand.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 50 secretsmanager PutSecretValue alice secret-name \
    '{\"eventName\":\"PutSecretValue\",\"requestParameters\":{\"secretString\":\"SECRET-STRING\",\"secretBinary\":\"SECRET-BINARY\"}}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-PutSecretValue.json"
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 0 ]
  for detail in 'taskDefinition=backend:123' 'desiredCount=0' 'forceNewDeployment=true' \
    'applyImmediately=false' 'minCapacity=0.5' 'maxCapacity=4' 'paths=2'; do
    assert_contains "$output" "$detail"
  done
  assert_contains "$output" accepted
  assert_contains "$output" 'accepted means request accepted, not change completed'
  assert_not_contains "$output" 'SECRET-'
  assert_not_contains "$output" 'owner@example.com'
}

@test "recent-changes bounds hung requests and retains independent results" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  # Accelerate only the watchdog. A gh auth request blocks until killed, and
  # the other source fixtures still use the normal portable watchdog code.
  cat > "$stub_bin/sleep" <<'STUB'
#!/usr/bin/env bash
exec /bin/sleep 1
STUB
  chmod +x "$stub_bin/sleep"
  cat > "$stub_bin/gh" <<'STUB'
#!/usr/bin/env bash
/bin/sleep 60 &
wait "$!"
STUB
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s' github skipped)"
  assert_contains "$output" 'request timed out after 30 seconds'
  assert_contains "$output" ROLLBACK_SUCCESSFUL
}

@test "recent-changes marks a timed out CloudTrail lookup partial and keeps other events" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  touch "$STUB/aws/cloudtrail/eu-west-2-ModifyDBInstance.hang"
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

@test "recent-changes limits concurrent repository and service workers to four each" {
  export STUB_AWS_ACCOUNT=382373577178
  jq -n '[range(10) | {name:("repo" + tostring),archived:false}]' > "$STUB/gh/repos.json"
  jq -n '{serviceArns:[range(10) | "arn:x/service" + tostring]}' > "$STUB/aws/services.json"
  for tool in gh aws; do
    mv "$stub_bin/$tool" "$stub_bin/$tool-original"
    cat > "$stub_bin/$tool" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
source_name="${0##*/}"
if [[ "$*" == *'/runs?'* || "$*" == *'ecs list-service-deployments'* ]]; then
  mkdir -p "$STUB/active-$source_name"
  touch "$STUB/active-$source_name/$$"
  files=("$STUB/active-$source_name/"*)
  if [[ "${#files[@]}" -gt 4 ]]; then touch "$STUB/excess-$source_name"; fi
  /bin/sleep 0.2
  rm "$STUB/active-$source_name/$$"
fi
exec "$0-original" "$@"
STUB
    chmod +x "$stub_bin/$tool"
  done
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  [ ! -e "$STUB/excess-gh" ]
  [ ! -e "$STUB/excess-aws" ]
  [ "$(grep -c '/runs?' "$STUB/gh-calls.txt")" -eq 10 ]
  [ "$(grep -c 'ecs list-service-deployments' "$STUB/aws-calls.txt")" -eq 10 ]
}

@test "recent-changes shows help" {
  run "$repo_root/bin/recent-changes" --help

  [ "$status" -eq 0 ]
  assert_contains "$output" "Usage: bin/recent-changes"
  assert_contains "$output" "Exit codes:"
  assert_contains "$output" 'auto (default), always or never'
  assert_contains "$output" 'appear inline after the summary or verbose details'
  assert_contains "$output" 'not an exact AWS event'
  assert_contains "$output" '[evidence unavailable]'
  assert_contains "$output" 'There are no numbered URL references'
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
  assert_contains "$output" "$(shown_ago 10)  github      backend"
  assert_contains "$output" "sha=abc1234"
  assert_contains "$output" "https://github.com/trade-tariff/backend/actions/runs/1234"
  assert_contains "$output" "frontend"
  assert_contains "$output" "failure"
  assert_not_contains "$output" "skip123"
  assert_not_contains "$output" "old1234"
  assert_contains "$output" "ecs, rds, cloudtrail: skipped. AWS credentials do not work (expired or invalid credentials). Check AWS_PROFILE, or run: aws sso login"

  # Newest first: the frontend deploy is 3 minutes ago, the backend 10.
  [[ "$output" == *def5678*abc1234* ]]

  # Archived repositories are not checked.
  assert_not_contains "$(cat "$STUB/gh-calls.txt")" "old-repo"

  # No AWS source runs without a working session.
  [ "$(cat "$STUB/aws-calls.txt")" = "sts get-caller-identity --region eu-west-2 --query Account --output text" ]
}

@test "recent-changes checks only the deploy workflow for the environment" {
  run "$repo_root/bin/recent-changes" staging

  calls="$(cat "$STUB/gh-calls.txt")"
  assert_contains "$calls" "repos/trade-tariff/trade-tariff-backend/actions/workflows/deploy-to-staging.yml/runs?"
  assert_contains "$calls" "..$(iso_ago 0)"
  assert_not_contains "$calls" "deploy-to-production.yml"
  assert_not_contains "$calls" "deploy-to-development-full.yml"

  run "$repo_root/bin/recent-changes" development
  assert_contains "$(cat "$STUB/gh-calls.txt")" "trade-tariff-backend/actions/workflows/deploy-to-development-full.yml/runs?"
}

@test "recent-changes shows all sources as one timeline in UTC" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' abc1234aaaa)"
  stub_aws_sources

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 0 ]
  assert_contains "$output" "$(shown_ago 20)  ecs         backend-uk"
  assert_contains "$output" "ROLLBACK_SUCCESSFUL"
  assert_contains "$output" "attempted=backend-uk:811 - Circuit breaker"
  assert_contains "$output" "$(shown_ago 30)  rds         postgres-aurora-production"
  assert_contains "$output" "Restart or reboot"
  assert_not_contains "$output" "restarted\\n"
  assert_contains "$output" "$(shown_ago 40)  cloudtrail  rds ModifyDBCluster"
  assert_contains "$output" "AccessDenied"
  # An ARN shows as its resource only.
  assert_contains "$output" "AccessDenied          cluster:postgres-aurora-production"
  assert_contains "$output" "ecs UpdateService"
  assert_contains "$output" "backend-uk region="
  assert_contains "$output" "cloudfront CreateInvalidation"

  # A DNS change by a person shows. ECS Cloud Map registrations do not.
  assert_contains "$output" "Z222 region="
  assert_not_contains "$output" "Z111"

  # Snapshots and log rotation are hidden.
  assert_not_contains "$output" "Automated snapshot"
  assert_not_contains "$output" "log_rotation_size"

  # Newest first across all sources.
  [[ "$output" == *abc1234*ROLLBACK_SUCCESSFUL*"Restart or reboot"*ModifyDBCluster*UpdateService*CreateInvalidation* ]]

  calls="$(cat "$STUB/aws-calls.txt")"
  assert_contains "$calls" "ecs list-services --cluster trade-tariff-cluster-production --region eu-west-2"
  assert_contains "$calls" "--service-revision-arns arn:rev/1"
  # RDS gets an explicit end time, because its default window is 60 minutes.
  rds_call="$(grep 'rds describe-events' <<< "$calls")"
  assert_contains "$rds_call" "--start-time $(iso_ago 120) --end-time"

  # ECS deployments are found from 7 days before the window.
  assert_contains "$calls" "--created-at {\"after\":\"$(iso_ago $((120 + 7 * 1440)))\",\"before\":\"$(iso_ago 0)\"}"

  # CloudTrail: one single-page lookup for each event name, in its region.
  [ "$(grep -c 'cloudtrail lookup-events' <<< "$calls")" -eq 21 ]
  [ "$(grep -c 'cloudtrail lookup-events.*--max-items 50 ' <<< "$calls")" -eq 21 ]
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
  for source in github ecs rds cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s 0 events' "$source" skipped)"
  done
  assert_contains "$output" 'Install the GitHub CLI'
  assert_contains "$output" 'Install the AWS CLI'
}

@test "recent-changes still shows AWS sources when gh is not logged in" {
  export STUB_AWS_ACCOUNT=382373577178
  export GH_AUTH_EXIT=1
  stub_aws_sources

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "github: skipped. gh is not logged in. Run: gh auth login"
  assert_contains "$output" "ROLLBACK_SUCCESSFUL"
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

@test "recent-changes warns when a GitHub repository cannot be read" {
  mkdir -p "$STUB/gh/trade-tariff-backend"
  touch "$STUB/gh/trade-tariff-backend/deploy-to-production.yml.error"
  stub_github_runs trade-tariff-frontend deploy-to-production.yml "$(github_run 3 '"success"' def5678aaaa)"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "github: could not finish reading trade-tariff-backend/deploy-to-production.yml: server error"
  assert_contains "$output" "def5678"
}

@test "recent-changes says when there are no changes" {
  export STUB_AWS_ACCOUNT=382373577178

  run "$repo_root/bin/recent-changes" production --since 30m

  [ "$status" -eq 0 ]
  assert_contains "$output" "(last 30m)"
  assert_contains "$output" "No matching changes were found in the available sources."
  for source in github ecs rds cloudtrail; do
    assert_contains "$output" "$(printf '  %-10s %-11s 0 events' "$source" complete)"
  done
}

@test "recent-changes warns when a CloudTrail event has more events than it reads" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '{"Events":[%s,%s],"NextToken":"more"}' \
    "$(cloudtrail_event 15 rds RebootDBInstance bob@example.com postgres-1)" \
    "$(cloudtrail_event 25 rds RebootDBInstance bob@example.com postgres-2)" \
    > "$STUB/aws/cloudtrail/eu-west-2-RebootDBInstance.json"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "RebootDBInstance"
  assert_contains "$output" "cloudtrail: more than 50 RebootDBInstance events. Showing the events after $(shown_ago 25) UTC only."
}

@test "recent-changes shows a GitHub re-run that started in the window" {
  # Created 3 hours ago, re-run 15 minutes ago.
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 15 '"failure"' rerun12aaaa 180 2)"

  run "$repo_root/bin/recent-changes" production --since 30m

  assert_contains "$output" "$(shown_ago 15)  github      backend"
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
  [ "$(grep -c 'cloudtrail lookup-events' "$STUB/aws-calls.txt")" -eq 21 ]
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
  assert_contains "$output" "$(shown_ago 150)  ecs         frontend"
  # Finished before the window.
  assert_not_contains "$output" "$(shown_ago 300)"
  assert_contains "$output" "$(shown_ago 130)  ecs         admin                             IN_PROGRESS"
  assert_not_contains "$output" "STOPPED"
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
  assert_contains "$(grep 'rollback-later' <<< "$output")" '[after cutoff*]'

  echo 'AccessDeniedException' > "$STUB/aws/ecs-describe-service-deployments.error"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" 'could not read deployment timestamps for frontend: AccessDenied'
  assert_contains "$(grep 'stopped-in-window' <<< "$output")" '[timing unknown]'
  assert_contains "$(grep 'rollback-later' <<< "$output")" '[timing unknown]'

  rm "$STUB/aws/ecs-describe-service-deployments.error"
  printf '%s' '{"serviceDeployments":[{"serviceDeploymentArn":"arn:deployment/stopped","stoppedAt":"invalid"}]}' \
    >| "$STUB/aws/deployment-details.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" 'AWS returned incomplete deployment timestamps for frontend'
  assert_contains "$(grep 'stopped-in-window' <<< "$output")" '[timing unknown]'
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

@test "recent-changes gives the AWS error when a source fails" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  echo "An error occurred (Throttling) when calling the DescribeEvents operation: Rate exceeded" \
    > "$STUB/aws/rds-describe-events.error"

  run "$repo_root/bin/recent-changes" production --verbose

  [ "$status" -eq 1 ]
  assert_contains "$output" "rds: failed: rate limited"
  # The other sources still show.
  assert_contains "$output" "ROLLBACK_SUCCESSFUL"
  assert_contains "$output" "ModifyDBCluster"
}

@test "recent-changes keeps private details out of both report modes and trace output" {
  export STUB_AWS_ACCOUNT=382373577178 TRACE=1
  stub_aws_sources
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 20 '"success"' def5678aaaa 20 2 | jq '.head_commit = {message: "PRIVATE-TITLE", author: {name: "PRIVATE-AUTHOR"}} | .triggering_actor.login = "PRIVATE-LOGIN"')"
  printf 'AccessDenied for PRIVATE-USER with token PRIVATE-TOKEN\n' > "$STUB/aws/cloudtrail/eu-west-2-UpdateSecret.error"
  printf '{"Events":[{"SourceIdentifier":"database","Message":"Restarted with PRIVATE-RDS-DATA","Date":"%s"}]}' \
    "$(aws_ago 30)" > "$STUB/aws/rds-events.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" 'sha=def5678 attempt 2'
  assert_not_contains "$output" 'PRIVATE-'
  assert_not_contains "$output" '@example.com'

  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" 'sha=def5678 attempt 2'
  assert_contains "$output" 'Restart or reboot'
  assert_contains "$output" 'could not look up UpdateSecret in eu-west-2: AccessDenied'
  assert_not_contains "$output" 'PRIVATE-'
  assert_not_contains "$output" '@example.com'
}

@test "recent-changes shows an unfinished GitHub deploy that started before the window" {
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(printf '{"name":"Deploy to production","created_at":"%s","run_started_at":"%s","updated_at":"%s","run_attempt":1,"status":"in_progress","conclusion":null,"head_sha":"stuck12aaaa","triggering_actor":{"login":"alice"},"html_url":"https://github.com/run/stuck"}' \
      "$(iso_ago 40)" "$(iso_ago 40)" "$(iso_ago 39)")"

  run "$repo_root/bin/recent-changes" production --since 30m

  assert_contains "$output" "$(shown_ago 40)  github      backend                           in_progress"
  assert_contains "$output" "sha=stuck12"
}

@test "recent-changes reads task definitions for each service separately" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  for service in backend-uk frontend; do
    printf '{"serviceDeployments":[{"serviceArn":"arn:x/%s","createdAt":"%s","status":"SUCCESSFUL","targetServiceRevisionArn":"arn:aws:ecs:eu-west-2:1:service-revision/trade-tariff-cluster-production/%s/1"}]}' \
      "$service" "$(aws_ago 20)" "$service" > "$STUB/aws/deployments/$service.json"
  done
  printf '%s' '{"serviceRevisions":[{"serviceRevisionArn":"arn:aws:ecs:eu-west-2:1:service-revision/trade-tariff-cluster-production/backend-uk/1","taskDefinition":"arn:x/backend-uk:811"},{"serviceRevisionArn":"arn:aws:ecs:eu-west-2:1:service-revision/trade-tariff-cluster-production/frontend/1","taskDefinition":"arn:x/frontend:42"}]}' \
    > "$STUB/aws/revisions.json"

  run "$repo_root/bin/recent-changes" production

  [ "$status" -eq 0 ]
  assert_contains "$output" "backend-uk:811"
  assert_contains "$output" "frontend:42"
}

@test "recent-changes widens a column for a long value, so the columns stay aligned" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  # An RDS identifier of 36 characters, longer than the usual WHAT column.
  printf '{"Events":[{"SourceIdentifier":"terraform-20250317100557844800000003","SourceType":"db-instance","Message":"Storage size 10 GiB is approaching the maximum","EventCategories":["notification"],"Date":"%s"}]}' \
    "$(aws_ago 30)" > "$STUB/aws/rds-events.json"

  run "$repo_root/bin/recent-changes" production

  [ "$status" -eq 0 ]
  # STATUS and SUMMARY start at the same position on every row.
  header="$(grep '^TIME (UTC)' <<< "$output")"
  rds_row="$(grep 'terraform-2025' <<< "$output")"
  ecs_row="$(grep 'ROLLBACK_SUCCESSFUL' <<< "$output")"
  status_at="${header%%STATUS*}"
  details_at="${header%%SUMMARY*}"
  rds_status="${rds_row%%notification*}"
  ecs_status="${ecs_row%%ROLLBACK_SUCCESSFUL*}"
  rds_details="${rds_row%%RDS event*}"
  ecs_details="${ecs_row%%attempted=backend-uk:811*}"
  [ "${#rds_status}" -eq "${#status_at}" ]
  [ "${#ecs_status}" -eq "${#status_at}" ]
  [ "${#rds_details}" -eq "${#details_at}" ]
  [ "${#ecs_details}" -eq "${#details_at}" ]
}

# script provides a real PTY without changing the command or adding a runtime
# dependency. BSD script takes argv; util-linux script takes a command string.
tty_report() {
  if [[ "$OSTYPE" == darwin* ]]; then
    script -q /dev/null "$repo_root/bin/recent-changes" "$@"
  else
    local command
    printf -v command '%q ' "$repo_root/bin/recent-changes" "$@"
    script -q -e -c "$command" /dev/null
  fi
}

@test "recent-changes compact and verbose rows append evidence URLs inline without labels or references" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' abc1234aaaa)"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  assert_contains "$output" "SUMMARY"
  assert_not_contains "$output" "SUMMARY / EVIDENCE"
  assert_contains "$output" "sha=abc1234 https://github.com/trade-tariff/backend/actions/runs/1234"
  assert_not_contains "$output" 'Evidence URLs'
  assert_not_contains "$output" 'GitHub run'
  assert_not_contains "$output" ' | '
  [[ ! "$output" =~ \[[0-9]+\] ]]
  local rows
  rows="$(printf '%s\n' "$output" | grep -E '^[0-9]{4}-')"
  [ "$(printf '%s\n' "$rows" | grep -c ' https://')" -eq "$(printf '%s\n' "$rows" | wc -l | tr -d ' ')" ]
  assert_not_contains "$output" $'\033'
  assert_not_contains "$output" 'activity='
  assert_not_contains "$output" 'started='
  assert_not_contains "$output" 'Full coverage notes'
  assert_not_contains "$output" '- GitHub: check'
  assert_not_contains "$output" '- ECS: check'
  assert_not_contains "$output" '- RDS: check'
  assert_not_contains "$output" '- CloudTrail: check'
  assert_contains "$output" 'Always check actual job activity, SQL and selected history'

  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 0 ]
  assert_contains "$output" DETAILS
  assert_contains "$output" 'sha=abc1234'
  assert_contains "$output" "activity=$(iso_ago 9)"
  assert_contains "$output" "started=$(iso_ago 20)"
  assert_contains "$output" 'Full coverage notes'
  assert_contains "$output" 'SQL/query changes'
  assert_contains "$output" "activity=$(iso_ago 9) https://github.com/trade-tariff/backend/actions/runs/1234"
  assert_not_contains "$output" 'Evidence URLs'
  assert_not_contains "$output" 'GitHub run'
  [[ ! "$output" =~ \[[0-9]+\] ]]
  rows="$(printf '%s\n' "$output" | grep -E '^[0-9]{4}-')"
  [ "$(printf '%s\n' "$rows" | grep -c ' https://')" -eq "$(printf '%s\n' "$rows" | wc -l | tr -d ' ')" ]
}

@test "recent-changes links the entire compact summary or verbose details for every source" {
  export STUB_AWS_ACCOUNT=382373577178 NO_COLOR=1
  stub_aws_sources
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 10 '"success"' abc1234aaaa)" "$(github_run 11 '"success"' abc1234bbbb)"
  local mode plain_rows linked_rows row summary url
  for mode in compact verbose; do
    local args=()
    [[ "$mode" != verbose ]] || args+=(--verbose)
    run "$repo_root/bin/recent-changes" ${args[@]+"${args[@]}"} --hyperlinks never
    [ "$status" -eq 0 ]
    plain_rows="$(printf '%s\n' "$output" | grep -E '^[0-9]{4}-')"
    [ "$(printf '%s\n' "$plain_rows" | grep -c 'https://github.com/trade-tariff/backend/actions/runs/1234')" -eq 2 ]
    run "$repo_root/bin/recent-changes" ${args[@]+"${args[@]}"} --hyperlinks always
    [ "$status" -eq 0 ]
    linked_rows="$(printf '%s\n' "$output" | grep -E '^[0-9]{4}-')"
    while IFS= read -r row; do
      summary="${row##*  }"
      url="${summary##* }"
      summary="${summary% "$url"}"
      assert_contains "$linked_rows" "$(printf '%s' $'\033]8;;' "$url" $'\033\\' "$summary" $'\033]8;;\033\\')"
    done <<< "$plain_rows"
    assert_not_contains "$output" 'Evidence URLs'
    assert_not_contains "$output" ' | '
    [[ ! "$output" =~ \[[0-9]+\] ]]
  done
}

@test "recent-changes hyperlink modes are independent of colour and never auto link pipes" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' abc1234aaaa)"
  TERM=xterm-kitty TERM_PROGRAM=WezTerm CLICOLOR_FORCE=1 run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  assert_not_contains "$output" $'\033]8;'
  assert_contains "$output" 'sha=abc1234 https://github.com/trade-tariff/backend/actions/runs/1234'
  NO_COLOR=1 run "$repo_root/bin/recent-changes" --hyperlinks always
  [ "$status" -eq 0 ]
  assert_contains "$output" $'\033]8;;https://github.com/trade-tariff/backend/actions/runs/1234\033\\sha=abc1234\033]8;;\033\\'
  assert_not_contains "$output" 'Evidence URLs'
  assert_not_contains "$output" $'\033['
  run "$repo_root/bin/recent-changes" --hyperlinks never
  [ "$status" -eq 0 ]
  assert_contains "$output" 'sha=abc1234 https://github.com/trade-tariff/backend/actions/runs/1234'
  assert_not_contains "$output" $'\033]8;'
  run "$repo_root/bin/recent-changes" --hyperlinks sometimes
  [ "$status" -eq 2 ]
  run "$repo_root/bin/recent-changes" --hyperlinks
  [ "$status" -eq 2 ]
}

@test "recent-changes auto hyperlinks use any non-dumb interactive terminal" {
  export STUB_AWS_ACCOUNT=382373577178 NO_COLOR=1
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' abc1234aaaa)"
  TERM=xterm-256color TERM_PROGRAM=WezTerm run tty_report
  [ "$status" -eq 0 ]
  assert_contains "$output" $'\033]8;;https://github.com/'
  TERM=dumb TERM_PROGRAM=WezTerm run tty_report
  [ "$status" -eq 0 ]
  assert_not_contains "$output" $'\033]8;'
  assert_contains "$output" 'sha=abc1234 https://github.com/trade-tariff/backend/actions/runs/1234'
  # An unknown terminal, such as rex or tmux, gets links too. A terminal
  # without OSC 8 support ignores the codes.
  TERM=xterm-256color TERM_PROGRAM=unknown run tty_report
  [ "$status" -eq 0 ]
  assert_contains "$output" $'\033]8;;https://github.com/'
  assert_not_contains "$output" 'alice https://github.com/'
  TERM=xterm-kitty TERM_PROGRAM=WezTerm run tty_report --hyperlinks never
  [ "$status" -eq 0 ]
  assert_not_contains "$output" $'\033]8;'
}

@test "recent-changes keeps global lookup region and event identifiers without invented event links" {
  export STUB_AWS_ACCOUNT=382373577178
  printf '{"Events":[%s]}' "$(cloudtrail_event 10 cloudfront CreateInvalidation alice E123 '{\"eventID\":\"global-event-123\"}')" \
    > "$STUB/aws/cloudtrail/us-east-1-CreateInvalidation.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  assert_contains "$output" 'E123 https://console.aws.amazon.com/cloudtrailv2/home?region=us-east-1#/events'
  assert_not_contains "$output" 'CloudTrail history'
  [[ ! "$output" =~ \[[0-9]+\] ]]
  assert_not_contains "$output" 'global-event-123'
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 0 ]
  assert_contains "$output" 'region=us-east-1 eventID=global-event-123'
  assert_not_contains "$output" 'events/global-event-123'
}

@test "recent-changes rejects unsafe returned URLs and strips external terminal controls" {
  export STUB_AWS_ACCOUNT=382373577178 NO_COLOR=1
  local url mode n=0
  local events=()
  for url in 'https://github.com.evil.test/a/b/actions/runs/1' \
    'javascript:alert(1)' 'https://user@github.com/a/b/actions/runs/1' \
    'https://github.com/a/b/actions/runs/1?x=bad' \
    'https://github.com/a/b/actions/runs/1%1b]8' \
    $'https://github.com/a/b/actions/runs/1\n' \
    $'https://github.com/a/b/actions/runs/1\033\\\033]8;;https://evil.test' '' null missing; do
    n=$((n + 1))
    events+=("$(github_run "$n" '"failure"' "abc123${n}aaa" | jq --arg url "$url" \
      '(if $url == "missing" then del(.html_url)
        else .html_url = (if $url == "null" then null else $url end) end)
       | .conclusion += "\u001b]2;title\u0007\u009b31m"')")
  done
  stub_github_runs trade-tariff-backend deploy-to-production.yml "${events[@]}"
  for mode in compact verbose; do
    local args=()
    [[ "$mode" != verbose ]] || args+=(--verbose)
    run "$repo_root/bin/recent-changes" ${args[@]+"${args[@]}"} --hyperlinks always
    [ "$status" -eq 0 ]
    [ "$(grep -Fc '[evidence unavailable]' <<< "$output")" -eq "${#events[@]}" ]
    assert_contains "$output" 'sha=abc1231'
    assert_contains "$output" failure
    assert_not_contains "$output" $'\033'
    assert_not_contains "$output" $'\007'
    assert_not_contains "$output" $'\302\233'
    assert_not_contains "$output" 'https://evil.test'
  done
}

@test "recent-changes omits generic text but retains failure cutoff and changed settings" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  local reason
  reason="$(printf 'generic %.0s' {1..30})end-of-safe-reason"
  jq --arg reason "$reason" --arg finished "$(iso_ago -1)" \
    '.serviceDeployments[0] += {statusReason: $reason, finishedAt: $finished}' \
    "$STUB/aws/deployments/backend-uk.json" > "$tmpdir/deployment.json"
  mv "$tmpdir/deployment.json" "$STUB/aws/deployments/backend-uk.json"
  jq --arg message "$reason" '.Events[0].Message = $message' \
    "$STUB/aws/rds-events.json" > "$tmpdir/rds.json"
  mv "$tmpdir/rds.json" "$STUB/aws/rds-events.json"
  printf '{"Events":[%s]}' "$(cloudtrail_event 10 ecs UpdateService alice backend \
    '{\"eventName\":\"UpdateService\",\"requestParameters\":{\"desiredCount\":0,\"forceNewDeployment\":true,\"taskDefinition\":\"backend:123\"}}')" \
    > "$STUB/aws/cloudtrail/eu-west-2-UpdateService.json"
  stub_github_runs trade-tariff-backend deploy-to-production.yml \
    "$(github_run 10 '"failure"' latefailure | jq --arg updated "$(iso_ago -1)" '.updated_at = $updated')"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  local row
  row="$(printf '%s\n' "$output" | grep ROLLBACK_SUCCESSFUL)"
  assert_contains "$row" 'backend-uk:811'
  assert_contains "$row" 'attempted=backend-uk:811 [after cutoff*]'
  row="$(printf '%s\n' "$output" | grep 'rds         postgres-aurora-production')"
  assert_contains "$row" 'RDS event'
  row="$(printf '%s\n' "$output" | grep sha=latefai)"
  assert_contains "$row" 'failure'
  assert_contains "$row" '[after cutoff*]'
  assert_contains "$output" 'desiredCount=0 forceNewDeployment=true'
  assert_contains "$output" 'taskDefinition=backend:123'
  assert_not_contains "$output" end-of-safe-reason
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 0 ]
  assert_not_contains "$output" "$reason"
  assert_contains "$output" 'status observed after cutoff; historical status unavailable'
}

@test "recent-changes classifies late RDS failures without exposing the message" {
  export STUB_AWS_ACCOUNT=382373577178
  local message row
  message='Applying DB parameter group production-aurora-postgresql-configuration-for-tariff-database-instance: update failed because the requested parameter combination is incompatible.'
  printf '{"Events":[{"SourceIdentifier":"postgres-aurora-production","SourceType":"db-instance","Message":"%s","EventCategories":["configuration change"],"Date":"%s"}]}' \
    "$message" "$(aws_ago 30)" > "$STUB/aws/rds-events.json"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 0 ]
  row="$(printf '%s\n' "$output" | grep 'rds         postgres-aurora-production')"
  assert_contains "$row" 'configuration change'
  assert_contains "$row" 'Failure'
  assert_not_contains "$row" "$message"
}

@test "recent-changes classifies diagnostics without exposing raw reasons or changing statuses" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  local reason ending row category
  for category in 'Rollback' 'Aborted' 'Access denied' 'Timeout'; do
    case "$category" in
      Timeout) ending='timed out' ;;
      *) ending="$category" ;;
    esac
    reason="$(printf 'generic %.0s' {1..30})$ending"
    jq --arg reason "$reason" '.serviceDeployments[0].statusReason = $reason' \
      "$STUB/aws/deployments/backend-uk.json" > "$tmpdir/deployment.json"
    mv "$tmpdir/deployment.json" "$STUB/aws/deployments/backend-uk.json"
    jq --arg reason "$reason" '.Events[0] += {Message: $reason, EventCategories: ["configuration change"]}' \
      "$STUB/aws/rds-events.json" > "$tmpdir/rds.json"
    mv "$tmpdir/rds.json" "$STUB/aws/rds-events.json"
    run "$repo_root/bin/recent-changes"
    [ "$status" -eq 0 ]
    row="$(printf '%s\n' "$output" | grep ROLLBACK_SUCCESSFUL)"
    assert_contains "$row" 'backend-uk:811'
    assert_contains "$row" "$category"
    assert_not_contains "$row" "$reason"
    row="$(printf '%s\n' "$output" | grep 'rds         postgres-aurora-production')"
    assert_contains "$row" 'configuration change'
    assert_contains "$row" "$category"
    assert_not_contains "$row" "$reason"
  done
}

@test "recent-changes partial coverage keeps evidence and gives only relevant follow-up" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  printf 'AccessDenied\033]2;unsafe\007\n' > "$STUB/aws/cloudtrail/eu-west-2-ModifyDBCluster.error"
  run "$repo_root/bin/recent-changes"
  [ "$status" -eq 1 ]
  assert_contains "$output" "$(printf '  %-10s %-11s 3 events' cloudtrail partial)"
  assert_contains "$output" 'https://console.aws.amazon.com/cloudtrailv2/home?region=us-east-1#/events'
  assert_contains "$output" 'region=us-east-1#/events'
  assert_contains "$output" '- CloudTrail: check failed/truncated'
  assert_not_contains "$output" '- ECS: check'
  assert_not_contains "$output" '- RDS: check'
  assert_not_contains "$output" '- GitHub: check'
  assert_not_contains "$output" $'\033'
  assert_not_contains "$output" 'unsafe'
  run "$repo_root/bin/recent-changes" --verbose
  [ "$status" -eq 1 ]
  assert_contains "$output" 'AccessDenied'
  assert_not_contains "$output" $'\033'
  assert_not_contains "$output" $'\007'
}

@test "recent-changes colours the status on a terminal only" {
  export STUB_AWS_ACCOUNT=382373577178
  stub_aws_sources
  stub_github_runs trade-tariff-backend deploy-to-production.yml "$(github_run 10 '"success"' abc1234aaaa)"

  # Not a terminal: no colour codes.
  run "$repo_root/bin/recent-changes" production
  assert_not_contains "$output" $'\033['

  CLICOLOR_FORCE=1 run "$repo_root/bin/recent-changes" production
  # A rollback and a CloudTrail error are red. A success is green.
  assert_contains "$output" $'\033[31mROLLBACK_SUCCESSFUL'
  assert_contains "$output" $'\033[31mAccessDenied'
  assert_contains "$output" $'\033[32msuccess'
  assert_contains "$output" $'\033[32maccepted'
  # An RDS notification has no colour.
  assert_contains "$output" "  notification"

  # NO_COLOR wins over CLICOLOR_FORCE.
  NO_COLOR=1 CLICOLOR_FORCE=1 run "$repo_root/bin/recent-changes" production
  assert_not_contains "$output" $'\033['
}
