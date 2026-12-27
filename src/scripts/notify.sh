#!/usr/bin/env bash
# TerraRunner notifications: the same message to email and to Slack.
#
#   NOTIFY_TOPIC_ARN  the core's email topic: plain text with a subject
#   CHAT_TOPIC_ARN    the core's chat topic: Amazon Q Developer in chat
#                     applications custom notifications, in Slack markdown
#
# verify.sh sources this file for its plan-ready message and terrarunner.sh
# for its applied message.
# Run directly, "notify.sh failed" and "notify.sh drift" are the workspace's
# notify build. "drift" reads a finished drift check: it sends a message if
# the plan has changes or the check failed. "failed" is the workspace's notify build, which the
# workspace's EventBridge rule starts when a run of its main pipeline fails
# (PIPELINE_NAME, PIPELINE_EXECUTION_ID, WORKSPACE, LOG_GROUP). It says where
# the run failed and why: who rejected it and their comment, or TerraRunner's
# own error lines from the failed build. Terraform/OpenTofu's errors stay in
# the build log, which can contain values.

# notify SUBJECT BODY_FUNCTION [ARGS...]: sends the same message to the email
# topic (NOTIFY_TOPIC_ARN) as plain text and to the chat topic
# (CHAT_TOPIC_ARN) as an Amazon Q Developer custom notification in Slack
# markdown. BODY_FUNCTION writes the body; its first argument is the format
# ("text" or "slack"), then ARGS. Never fails the run: a lost message mustn't
# block a plan or an apply.
notify() {
  local subject="TerraRunner ${1}" fn=$2 msg icon=""
  shift 2
  subject="${subject//[$'\n\r']/ }"
  ((${#subject} > 99)) && subject="${subject:0:96}..."
  if [[ -n "${NOTIFY_TOPIC_ARN:-}" ]]; then
    aws sns publish --topic-arn "$NOTIFY_TOPIC_ARN" --subject "$subject" \
      --message "$("$fn" text "$@")" >/dev/null || log "WARNING: could not send the email notification"
  fi
  if [[ -n "${CHAT_TOPIC_ARN:-}" ]]; then
    # Email subjects must be ASCII; Slack titles also get an icon.
    case "$subject" in
      *" SUCCEEDED"*) icon="✅ " ;;
      *" FAILED"* | *" REJECTED"*) icon="❌ " ;;
      *" APPROVAL NEEDED"*) icon="⏳ " ;;
      *" DRIFT FOUND"*) icon="⚠️ " ;;
    esac
    msg="$(jq -n --arg title "$icon$subject" --arg body "$("$fn" slack "$@")" \
      '{version: "1.0", source: "custom",
        content: {textType: "client-markdown", title: $title, description: $body}}')"
    aws sns publish --topic-arn "$CHAT_TOPIC_ARN" --message "$msg" >/dev/null ||
      log "WARNING: could not send the chat notification"
  fi
  return 0
}
# esc FMT TEXT: TEXT from a commit, plan or person, with Slack's control
# characters escaped, so it can't add links or mentions to a message.
esc() {
  # sed: Bash 5.2 and older versions disagree on "&" in ${t//x/&y}.
  if [[ $1 == slack ]]; then sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' <<<"$2"; else printf '%s' "$2"; fi
}
# code FMT TEXT: TEXT as code in Slack, as is in email.
code() { if [[ $1 == slack ]]; then printf '\x60%s\x60' "$2"; else printf '%s' "$2"; fi; }
# link FMT LABEL URL: a Slack link, or the label and the URL on its own line.
link() { if [[ $1 == slack ]]; then printf '<%s|%s>' "$3" "$2"; else printf '%s:\n  %s' "$2" "$3"; fi; }
# done_summary SUMMARY: "1 to add, ..." as what an apply did: "1 added, ...".
done_summary() { sed 's/to add/added/; s/to change/changed/; s/to destroy/destroyed/' <<<"$1"; }
# notify_details FMT SUMMARY_JSON [applied]: the plan summary (or, once
# applied, what was done), run, hash and changes
# (addresses and actions only, never attribute values).
notify_details() {
  local first
  first="Plan: $(jq -r .summary "$2")"
  [[ "${3:-}" != applied ]] || first="Applied: $(done_summary "$(jq -r .summary "$2")")"
  jq -r --arg fmt "$1" --arg first "$first" '
    def esc: if $fmt == "slack" then gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;") else . end;
    def line: gsub("[[:cntrl:]]+"; " ");
    def code: line[:300] | if $fmt == "slack" then "`\(gsub("`"; "") | esc)`" else . end;
    # Data sources read again at apply time change nothing: leave them out.
    [ .changes[] | select(.actions != ["read"]) ] as $c
    | ($c | length) as $n
    | ($first | esc),
      "Run: \(.run | line | esc)",
      "Plan SHA-256: \(.plan_sha256 | code)",
      (if $n > 0 then "", "Changes:",
        ($c[:50][]
         | (.actions | join(",")) as $a
         | ({"delete,create": "replace", "create,delete": "replace"}[$a] // $a) as $l
         | "  \(if $l == "no-op" then (if .importing then "import" else "move" end) else $l end) \(.address | code)"
           + (if .previous_address then " (moved from \(.previous_address | code))" else "" end)),
        (if $n > 50 then "  ... and \($n - 50) more (see the plan log)" else empty end)
      else empty end),
      (if (.build_url | test("^https://([a-z0-9-]+\\.)?console\\.(aws\\.amazon|amazonaws-us-gov|amazonaws)\\.(com|cn)/[^\\s<>|]+$") | not) then empty
       elif $fmt == "slack" then "", "<\(.build_url)|The full plan (build log)>"
       else "", "The full plan (build log):", "  \(.build_url)" end)' "$2"
}
console_url() {
  printf 'https://%s.console.aws.amazon.com/codesuite/codepipeline/pipelines/%s/executions/%s/visualization?region=%s' \
    "$AWS_REGION" "${PIPELINE_NAME:-terrarunner-$WORKSPACE}" "${PIPELINE_EXECUTION_ID:-}" "$AWS_REGION"
}
# Message bodies: FMT SUMMARY_JSON.
plan_ready_body() {
  printf '%s (%s %s) has a plan waiting for approval. Nothing is applied yet.\n\n' "$WORKSPACE" "$TOOL" "${IAC_VERSION:-}"
  notify_details "$1" "$2"
  printf '\n%s\n' "$(link "$1" "Approve in the console (the approval opens within a minute of this message)" "$(console_url)")"
  printf 'or, after reviewing the plan:\n  %s\n' \
    "$(code "$1" "terrarunner approve $WORKSPACE ${PIPELINE_EXECUTION_ID:-} --sha $(jq -r .plan_sha256 "$2")")"
}
applied_body() {
  printf 'SUCCEEDED: %s (%s %s) applied all the changes in its plan.\n\n' "$WORKSPACE" "$TOOL" "${IAC_VERSION:-}"
  notify_details "$1" "$2" applied
  printf '\n%s\n' "$(link "$1" "The run in the console" "$(console_url)")"
}

# ---- Failed runs -----------------------------------------------------------
# who ARN: the person in a principal ARN (role session or user name).
who() { local a="${1:-}"; [[ -n "$a" ]] && printf '%s' "${a##*/}" || printf 'someone'; }

failed_main() {
  : "${WORKSPACE:?}" "${PIPELINE_NAME:?}" "${PIPELINE_EXECUTION_ID:?}" "${AWS_REGION:?}"
  local ex acts act stage action build="" kind errors=""
  ex="$(aws codepipeline get-pipeline-execution --pipeline-name "$PIPELINE_NAME" \
    --pipeline-execution-id "$PIPELINE_EXECUTION_ID" --output json)"
  acts="$(aws codepipeline list-action-executions --pipeline-name "$PIPELINE_NAME" \
    --filter "pipelineExecutionId=$PIPELINE_EXECUTION_ID" --output json)"
  act="$(jq -c '[.actionExecutionDetails[] | select(.status == "Failed")]
    | sort_by(.lastUpdateTime) | last // {}' <<<"$acts")"
  stage="$(jq -r '.stageName // empty' <<<"$act")"
  action="$(jq -r '.actionName // empty' <<<"$act")"
  if [[ "$(jq -r '.input.actionTypeId.category // empty' <<<"$act")" == Approval ]]; then
    kind="approval rejected"
  elif [[ "$(jq -r '.input.actionTypeId.provider // empty' <<<"$act")" == CodeBuild ]]; then
    kind="$(tr '[:upper:]' '[:lower:]' <<<"$action") failed"
    build="$(jq -r '.output.executionResult.externalExecutionId // empty' <<<"$act")"
  elif [[ -n "$action" ]]; then
    kind="$(tr '[:upper:]' '[:lower:]' <<<"$stage") failed"
  else
    kind="failed"
  fi
  if [[ -n "$build" && -n "${LOG_GROUP:-}" ]]; then
    local stream="$WORKSPACE"
    case "$build" in
      *-gate:* | *-verify:*) stream="${WORKSPACE}_gate" ;;
      *_check:*) stream="${WORKSPACE}_check" ;;
    esac
    errors="$(aws logs filter-log-events --log-group-name "$LOG_GROUP" \
      --log-stream-names "$stream/${build#*:}" --filter-pattern '"TERRARUNNER: ERROR:"' \
      --output json 2>/dev/null | jq -r '[.events[].message | rtrimstr("\n")
        | sub("^TERRARUNNER: ERROR: "; "")] | unique | .[:5][]' || true)"
  fi
  FAILED_EX="$ex" FAILED_ACT="$act" FAILED_KIND="$kind" FAILED_ERRORS="$errors" FAILED_BUILD="$build"
  [[ "$kind" != failed ]] || kind="run failed"
  [[ "$PIPELINE_NAME" != *_drift ]] || kind="drift check failed"
  notify "${WORKSPACE}: $(tr '[:lower:]' '[:upper:]' <<<"$kind")" failed_body
}

# failed_body FMT
failed_body() {
  local fmt=$1 stage action summary url commit msg trigger pushed_branch line
  stage="$(jq -r '.stageName // empty' <<<"$FAILED_ACT")"
  action="$(jq -r '.actionName // empty' <<<"$FAILED_ACT")"
  summary="$(jq -r '.output.executionResult.externalExecutionSummary //
    .output.executionResult.errorDetails.message // empty' <<<"$FAILED_ACT")"
  url="$(jq -r '.output.executionResult.externalExecutionUrl // empty' <<<"$FAILED_ACT")"
  commit="$(jq -r '.pipelineExecution.artifactRevisions[0].revisionId // empty' <<<"$FAILED_EX")"
  msg="$(jq -r '.pipelineExecution.artifactRevisions[0].revisionSummary // empty
    | . as $text | (try (fromjson | .CommitMessage) catch $text) // "" | split("\n")[0]' <<<"$FAILED_EX")"
  trigger="$(jq -r '.pipelineExecution.trigger.triggerType // empty' <<<"$FAILED_EX")"
  pushed_branch="$(jq -r '.pipelineExecution.trigger.triggerDetail // empty
    | (try (fromjson | .branchName) catch empty) // empty' <<<"$FAILED_EX")"

  if [[ -n "$stage" ]]; then
    printf '%s: %s, at %s / %s.' "$([[ "$FAILED_KIND" == "approval rejected" ]] && echo REJECTED || echo FAILED)" \
      "$WORKSPACE" "$stage" "$action"
  else
    printf 'FAILED: %s.' "$WORKSPACE"
  fi
  # Only the Apply action changes anything.
  if [[ "$action" == Apply ]]; then
    printf ' Some changes may have been applied: check the build log.\n\n'
  else
    printf ' Nothing was applied.\n\n'
  fi
  case "$FAILED_KIND" in
    "approval rejected")
      printf 'Rejected by %s' "$(esc "$fmt" "$(who "$(jq -r '.updatedBy // empty' <<<"$FAILED_ACT")")")"
      if [[ -n "$summary" ]]; then printf ': "%s"\n' "$(esc "$fmt" "$summary")"; else printf '\n'; fi
      ;;
    *)
      if [[ -n "$FAILED_ERRORS" ]]; then
        printf 'Why:\n'
        while IFS= read -r line; do printf '  %s\n' "$(esc "$fmt" "$line")"; done <<<"$FAILED_ERRORS"
      fi
      if [[ -n "$FAILED_BUILD" ]]; then
        printf 'Errors from Terraform/OpenTofu are in the build log.\n'
      elif [[ -z "$FAILED_ERRORS" && -n "$summary" ]]; then
        printf 'Why: %s\n' "$(esc "$fmt" "$summary")"
      fi
      ;;
  esac
  printf '\n'
  if [[ -n "$commit" ]]; then
    printf 'Run: commit %s' "$(code "$fmt" "${commit:0:12}")"
    [[ -n "$msg" ]] && printf ' ("%s")' "$(esc "$fmt" "$msg")"
    [[ "$PIPELINE_NAME" != *_drift ]] || trigger="drift check"
    case "$trigger" in
      WebhookV2 | Webhook) printf ', push%s' "$(esc "$fmt" "${pushed_branch:+ to $pushed_branch}")" ;;
      StartPipelineExecution) printf ', started by hand' ;;
      CreatePipeline) printf ', pipeline created' ;;
      "") ;;
      *) printf ', %s' "$trigger" ;;
    esac
    printf '\n'
  fi
  printf 'Run ID: %s\n\n' "$(code "$fmt" "$PIPELINE_EXECUTION_ID")"
  [[ "$url" == *codebuild* ]] && printf '%s\n' "$(link "$fmt" "The build log" "$url")"
  printf '%s\n' "$(link "$fmt" "The run in the console" "$(console_url)")"
  printf 'Details:\n  %s\n' "$(code "$fmt" "terrarunner show $WORKSPACE $PIPELINE_EXECUTION_ID")"
}

# ---- Drift checks ----------------------------------------------------------
drift_main() {
  : "${WORKSPACE:?}" "${PIPELINE_NAME:?}" "${PIPELINE_EXECUTION_ID:?}" "${AWS_REGION:?}" "${LOG_GROUP:?}"
  local ex plan summary build lock running
  ex="$(aws codepipeline get-pipeline-execution --pipeline-name "$PIPELINE_NAME" \
    --pipeline-execution-id "$PIPELINE_EXECUTION_ID" --output json)"
  if [[ "$(jq -r .pipelineExecution.trigger.triggerType <<<"$ex")" == CreatePipeline ]]; then
    log "this check ran because the pipeline is new, before the schedule: no message"
    return 0
  fi
  # A branch applied before merge: AWS matches that branch, not this one.
  if lock="$(aws ssm get-parameter --name "/terrarunner-locks/$WORKSPACE" --query Parameter.Name --output text 2>&1)"; then
    log "the workspace is locked to a branch applied before merge: no message"
    return 0
  elif [[ "$lock" != *ParameterNotFound* ]]; then
    log "WARNING: could not read the branch lock: $lock"
  fi
  if [[ "$(jq -r .pipelineExecution.status <<<"$ex")" != Succeeded ]]; then
    failed_main
    return
  fi
  plan="$(aws codepipeline list-action-executions --pipeline-name "$PIPELINE_NAME" \
    --filter "pipelineExecutionId=$PIPELINE_EXECUTION_ID" --output json |
    jq -c '[.actionExecutionDetails[] | select(.actionName == "Plan" and .status == "Succeeded")] | sort_by(.startTime) | last // {}')"
  case "$(jq -r '.output.outputVariables.HAS_CHANGES // empty' <<<"$plan")" in
    false) log "no drift"; return 0 ;;
    true) ;;
    *) echo "TERRARUNNER: ERROR: the check didn't say whether it found changes" >&2; return 1 ;;
  esac
  # The plan ran the workspace's code: it can say wrong numbers, not other text.
  summary="$(jq -r '.output.outputVariables.SUMMARY // empty' <<<"$plan")"
  [[ "$summary" =~ ^[0-9]+\ to\ add,\ [0-9]+\ to\ change,\ [0-9]+\ to\ destroy$ ]] || summary="see the plan"
  build="$(jq -r '.output.executionResult.externalExecutionId // empty' <<<"$plan")"
  DRIFT_CHANGES="$(aws logs filter-log-events --log-group-name "$LOG_GROUP" \
    --log-stream-names "${WORKSPACE}_check/${build#*:}" --filter-pattern '"TERRARUNNER: CHANGE"' \
    --output json | jq -c '[.events[].message | capture("^TERRARUNNER: CHANGE (?<action>[a-z-]+) (?<address>.+?)\n?$")
      | select(.action != "read")]')" || DRIFT_CHANGES="[]"
  running="$(aws codepipeline list-pipeline-executions --pipeline-name "terrarunner-$WORKSPACE" --max-items 20 \
    --output json | jq -r '[.pipelineExecutionSummaries[] | select(.status == "InProgress") | .pipelineExecutionId] | first // empty')" || running=""
  DRIFT_SUMMARY="$summary" DRIFT_RUNNING="$running"
  DRIFT_COMMIT="$(jq -r '.pipelineExecution.artifactRevisions[0].revisionId // empty' <<<"$ex")"
  notify "${WORKSPACE}: DRIFT FOUND, ${summary}" drift_body
}

# drift_body FMT
drift_body() {
  printf "%s: what's in AWS doesn't match the code on %s. Nothing was changed.\n\n" "$WORKSPACE" "$(esc "$1" "${BRANCH:-its branch}")"
  if [[ -n "$DRIFT_RUNNING" ]]; then
    printf 'A run is in progress or waiting for approval (%s), so these may be changes it has not applied yet.\n\n' "$(code "$1" "$DRIFT_RUNNING")"
  else
    printf 'Something changed outside TerraRunner, or merged code was never applied.\n\n'
  fi
  printf 'To match the code again: %s\n' "$DRIFT_SUMMARY"
  [[ -z "$DRIFT_COMMIT" ]] || printf 'Commit: %s\n' "$(code "$1" "${DRIFT_COMMIT:0:12}")"
  jq -r --arg fmt "$1" '
    def clean: gsub("[[:cntrl:]]+"; " ") | .[:300] | if $fmt == "slack" then "`\(gsub("`"; "") | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;"))`" else . end;
    if length == 0 then empty else "", "Changes:", (.[:50][] | "  \(.action) \(.address | clean)"),
      (if length > 50 then "  ... and \(length - 50) more (see the plan)" else empty end) end' <<<"$DRIFT_CHANGES"
  printf '\nTo put AWS back to what the code says, start a run and approve it:\n  %s\n' "$(code "$1" "terrarunner run $WORKSPACE")"
  printf 'To keep what is in AWS, change the code to match.\n\n'
  printf 'The plan:\n  %s\n' "$(code "$1" "terrarunner show $WORKSPACE $PIPELINE_EXECUTION_ID --plan")"
  printf '%s\n' "$(link "$1" "The check in the console" "$(console_url)")"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  log() { echo "TERRARUNNER: $*"; }
  case "${1:-}" in
    failed) failed_main ;;
    drift) drift_main ;;
    *) echo "usage: notify.sh failed | drift" >&2; exit 2 ;;
  esac
fi
