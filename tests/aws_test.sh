#!/usr/bin/env bash
# TerraRunner's test on real AWS: what the offline tests and an emulator can't
# show, IAM and bucket policies refusing things, and real pipeline runs. Takes
# about 10 minutes and a few cents, in a sandbox account with a core stack.
#
#   TEST_REPOSITORY=owner/repo [TEST_CONNECTION_ARN=arn] make test-aws
#   tests/aws_test.sh --clean     remove what an interrupted test left behind
#
# It creates a throwaway workspace, "aws-test", of a throwaway team, "aws", from
# the working tree's templates, with the team's own topics (nobody is notified)
# and its own target roles in the same account, and deletes them at the end (--keep doesn't). The core
# stack is the deployed one, so its bucket policies are too. Needs:
#   - admin access to that account (AWS_PROFILE, AWS_REGION), as one of the core
#     stack's StateAdminPrincipalArns
#   - TEST_REPOSITORY, a scratch repository. The test force-pushes the branch
#     terrarunner-aws-test and deletes it. TEST_GIT_URL is where to push,
#     git@github.com:TEST_REPOSITORY.git by default.
#   - TEST_CONNECTION_ARN if the core stack's connection can't read it
#   - optional: TOOL (terraform or opentofu), IAC_VERSION, CORE_STACK
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$here/.."
export AWS_PAGER=""
: "${AWS_REGION:?set AWS_REGION}"
ws=aws-test pipeline=terrarunner-aws-test branch=terrarunner-aws-test
fixture=terrarunner-aws-test-fixture target=terrarunner-target-aws-test stack=terrarunner-ws-aws-test team=terrarunner-team-aws
core="${CORE_STACK:-terrarunner-core}" tool="${TOOL:-terraform}"
case "$tool" in terraform) iac="${IAC_VERSION:-1.13.4}" ;; opentofu) iac="${IAC_VERSION:-1.10.6}" ;; *) echo "TOOL?" >&2; exit 2 ;; esac
keep=false clean=false
for a in "$@"; do case "$a" in --keep) keep=true ;; --clean) clean=true ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
[[ -n "${TEST_REPOSITORY:-}" ]] || { echo "set TEST_REPOSITORY" >&2; exit 2; }
git_url="${TEST_GIT_URL:-git@github.com:$TEST_REPOSITORY.git}"
account="$(aws sts get-caller-identity --query Account --output text)" || exit 1
bucket="$(aws cloudformation describe-stacks --stack-name "$core" --output text \
  --query "Stacks[0].Outputs[?OutputKey=='RunnerBucket'].OutputValue")" || exit 1
states="${bucket/-runner-/-state-}" artifacts="${bucket/-runner-/-artifacts-}"
tmp="$(mktemp -d)"
failed=0
say() { printf '%s  %s\n' "$(date +%H:%M:%S)" "$*"; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
# expect NAME WANT GOT [RUN]: on a mismatch, also shows the run.
expect() {
  if [[ "$3" == "$2" ]]; then ok "$1"; return; fi
  bad "$1 (wanted $2, got $3)"
  [[ -z "${4:-}" ]] || cli show "$ws" "$4"
}
stop() { say "$1"; failed=1; exit 1; }

cleanup() {
  local s r id
  say "removing the test workspace"
  # shellcheck disable=SC2016 # JMESPath literals
  for id in $(aws codepipeline list-pipeline-executions --pipeline-name "$pipeline" --output text \
    --query 'pipelineExecutionSummaries[?status==`InProgress`].pipelineExecutionId' 2>/dev/null); do
    aws codepipeline stop-pipeline-execution --pipeline-name "$pipeline" --pipeline-execution-id "$id" \
      --abandon --reason "test finished" >/dev/null 2>&1
  done
  # Only there if the apply was cut short, or a rule failed to refuse.
  for r in TerraRunnerAwsTestProbe TerraRunnerAwsTestProbeNone; do
    aws iam delete-role-policy --role-name "$r" --policy-name all-iam 2>/dev/null
    aws iam delete-role --role-name "$r" 2>/dev/null
  done
  aws ssm delete-parameter --name /terrarunner/aws-test-none/vars/x >/dev/null 2>&1
  for s in "$stack" "$fixture" "$target"; do aws cloudformation delete-stack --stack-name "$s"; done
  for s in "$stack" "$fixture" "$target" "$team"; do
    # The fixture's role uses the team's policies: the team goes last.
    [[ "$s" != "$team" ]] || aws cloudformation delete-stack --stack-name "$s"
    aws cloudformation wait stack-delete-complete --stack-name "$s" ||
      { echo "FAIL could not delete stack $s: look at it in CloudFormation"; failed=1; }
  done
  aws s3 rm --recursive --only-show-errors "s3://$bucket/runner/aws-test/"
  aws s3 rm --recursive --only-show-errors "s3://$bucket/templates/aws-test/"
  for s in "$states/aws-test/" "$states/aws-test-other/" "$artifacts/aws-test-probe/"; do
    aws s3 rm --recursive --only-show-errors "s3://$s"
  done
  git push -q "$git_url" ":refs/heads/$branch" 2>/dev/null
}
finish() {
  trap - EXIT INT TERM
  if $keep; then say "kept the test workspace: tests/aws_test.sh --clean removes it"; else cleanup; fi
  rm -rf "$tmp"
  if ((failed)); then say "FAILED"; else say "all passed"; fi
  exit "$failed"
}
if $clean; then finish; fi
for s in "$fixture" "$target" "$stack" "$team"; do
  if aws cloudformation describe-stacks --stack-name "$s" >/dev/null 2>&1; then
    echo "stack $s exists: another test is running, or run tests/aws_test.sh --clean" >&2; rm -rf "$tmp"; exit 1
  fi
done
trap 'failed=1; finish' INT TERM
trap finish EXIT

deploy() { # STACK TEMPLATE KEY=VALUE...
  local name=$1 file=$2
  shift 2
  aws cloudformation deploy --stack-name "$name" --template-file "$file" --s3-bucket "$bucket" --s3-prefix templates/aws-test \
    --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset ${1:+--parameter-overrides "$@"} >"$tmp/$name.log" 2>&1 ||
    { cat "$tmp/$name.log"; return 1; }
}
push() { # MESSAGE: commits the workspace's code; sets sha
  date +%s%N >"$tmp/repo/infra/stamp"
  git -C "$tmp/repo" add -A
  git -C "$tmp/repo" -c user.name=terrarunner-test -c user.email=test@example.com commit -q -m "$1" || return 1
  git -C "$tmp/repo" push -q -f "$git_url" "HEAD:refs/heads/$branch" 2>"$tmp/push" || { cat "$tmp/push"; return 1; }
  sha="$(git -C "$tmp/repo" rev-parse HEAD)"
}
# run_of SHA: the main pipeline's run of a commit.
run_of() {
  local id
  for _ in $(seq 30); do
    id="$(aws codepipeline list-pipeline-executions --pipeline-name "$pipeline" --output json |
      jq -r --arg c "$1" '[.pipelineExecutionSummaries[] | select(any(.sourceRevisions[]?; .revisionId == $c))][0].pipelineExecutionId // empty')"
    [[ -z "$id" ]] || { echo "$id"; return; }
    sleep 4
  done
  return 1
}
actions() { aws codepipeline list-action-executions --pipeline-name "$pipeline" --filter "pipelineExecutionId=$1" --output json; }
cli() { "$root/bin/terrarunner" "$@"; }
# probes WHERE TEXT: reports the probes found in a log, and that all of them ran.
probes() {
  local lines n
  if [[ "$1" == apply ]]; then # printed; the log also has the plan's results, as an output
    lines="$(sed -n 's/.*PROBE \(ok .*\|FAIL .*\)$/\1/p' <<<"$2")"
    n="$(sed -n 's/.*PROBE done \([0-9]*\)$/\1/p' <<<"$2")"
  else
    lines="$(sed -n 's/.*"PROBE 1[0-9]*" *= "\(.*\)"$/\1/p' <<<"$2")"
    n="$(sed -n 's/.*"PROBE done" *= "\([0-9]*\)"$/\1/p' <<<"$2")"
  fi
  while read -r result name; do
    case "$result" in ok) ok "$1: $name" ;; FAIL) bad "$1: $name" ;; esac
  done <<<"$lines"
  [[ -n "$n" && "$n" -gt 0 && "$(grep -c . <<<"$lines")" == "$n" ]] || bad "$1: not every probe reported (${n:-none expected})"
}
# message NAME SUBJECT: both topics got a message with this in its title.
message() {
  local n=0
  for _ in $(seq 12); do
    aws sqs receive-message --queue-url "$queue" --max-number-of-messages 10 --wait-time-seconds 5 --output json >"$tmp/m.json"
    if [[ -s "$tmp/m.json" ]]; then
      jq -r '.Messages[]?.Body | fromjson | "\(.TopicArn | split("-") | last) \(.Subject // (.Message | fromjson | .content.title)) \(.Message | gsub("\n"; " "))"' "$tmp/m.json" >>"$tmp/messages"
      jq -r '.Messages[]?.ReceiptHandle' "$tmp/m.json" | while read -r h; do
        aws sqs delete-message --queue-url "$queue" --receipt-handle "$h"
      done
    fi
    n="$(grep -F "$2" "$tmp/messages" 2>/dev/null | cut -d' ' -f1 | sort -u | grep -c .)"
    [[ "$n" == 2 ]] && { ok "$1"; return; }
  done
  bad "$1 (on $n of 2 topics)"
}

# ---- Set up ------------------------------------------------------------------
say "packaging, and creating the test's topics and roles in $account"
python3 "$root/tools/package.py" aws-test >/dev/null || stop "packaging failed"
aws s3 cp --only-show-errors "$root/build/runner.zip" "s3://$bucket/$(cat "$root/build/runner.key")" || stop "could not upload the runner"
for o in "$states/aws-test/seed" "$states/aws-test-other/seed" "$artifacts/aws-test-probe/PlanOutput/seed"; do
  echo seed | aws s3 cp --only-show-errors - "s3://$o" || stop "could not write $o (are you in StateAdminPrincipalArns?)"
done
# The packaged template, but drift checks start on time, not within 15 minutes.
python3 - "$root/build/templates/workspace.yaml" "$tmp/workspace.yaml" <<'PY' || stop "could not prepare the workspace template"
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text()
old = "FlexibleTimeWindow: { Mode: FLEXIBLE, MaximumWindowInMinutes: 15 }"
assert text.count(old) == 1
pathlib.Path(sys.argv[2]).write_text(text.replace(old, 'FlexibleTimeWindow: { Mode: "OFF" }'))
PY
mkdir "$tmp/repo"
cp -r "$here/aws/infra" "$tmp/repo/infra"
git -C "$tmp/repo" init -q
push "test: first run" || stop "could not push to $git_url"
deploy "$team" "$root/build/templates/team.yaml" Team=aws CoreStackName="$core" || stop "the team stack was not created"
deploy "$fixture" "$here/aws/fixture.yaml" &
deploy "$target" "$root/build/templates/target-account.yaml" ToolingAccountId="$account" RoleNameSuffix=AwsTest \
  AllowedWorkspaces="$ws" ApplyPolicyArns=arn:aws:iam::aws:policy/IAMFullAccess RequirePermissionsBoundary=true \
  ProtectedPrincipalArns="arn:aws:iam::$account:role/terrarunner-aws-test-protected" &
wait
for s in "$fixture" "$target"; do
  [[ "$(aws cloudformation describe-stacks --stack-name "$s" --query 'Stacks[0].StackStatus' --output text)" == CREATE_COMPLETE ]] ||
    stop "stack $s was not created"
done
queue="$(aws cloudformation describe-stacks --stack-name "$fixture" --query 'Stacks[0].Outputs[0].OutputValue' --output text)"
say "creating the workspace ($tool $iac)"
deploy "$stack" "$tmp/workspace.yaml" WorkspaceName="$ws" CoreStackName="$core" RepositoryId="$TEST_REPOSITORY" \
  Branch="$branch" Directory=infra Tool="$tool" IacVersion="$iac" TargetAccountId="$account" \
  PlanRoleName=TerraRunnerPlanAwsTest ApplyRoleName=TerraRunnerApplyAwsTest ApprovalRequired=false \
  Team=aws TeamNotifications=true DriftSchedule="rate(5 minutes)" CheckVariables=separate ${TEST_CONNECTION_ARN:+ConnectionArn="$TEST_CONNECTION_ARN"} || stop "the workspace stack was not created"

# ---- A run nobody pushed waits for a person, even with auto-apply ---------------
say "first run (started by creating the pipeline), and a check beside it"
first="$(run_of "$sha")" || stop "no first run"
check="$(cli check "$ws" --ref "$sha" 2>/dev/null)" || bad "could not start a check"
st="$(cli wait "$ws" "$first" --timeout 420)"
expect "a run without a push waits for approval" WaitingForApproval "$st" "$first"
probes plan "$(cli show "$ws" "$first" --plan)"
if [[ -n "$check" ]]; then
  st="$(cli wait "$ws" "$check" --timeout 300)"
  expect "a check succeeds" Succeeded "$st" "$check"
  probes check "$(cli show "$ws" "$check" --plan)"
fi
message "the approval message arrives" "APPROVAL NEEDED"

# ---- A team's member reaches only the team's workspaces ---------------------------
say "a member of the team, with all four of its policies"
read -r key secret token < <(aws sts assume-role --role-arn "arn:aws:iam::$account:role/terrarunner-aws-test-member" --role-session-name member \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)
member() { env -u AWS_PROFILE AWS_ACCESS_KEY_ID="$key" AWS_SECRET_ACCESS_KEY="$secret" AWS_SESSION_TOKEN="$token" "$@"; }
can() { local n=$1 out; shift; if out="$(member "$@" 2>&1)"; then ok "member can $n"; else bad "member can $n: $out"; fi; }
cannot() { # Only a refusal counts: a missing resource or a wrong call doesn't.
  local n=$1 out
  shift
  out="$(member "$@" 2>&1)" && { bad "member can't $n: it worked"; return; }
  if [[ "$out" == *AccessDenied* || "$out" == *"not authorized"* ]]; then ok "member can't $n"; else bad "member can't $n: $out"; fi
}
can "see the team's workspace" "$root/bin/terrarunner" status "$ws"
can "read its plan and log" "$root/bin/terrarunner" show "$ws" "$first" --plan
can "start a check" aws codepipeline start-pipeline-execution --name "${pipeline}_check"
can "write a variable of the team" aws ssm put-parameter --name /terrarunner/aws-test-none/vars/x --type SecureString --value x
can "read it back" aws ssm get-parameter --name /terrarunner/aws-test-none/vars/x --with-decryption
# "awsx" starts like "aws". None of these has to exist: IAM refuses first.
cannot "see another team's pipeline" aws codepipeline get-pipeline-state --name terrarunner-awsx-test
cannot "see the admin workspace" aws codepipeline get-pipeline-state --name terrarunner-admin
cannot "start another team's run" aws codepipeline start-pipeline-execution --name terrarunner-awsx-test
cannot "approve another team's run" aws codepipeline put-approval-result --pipeline-name terrarunner-awsx-test --stage-name Apply \
  --action-name Approval --token 11111111-1111-1111-1111-111111111111 --result summary=x,status=Approved
cannot "read another team's variables" aws ssm get-parameters-by-path --path /terrarunner/awsx-test/vars
cannot "write another team's variables" aws ssm put-parameter --name /terrarunner/awsx-test/vars/x --type String --value x
cannot "read another team's logs" aws logs get-log-events --log-group-name /terrarunner/codebuild --log-stream-name awsx-test/1
cannot "start a drift check" aws codepipeline start-pipeline-execution --name "${pipeline}_drift"
cannot "start a build directly" aws codebuild start-build --project-name "$pipeline-apply"
cannot "change its own pipeline" aws codepipeline delete-pipeline --name "$pipeline-none"
cannot "read its own state" aws s3api get-object --bucket "$states" --key aws-test/seed /dev/null

# ---- Drift ---------------------------------------------------------------------
say "the schedule's first drift check (within 5 minutes)"
for _ in 1 2 3 4 5 6 7 8; do (message drift "DRIFT FOUND") >"$tmp/drift"; grep -q '^ok' "$tmp/drift" && break; done
if grep -q '^ok' "$tmp/drift"; then ok "a drift message arrives"; else bad "a drift message arrives"; fi
if grep "DRIFT FOUND" "$tmp/messages" | grep -q "$first"; then ok "it names the run that waits"; else bad "it names the run that waits"; fi
cli approve "$ws" "$first" --reject --comment "test" --sha "$(cli show "$ws" "$first" --json | jq -r .plan.PLAN_SHA256)" >/dev/null || bad "could not reject"
message "the rejection message arrives" "APPROVAL REJECTED"

# ---- A push applies by itself --------------------------------------------------
say "a pushed run, with the apply role's probes"
push "test: apply" || stop "could not push"
second="$(run_of "$sha")" || stop "the push started no run"
st="$(cli wait "$ws" "$second" --timeout 600)"
expect "a push applies by itself" Succeeded "$st" "$second"
build="$(actions "$second" | jq -r '[.actionExecutionDetails[] | select(.actionName == "Apply")][0].output.executionResult.externalExecutionId // empty')"
log=""
[[ -z "$build" ]] || log="$(aws logs get-log-events --log-group-name /terrarunner/codebuild --log-stream-name "$ws/${build#*:}" \
  --start-from-head --output json | jq -r '.events[].message | rtrimstr("\n")')"
probes apply "$log"
message "the applied message arrives" "APPLY SUCCEEDED"

# ---- Tampered plan results are refused -------------------------------------------
say "a run whose code rewrites its plan's results"
touch "$tmp/repo/infra/tamper"
push "test: tamper" || stop "could not push"
third="$(run_of "$sha")" || stop "the push started no run"
st="$(cli wait "$ws" "$third" --timeout 420)"
ran="$(actions "$third" | jq -r '[.actionExecutionDetails[] | select(.stageName == "Apply") | "\(.actionName) \(.status)"] | join(", ")')"
expect "tampered results never reach the apply" "Failed: Verify Failed" "$st: $ran" "$third"
message "the failure message arrives" "VERIFY FAILED"
if grep -q FORGED "$tmp/messages"; then bad "no forged message got out"; else ok "no forged message got out"; fi
