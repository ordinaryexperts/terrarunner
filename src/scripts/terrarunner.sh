#!/usr/bin/env bash
# TerraRunner runner: one step (plan | verify | apply) of one workspace's
# pipeline, inside CodeBuild. Works unchanged with Terraform and OpenTofu.
#
# Environment (set by the workspace's CodeBuild projects and pipeline):
#   WORKSPACE         workspace name; SSM variables live under /terrarunner/<WORKSPACE>/
#   TOOL              terraform | opentofu
#   WS_DIR            workspace directory, relative to the repository root
#   STATE_BUCKET      central state bucket
#   STATE_KEY         this workspace's state object key
#   STATE_ROLE_ARN    role that may read/write only this workspace's state
#   TARGET_ROLE_ARN   role the provider uses (plan: read-only, apply: apply role)
#   AWS_REGION        set by CodeBuild
#   plan:    PIPELINE_NAME, PIPELINE_EXECUTION_ID (to read run options and
#            how the run started); CHECK=true for a check (plan-only) pipeline;
#            main pipeline: BRANCH and BRANCH_HEAD (the branch's head commit
#            when the run started), to flag runs of any other commit
#   verify:  EXPECTED_STATE_VERSION    apply:  EXPECTED_PLAN_SHA256
#   (apply also refuses SSM variables that changed since the plan)
#
# Run options: a run started by hand can set the pipeline variables TARGETS
# and REPLACE to resource addresses (separated by spaces or commas; "none"
# means not set). The plan then uses -target / -replace for each, and the
# approval message says so. Apply always runs the saved plan, so targeting
# can only ever narrow what was approved.
#
# Auto-apply: the plan exports APPROVE_MANUAL_RUN=true when the plan has
# changes and the run was not a plain push-triggered run (it was started by
# hand, by creating the pipeline, or with run options). Auto-apply
# workspaces then wait for a person; see the ManualRunApproval stage.
#
# Check runs (CHECK=true) plan any pushed commit without locking state; the
# check pipeline has no apply stage and its state role is read-only.
#
# Machine-readable output, for scripts and agents (bin/terrarunner):
#   TERRARUNNER: PLAN BEGIN / TERRARUNNER: PLAN END   around the plan text
#   TERRARUNNER: CHANGE <action> <address> [...]      one line per change
#   changes.json in the plan artifact                  the same, as JSON
# Neither contains attribute values.
#
# Credentials: two AWS config profiles, terrarunner-state (backend) and
# terrarunner-target (provider, through AWS_PROFILE). Each is a
# credential_process that assumes its role from the CodeBuild container's
# credentials. They refresh themselves, so runs are not capped by the 1-hour
# limit on role chaining. Terraform/OpenTofu runs (tf) without the container
# credentials endpoint and with instance metadata off, so a provider that
# ignores the profile (old aws-sdk-go v1 providers do unless
# AWS_SDK_LOAD_CONFIG is set) finds no credentials and fails, rather than
# silently running as the CodeBuild role in the tooling account. The
# CodeBuild role itself has no access to state or to the target account.
#
# Lines starting "TERRARUNNER:" are the runner's own messages.
set -euo pipefail
set +x # never trace: variables may hold secrets

step="${1:?usage: terrarunner.sh plan|verify|apply}"
: "${WORKSPACE:?}" "${TOOL:?}" "${WS_DIR:?}" "${STATE_BUCKET:?}" "${STATE_KEY:?}" \
  "${STATE_ROLE_ARN:?}" "${TARGET_ROLE_ARN:?}" "${AWS_REGION:?}"

log() { echo "TERRARUNNER: $*"; }
die() { echo "TERRARUNNER: ERROR: $*" >&2; exit 1; }

src="${CODEBUILD_SRC_DIR:?not running in CodeBuild}"
tfdir="$src/$WS_DIR"
out="$src/.terrarunner-out"
[[ -d "$tfdir" ]] || die "workspace directory '$WS_DIR' not found in the repository"

case "$TOOL" in
  terraform) bin=terraform ;;
  opentofu) bin=tofu ;;
  *) die "TOOL must be terraform or opentofu, got '$TOOL'" ;;
esac

[[ -n "${AWS_CONTAINER_CREDENTIALS_RELATIVE_URI:-}${AWS_CONTAINER_CREDENTIALS_FULL_URI:-}" ]] \
  || die "no container credentials endpoint (AWS_CONTAINER_CREDENTIALS_*_URI)"

# The container credential variables, kept for the credential helper only.
container_env=()
for v in AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI \
  AWS_CONTAINER_AUTHORIZATION_TOKEN AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE; do
  [[ -n "${!v:-}" ]] && container_env+=("$v=${!v}")
done

export AWS_CONFIG_FILE=/tmp/terrarunner-aws-config
cred_helper=/tmp/terrarunner-credentials
(
  umask 077
  {
    echo '#!/bin/bash'
    echo '# credential_process for the terrarunner-<state|target> profiles.'
    echo 'set -euo pipefail'
    printf 'export AWS_CONFIG_FILE=%q\n' "$AWS_CONFIG_FILE"
    for e in "${container_env[@]}"; do printf 'export %q\n' "$e"; done
    # shellcheck disable=SC2016 # $1 is the helper's own argument
    echo 'exec aws configure export-credentials --profile "terrarunner-$1-source" --format process'
  } >"$cred_helper"
  chmod 700 "$cred_helper"
  cat >"$AWS_CONFIG_FILE" <<EOF
[profile terrarunner-state-source]
role_arn = ${STATE_ROLE_ARN}
credential_source = EcsContainer
role_session_name = terrarunner-${WORKSPACE}-state

[profile terrarunner-target-source]
role_arn = ${TARGET_ROLE_ARN}
credential_source = EcsContainer
role_session_name = terrarunner-${WORKSPACE}-${step}

[profile terrarunner-state]
credential_process = ${cred_helper} state

[profile terrarunner-target]
credential_process = ${cred_helper} target
EOF
)
unset AWS_PROFILE

# tf ARGS...: runs Terraform/OpenTofu as the target role and nothing else: no
# container credentials, no instance metadata, no credentials in the
# environment. Shared config is loaded for SDKs that only read it on request.
tf() {
  env -u AWS_CONTAINER_CREDENTIALS_RELATIVE_URI -u AWS_CONTAINER_CREDENTIALS_FULL_URI \
    -u AWS_CONTAINER_AUTHORIZATION_TOKEN -u AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE \
    -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
    AWS_EC2_METADATA_DISABLED=true AWS_SDK_LOAD_CONFIG=1 AWS_PROFILE=terrarunner-target \
    "$bin" "$@"
}

# Fail before running anything if the target profile does not resolve, by the
# same isolated path Terraform/OpenTofu uses, to the target role's account.
target_account="$(env -u AWS_CONTAINER_CREDENTIALS_RELATIVE_URI -u AWS_CONTAINER_CREDENTIALS_FULL_URI \
  -u AWS_CONTAINER_AUTHORIZATION_TOKEN -u AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE \
  AWS_EC2_METADATA_DISABLED=true AWS_PROFILE=terrarunner-target \
  aws sts get-caller-identity --query Account --output text)" \
  || die "could not assume the target role ${TARGET_ROLE_ARN}"
[[ "$target_account" == "$(cut -d: -f5 <<<"$TARGET_ROLE_ARN")" ]] \
  || die "target credentials are for account ${target_account}, not the target role's"
log "target account ${target_account}"

export TF_IN_AUTOMATION=1 TF_INPUT=0

state_version() {
  AWS_PROFILE=terrarunner-state aws s3api head-object --bucket "$STATE_BUCKET" --key "$STATE_KEY" \
    --query VersionId --output text 2>/dev/null || echo none
}

# Workspace variables from SSM Parameter Store (CodeBuild role's own access):
#   /terrarunner/<ws>/vars/<name>  -> TF_VAR_<name>
#   /terrarunner/<ws>/env/<NAME>   -> environment variable <NAME>
# Values are exported without ever being printed.
# Loads the workspace's SSM variables and sets vars_sha256, a fingerprint of
# every loaded name and value. Plan keeps it in the encrypted plan artifact
# (never in logs or pipeline variables: a hash of a short secret can be
# guessed), and apply refuses to run if the variables have changed since.
vars_sha256=""
load_variables() {
  local prefix="/terrarunner/${WORKSPACE}/" name value kind short count=0 sums=()
  while IFS= read -r -d '' name && IFS= read -r -d '' value; do
    kind="${name#"$prefix"}"; kind="${kind%%/*}"
    short="${name##*/}"
    if [[ ! "$short" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      log "skipping SSM parameter $name: not a valid variable name"
      continue
    fi
    case "$kind" in
      vars) export "TF_VAR_${short}=${value}" ;;
      env)
        case "$short" in
          AWS_* | TF_* | CODEBUILD_* | PATH | HOME) log "skipping SSM parameter $name: reserved name"; continue ;;
        esac
        export "${short}=${value}"
        ;;
      *) log "skipping SSM parameter $name: not under vars/ or env/"; continue ;;
    esac
    count=$((count + 1))
    sums+=("$(printf '%s\0%s' "$name" "$value" | sha256sum | cut -d' ' -f1)")
  done < <(aws ssm get-parameters-by-path --path "$prefix" --recursive --with-decryption \
    --output json | jq -j '.Parameters[] | .Name, "\u0000", .Value, "\u0000"')
  vars_sha256=none
  if ((${#sums[@]} > 0)); then
    vars_sha256="$(printf '%s\n' "${sums[@]}" | LC_ALL=C sort | sha256sum | cut -d' ' -f1)"
  fi
  log "loaded $count variable(s) from SSM ${prefix}"
}

# parse_addresses ARRAY_NAME LABEL TEXT: splits TEXT into ARRAY_NAME. Dies on
# anything that is not a resource address (type.name, module.x,
# data.type.name, each optionally indexed [0] or ["key"]).
parse_addresses() {
  local -n _list="$1"
  local what="$2" rest="$3" seg idx re m
  seg='[A-Za-z_][A-Za-z0-9_-]*'
  idx='(\[([0-9]+|"([^"\\]|\\.)*")\])?'
  re="^(${seg}${idx}(\.${seg}${idx})+)([[:space:],]|$)"
  _list=()
  [[ "${rest,,}" =~ ^[[:space:]]*(none)?[[:space:]]*$ ]] && return 0
  while :; do
    rest="${rest#"${rest%%[![:space:],]*}"}"
    [[ -n "$rest" ]] || break
    [[ "$rest" =~ $re ]] || die "$what: '${rest%%[[:space:],]*}' is not a resource address"
    m="${BASH_REMATCH[1]}"
    _list+=("$m")
    rest="${rest:${#m}}"
  done
}

# Reads this execution's run options (TARGETS, REPLACE pipeline variables),
# how it was started, and its commit.
targets=()
replaces=()
trigger_type=unknown
trigger_detail=""
commit=unknown
read_run() {
  if [[ -z "${PIPELINE_EXECUTION_ID:-}" ]]; then
    log "not started by a pipeline execution: no run options"
    return
  fi
  local ex
  ex="$(aws codepipeline get-pipeline-execution --pipeline-name "${PIPELINE_NAME:?}" \
    --pipeline-execution-id "$PIPELINE_EXECUTION_ID" --query pipelineExecution \
    --output json)" || die "could not read this run's pipeline execution"
  parse_addresses targets TARGETS "$(pipeline_var TARGETS "$ex")"
  parse_addresses replaces REPLACE "$(pipeline_var REPLACE "$ex")"
  trigger_type="$(jq -r '.trigger.triggerType // "unknown"' <<<"$ex")"
  trigger_detail="$(jq -r '.trigger.triggerDetail // ""' <<<"$ex")"
  # The main pipeline has a second source action (BranchHead): pick the
  # run's own source by artifact name.
  commit="$(jq -r '[.artifactRevisions[]? | select(.name == "SourceOutput") | .revisionId][0] // "unknown"' <<<"$ex")"
}
pipeline_var() { jq -r --arg n "$1" '[.variables[]? | select(.name == $n) | .resolvedValue][0] // ""' <<<"$2"; }
join() {
  local sep="$1" out="${2-}" x
  shift $(($# < 2 ? $# : 2))
  for x in "$@"; do out+="$sep$x"; done
  printf '%s' "$out"
}

tf_init() {
  (cd "$tfdir" && tf init -input=false -no-color "$@" \
    -backend-config="bucket=${STATE_BUCKET}" \
    -backend-config="key=${STATE_KEY}" \
    -backend-config="region=${AWS_REGION}" \
    -backend-config="use_lockfile=true" \
    -backend-config="encrypt=true" \
    -backend-config="profile=terrarunner-state")
}

case "$step" in
  plan)
    read_run
    check=false
    [[ "${CHECK:-}" == true ]] && check=true
    started="started by $trigger_type${trigger_detail:+ ($trigger_detail)}"
    case "$trigger_type" in Webhook | WebhookV2) started="push" ;; esac
    run_source="commit ${commit:0:12}, $started"
    # BRANCH_HEAD is what the workspace's branch pointed to when this run
    # started (the main pipeline's BranchHead source action). Applying any
    # other commit (another branch, or an older one) leaves state ahead of or
    # behind the branch: the next run from the branch plans to undo it.
    if [[ -n "${BRANCH_HEAD:-}" && "$commit" != "$BRANCH_HEAD" ]]; then
      run_source="NOT THE HEAD OF ${BRANCH:?} (head is ${BRANCH_HEAD:0:12}): $run_source"
      log "this commit is not the head of ${BRANCH}; after an apply, the next run from ${BRANCH} plans to undo these changes unless they are merged"
    fi
    ((${#run_source} > 200)) && run_source="${run_source:0:197}..."
    log "run: $run_source"
    plan_args=()
    # Check runs may run unmerged code: they never take the state lock (their
    # state role is read-only anyway).
    [[ $check == true ]] && plan_args+=("-lock=false")
    run_opts=()
    for a in "${targets[@]}"; do run_opts+=("-target=$a"); done
    for a in "${replaces[@]}"; do run_opts+=("-replace=$a"); done
    run_options="full plan"
    if ((${#run_opts[@]} > 0)); then
      opts=()
      if ((${#targets[@]} > 0)); then
        opts+=("TARGETED: $(join ', ' "${targets[@]}")")
        log "targeted run: only these resources and what they depend on are planned; the next full run shows any other changes"
      fi
      if ((${#replaces[@]} > 0)); then opts+=("REPLACE: $(join ', ' "${replaces[@]}")"); fi
      run_options="$(join '; ' "${opts[@]}")"
      log "run options: $run_options"
      # The approval message has a size limit; the full list is in this log.
      if ((${#run_options} > 300)); then
        run_options="TARGETED: ${#targets[@]} address(es); REPLACE: ${#replaces[@]} address(es) (listed in the build log)"
      fi
    fi
    sv="$(state_version)" # recorded before planning; Verify compares against it
    load_variables
    tf_init
    cd "$tfdir"
    set +e
    log "PLAN BEGIN"
    tf plan -input=false -no-color -lock-timeout=10m \
      -detailed-exitcode -out=tfplan "${plan_args[@]}" "${run_opts[@]}"
    rc=$?
    log "PLAN END"
    set -e
    [[ $rc -eq 0 || $rc -eq 2 ]] || die "plan failed (exit $rc)"
    # The JSON plan can contain sensitive values: it only ever exists in this
    # pipe. Only addresses and actions are kept.
    changes="$(tf show -json tfplan | jq -c '
      [ .resource_changes[]?
        | { address, actions: .change.actions,
            previous_address: (.previous_address // null),
            importing: (.change.importing != null) }
        | select(.actions != ["no-op"] or .previous_address != null or .importing) ]')"
    read -r add change destroy < <(jq -r '
      [.[].actions] as $a
      | [ ($a | map(select(index("create"))) | length),
          ($a | map(select(. == ["update"])) | length),
          ($a | map(select(index("delete"))) | length) ] | @tsv' <<<"$changes")
    jq -r '.[]
      | (.actions | join(",")) as $a
      | (if $a == "no-op" then (if .importing then "import" else "move" end)
         else ({"delete,create": "replace", "create,delete": "replace"}[$a] // $a) end) as $label
      | "TERRARUNNER: CHANGE \($label) \(.address)"
        + (if .previous_address then " (moved from \(.previous_address))" else "" end)
        + (if .importing and $label != "import" then " (import)" else "" end)' <<<"$changes"
    sha="$(sha256sum tfplan | cut -d' ' -f1)"
    has=false
    [[ $rc -eq 2 ]] && has=true
    # Auto-apply applies only plain push-triggered runs; anything else waits
    # for a person (ManualRunApproval stage).
    approve_manual=false
    if [[ $has == true && $check == false ]]; then
      if ((${#run_opts[@]} > 0)) || [[ $started != push ]]; then approve_manual=true; fi
    fi
    mkdir -p "$out"
    cp tfplan .terraform.lock.hcl "$out/"
    printf '%s\n' "$vars_sha256" >"$out/variables.sha256"
    jq '{changes: .}' <<<"$changes" >"$out/changes.json"
    # The buildspec sources this file: quote every value for the shell.
    {
      printf 'PLAN_SHA256=%q\n' "$sha"
      printf 'HAS_CHANGES=%q\n' "$has"
      printf 'STATE_VERSION=%q\n' "$sv"
      printf 'SUMMARY=%q\n' "${add} to add, ${change} to change, ${destroy} to destroy"
      printf 'RUN_OPTIONS=%q\n' "$run_options"
      printf 'RUN_SOURCE=%q\n' "$run_source"
      printf 'APPROVE_MANUAL_RUN=%q\n' "$approve_manual"
      printf 'BUILD_URL=%q\n' "${CODEBUILD_BUILD_URL:-}"
    } >"$src/exports.env"
    log "plan: ${add} to add, ${change} to change, ${destroy} to destroy (has_changes=$has)"
    log "plan sha256 $sha; state version at plan time: $sv"
    ;;

  verify)
    current="$(state_version)"
    log "state version at plan time ${EXPECTED_STATE_VERSION:-unset}, now $current"
    [[ "$current" == "${EXPECTED_STATE_VERSION:-}" ]] ||
      die "state changed since this plan was made; run the pipeline again for a fresh plan"
    log "state unchanged since plan"
    ;;

  apply)
    plan_dir="${CODEBUILD_SRC_DIR_PlanOutput:?plan artifact missing}"
    [[ -s "$plan_dir/tfplan" ]] || die "saved plan missing or empty"
    [[ -n "${EXPECTED_PLAN_SHA256:-}" ]] || die "no approved plan hash given"
    actual="$(sha256sum "$plan_dir/tfplan" | cut -d' ' -f1)"
    [[ "$actual" == "$EXPECTED_PLAN_SHA256" ]] ||
      die "plan hash mismatch (approved $EXPECTED_PLAN_SHA256, got $actual)"
    log "plan hash matches the approved plan ($actual)"
    # Variable values are inside the saved plan, but providers configured from
    # environment variables (env/) need them again at apply time. They must be
    # the ones the approved plan was made with: a change after approval would
    # otherwise reach an apply nobody reviewed with it.
    load_variables
    [[ -s "$plan_dir/variables.sha256" ]] ||
      die "the saved plan has no variables fingerprint (made by an older TerraRunner); run the pipeline again for a fresh plan"
    [[ "$vars_sha256" == "$(cat "$plan_dir/variables.sha256")" ]] ||
      die "variables under /terrarunner/${WORKSPACE}/ changed since this plan was made; run the pipeline again for a fresh plan"
    log "variables unchanged since plan"
    cp "$plan_dir/tfplan" "$plan_dir/.terraform.lock.hcl" "$tfdir/"
    tf_init -lockfile=readonly
    (cd "$tfdir" && tf apply -input=false -no-color \
      -lock-timeout=10m tfplan)
    log "applied the approved plan"
    ;;

  *) die "unknown step '$step'" ;;
esac
