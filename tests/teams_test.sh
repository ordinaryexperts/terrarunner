#!/usr/bin/env bash
# Offline tests of the admin workspace's team rules, with a stand-in AWS
# provider: tests/teams_test.sh [terraform|opentofu]
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tf=terraform
[[ "${1:-terraform}" == opentofu ]] && tf=tofu
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failed=0
ok() { if [[ "$2" == true ]]; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi; }

base="$tmp/base"
cp -r "$here/../examples/admin-workspace" "$base"
rm -rf "$base/.terraform"
cat >"$base/terraform.tfvars" <<'EOF'
workspace_template_url = "https://b.s3.us-west-2.amazonaws.com/templates/1.2.3/workspace.yaml"
repository             = "acme/infra"
slack_workspace_id     = "T0123456789"
EOF
cat >"$base/plan.tftest.hcl" <<'EOF'
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "999999999999" }
  }
  mock_data "aws_cloudformation_stack" {
    defaults = { outputs = { Version = "1.2.3" }, parameters = { RepositoryId = "acme/infra", Branch = "main" } }
  }
  mock_resource "aws_cloudformation_stack" {
    defaults = { outputs = { PipelineName = "p" } }
  }
}
run "plan" {
  command = plan
}
EOF
# OpenTofu already uses the stand-in values in a plan.
[[ $tf == tofu ]] || sed -i 's/^  mock_resource.*/&\n    override_during = plan/' "$base/plan.tftest.hcl"
(cd "$base" && "$tf" init -backend=false -input=false >/dev/null) || { echo "FAIL init"; exit 1; }
copy() { cp -r "$base" "$tmp/$1"; cd "$tmp/$1" || exit 1; }
# Without the wrapping, borders and alignment of the tool's output.
result() { "$tf" test -no-color -verbose 2>&1 | sed 's/│//g; s/^ *+ //' | tr -s ' \n' ' '; }

none() { # the example as it is: no teams
  copy none
  out="$(result)"
  ok "without teams.yaml, workspaces.yaml works as before" \
    "$([[ "$out" == *"1 passed, 0 failed"* && "$out" == *'terrarunner-ws-network-dev"'* && "$out" != *'"terrarunner-team-'* ]] && echo true)"
}

good() {
  copy good
  mkdir teams
  cat >workspaces.yaml <<'EOF'
workspaces:
  shared: { directory: shared, tool: terraform, version: 1.17.3, drift_schedule: rate(1 day) }
EOF
  cat >teams.yaml <<'EOF'
teams:
  payments:
    accounts: [111111111111, "222222222222"]
    production_accounts: ["222222222222"]
    repositories: [Acme/payments]
    roles: [TerraRunnerApplyData]
    remote_state_read: [shared]
    notifications: { email: p@example.com, slack_channel_id: C0123456789 }
  web:
    accounts: ["999999999999"]
    repositories: [acme/infra]
EOF
  cat >teams/payments.yaml <<'EOF'
workspaces:
  payments-dev: { directory: dev, tool: terraform, version: 1.17.3, target_account: 111111111111, repository: acme/payments, approval: false }
  payments-prod: { directory: prod, tool: opentofu, version: 1.13.11, target_account: "222222222222", repository: acme/payments, apply_role: TerraRunnerApplyData, remote_state_read: [shared, payments-dev] }
EOF
  echo 'workspaces: { web-site: { directory: web, tool: opentofu, version: 1.13.11 } }' >teams/web.yaml
  out="$(result)"
  ok "entries inside their team's limits are planned" "$([[ "$out" == *"1 passed, 0 failed"* ]] && echo true)"
  [[ "$out" == *"1 passed"* ]] || tail -c 1500 <<<"$out"
  local w
  for w in shared payments-dev payments-prod web-site; do
    ok "  $w" "$([[ "$out" == *"\"terrarunner-ws-$w\""* ]] && echo true)"
  done
  ok "  each team gets a stack from team.yaml" \
    "$([[ "$out" == *'"terrarunner-team-payments"'* && "$out" == *'"terrarunner-team-web"'* && "$out" == *"/templates/1.2.3/team.yaml"* ]] && echo true)"
  ok "  a team with notifications gets its own topics" \
    "$([[ "$out" == *'"Team" = "payments" "TeamNotifications" = "true"'* && "$out" == *'"Team" = "web" "TeamNotifications" = "false"'* ]] && echo true)"
  ok "  drift schedules are passed on" "$([[ "$out" == *'"DriftSchedule" = "rate(1 day)"'* ]] && echo true)"
}

bad() {
  copy bad
  mkdir teams
  cat >workspaces.yaml <<'EOF'
workspaces:
  payments-sneaky: { directory: x, tool: terraform, version: 1.17.3 }
  payments: { directory: y, tool: terraform, version: 1.17.3 }
EOF
  cat >teams.yaml <<'EOF'
teams:
  payments: { accounts: ["111111111111"], production_accounts: ["111111111111"], repositories: [acme/payments] }
  web: { accounts: ["111111111111"], repositories: [acme/infra], connections: ["arn:good"] }
  pay-roll: { accounts: [], repositories: [] }
  admin: { accounts: [], repositories: [] }
EOF
  cat >teams/payments.yaml <<'EOF'
workspaces:
  payments-text: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111", repository: acme/payments, approval: "false" }
  payments-off: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111", repository: acme/payments, approval: false }
  payments-null: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111", repository: acme/payments, approval: null }
  payments-here: { directory: a, tool: terraform, version: 1.17.3, repository: acme/payments }
  payments-repo: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111" }
  payments-role: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111", repository: acme/payments, apply_role: TerraRunnerApplyAdmin }
  payments-reads: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111", repository: acme/payments, remote_state_read: [web-site, "payments-a,web-site", "payments-*"] }
  web-stolen: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111", repository: acme/payments }
EOF
  cat >teams/web.yaml <<'EOF'
workspaces:
  web-stolen: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111" }
  web-conn: { directory: a, tool: terraform, version: 1.17.3, target_account: "111111111111", connection: "arn:bad" }
EOF
  echo 'workspaces: {}' >teams/ghosts.yaml
  echo 'workspaces: {}' >teams/other.yml
  out="$(result)"
  refused() { ok "refused: $1" "$([[ "$out" == *"$2"* ]] && echo true)"; }
  ok "the plan fails" "$([[ "$out" == *"0 passed, 1 failed"* ]] && echo true)"
  refused "a shared workspace with a team's prefix" "workspaces.yaml: payments-sneaky: this name belongs to team payments"
  refused "a shared workspace with a team's name" "workspaces.yaml: payments: this name belongs to team payments"
  refused "a team name with a hyphen" "teams.yaml: pay-roll: team names are"
  refused "a team called admin" 'teams.yaml: admin: "admin" is'
  refused "a file of an unknown team" "teams/ghosts.yaml: ghosts isn't in teams.yaml"
  refused "a .yml file, which would be ignored" "teams/other.yml: name it .yaml"
  refused "no approval in production" "teams/payments.yaml: payments-off: account 111111111111 is a production account"
  refused "no approval, written as text" "teams/payments.yaml: payments-text: account 111111111111 is a production account"
  refused "no approval, written as null" "teams/payments.yaml: payments-null: account 111111111111 is a production account"
  refused "the tooling account by default" "teams/payments.yaml: payments-here: account 999999999999 isn't in"
  refused "the default repository" "teams/payments.yaml: payments-repo: repository acme/infra isn't in"
  refused "another role" "teams/payments.yaml: payments-role: role TerraRunnerApplyAdmin isn't in"
  refused "another team's state" "teams/payments.yaml: payments-reads: may not read the state of web-site:"
  refused "another team's state after a comma" "may not read the state of payments-a,web-site:"
  refused "a wildcard of states" "may not read the state of payments-*:"
  refused "another team's name" "teams/payments.yaml: web-stolen: must be named payments-<name>"
  refused "one name in two files" "web-stolen is in more than one file: teams/payments.yaml, teams/web.yaml"
  refused "another connection" "teams/web.yaml: web-conn: connection arn:bad isn't in"
}
(none) >"$tmp/none.log" 2>&1 &
(good) >"$tmp/good.log" 2>&1 &
(bad) >"$tmp/bad.log" 2>&1 &
wait
for t in none good bad; do
  cat "$tmp/$t.log"
  if ! grep -q '^ok' "$tmp/$t.log" || grep -q '^FAIL' "$tmp/$t.log"; then failed=1; fi
done
exit "$failed"
