#!/usr/bin/env bash
# TerraRunner verify: runs just before an approval or an apply, in its own
# build with its own role, and never runs anything from the repository.
#
#   1. The plan build's results have the form they must have. The plan runs
#      the code being planned, so its counts can be wrong, but they can't
#      carry other text or links into the approval. Later actions use only
#      the copies exported here.
#   2. The state hasn't changed since the plan.
#   3. If the run now waits for a person, sends the approval message. The
#      commit, the run options and the link to the plan log come from the gate
#      and from CodePipeline, not from the plan build.
#
# Environment: WORKSPACE, TOOL, IAC_VERSION, STATE_BUCKET, STATE_KEY,
# PIPELINE_NAME, PIPELINE_EXECUTION_ID; ASK=true when an approval follows;
# CODEBUILD_SRC_DIR (the plan artifact). Writes verify.env (sourced by the
# buildspec): SUMMARY, PLAN_SHA256 and INPUTS_SHA256 of the plan, checked, and
# BUILD_URL, the plan build's.
set -euo pipefail

log() { echo "TERRARUNNER: $*"; }
die() { echo "TERRARUNNER: ERROR: $*" >&2; exit 1; }
: "${WORKSPACE:?}" "${STATE_BUCKET:?}" "${STATE_KEY:?}" "${PIPELINE_NAME:?}" \
  "${PIPELINE_EXECUTION_ID:?}" "${CODEBUILD_SRC_DIR:?}"
# shellcheck source-path=SCRIPTDIR source=notify.sh
. "$(dirname "${BASH_SOURCE[0]}")/notify.sh"

acts="$(aws codepipeline list-action-executions --pipeline-name "$PIPELINE_NAME" \
  --filter "pipelineExecutionId=$PIPELINE_EXECUTION_ID" --output json)" ||
  die "could not read this run's actions"
# latest ACTION JQ_FILTER: from the action's last successful execution.
latest() {
  jq -r --arg a "$1" '[.actionExecutionDetails[] | select(.actionName == $a and .status == "Succeeded")]
    | sort_by(.startTime) | last // {} | '"$2"' // empty' <<<"$acts"
}
altered="the plan build's results aren't in the expected form: the planned code may have altered them"
sha="$(latest Plan .output.outputVariables.PLAN_SHA256)"
inputs="$(latest Plan .output.outputVariables.INPUTS_SHA256)"
[[ "$sha" =~ ^[0-9a-f]{64}$ && "$inputs" =~ ^[0-9a-f]{64}$ ]] || die "$altered (hashes)"
planned="$(latest Plan .output.outputVariables.STATE_VERSION)"
[[ "$planned" =~ ^[A-Za-z0-9._-]+$ ]] || die "$altered (state version)"
summary="$(latest Plan .output.outputVariables.SUMMARY)"
[[ "$summary" =~ ^[0-9]+\ to\ add,\ [0-9]+\ to\ change,\ [0-9]+\ to\ destroy$ ]] ||
  die "$altered (summary)"
url="$(latest Plan .output.executionResult.externalExecutionUrl)"
[[ -n "$url" ]] || die "could not find the plan build"

if ! current="$(aws s3api head-object --bucket "$STATE_BUCKET" --key "$STATE_KEY" \
  --query VersionId --output text 2>&1)"; then
  [[ "$current" == *"(404)"* ]] || die "could not read the state's version: $current"
  current=none
fi
log "state version at plan time $planned, now $current"
[[ "$current" == "$planned" ]] ||
  die "state changed since this plan was made; run the pipeline again for a fresh plan"
log "state unchanged since plan"

{
  printf 'SUMMARY=%q\n' "$summary"
  printf 'PLAN_SHA256=%q\n' "$sha"
  printf 'INPUTS_SHA256=%q\n' "$inputs"
  printf 'BUILD_URL=%q\n' "$url"
} >"${VERIFY_ENV:-/tmp/verify.env}"

if [[ "${ASK:-}" == true ]]; then
  file="$CODEBUILD_SRC_DIR/summary.json"
  [[ -f "$file" && ! -L "$file" ]] || die "the plan artifact has no summary"
  [[ "$(sha256sum <"$file" | cut -d' ' -f1)" == "$(latest Plan .output.outputVariables.SUMMARY_SHA256)" ]] ||
    die "the plan artifact changed since the plan; run the pipeline again for a fresh plan"
  message="$(mktemp)"
  jq --arg s "$summary" --arg sha "$sha" --arg url "$url" \
    --arg run "$(latest Gate .output.outputVariables.RUN_OPTIONS); $(latest Gate .output.outputVariables.RUN_SOURCE)" \
    '{summary: $s, run: $run, plan_sha256: $sha, build_url: $url,
      changes: [.changes[] | {address: (.address | strings), actions: [.actions[] | strings], importing,
        previous_address: (.previous_address | strings // null)}]}' "$file" >"$message" ||
    die "the plan's change list isn't valid"
  notify "${WORKSPACE}: APPROVAL NEEDED, ${summary}" plan_ready_body "$message"
fi
