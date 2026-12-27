#!/usr/bin/env bash
# Offline tests of the CLI: finding a run, as a CI role and as a person.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
# Run c1 is a check and m1 a main run. DENY_MAIN: the main pipeline's runs can't be read.
cat >"$tmp/bin/aws" <<'AWS'
#!/usr/bin/env bash
case "$*" in
  *list-pipelines*) echo '{"pipelines":[{"name":"terrarunner-app"},{"name":"terrarunner-app_check"},{"name":"terrarunner-app_drift"},{"name":"terrarunner-pay-x"},{"name":"terrarunner-payroll-x"},{"name":"other"}]}'; exit ;;
  *get-pipeline-state*) echo '{"stageStates":[]}'; exit ;;
  *get-pipeline-execution*) ;;
  *) exit 1 ;;
esac
case "$*" in
  *"terrarunner-app_check "*c1*) echo Succeeded ;;
  *"terrarunner-app_drift "*d1*) echo Succeeded ;;
  *"terrarunner-app_drift "*) echo AccessDeniedException >&2; exit 254 ;;
  *"terrarunner-app_check "*) echo PipelineExecutionNotFoundException >&2; exit 254 ;;
  *) [[ -z "${DENY_MAIN:-}" ]] || { echo AccessDeniedException >&2; exit 254; }
     [[ "$*" == *m1* ]] && echo Succeeded || { echo PipelineExecutionNotFoundException >&2; exit 254; } ;;
esac
AWS
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH" AWS_REGION=us-west-2
failed=0
finds() { # NAME WANT RUN
  local out
  out="$("$here/../bin/terrarunner" wait app "$3" 2>&1)"
  if [[ "$out" == *"$2"* ]]; then echo "ok   $1"; else echo "FAIL $1: $out"; failed=1; fi
}
lists() { # NAME WANT [OPTIONS]
  local name=$1 want=$2 out
  shift 2
  out="$("$here/../bin/terrarunner" list "$@" 2>&1 | xargs)"
  if [[ "$out" == "$want" ]]; then echo "ok   $name"; else echo "FAIL $name: $out"; failed=1; fi
}
lists "list shows workspaces once" "app pay-x payroll-x"
lists "list --team shows only that team's" "pay-x" --team pay
finds "a drift check is found" Succeeded d1
finds "a check run is found" Succeeded c1
finds "a main run is found" Succeeded m1
DENY_MAIN=1 finds "a CI role finds its check without reading main runs" Succeeded c1
DENY_MAIN=1 finds "a CI role can't read a main run" AccessDenied m1
exit "$failed"
