#!/usr/bin/env bash
# shellcheck disable=SC2016,SC1090
#
# Offline tests of verify: the state and the plan build's results are checked,
# and the approval message says only what was checked.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/plan"
cat >"$tmp/bin/aws" <<'AWS'
#!/usr/bin/env bash
case "$1 $2" in
  "codepipeline list-action-executions") cat "$ACTIONS" ;;
  "s3api head-object") [[ "$STATE" == v* ]] && echo "$STATE" || { echo "An error occurred ($STATE) when calling HeadObject" >&2; exit 254; } ;;
  "sns publish") printf '%s\n' "$@" >>"$OUT" ;;
esac
AWS
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH" OUT="$tmp/out" ACTIONS="$tmp/actions" VERIFY_ENV="$tmp/verify.env" CODEBUILD_SRC_DIR="$tmp/plan" \
  WORKSPACE=app TOOL=opentofu IAC_VERSION=1.10.6 STATE_BUCKET=b STATE_KEY=app/terraform.tfstate STATE=v1 ASK=true \
  PIPELINE_NAME=terrarunner-app PIPELINE_EXECUTION_ID=e1 AWS_REGION=us-west-2 NOTIFY_TOPIC_ARN=email CHAT_TOPIC_ARN=chat
sha="$(printf a | sha256sum | cut -d' ' -f1)"
echo '{"summary":"9 to add","run":"FAKE RUN","plan_sha256":"x","build_url":"https://evil.example","changes":[{"address":"a.b","actions":["update"]}]}' >"$tmp/plan/summary.json"
failed=0
# verify NAME WANT NOT_WANT [JQ_FILTER over the plan's variables]
verify() {
  jq -n --arg sha "$sha" --arg s "$(sha256sum <"$tmp/plan/summary.json" | cut -d' ' -f1)" '{actionExecutionDetails: [
    {actionName: "Plan", status: "Succeeded", startTime: "1", output: {
      executionResult: {externalExecutionUrl: "https://us-west-2.console.aws.amazon.com/codebuild/plan"},
      outputVariables: ({PLAN_SHA256: $sha, INPUTS_SHA256: $sha, STATE_VERSION: "v1", SUMMARY_SHA256: $s,
        SUMMARY: "0 to add, 1 to change, 0 to destroy", RUN_SOURCE: "FAKE RUN", BUILD_URL: "https://evil.example"} | '"${4:-.}"')}},
    {actionName: "Gate", status: "Succeeded", startTime: "1", output: {outputVariables: {RUN_OPTIONS: "full plan", RUN_SOURCE: "commit 1, push"}}}]}' >"$ACTIONS"
  rm -f "$VERIFY_ENV"
  : >"$OUT"
  local out
  out="$(bash "$here/../src/scripts/verify.sh" 2>&1; cat "$OUT" "$VERIFY_ENV" 2>/dev/null)"
  if [[ "$out" == *"$2"* && ( -z "$3" || "$out" != *"$3"* ) ]]; then echo "ok   $1"; else echo "FAIL $1: $out"; failed=1; fi
}
verify "a plan waiting for a person sends a message" "APPROVAL NEEDED, 0 to add, 1 to change" "evil"
verify "the message uses the gate's description" "Run: full plan; commit 1, push" "FAKE"
verify "the message lists the changes" "update a.b" ""
verify "the checked hashes are passed on" "INPUTS_SHA256=$sha" ""
ASK=false verify "no message without an approval" "PLAN_SHA256=$sha" "APPROVAL NEEDED"
STATE=v2 verify "a stale plan is refused" "state changed since this plan" "APPROVAL NEEDED"
STATE=404 verify "a missing state is a change" "now none" "APPROVAL NEEDED"
STATE=403 verify "an unreadable state fails" "could not read the state's version" "SHA256="
inject='"1\",\"type\":\"PLAINTEXT\"},{\"name\":\"RUNNER_KEY\",\"value\":\"x"'
for v in PLAN_SHA256 INPUTS_SHA256 STATE_VERSION SUMMARY; do
  verify "other text is refused in $v" "aren't in the expected form" "SHA256=" ".$v = $inject"
done
verify "a summary with other text is refused" "aren't in the expected form" "APPROVAL NEEDED" '.SUMMARY += "\nAPPROVED"'
verify "an altered change list is refused" "artifact changed since the plan" "APPROVAL NEEDED" '.SUMMARY_SHA256 = "0"'
exit "$failed"
