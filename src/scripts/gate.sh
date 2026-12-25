#!/usr/bin/env bash
# TerraRunner gate: decides whether a run needs a person, and describes the
# run to its approver. It runs beside the plan, in its own build with its own
# role, and never runs anything from the repository. A plan runs the code
# being planned, so nothing a plan build says about the run can be trusted
# for these decisions.
#
# Works in a clone made by the pipeline's BranchHead source action. The branch
# head is read from the clone's origin refs, not from the action's revision:
# whoever starts a run by hand can override the revision of any source action.
#
# Environment: PIPELINE_NAME, PIPELINE_EXECUTION_ID, BRANCH,
# APPLY_BEFORE_MERGE, CODEBUILD_SRC_DIR. Writes gate.env (sourced by the
# buildspec, exported as the pipeline's Gate variables):
#   MANUAL_RUN   false only for a plain push-triggered run without run options
#   RUN_SOURCE   the commit, how the run started, and whether it's the head
#   RUN_OPTIONS  the -target / -replace options, or "full plan"
set -euo pipefail

log() { echo "TERRARUNNER: $*"; }
die() { echo "TERRARUNNER: ERROR: $*" >&2; exit 1; }
: "${PIPELINE_NAME:?}" "${PIPELINE_EXECUTION_ID:?}" "${BRANCH:?}" "${CODEBUILD_SRC_DIR:?}"

git_src() { git -C "$CODEBUILD_SRC_DIR" "$@"; }
has_commit() { git_src cat-file -e "$1^{commit}" 2>/dev/null; }

ex="$(aws codepipeline get-pipeline-execution --pipeline-name "$PIPELINE_NAME" \
  --pipeline-execution-id "$PIPELINE_EXECUTION_ID" --query pipelineExecution --output json)" ||
  die "could not read this run's pipeline execution"
# One line of printable text, for the approval message.
clean() { tr -s '[:cntrl:]' ' ' <<<"$1" | cut -c1-"$2" | sed 's/ *$//'; }
option() {
  local v
  v="$(jq -r --arg n "$1" '[.variables[]? | select(.name == $n) | .resolvedValue][0] // ""' <<<"$ex")"
  [[ "${v,,}" =~ ^[[:space:],]*(none)?[[:space:],]*$ ]] || clean "$v" 140
}
trigger="$(jq -r '.trigger.triggerType // "unknown"' <<<"$ex")"
detail="$(jq -r '.trigger.triggerDetail // ""' <<<"$ex")"
commit="$(jq -r '[.artifactRevisions[]? | select(.name == "SourceOutput") | .revisionId][0] // ""' <<<"$ex")"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "could not read this run's commit"

targets="$(option TARGETS)"
replaces="$(option REPLACE)"
options=""
[[ -z "$targets" ]] || options="TARGETED: $targets"
[[ -z "$replaces" ]] || options+="${options:+; }REPLACE: $replaces"

manual=true
started="started by $trigger${detail:+ ($detail)}"
case "$trigger" in
  Webhook | WebhookV2)
    started="push"
    [[ -n "$options" ]] || manual=false
    ;;
esac

head="$(git_src rev-parse --verify --quiet "refs/remotes/origin/${BRANCH}^{commit}")" ||
  die "could not find ${BRANCH} in the clone"
source="commit ${commit:0:12}, $started"
if [[ "$commit" != "$head" ]]; then
  if [[ "${APPLY_BEFORE_MERGE:-}" == true ]] && has_commit "$commit"; then
    git_src merge-base --is-ancestor "$head" "$commit" ||
      die "commit ${commit:0:12} doesn't contain the head of ${BRANCH} (${head:0:12}): merge or rebase ${BRANCH} into it first"
    branches="$(git_src for-each-ref --points-at "$commit" --format='%(refname:lstrip=3)' refs/remotes/origin | paste -sd, -)"
    source="BRANCH APPLY of ${branches:-a commit}, up to date with ${BRANCH}: $source"
  else
    source="NOT THE HEAD OF ${BRANCH} (head is ${head:0:12}): $source"
  fi
fi

{
  printf 'MANUAL_RUN=%q\n' "$manual"
  printf 'RUN_SOURCE=%q\n' "$(clean "$source" 200)"
  printf 'RUN_OPTIONS=%q\n' "${options:-full plan}"
} >"${GATE_ENV:-/tmp/gate.env}"
log "run: ${options:-full plan}; $source (started by hand or with options: $manual)"
