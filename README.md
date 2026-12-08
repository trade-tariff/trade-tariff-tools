# trade-tariff-tools

This repository provides shared GitHub Actions workflows, composite actions and
operational commands for the Trade Tariff team. Other repositories consume these
interfaces, so changes must preserve compatibility or coordinate a migration.

- [.github/workflows/](.github/workflows/): reusable workflows and automation.
- [.github/actions/](.github/actions/): composite actions.
- [bin/](bin/): public commands.
- [scripts/](scripts/): implementations and internal helpers.
- [tests/](tests/): Bats regression tests.

Read [CONTRIBUTING.md](CONTRIBUTING.md) for the fork workflow, review process and
private security reporting. Operational commands can run jobs, change data or
remove AWS resources. Confirm the target account and obtain approval before
using a command that changes shared resources.

## Setup Guide

### Prerequisites

- **Python 3.11.4+** (or recent 3.x)
- **pip** (Python package manager)
- **For the `ecs` script:**
  - AWS CLI configured with credentials
  - Session Manager Plugin
  - `jq` (JSON processor)
  - `fzf` (fuzzy finder)

### Installation Steps

1. **Install Python dependencies:**

   ```bash
   python3 -m venv .venv
   source .venv/bin/activate
   python3 -m pip install requests openpyxl
   ```

2. **Install system dependencies (for macOS):**

   ```bash
   # Install AWS CLI
   brew install awscli

   # Install Session Manager Plugin
   brew install session-manager-plugin

   # Install jq (JSON processor)
   brew install jq

   # Install fzf (fuzzy finder)
   brew install fzf
   ```

3. **Configure AWS credentials (for `ecs` script):**
   - Use the approved role through the [AWS access portal](https://d-9c677042e2.awsapps.com/start/).

4. **Verify Session Manager Plugin installation:**

   ```bash
   session-manager-plugin
   ```

   You should see usage information if it's installed correctly.

## Check changes

Run `bats tests` for the shell regression suite. Use `bash -n` on changed Bash
scripts and `shellcheck` for static analysis. See [AGENTS.md](AGENTS.md) and
[CI](.github/workflows/ci.yml) for the full command list.

AWS access is not needed just to review documentation. Do not run the operational
examples below as smoke tests against a shared account.

## Require a Jira ticket

`.github/workflows/require-ticket.yml` fails a pull request that changes files
under `app/` when the description names no Jira ticket. It is built to run as an
organisation-required workflow, so no repository needs its own copy.

The check passes without a ticket when any of these is true:

- The author is `dependabot[bot]`.
- The pull request has the `no-ticket` label.
- No changed file is under `app/`.
- The base branch has no `app/` folder.

The check reads the description, labels and changed files from the GitHub API,
not from the event payload. It counts both sides of a rename, so moving a file out
of `app/` still needs a ticket. If the API fails, the job fails. It never exempts
a change because of an error.

In a merge queue the event is `merge_group`. The job passes at once there, because
the PR passed the check to enter the queue. GitHub lists at most 3,000
files for a PR. If the list is shorter than the PR, the job cannot tell whether
`app/` changed. A ticket in the description or the `no-ticket` label still passes
the check. Without either, it fails instead of exempting the PR.

A ruleset runs the workflow only when a PR is opened, updated or reopened. After
you add a ticket or the `no-ticket` label to a PR that has already had a run, use
**Re-run all jobs** on the check, or push a commit. The re-run reads the new
description and labels. A PR that has never had a run has nothing to re-run. Push a
commit, or close and reopen the PR.

Ticket keys are `HMRC-123`, `AI-123` or `HOTT-123`. To change the prefixes, edit
`TICKET_PREFIXES` in the workflow. The check ignores HTML comments, so the
placeholder text in the pull request template does not count as a ticket.

The workflow has no `paths:` filter on purpose. A required check that a filter
skips stays pending and blocks the merge. The script decides inside the job.
The script is inline because an org-required workflow cannot check out this
repository. `tests/require-ticket.bats` extracts it from the workflow and runs it.

### Deploy it

You need to be an owner of the `trade-tariff` GitHub organisation.

1. Merge the pull request that adds the workflow to `main`. A ruleset runs the
   workflow from the branch you choose, so `main` is the right one.
2. Create the `no-ticket` label in every repository the ruleset targets. A ruleset
   does not create labels.

   ```bash
   gh label create no-ticket --repo trade-tariff/<repo> \
     --description "PR needs no Jira ticket" --color ededed
   ```

3. In GitHub, open the organisation **Settings > Rules > Rulesets** and choose
   **New ruleset > New branch ruleset**.
4. Name it `Require Jira ticket`. Set **Enforcement status** to **Active**. The
   check blocks merges from the moment you save, so do step 5 as written.
5. Under **Target repositories**, first pick only `trade-tariff-github-testing`.
   Add the Rails repositories in step 10: `trade-tariff-backend`,
   `trade-tariff-frontend`, `trade-tariff-admin`, `trade-tariff-dev-hub`, `identity`
   and `mcp`.
   Do not target the Terraform repositories (`trade-tariff-platform-aws-terraform`,
   `trade-tariff-platform-terraform-aws-accounts`,
   `trade-tariff-platform-terraform-modules`, `trade-tariff-team` and
   `trade-tariff-flagsmith`). They have no `app/` folder, so the check would only
   add a job that exits at once. If you target repositories by pattern, exclude
   `*terraform*`, `trade-tariff-team` and `trade-tariff-flagsmith`.
6. Under **Target branches**, choose **Include default branch**.
7. Turn on **Require workflows to pass before merging**. Add
   `trade-tariff/trade-tariff-tools`, the path `.github/workflows/require-ticket.yml`,
   and the ref `refs/heads/main`.
8. Before you save, make sure `trade-tariff-github-testing` has an `app/` folder
   on its default branch. The check reads the base branch, so a PR that adds
   `app/` for the first time is exempt and would not test the failure case. If the
   folder is missing, add `app/.keep` to the default branch first.
9. Save the ruleset. Then open test pull requests that each change a file
   under `app/`:
   - With a ticket such as `HMRC-1` in the description. The check must pass.
   - With no ticket. The check must fail, and the merge must be blocked.
   - With no ticket and the `no-ticket` label. The check must pass.
   - Edit the failing PR: add a ticket to the description. Note whether the check
     re-runs by itself. If not, use **Re-run all jobs**. It must then pass. This
     shows whether a ruleset reacts to description and label edits, which this
     README assumes it does not.

   Confirm that the check name shows as a required check on each PR. If the
   repository uses a merge queue, also check that a queued PR still merges.
10. Edit the ruleset and add the Rails repositories listed in step 5.
11. Tell the team the check is on. A pull request that is already open has no
    run of this workflow. There is no **Re-run all jobs** to use. The author must
    push a commit, or close and reopen the PR, before the check reports. Until
    then the ruleset blocks the merge.

### Roll back

Set the ruleset to **Disabled**, or delete it. Nothing else depends on the
workflow, so no repository needs a change.

## Licence

The code and associated documentation use the [MIT licence](LICENCE.md), with
Crown copyright (HM Revenue & Customs). Dependencies and third-party actions
retain their own licences.

## Usage Guide

### E2E workflow projects

The reusable `deploy-ecs-v2.yml` and `deploy-multi-ecs-v2.yml`
workflows accept `test-projects`. The reusable `e2e-tests-v2.yml` workflow
accepts `projects`. These inputs default to `api,frontend`.

These workflows are additive. The existing `deploy-ecs.yml`,
`deploy-multi-ecs.yml`, `e2e-tests.yml` and `e2e-fpo-tests.yml` workflows are
unchanged. They keep `test-flavour`, `skip-admin`, `skip-dev-hub` and
`skip-myott`. Existing callers do not need to change.

Use a comma-separated list of `api`, `admin`, `frontend`, `dev-hub`, and `myott`.
Spaces around names are optional. For example, use `test-projects: 'api,myott'`
to test the API and MyOTT after deployment.

Set `test-projects: ''` to skip E2E tests during deployment. Multi-app deployment
skips E2E tests for each app and runs the selected projects once after all apps
deploy. A direct E2E workflow call rejects an empty `projects` value.

The E2E suite does not enable `admin`, `dev-hub`, or `myott` when
`skip-passwordless` is `true`, or in production. The launcher removes these
projects with a warning. If none remain, it skips the E2E tests.

The E2E workflow always honours `skip-passwordless`, which defaults to `true`,
regardless of the selected projects. Set `skip-passwordless: false` when
passwordless verification is needed, such as for passwordless journeys in
`admin`, `dev-hub`, or `myott`. Callers must provide the environment access that
the selected projects need.

**Migration (optional):** To move to project selection, change the called
workflow to its `-v2` equivalent. Replace `test-flavour: tariff` with
`test-projects: 'api,frontend'`, or select the projects that the deployment
needs. Replace `test-flavour: none` with `test-projects: ''`. Replace the E2E
inputs `skip-admin`, `skip-dev-hub`, and `skip-myott` with an explicit
`projects` list. The `-v2` workflows do not run the FPO E2E suite.
Callers that need it keep using `deploy-ecs.yml` with `test-flavour: fpo`.

### 1. `bin/fetch-commodities`

Fetches commodity codes and descriptions from the Trade Tariff service API and generates a markdown table.

**Setup:**

- Edit `commodities.txt` with your commodity codes (one per line)

**Usage:**

```bash
./bin/fetch-commodities
```

**Output:** Prints a markdown table with commodity codes and descriptions that can be copied into Stop Press Notices.

For example, this will produce:

| Commodity Code | Description |
| -------------- | ----------- |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/3824999214" target="_blank">3824999214</a> | Other |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/1516209831" target="_blank">1516209831</a> | Consigned from the United Kingdom |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/1516209822" target="_blank">1516209822</a> | Consigned from the United Kingdom |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/1516209823" target="_blank">1516209823</a> | Consigned from China |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/1516209832" target="_blank">1516209832</a> | Consigned from China |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/1518009122" target="_blank">1518009122</a> | Consigned from the United Kingdom |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/1518009123" target="_blank">1518009123</a> | Consigned from China |
| <a href="https://www.trade-tariff.service.gov.uk/commodities/1518009131" target="_blank">1518009131</a> | Consigned from the United Kingdom |

### 2. `bin/ecs`

Interactive script to execute commands in AWS ECS tasks. Uses `fzf` for interactive selection of clusters, services, and tasks.

**Usage:**

```bash
# Interactive shell (default)
./bin/ecs

# Run a specific command
./bin/ecs 'bundle exec rails console'

# Run a rake task
./bin/ecs 'bundle exec rake tariff:jobs'

# Select and run a scheduled job from the current AWS account
./bin/ecs run

# Run a scheduled job by name from the current AWS account
./bin/ecs run backend-database-replication

# Run the replication job without prompts and without tailing logs
./bin/ecs run --yes --no-tail backend-database-replication

# Filter explicitly if a job name exists in more than one environment in the account
./bin/ecs run --environment staging --yes --no-tail backend-database-replication

# Fuzzy-select and dispatch a workflow in trade-tariff/trade-tariff-tools
./bin/ecs dispatch

# Dispatch a workflow from a specific branch or tag
./bin/ecs dispatch --ref main
```

`ecs run` discovers scheduled jobs from the AWS account represented by your
current credentials. Use `--environment` only as a filter when that account has
more than one matching environment.

`ecs dispatch` lists active workflows that support `workflow_dispatch` in
`trade-tariff/trade-tariff-tools`, regardless of your current directory. Select a
workflow with `fzf`, then confirm the workflow and ref. GitHub CLI prompts for
workflow inputs. The default ref is the repository's default branch.

This command requires `gh`, `jq`, and `fzf`. Authenticate `gh` with an account
that has permission to dispatch workflows. AWS credentials and Session Manager
Plugin are not required for this command.

![Offline workflow dispatch example with stubbed GitHub responses](.github/assets/ecs-dispatch.gif)

**Features:**

- Interactive selection of clusters, services, and tasks using `fzf`
- Starts scheduled EventBridge-backed ECS jobs on demand with `ecs run`
- Dispatches GitHub workflows with fuzzy selection and confirmation using `ecs dispatch`
- Discovers scheduled jobs from the current AWS account credentials
- Resolves the latest active task definition before starting scheduled jobs
- Lists every job (`admin-job`, `backend-job`, `dev-hub-job`, `identity-job`, ...) next to the ECS services
- Reuses a running job task that has ECS Exec enabled, or starts a new one if none exists
- Automatically stops the job tasks that it started when you exit
- Sets `RAILS_LOG_LEVEL=debug` for all commands

**Note:** The script requires Session Manager Plugin to be installed. If you encounter an error about SessionManagerPlugin not being found, install it using:

```bash
brew install session-manager-plugin
```

### 3. `bin/ott-search-stat`

Performs OTT (Online Trade Tariff) searches and outputs results to an Excel file.

**Setup:**

- Edit `queries.txt` with your search queries (one per line)

**Usage:**

```bash
./bin/ott-search-stat
```

**Output:** Creates `search_results.xlsx` with three sheets:

- "Commodity Match" - Top 5 commodity matches
- "Results" - Reference match results
- "Other Results" - Other search results

**Configuration:** The script currently points to `http://localhost:3000`. You may need to modify the `url` variable in the script (line 32) to point to your desired environment.

### 4. `bin/cleanup-ecs-families`

This script reports on and optionally deregisters unused Amazon ECS task definition families. It is designed to help keep your ECS task definitions clean by identifying and removing old, inactive families that are no longer associated with active services or recently run tasks.

**Important Safeguards:**

- Task definition families ending in `-job` are preserved from family cleanup, because scheduled job families are not necessarily attached to ECS services.
- It also considers families of recently running or stopped tasks as 'in-use' for a short period.

**Usage:**

```bash
# Report mode (default): Lists unused task definition families without making any changes.
./bin/cleanup-ecs-families report

# Deregister mode: Deregisters the identified unused task definition families.
./bin/cleanup-ecs-families deregister [--family FAMILY_NAME] [--environment ENV_NAME]
```

**Options:**

- `--family FAMILY_NAME`: Target a specific task definition family for reporting or deregistration.
- `--environment ENV_NAME`: Specify the environment (e.g., `development`, `staging`, `production`). Defaults to `development`.

### 5. `bin/rotate-task-definitions`

Deregisters old, unused ECS task definition revisions, keeping a specified number of recent revisions and all currently in-use revisions.

**Usage:**

```bash
./bin/rotate-task-definitions [number_to_keep]
```

The `number_to_keep` argument is optional and defaults to 4. All revisions currently in use by services or running tasks are always preserved, regardless of this number.

When AWS returns task definitions for a family prefix, the script only deregisters revisions whose exact family matches the family currently being rotated.

### 6. `bin/healthcheck`

Checks the public healthcheck endpoint of every Trade Tariff service and prints a table. Use it in the first minutes of an incident to see which service, and which backend dependency, is down. See the [Incident Triage Playbook](https://transformuk.atlassian.net/wiki/spaces/HO/pages/22703636484/Incident+Triage+Playbook).

It checks the frontend, backend UK and XI, admin, hub, identity, MCP, Flagsmith, Flagsmith edge and FPO search. The backend rows show Postgres, Redis, OpenSearch and Sidekiq. It sends public HTTP requests only, so it does not need AWS credentials. It needs `curl` and `jq`.

**Usage:**

```bash
./bin/healthcheck                 # production
./bin/healthcheck staging
./bin/healthcheck all             # development, staging and production
./bin/healthcheck --timeout 5 production
FPO_API_KEY_PRODUCTION=KEY ./bin/healthcheck production   # also checks FPO search
```

Replace `KEY` with the FPO search API key. An FPO API key works in one environment only, so each environment has its own variable: `FPO_API_KEY_DEVELOPMENT`, `FPO_API_KEY_STAGING` or `FPO_API_KEY_PRODUCTION`. The command sends each key only to its own environment. If an environment has no key, the command skips its FPO search check.

The command exits with 1 if any check fails. A failed row shows the CloudFront `x-cache` header when there is one. `Hit from cloudfront` means CloudFront cached an error.

### 7. `bin/recent-changes`

Lists what changed in one environment in a recent time window, as one timeline in UTC, newest first. Use it in the first minutes of an incident, together with `bin/healthcheck`, to answer "what changed?". See step 1 of the [Incident Triage Playbook](https://transformuk.atlassian.net/wiki/spaces/HO/pages/22703636484/Incident+Triage+Playbook).

The command only reads. It shows:

- `github`: runs of `deploy-to-<env>.yml` in non-archived `trade-tariff` repositories visible to `gh`, including Terraform. Development also checks `deploy-to-development-full.yml`.
- `ecs`: ECS service deployments, including a manual `--force-new-deployment` or rollback. On rollback rows, `attempted=` identifies the task definition ECS tried to deploy, not the one it restored.
- `rds`: RDS events, such as reboots, failovers, maintenance and parameter changes.
- `cloudtrail`: changes to RDS, ECS, ElastiCache, OpenSearch, load balancers, secrets, CloudFront, WAF and Route 53. For example `ModifyDBCluster`, `UpdateService` or `ExecuteCommand`. AWS limits CloudTrail lookups for the whole account, so the command looks up 21 event names, one at a time, and reads at most 50 events of each. If there are more, it tells you the time of the oldest event it read.

The report shows the environment and a fixed UTC start and end time. All queries and local filters use the same end time. A source summary precedes the timeline. For each source, it shows the matching event count and one coverage status:

- `complete`: the supported queries completed. This does not mean that all possible changes are covered.
- `partial`: some queries completed, but a request failed, timed out, returned incomplete or malformed data, or reached a history limit.
- `unavailable`: the source returned no usable query results.
- `skipped`: the required tool or credentials were not available, or the AWS account did not match.

A GitHub 404 does not prove that a deploy workflow is absent. The command checks the repository’s workflow list and reports incomplete coverage if it cannot confirm the workflow is absent. An ECS deployment still appears if its task definition cannot be read, but ECS coverage is marked `partial`.

The default timeline shows a short summary with an evidence link. GitHub deploys show the short commit SHA and, for re-runs, the attempt number. ECS and RDS messages are reduced to categories such as `Circuit breaker` or `Restart or reboot`. `--verbose` adds timestamps, warning categories and coverage notes. Neither mode prints actor names, commit messages or raw diagnostic text. Follow the evidence link if you need that information. An empty timeline says that no matching changes were found in the available sources. It does not prove that nothing changed.

A change shows if it was active in the window. TIME is when it started, so a deploy that started before the window and ended in it shows an earlier time. A re-run deploy shows the start of its latest attempt. GitHub details show the latest activity time. ECS details show available start, finish, stop, update and rollback-start times. The command makes a read-only detail lookup for stopped and rollback deployments. If the relevant timestamp is unavailable, it keeps the deployment, marks it `[timing unknown]` and reports partial ECS coverage. Deployments that start by the cutoff remain visible if they overlap the window, even when later activity falls after the cutoff. The compact report marks these later statuses with `[after cutoff*]`. The verbose report labels the later timestamps and status observations in full. They do not show the historical status at the cutoff. GitHub discovery includes runs created up to 30 days before the window. ECS discovery includes deployments created up to 7 days before the window, with at most 5 pages per service.

CloudTrail `accepted` means that AWS accepted the request, not that the change completed. Request details use an explicit allowlist. They can include an ECS task definition, desired count and force-new-deployment flag, RDS apply timing and capacity, or the number of CloudFront invalidation paths. The report does not print full request payloads, secret contents, ECS command strings or the paths themselves. Allowed values are limited to 160 characters.

Collection has a shared 60-second request budget. Set `RECENT_CHANGES_TIMEOUT` to a whole number from 1 to 300 to change it. Each `gh` or `aws` invocation gets at most 30 seconds, or the remaining budget if shorter, including retries and pagination. Progress goes to stderr. Once the budget expires, the command sorts and prints the results already collected. GitHub and ECS each run at most four repository or service workers at a time. This works with macOS and Linux Bash and does not need GNU `timeout`. Valid events remain visible when another request fails or another record is malformed. For GitHub, completed pages still show when a later page fails. The source summary shows the first safe failure reason for each incomplete source, even without `--verbose`. Use `--verbose` to see all warnings, including rejected record counts. Exit 0 means that all supported queries completed. Exit 1 means that a source was skipped, failed or incomplete, or that a required tool was missing. Exit 2 means that the arguments were invalid. `TRACE` does not trace the queries or their results.

The report ends with manual checks for sources with partial, unavailable or skipped coverage. Each check gives a relevant history or console location. One reminder always covers job activity, SQL and selected history. The report also links to the incident playbook. Use `--verbose` for all coverage notes, including unrecognised workflow names, history limits, database connection use and job checks. CloudTrail covers selected API events only. The report does not identify a root cause or take recovery actions.

GitHub evidence uses the returned run URL after validation. AWS evidence uses region-specific console or history pages, not exact event links. The ECS link opens the console at `https://console.aws.amazon.com/ecs/v2`. Select the cluster, then **Services > Deployments**. CloudTrail evidence keeps the lookup region, including `us-east-1` for global services. The verbose report also keeps `eventID` when present. External terminal controls are removed from displayed fields and warnings. URL components are validated or encoded. Unsafe or missing run URLs leave the summary or details as plain text with an `[evidence unavailable]` marker.

Use `--hyperlinks auto|always|never` to control evidence links. The default `auto` makes the summary or verbose details text clickable with OSC 8 when stdout is an interactive terminal and `TERM` is not `dumb`. A terminal without OSC 8 support ignores the codes and shows plain text. If your terminal shows the codes or does not make the links clickable, use `never`. Pipes and logs get plain text followed by the full URL inline on each row. `always` forces OSC 8, including in pipes. `never` always appends the URL inline. There are no numbered references or separate URL section. Hyperlink detection is separate from colour detection. `CLICOLOR_FORCE` does not enable hyperlinks, and `NO_COLOR` does not disable them.

On a terminal, the STATUS column has colours: red for a failed or rolled back change, yellow for an unfinished change and green for a successful change. Set `CLICOLOR_FORCE=1` to show colours in a pipe, or `NO_COLOR=1` to turn them off.

The `ecs`, `rds` and `cloudtrail` sources need AWS credentials for the account of the environment. If the credentials are missing, expired or for a different account, the command shows the GitHub deploys, writes a warning and exits with 1. SQL changes inside the database, such as `ALTER DATABASE`, are not in CloudTrail. The command needs `jq`.

**Usage:**

Use `-s` or `--since` for a window such as `30m`, `2h` or `1d`, up to 14 days. Use `-h` or `--help` for all options.

```bash
./bin/recent-changes                      # production, last 2 hours
./bin/recent-changes staging --since 30m
./bin/recent-changes --verbose             # full safe details and coverage notes
./bin/recent-changes --hyperlinks never    # plain text with inline URLs
AWS_PROFILE=production ./bin/recent-changes production --since 1d
```
