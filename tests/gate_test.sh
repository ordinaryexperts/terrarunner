#!/usr/bin/env bash
# shellcheck disable=SC2016,SC1090
#
# Offline tests of the gate: which runs need a person, and how they're described.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
printf '#!/usr/bin/env bash\ncat "$RUN"\n' >"$tmp/bin/aws"
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH" RUN="$tmp/run.json" GATE_ENV="$tmp/gate.env" CODEBUILD_SRC_DIR="$tmp/clone" \
  PIPELINE_NAME=terrarunner-app PIPELINE_EXECUTION_ID=e1 BRANCH=main APPLY_BEFORE_MERGE=false
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com \
  GIT_CONFIG_GLOBAL=/dev/null
{
  git init -q -b main "$tmp/repo"
  cd "$tmp/repo" || exit 1
  git commit -q --allow-empty -m one; old="$(git rev-parse HEAD)"
  git checkout -q -b stale; git commit -q --allow-empty -m stale; stale="$(git rev-parse HEAD)"
  git checkout -q main; git commit -q --allow-empty -m two; head="$(git rev-parse HEAD)"
  git checkout -q -b feature; git commit -q --allow-empty -m feature; feature="$(git rev-parse HEAD)"
  git checkout -q main
  git clone -q "$tmp/repo" "$tmp/clone"
}
failed=0
# gate NAME WANT_MANUAL WANT_TEXT TRIGGER COMMIT [TARGETS]
gate() {
  jq -n --arg t "$4" --arg c "$5" --arg v "${6:-none}" '{trigger: {triggerType: $t, triggerDetail: "dev"},
    variables: [{name: "TARGETS", resolvedValue: $v}, {name: "REPLACE", resolvedValue: "none"}],
    artifactRevisions: [{name: "BranchHeadOutput", revisionId: $c}, {name: "SourceOutput", revisionId: $c}]}' >"$RUN"
  rm -f "$GATE_ENV"
  local out
  out="$(bash "$here/../src/scripts/gate.sh" 2>&1)"
  [[ ! -f "$GATE_ENV" ]] || out="$(. "$GATE_ENV"; echo "manual=$MANUAL_RUN $RUN_OPTIONS; $RUN_SOURCE")"
  if [[ "$out" == *"$2"*"$3"* ]]; then echo "ok   $1"; else echo "FAIL $1: $out"; failed=1; fi
}
gate "a push of the head applies by itself" "manual=false" "full plan; commit" WebhookV2 "$head"
gate "a run started by hand needs a person" "manual=true" "started by StartPipelineExecution" StartPipelineExecution "$head"
gate "an unknown trigger needs a person" "manual=true" "" Other "$head"
gate "run options need a person" "manual=true" "TARGETED: a.b;" WebhookV2 "$head" "a.b"
# The revisions of both source actions are overridden here; the clone isn't.
gate "another commit is flagged" "manual=true" "NOT THE HEAD OF main (head is ${head:0:12})" StartPipelineExecution "$feature"
gate "an older commit is flagged" "manual=true" "NOT THE HEAD OF main" StartPipelineExecution "$old"
gate "options stay on one line" "manual=true" "TARGETED: a.b MANUAL_RUN=false;" StartPipelineExecution "$head" $'a.b\nMANUAL_RUN=false'
gate "options aren't run as shell" "manual=true" 'TARGETED: $(touch' StartPipelineExecution "$head" '$(touch /tmp/x)'
gate "no commit fails" "ERROR" "could not read this run's commit" WebhookV2 ""
export APPLY_BEFORE_MERGE=true
gate "an up-to-date branch may apply" "manual=true" "BRANCH APPLY of feature, up to date with main" StartPipelineExecution "$feature"
gate "a stale branch is refused" "ERROR" "doesn't contain the head of main" StartPipelineExecution "$stale"
export BRANCH=gone
gate "a missing branch fails" "ERROR" "could not find gone" WebhookV2 "$head"
exit "$failed"
