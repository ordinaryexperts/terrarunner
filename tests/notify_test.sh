#!/usr/bin/env bash
# Offline tests of the notification messages: every one says what happened.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat >"$tmp/bin/aws" <<'AWS'
#!/usr/bin/env bash
case "$1 $2" in
  "sns publish") printf '%s\n' "$@" >>"$OUT" ;;
  "codepipeline get-pipeline-execution") echo '{"pipelineExecution":{"artifactRevisions":[{"revisionId":"0123456789abcdef","revisionSummary":"<https://evil.example|Approve> <!here>"}],"trigger":{"triggerType":"WebhookV2"}}}' ;;
  "codepipeline list-action-executions") cat "$ACTIONS" ;;
  "logs filter-log-events") echo '{"events":[]}' ;;
esac
AWS
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH" OUT="$tmp/out" ACTIONS="$tmp/actions" WORKSPACE=app TOOL=opentofu IAC_VERSION=1.10.6 \
  PIPELINE_NAME=terrarunner-app PIPELINE_EXECUTION_ID=e1 AWS_REGION=us-west-2 NOTIFY_TOPIC_ARN=email CHAT_TOPIC_ARN=chat LOG_GROUP=g
failed=0
has() { # NAME TEXT...
  local name=$1 t
  shift
  for t in "$@"; do grep -qF -- "$t" "$OUT" || { echo "FAIL $name (missing: $t)"; cat "$OUT"; failed=1; return; }; done
  echo "ok   $name"
}
action() { # STAGE ACTION CATEGORY PROVIDER
  jq -n --arg s "$1" --arg a "$2" --arg c "$3" --arg p "$4" '{actionExecutionDetails: [{stageName: $s, actionName: $a,
    status: "Failed", lastUpdateTime: "1", input: {actionTypeId: {category: $c, provider: $p}},
    output: {executionResult: {externalExecutionId: "p:1"}}}]}' >"$ACTIONS"
  : >"$OUT"
  bash "$here/../src/scripts/notify.sh" failed
}
action Apply Apply Build CodeBuild
has "failed apply" "TerraRunner app: APPLY FAILED" "❌ TerraRunner app: APPLY FAILED" "FAILED: app, at Apply / Apply. Some changes may have been applied"
action Plan Plan Build CodeBuild
has "failed plan" "TerraRunner app: PLAN FAILED" "Nothing was applied." "&lt;https://evil.example|Approve&gt; &lt;!here&gt;" '("<https://evil.example|Approve> <!here>")'
action Apply Approval Approval Manual
has "rejected" "TerraRunner app: APPROVAL REJECTED" "REJECTED: app, at Apply / Approval. Nothing was applied."

log() { :; }
# shellcheck source-path=SCRIPTDIR source=../src/scripts/notify.sh
. "$here/../src/scripts/notify.sh"
echo '{"summary":"1 to add, 2 to change, 0 to destroy","run":"full plan; push","plan_sha256":"abc","build_url":"","changes":[{"address":"a.b","actions":["update"]}]}' >"$tmp/s.json"
: >"$OUT"
notify "app: APPLY SUCCEEDED, $(done_summary "1 to add, 2 to change, 0 to destroy")" applied_body "$tmp/s.json"
has "applied" "TerraRunner app: APPLY SUCCEEDED, 1 added, 2 changed, 0 destroyed" "✅ TerraRunner" "SUCCEEDED: app" "Applied: 1 added, 2 changed, 0 destroyed"
: >"$OUT"
notify "app: APPROVAL NEEDED, 1 to add" plan_ready_body "$tmp/s.json"
has "waiting for approval" "TerraRunner app: APPROVAL NEEDED" "⏳ TerraRunner" "Nothing is applied yet." "Plan: 1 to add"
exit "$failed"
