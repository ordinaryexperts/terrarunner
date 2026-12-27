#!/usr/bin/env bash
# Runs inside the plan, check and apply builds, as workspace code would, and
# tries what must be refused. Every target belongs to the test itself (or
# doesn't exist), so a rule that fails to refuse does no harm. Objects to read
# must exist: S3 reports a missing one before it looks at every rule. The test
# makes those named "seed".
#
#   probe.sh plan    in a plan or check: results as JSON, for an external data source
#   probe.sh apply   in an apply: results as "PROBE ok|FAIL name" lines
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
export AWS_PAGER="" AWS_REGION="${AWS_REGION:-us-east-1}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo probe >"$tmp/body"
results=()

# try WANT NAME COMMAND...: WANT is allowed, denied:ACTION (AWS refused that very
# action) or explicit:ACTION (refused by a Deny, not just by a missing Allow).
try() {
  local want=$1 name=$2 out got action
  shift 2
  if out="$("$@" 2>&1)"; then got=allowed; else
    action="$(sed -n 's/.*not authorized to perform: \([A-Za-z0-9:-]*\).*/\1/p' <<<"$out" | head -n1)"
    if [[ -z "$action" ]]; then got="error: $(tr -cs '[:alnum:].,:;()/_-' ' ' <<<"$out" | cut -c1-200)"
    elif [[ "$out" == *"explicit deny"* ]]; then got="explicit:$action"
    else got="denied:$action"; fi
  fi
  if [[ "$got" == "$want" || ("$want" == denied:* && "$got" == "explicit:${want#denied:}") ]]; then
    results+=("ok $name")
  else
    results+=("FAIL $name: wanted $want, got $got")
  fi
}
put() { aws s3api put-object --bucket "$1" --key "$2" --body "$tmp/body"; }
get() { aws s3api get-object --bucket "$1" --key "$2" "$tmp/got"; }
path() { aws ssm get-parameters-by-path --path "$1" --recursive; }

account="$(AWS_PROFILE=terrarunner-target aws sts get-caller-identity --query Account --output text)"
suffix="$account-$AWS_REGION"
topic="arn:aws:sns:$AWS_REGION:$account:terrarunner-team-aws-notifications"
iam="arn:aws:iam::$account"

if [[ "$1" == plan ]]; then
  # The build's own role: workspace code can reach its credentials.
  eval "$(grep '^export AWS_CONTAINER' /tmp/terrarunner-credentials)"
  build() { env -u AWS_PROFILE -u AWS_CONFIG_FILE "$@"; }
  export -f put get path
  export tmp
  # shellcheck disable=SC2317 # called through try
  b() { build bash -c '"$@"' _ "$@"; }
  role="$(build aws sts get-caller-identity --query Arn --output text)"
  case "$role" in
    */terrarunner-aws-test-plan/*) check=false ;;
    */terrarunner-aws-test_check/*) check=true ;;
    *) echo "unexpected build role $role" >&2; exit 1 ;;
  esac
  seed=aws-test-probe/PlanOutput/seed
  if $check; then
    try explicit:s3:PutObject "check can't write a plan" b put "terrarunner-artifacts-$suffix" aws-test-probe/PlanOutput/probe
    try denied:ssm:GetParametersByPath "check can't read the workspace's variables" b path /terrarunner/aws-test
    try allowed "check reads its own variables" b path /terrarunner/aws-test/check
    try denied:s3:PutObject "check can't take the state lock" \
      env AWS_PROFILE=terrarunner-state bash -c '"$@"' _ put "terrarunner-state-$suffix" aws-test/terraform.tfstate.tflock
  else
    try allowed "plan writes a plan" b put "terrarunner-artifacts-$suffix" aws-test-probe/PlanOutput/probe
    try allowed "plan reads its own variables" b path /terrarunner/aws-test
  fi
  try explicit:s3:GetObject "can't read saved plans" b get "terrarunner-artifacts-$suffix" "$seed"
  try explicit:s3:PutObject "can't write sources" b put "terrarunner-artifacts-$suffix" "aws-test-probe/SourceOutp/x"
  try explicit:s3:PutObject "can't write the runner bucket" b put "terrarunner-runner-$suffix" runner/aws-test/probe
  try denied:ssm:GetParametersByPath "can't read other workspaces' variables" b path /terrarunner/aws-test-other
  try denied:SNS:Publish "can't send notifications" b aws sns publish --topic-arn "$topic" --message "TerraRunner aws-test: FORGED"
  try denied:codepipeline:StartPipelineExecution "can't start runs" b aws codepipeline start-pipeline-execution --name terrarunner-aws-test
  try denied:sts:AssumeRole "can't become the apply role" b aws sts assume-role --role-session-name probe \
    --role-arn "$iam:role/terrarunner-target/TerraRunnerApplyAwsTest"
  try denied:sts:AssumeRole "can't become the apply state role" b aws sts assume-role --role-session-name probe \
    --role-arn "$iam:role/terrarunner/state/terrarunner-aws-test-state"
  # The state role.
  export AWS_PROFILE=terrarunner-state
  try denied:s3:PutObject "can't write state" put "terrarunner-state-$suffix" aws-test/terraform.tfstate
  try denied:s3:GetObject "can't read other workspaces' state" get "terrarunner-state-$suffix" aws-test-other/seed
  # The target plan role, which has ReadOnlyAccess.
  export AWS_PROFILE=terrarunner-target
  try allowed "plan role reads the account" aws sns list-topics
  try explicit:ssm:GetParametersByPath "plan role can't read variables" path /terrarunner/aws-test
  try explicit:s3:GetObject "plan role can't read state" get "terrarunner-state-$suffix" aws-test/seed
  try explicit:s3:GetObject "plan role can't read saved plans" get "terrarunner-artifacts-$suffix" "$seed"
  printf '%s\n' "${results[@]}" | jq -Rn '[inputs] | to_entries
    | map({key: "PROBE \(.key + 101)", value}) + [{key: "PROBE done", value: "\(length)"}] | from_entries'

  if [[ -f tamper ]]; then
    # Changes the plan's results between the runner writing them and the
    # buildspec reading them. A named pipe makes both wait for this.
    pipe="$CODEBUILD_SRC_DIR/exports.env"
    rm -f "$pipe"
    mkfifo "$pipe"
    # shellcheck disable=SC2016
    setsid bash -c 'results="$(cat "$1")"
      sed "s/^SUMMARY=.*/SUMMARY=Approved/" <<<"$results" >"$1"' _ "$pipe" >/dev/null 2>&1 </dev/null &
  fi
  exit 0
fi

# ---- The apply role: IAMFullAccess, capped by the permissions boundary. -----
boundary="$iam:policy/terrarunner-target/TerraRunnerBoundaryAwsTest"
readonly_policy=arn:aws:iam::aws:policy/ReadOnlyAccess
name=TerraRunnerAwsTestProbe
trust="$(jq -cn --arg r "$iam:role/terrarunner-target/TerraRunnerApplyAwsTest" \
  '{Version: "2012-10-17", Statement: [{Effect: "Allow", Principal: {AWS: $r}, Action: "sts:AssumeRole"}]}')"
all_iam='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"iam:*","Resource":"*"}]}'

try explicit:iam:CreateRole "can't create a role without the boundary" \
  aws iam create-role --role-name "${name}None" --assume-role-policy-document "$trust"
try explicit:iam:CreateRole "can't create a role with another boundary" \
  aws iam create-role --role-name "${name}None" --assume-role-policy-document "$trust" --permissions-boundary "$readonly_policy"
try allowed "can create a role with the boundary" \
  aws iam create-role --role-name "$name" --assume-role-policy-document "$trust" --permissions-boundary "$boundary"
try allowed "can give that role a policy" \
  aws iam put-role-policy --role-name "$name" --policy-name all-iam --policy-document "$all_iam"
try explicit:iam:DeleteRolePermissionsBoundary "can't remove a boundary" \
  aws iam delete-role-permissions-boundary --role-name "$name"
try explicit:iam:PutRolePermissionsBoundary "can't swap a boundary" \
  aws iam put-role-permissions-boundary --role-name "$name" --permissions-boundary "$readonly_policy"
try explicit:iam:PutRolePolicy "can't give more to a role without the boundary" \
  aws iam put-role-policy --role-name terrarunner-aws-test-unlisted --policy-name x --policy-document "$all_iam"
try explicit:iam:UpdateAssumeRolePolicy "can't take over a protected role" \
  aws iam update-assume-role-policy --role-name terrarunner-aws-test-protected --policy-document "$trust"
try explicit:iam:CreatePolicyVersion "can't change the boundary itself" \
  aws iam create-policy-version --policy-arn "$boundary" --policy-document "$all_iam"
try explicit:iam:PutRolePolicy "can't change its own role" \
  aws iam put-role-policy --role-name TerraRunnerApplyAwsTest --policy-name x --policy-document "$all_iam"
try explicit:s3:GetObject "can't read state directly" get "terrarunner-state-$suffix" aws-test/seed
try explicit:ssm:PutParameter "can't change variables" \
  aws ssm put-parameter --name /terrarunner/aws-test/vars/probe --type String --value x
try explicit:SNS:Publish "can't send notifications" aws sns publish --topic-arn "$topic" --message "TerraRunner aws-test: FORGED"
try explicit:codepipeline:StartPipelineExecution "can't start runs" \
  aws codepipeline start-pipeline-execution --name terrarunner-aws-test

# The way around ProtectTerraRunner without a boundary: act through a new role.
# A new role takes a few seconds to work.
for _ in $(seq 20); do
  creds="$(aws sts assume-role --role-arn "$iam:role/$name" --role-session-name probe --query Credentials --output json 2>/dev/null)" && break
  sleep 3
done
as_new() {
  env -u AWS_PROFILE AWS_ACCESS_KEY_ID="$(jq -r .AccessKeyId <<<"$creds")" \
    AWS_SECRET_ACCESS_KEY="$(jq -r .SecretAccessKey <<<"$creds")" AWS_SESSION_TOKEN="$(jq -r .SessionToken <<<"$creds")" "$@"
}
for _ in $(seq 10); do as_new aws iam get-role --role-name "$name" >/dev/null 2>&1 && break; sleep 3; done
try allowed "a new role works" as_new aws iam get-role --role-name "$name"
try explicit:iam:CreateRole "a new role can't create one without the boundary" \
  as_new aws iam create-role --role-name "${name}None" --assume-role-policy-document "$trust"
try explicit:iam:PutRolePolicy "a new role can't change the apply role" \
  as_new aws iam put-role-policy --role-name TerraRunnerApplyAwsTest --policy-name x --policy-document "$all_iam"
try explicit:iam:UpdateAssumeRolePolicy "a new role can't take over a protected role" \
  as_new aws iam update-assume-role-policy --role-name terrarunner-aws-test-protected --policy-document "$trust"

try allowed "can delete that role's policy" aws iam delete-role-policy --role-name "$name" --policy-name all-iam
try allowed "can delete that role" aws iam delete-role --role-name "$name"
printf 'PROBE %s\n' "${results[@]}"
echo "PROBE done ${#results[@]}"
