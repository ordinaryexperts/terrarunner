#!/usr/bin/env bash
# Tests of the pipelines and the CLI on AWS Emulator, in Docker, without an AWS
# account: which runs wait, apply, skip or fail, and what the CLI and the
# messages say. See tests/emulator/adapt.py for what's real and what isn't.
# The emulator never refuses a request, so permissions are for aws_test.sh.
#
#   tests/emulator_test.sh [--keep]    --keep leaves the emulator running
# EMULATOR_PORT (default 9297) must be free.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
port="${EMULATOR_PORT:-9297}" name="terrarunner-emulator-${EMULATOR_PORT:-9297}"
tmp="$(mktemp -d)"
keep=false
[[ "${1:-}" == --keep ]] && keep=true
# shellcheck disable=SC2329,SC2317 # run by the trap
cleanup() {
  $keep && { echo "kept $name; environment: . $tmp/env"; return; }
  docker stop "$name" >/dev/null 2>&1
  docker network rm "$name" >/dev/null 2>&1
  rm -rf "$tmp"
}
trap cleanup EXIT
fail() { echo "FAIL $*" >&2; exit 1; }

docker build -q -t terrarunner-aws-emulator "$here/emulator" >/dev/null || fail "could not build the emulator's image"
mkdir -p "$tmp/home"
docker network create "$name" >/dev/null || fail "is another test running?"
docker run -d --rm --name "$name" --network "$name" --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp \
  --user "$(id -u):$(id -g)" -p "127.0.0.1:$port:$port" -v "$tmp/home:/home/emulator/.aws/emulator/$port" \
  terrarunner-aws-emulator -p "$port" --idle-timeout 1800 >/dev/null || fail "could not start the emulator"
# The AWS CLI may only ever reach the emulator from here on.
cat >"$tmp/env" <<ENV
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE AWS_WEB_IDENTITY_TOKEN_FILE \
  AWS_ROLE_ARN AWS_ROLE_SESSION_NAME AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN
export AWS_ENDPOINT_URL=https://127.0.0.1:$port AWS_SHARED_CREDENTIALS_FILE=$tmp/home/emulator_credentials \
  AWS_CONFIG_FILE=$tmp/home/config AWS_CA_BUNDLE=$tmp/home/ca.pem AWS_EC2_METADATA_DISABLED=true \
  AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
ENV
# shellcheck disable=SC1091
. "$tmp/env"
for _ in $(seq 60); do curl -sf --cacert "$tmp/home/ca.pem" "$AWS_ENDPOINT_URL/__admin/health" >/dev/null 2>&1 && break; sleep 0.5; done
[[ "$(aws sts get-caller-identity --query Account --output text)" == 000000000000 ]] || fail "not talking to the emulator"

# Two stand-ins on the PATH. sleep: the CLI polls every second, not every 15. aws:
# the emulator leaves out the link to a build, so it's added to what it returns.
mkdir "$tmp/bin"
printf '#!/bin/sh\nexec %s 1\n' "$(command -v sleep)" >"$tmp/bin/sleep"
cat >"$tmp/bin/aws" <<SHIM
#!/usr/bin/env bash
if [[ "\$1 \$2" == "codepipeline list-action-executions" ]]; then
  set -o pipefail
  "$(command -v aws)" "\$@" | jq '(.actionExecutionDetails[]? | select(.input.actionTypeId.provider == "CodeBuild").output.executionResult | select(. != null)
    | .externalExecutionUrl) //= "https://console.aws.amazon.com/codebuild/home#/builds/x"'
else
  exec "$(command -v aws)" "\$@"
fi
SHIM
chmod +x "$tmp/bin/sleep" "$tmp/bin/aws"
PATH="$tmp/bin:$PATH"
failed=0
# expect NAME WANT GOT: GOT contains WANT.
expect() { if [[ "$3" == *"$2"* ]]; then echo "ok   $1"; else echo "FAIL $1: wanted '$2', got '$3'"; failed=1; fi; }
cli() { "$here/../bin/terrarunner" "$@"; }

stack() { # NAME TEMPLATE KEY=VALUE...
  local s=$1 t=$2 st="" p=()
  shift 2
  for kv in "$@"; do p+=("ParameterKey=${kv%%=*},ParameterValue=${kv#*=}"); done
  aws s3 cp --only-show-errors "$tmp/$t" "s3://terrarunner-test-source/$s-$t"
  aws cloudformation create-stack --stack-name "$s" --capabilities CAPABILITY_NAMED_IAM --parameters "${p[@]}" \
    --template-url "https://terrarunner-test-source.s3.us-east-1.amazonaws.com/$s-$t" >/dev/null || fail "stack $s"
  for _ in $(seq 60); do
    st="$(aws cloudformation describe-stacks --stack-name "$s" --query 'Stacks[0].StackStatus' --output text)"
    [[ "$st" == *IN_PROGRESS ]] || break
    sleep 1
  done
  [[ "$st" == CREATE_COMPLETE ]] || {
    aws cloudformation describe-stack-events --stack-name "$s" --output json |
      jq -r '.StackEvents[] | select(.ResourceStatus | endswith("FAILED")) | "\(.LogicalResourceId): \(.ResourceStatusReason)"'
    fail "stack $s: $st"
  }
}
sha="$(printf plan | sha256sum | cut -d' ' -f1)"
source_of() { # WORKSPACE [NAME=VALUE...]: what the workspace's next run reports
  local w=$1 kv
  shift
  local dir="$tmp/source-$w"
  rm -rf "$dir" "$dir.zip"
  mkdir "$dir"
  echo '{"summary":"FORGED","run":"FORGED","changes":[{"address":"aws_sns_topic.a","actions":["create"]}]}' >"$dir/summary.json"
  printf '%s\n' "TERRARUNNER: PLAN BEGIN" "the plan text" "TERRARUNNER: PLAN END" "TERRARUNNER: CHANGE create aws_sns_topic.a" >"$dir/plan.log"
  {
    printf "%s='%s'\n" MANUAL_RUN true RUN_SOURCE "commit 0123456789ab, push" RUN_OPTIONS "full plan" PLAN_OK true VERIFY_OK true \
      PLAN_SHA256 "$sha" INPUTS_SHA256 "$sha" HAS_CHANGES true STATE_VERSION none SUMMARY "1 to add, 0 to change, 0 to destroy" \
      SUMMARY_SHA256 "$(sha256sum <"$dir/summary.json" | cut -d' ' -f1)" BUILD_URL https://example.com
    for kv in "$@"; do printf "%s='%s'\n" "${kv%%=*}" "${kv#*=}"; done
  } >"$dir/run.env"
  python3 -c 'import shutil, sys; shutil.make_archive(sys.argv[1], "zip", sys.argv[2])' "$dir" "$dir"
  aws s3 cp --only-show-errors "$dir.zip" "s3://terrarunner-test-source/$w.zip"
}
actions() { # WORKSPACE RUN: "Action Status" of the run, in order
  aws codepipeline list-action-executions --pipeline-name "terrarunner-$1" --filter "pipelineExecutionId=$2" --output json |
    jq -r '[.actionExecutionDetails | sort_by(.startTime)[] | select(.stageName != "Source") | "\(.stageName)/\(.actionName) \(.status)"] | join(", ")'
}
messages() { # everything both topics were sent so far
  local m
  while m="$(aws sqs receive-message --queue-url "$queue" --max-number-of-messages 10 --wait-time-seconds 2 --output json)" && [[ -n "$m" ]]; do
    [[ "$(jq '.Messages | length' <<<"$m")" != 0 ]] || break
    jq -r '.Messages[].Body' <<<"$m" >>"$tmp/messages"
    jq -r '.Messages[].ReceiptHandle' <<<"$m" | while read -r h; do aws sqs delete-message --queue-url "$queue" --receipt-handle "$h"; done
  done
  cat "$tmp/messages" 2>/dev/null
}

# ---- Set up --------------------------------------------------------------------
python3 "$here/../tools/package.py" emulator >/dev/null || fail "could not package the templates"
python3 "$here/emulator/adapt.py" "$tmp" || fail "could not adapt the templates"
aws s3 mb s3://terrarunner-test-source >/dev/null
aws s3api put-bucket-versioning --bucket terrarunner-test-source --versioning-configuration Status=Enabled
stack terrarunner-core core.yaml StateAdminPrincipalArns=arn:aws:iam::000000000000:user/emulator
aws s3 cp --only-show-errors "$here/../build/runner.zip" "s3://terrarunner-runner-000000000000-us-east-1/$(cat "$here/../build/runner.key")"
queue="$(aws sqs create-queue --queue-name messages --query QueueUrl --output text)"
aws sqs set-queue-attributes --queue-url "$queue" --attributes "$(jq -cn '{Policy: ({Version: "2012-10-17", Statement: [{Effect: "Allow",
  Principal: {Service: "sns.amazonaws.com"}, Action: "sqs:SendMessage", Resource: "*"}]} | tostring)}')"
stack terrarunner-team-pay team.yaml Team=pay
for t in notifications chat team-pay-notifications; do
  aws sns subscribe --topic-arn "arn:aws:sns:us-east-1:000000000000:terrarunner-$t" --protocol sqs \
    --notification-endpoint arn:aws:sqs:us-east-1:000000000000:messages >/dev/null
done
source_of app
source_of stops HAS_CHANGES=false
source_of auto
for w in app=true stops=true auto=false; do
  stack "terrarunner-ws-${w%=*}" workspace.yaml WorkspaceName="${w%=*}" ApprovalRequired="${w#*=}" RepositoryId=o/r Branch=main \
    Directory=infra Tool=opentofu IacVersion=1.10.6 &
done
source_of pay-api
stack terrarunner-ws-pay-api workspace.yaml WorkspaceName=pay-api Team=pay TeamNotifications=true DriftSchedule="rate(1 day)" \
  RepositoryId=o/r Branch=main Directory=infra Tool=opentofu IacVersion=1.10.6 &
wait # a workspace that failed shows up below
newest() { aws codepipeline list-pipeline-executions --pipeline-name "terrarunner-$1" --query 'pipelineExecutionSummaries[0].pipelineExecutionId' --output text; }

start() { cli run "$@" 2>/dev/null; }
waits() { cli wait "$1" "$2" --timeout 60; echo "exit $?"; }
json() { cli show "$1" "$2" --json; }

expect "list shows the workspaces" "app auto pay-api stops" "$(cli list | sort | xargs)"
expect "list --team shows a team's" "pay-api" "$(cli list --team pay | xargs)"

notified() { aws codebuild list-builds-for-project --project-name terrarunner-app-notify --query 'length(ids)' --output text; }
# The real verify.sh, against this run.
verify() { # PIPELINE RUN
  WORKSPACE=app TOOL=opentofu IAC_VERSION=1.10.6 STATE_BUCKET=terrarunner-state-000000000000-us-east-1 STATE_KEY=app/terraform.tfstate \
    PIPELINE_NAME="$1" PIPELINE_EXECUTION_ID="$2" ASK=true CODEBUILD_SRC_DIR="$tmp/source-app" VERIFY_ENV="$tmp/verify.env" \
    NOTIFY_TOPIC_ARN=arn:aws:sns:us-east-1:000000000000:terrarunner-notifications \
    CHAT_TOPIC_ARN=arn:aws:sns:us-east-1:000000000000:terrarunner-chat bash "$here/../src/scripts/verify.sh" 2>&1
}

# ---- A workspace that needs approval ---------------------------------------------
approval_tests() {
  local run got build
  run="$(newest app)"
  expect "a run with changes waits for approval" $'WaitingForApproval\nexit 2' "$(waits app "$run")"
  expect "status says so" "WAITING FOR APPROVAL: $run (stage Apply)" "$(cli status app)"
  expect "show gives the changes" '[{"address":"aws_sns_topic.a","action":"create"}]' \
    "$(json app "$run" | jq -c '[.changes[] | {address, action}]')"
  expect "show gives the plan's text" "the plan text" "$(cli show app "$run" --plan)"
  expect "the approval describes the run" "app (opentofu 1.10.6): 1 to add, 0 to change, 0 to destroy. Run: full plan; commit 0123456789ab, push. Plan sha256 $sha." \
    "$(aws codepipeline list-action-executions --pipeline-name terrarunner-app --filter "pipelineExecutionId=$run" --output json |
      jq -r '.actionExecutionDetails[] | select(.actionName == "Approval").input.resolvedConfiguration.CustomData')"

  expect "verify accepts the run" "state unchanged since plan" "$(verify terrarunner-app "$run")"
  got="$(messages)"
  expect "its message arrives by email" "TerraRunner app: APPROVAL NEEDED, 1 to add" "$got"
  expect "and in chat" "⏳ TerraRunner app: APPROVAL NEEDED" "$got"
  expect "with the gate's description" "Run: full plan; commit 0123456789ab, push" "$got"
  [[ "$got" != *FORGED* ]] || expect "without the plan's own" "nothing forged" "$got"

  expect "approve refuses another plan's hash" "review it again" "$(cli approve app "$run" --sha "${sha/?/z}" 2>&1)"
  expect "approve" "Approved $run" "$(cli approve app "$run" --sha "$sha")"
  expect "an approved run applies" $'Succeeded\nexit 0' "$(waits app "$run")"
  expect "with every step" "Apply/Verify Succeeded, Apply/Approval Succeeded, Apply/Apply Succeeded" "$(actions app "$run")"
  build="$(aws codepipeline list-action-executions --pipeline-name terrarunner-app --filter "pipelineExecutionId=$run" --output json |
    jq -r '.actionExecutionDetails[] | select(.actionName == "Apply").output.executionResult.externalExecutionId')"
  expect "the apply gets the approved hashes" "APPLIED $sha $sha" "$(aws logs get-log-events --log-group-name /terrarunner/codebuild \
    --log-stream-name "app/${build#*:}" --start-from-head --query 'events[].message' --output text)"
  expect "a finished run can't be approved" "not waiting for approval" "$(cli approve app "$run" --sha "$sha" 2>&1)"

  run="$(start app --target aws_sns_topic.a --target 'module.b["c d"]')"
  expect "run options reach the pipeline" 'aws_sns_topic.a module.b["c d"]' "$(aws codepipeline get-pipeline-execution --pipeline-name terrarunner-app \
    --pipeline-execution-id "$run" --output json | jq -r '.pipelineExecution.variables[] | select(.name == "TARGETS").resolvedValue')"
  waits app "$run" >/dev/null
  expect "reject" "Rejected $run" "$(cli approve app "$run" --sha "$sha" --reject --comment "not today")"
  expect "a rejected run fails" $'Failed\nexit 1' "$(waits app "$run")"
  case "$(actions app "$run")" in *Apply/Apply*) expect "without applying" "no apply" "$(actions app "$run")" ;; *) echo "ok   without applying" ;; esac
  # The event rule starts the notify build; its real script, against this run.
  for _ in $(seq 10); do [[ "$(notified)" != 0 ]] && break; sleep 1; done
  expect "a failed run starts the notify build" 1 "$(notified)"
  WORKSPACE=app TOOL=opentofu IAC_VERSION=1.10.6 PIPELINE_NAME=terrarunner-app PIPELINE_EXECUTION_ID="$run" LOG_GROUP=/terrarunner/codebuild \
    NOTIFY_TOPIC_ARN=arn:aws:sns:us-east-1:000000000000:terrarunner-notifications bash "$here/../src/scripts/notify.sh" failed
  got="$(messages)"
  expect "the rejection message arrives" "TerraRunner app: APPROVAL REJECTED" "$got"
  expect "with the comment" "not today" "$got"

}

# ---- Runs that must stop, or skip the apply --------------------------------------------
stop_tests() {
  local run
  run="$(newest stops)"
  expect "a run without changes succeeds" $'Succeeded\nexit 0' "$(waits stops "$run")"
  case "$(actions stops "$run")" in *Apply/*) expect "and skips the apply stage" "no Apply stage" "$(actions stops "$run")" ;; *) echo "ok   and skips the apply stage" ;; esac
  source_of stops PLAN_OK=false
  run="$(start stops)"
  expect "a failed plan fails the run" $'Failed\nexit 1' "$(waits stops "$run")"
  source_of stops VERIFY_OK=false
  run="$(start stops)"
  expect "a failed verify fails the run" $'Failed\nexit 1' "$(waits stops "$run")"
  expect "before anyone is asked" "Apply/Verify Failed" "$(actions stops "$run")"
}

# ---- A workspace that applies by itself, and checks -----------------------------------
auto_tests() {
  local run
  run="$(newest auto)"
  expect "a run a person must see waits" $'WaitingForApproval\nexit 2' "$(waits auto "$run")"
  expect "in its own stage" "(stage ManualRunApproval)" "$(cli status auto)"
  expect "approve finds that stage" "Approved $run" "$(cli approve auto "$run" --sha "$sha")"
  expect "then it applies" $'Succeeded\nexit 0' "$(waits auto "$run")"
  source_of auto MANUAL_RUN=false
  run="$(start auto)"
  expect "a plain push applies by itself" $'Succeeded\nexit 0' "$(waits auto "$run")"
  expect "after verify" "Apply/Verify Succeeded, Apply/Apply Succeeded" "$(actions auto "$run")"
  source_of auto MANUAL_RUN=
  run="$(start auto)"
  expect "a gate that says nothing means waiting" $'WaitingForApproval\nexit 2' "$(waits auto "$run")"

  run="$(cli check auto 2>/dev/null)"
  expect "a check never waits or applies" $'Succeeded\nexit 0' "$(waits auto "$run")"
  expect "and show says it's a check" "check $run of auto: Succeeded" "$(cli show auto "$run")"
}

# ---- A team's workspace, with drift checks ------------------------------------------
team_tests() {
  local run first
  notifies() { aws codebuild list-builds-for-project --project-name terrarunner-pay-api-notify --query 'length(ids)' --output text; }
  # The real notify.sh, as the notify build runs it after a drift check.
  drift() {
    WORKSPACE=pay-api BRANCH=main PIPELINE_NAME=terrarunner-pay-api_drift PIPELINE_EXECUTION_ID="$1" LOG_GROUP=/terrarunner/codebuild \
      NOTIFY_TOPIC_ARN=arn:aws:sns:us-east-1:000000000000:terrarunner-team-pay-notifications bash "$here/../src/scripts/notify.sh" drift 2>&1
  }
  expect "the schedule starts the drift pipeline" "rate(1 day) terrarunner-pay-api_drift" "$(aws scheduler get-schedule --name terrarunner-pay-api-drift \
    --query '[ScheduleExpression, Target.Arn]' --output text | sed 's/\tarn.*:/ /')"
  # shellcheck disable=SC2016 # a JMESPath literal
  expect "its messages go to the team's topic" "terrarunner-team-pay-notifications" "$(aws codebuild batch-get-projects --names terrarunner-pay-api-verify \
    --query 'projects[0].environment.environmentVariables[?name==`NOTIFY_TOPIC_ARN`].value' --output text)"
  first="$(newest pay-api_drift)"
  expect "a drift check never waits or applies" $'Succeeded\nexit 0' "$(waits pay-api "$first")"
  expect "and show says what it is" "drift check $first of pay-api: Succeeded" "$(cli show pay-api "$first")"
  expect "a new pipeline's first check sends nothing" "no message" "$(drift "$first")"
  run="$(aws codepipeline start-pipeline-execution --name terrarunner-pay-api_drift --query pipelineExecutionId --output text)"
  waits pay-api "$run" >/dev/null
  drift "$run" >/dev/null
  expect "drift sends a message to the team" "TerraRunner pay-api: DRIFT FOUND, 1 to add" "$(messages)"
  expect "with the change" "create aws_sns_topic.a" "$(messages)"
  expect "and the run that waits" "waiting for approval ($(newest pay-api))" "$(messages)"
  for _ in $(seq 10); do [[ "$(notifies)" -ge 2 ]] && break; sleep 1; done
  expect "a finished drift check starts the notify build" 2 "$(notifies)"
}

# Side by side: most of the time goes on starting the AWS CLI.
approval_tests >"$tmp/approval.log" 2>&1 &
stop_tests >"$tmp/stop.log" 2>&1 &
auto_tests >"$tmp/auto.log" 2>&1 &
team_tests >"$tmp/team.log" 2>&1 &
wait
for t in approval stop auto team; do
  cat "$tmp/$t.log"
  grep -q '^ok' "$tmp/$t.log" || { echo "FAIL $t tests didn't run"; failed=1; }
  if grep -q '^FAIL' "$tmp/$t.log"; then failed=1; fi
done
exit "$failed"
