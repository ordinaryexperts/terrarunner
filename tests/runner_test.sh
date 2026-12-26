#!/usr/bin/env bash
# shellcheck disable=SC2016  # test commands are expanded later, by apply()
#
# Offline tests of the runner's plan and apply steps, with a real Terraform or
# OpenTofu, local state and a stand-in AWS CLI. No AWS account or network.
#
#   tests/runner_test.sh terraform|opentofu
set -uo pipefail

tool="${1:?usage: runner_test.sh terraform|opentofu}"
binary="$tool"
[[ "$tool" != opentofu ]] || binary=tofu
REAL_IAC="$(command -v "$binary")" || { echo "$binary is not installed"; exit 1; }
export REAL_IAC
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
runner="$here/../src/scripts/terrarunner.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cp "$here/bin/aws" "$tmp/bin/aws"
cp "$here/bin/iac" "$tmp/bin/$binary"
export PATH="$tmp/bin:$PATH"

export WORKSPACE=app TOOL="$tool" WS_DIR=infra IAC_VERSION=1.10.0 STATE_BUCKET=b STATE_KEY=k \
  AWS_REGION=us-west-2 STATE_ROLE_ARN=arn:aws:iam::111122223333:role/s \
  TARGET_ROLE_ARN=arn:aws:iam::111122223333:role/t AWS_CONTAINER_CREDENTIALS_RELATIVE_URI=/none \
  PIPELINE_NAME=terrarunner-app PIPELINE_EXECUTION_ID=e1 BRANCH=main \
  BRANCH_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export TEST_EXECUTION="$tmp/execution.json" TEST_PARAMETERS="$tmp/parameters.json"
echo '{"Parameters":[]}' >"$TEST_PARAMETERS"

execution() { # TRIGGER COMMIT
  jq -n --arg t "$1" --arg c "$2" '{trigger: {triggerType: $t, triggerDetail: "arn:aws:sts::111122223333:assumed-role/dev/x"},
    artifactRevisions: [{name: "SourceOutput", revisionId: $c}]}' >"$TEST_EXECUTION"
}

source_tree() { # DIR
  rm -rf "$1"
  mkdir -p "$1/infra/dir with space"
  cat >"$1/infra/main.tf" <<'TF'
terraform {
  backend "local" {}
}
resource "terraform_data" "x" {
  provisioner "local-exec" {
    command = "sh ${path.module}/deploy.sh"
  }
}
TF
  echo 'echo PLANNED-SCRIPT-RAN' >"$1/infra/deploy.sh"
  echo a >"$1/infra/dir with space/f"
  ln -s deploy.sh "$1/infra/link"
  touch "$1/infra/.terraform.lock.hcl"
}

failed=0
check() { # NAME WANTED_TEXT UNWANTED_TEXT OUTPUT
  if grep -qF -- "$2" <<<"$4" && { [[ -z "$3" ]] || ! grep -qF -- "$3" <<<"$4"; }; then
    echo "ok   $1"
  else
    echo "FAIL $1 (wanted: $2)"; tail -15 <<<"$4" | while IFS= read -r l; do echo "     | $l"; done; failed=1
  fi
}

plan() { # DIR
  (cd "$1" && CODEBUILD_SRC_DIR="$1" bash "$runner" plan 2>&1)
}
# shellcheck disable=SC1091
value() { (set +u; . "$tmp/plan/exports.env"; printf '%s' "${!1}"); }

# --- plan -----------------------------------------------------------------
execution Webhook "$BRANCH_HEAD"
source_tree "$tmp/plan"
out="$(plan "$tmp/plan")"
check "plan succeeds" "1 to add, 0 to change, 0 to destroy" "" "$out"
EXPECTED_PLAN_SHA256="$(value PLAN_SHA256)"
EXPECTED_INPUTS_SHA256="$(value INPUTS_SHA256)"
export EXPECTED_PLAN_SHA256 EXPECTED_INPUTS_SHA256
cp -a "$tmp/plan/.terrarunner-out" "$tmp/planned"

execution StartPipelineExecution bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
source_tree "$tmp/manual"
out="$(plan "$tmp/manual")"
check "a run of another commit is flagged" "NOT THE HEAD OF main" "" "$out"

jq -n '{Parameters: [{Name: "/terrarunner/app/vars/a", Value: "1"}, {Name: "/terrarunner/app/check/vars/b", Value: "2"}]}' >"$TEST_PARAMETERS"
source_tree "$tmp/vars"
check "a run ignores the check variables" "loaded 1 variable(s) from SSM /terrarunner/app/" "" "$(plan "$tmp/vars")"
jq -n '{Parameters: [{Name: "/terrarunner/app/check/vars/b", Value: "2"}]}' >"$TEST_PARAMETERS"
source_tree "$tmp/vars"
check "a check can have its own variables" "loaded 1 variable(s) from SSM /terrarunner/app/check/" "" \
  "$(CHECK=true CHECK_VARIABLES=separate plan "$tmp/vars")"
echo '{"Parameters":[]}' >"$TEST_PARAMETERS"
source_tree "$tmp/vars"
rm "$tmp/vars/infra/.terraform.lock.hcl"
check "a missing provider lock file is reported" "WARNING: no .terraform.lock.hcl" "" "$(plan "$tmp/vars")"

# --- apply: only what was planned ------------------------------------------
apply() { # COMMANDS: run in the workspace directory, with $PLAN set, before apply
  source_tree "$tmp/apply"
  rm -rf "$tmp/artifact"
  cp -a "$tmp/planned" "$tmp/artifact"
  (cd "$tmp/apply/infra" && PLAN="$tmp/artifact" bash -c "$1") || { echo "setup failed: $1"; return; }
  (cd "$tmp/apply" && CODEBUILD_SRC_DIR="$tmp/apply" CODEBUILD_SRC_DIR_PlanOutput="$tmp/artifact" \
    bash "$runner" apply 2>&1)
}
rejects() { # NAME COMMANDS MESSAGE
  check "apply refuses $1" "$3" "applied the approved plan" "$(apply "$2")"
}
changed="the source or the plan files changed since the plan"
check "apply runs the planned source" "PLANNED-SCRIPT-RAN" "ERROR" "$(apply :)"
rejects "a changed script" 'echo "echo OTHER" >deploy.sh' "$changed"
rejects "an added file" 'echo "x = 1" >x.auto.tfvars' "$changed"
rejects "a removed file" 'rm "dir with space/f"' "$changed"
rejects "a file made executable" 'chmod +x deploy.sh' "$changed"
rejects "a changed symlink" 'ln -sfn /etc/hostname link' "$changed"
rejects "a changed provider lock file" 'echo "# x" >>"$PLAN/.terraform.lock.hcl"' "$changed"
rejects "a lock file that links elsewhere" 'ln -sfn /dev/null .terraform.lock.hcl' "$changed"
rejects "a changed variables fingerprint" 'echo x >"$PLAN/variables.sha256"' "$changed"
rejects "a changed summary" 'echo "{}" >"$PLAN/summary.json"' "$changed"
rejects "a special file" 'mkfifo pipe' "could not hash the source"
rejects "a changed plan" 'echo x >>"$PLAN/tfplan"' "plan hash mismatch"
unset EXPECTED_INPUTS_SHA256
rejects "a run without the hash of its inputs" : "no hash of the planned source"

exit "$failed"
