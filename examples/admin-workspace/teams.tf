# Teams (optional): without a teams.yaml, only workspaces.yaml is used.
#
#   teams.yaml          what each team may use. Owned by the platform team.
#   teams/<team>.yaml   that team's workspaces, with workspaces.yaml's fields.
#
# The rules here stop an entry from reaching past its team. Whoever can change
# this directory's .tf files or teams.yaml can change the rules, so protect
# them in the repository (CODEOWNERS), and read every admin plan. Each target
# account's AllowedWorkspaces has the last word.
locals {
  teams_file = "${path.module}/teams.yaml"
  teams      = yamldecode(fileexists(local.teams_file) ? file(local.teams_file) : "teams: {}").teams

  # Every team workspace, as a list: two files can't hide each other's entries.
  team_entries = flatten([
    for f in sort(fileset(path.module, "teams/*.yaml")) : [
      for name, w in yamldecode(file("${path.module}/${f}")).workspaces :
      { file = f, team = trimsuffix(basename(f), ".yaml"), name = name, w = w }
    ]
  ])
  team_workspaces = { for e in local.team_entries : e.name => e... }
  workspace_team  = { for name, e in local.team_workspaces : name => e[0].team }
  workspaces      = merge(local.shared_workspaces, { for name, e in local.team_workspaces : name => e[0].w })

  # What a team may use, with every value as text: YAML may read them as numbers.
  team_allows = {
    for t, c in local.teams : t => {
      for k in ["accounts", "production_accounts", "repositories", "connections", "roles", "remote_state_read"] :
      k => try([for v in c[k] : tostring(v)], [])
    }
  }
  no_team = { accounts = [], production_accounts = [], repositories = [], connections = [], roles = [], remote_state_read = [] }

  # What each entry uses, defaults included. Text here too: approval: "false"
  # turns approval off just like approval: false.
  team_uses = [
    for e in local.team_entries : {
      at          = "${e.file}: ${e.name}"
      team        = e.team
      name        = e.name
      allows      = try(local.team_allows[e.team], local.no_team)
      account     = coalesce(try(tostring(e.w.target_account), null), try(data.aws_caller_identity.tooling[0].account_id, "unknown"))
      repository  = try(tostring(e.w.repository), var.repository)
      connection  = try(tostring(e.w.connection), "")
      roles       = [try(tostring(e.w.plan_role), "TerraRunnerPlan"), try(tostring(e.w.apply_role), "TerraRunnerApply")]
      approval    = try(tostring(e.w.approval), "true")
      state_reads = [for s in try(e.w.remote_state_read, []) : tostring(s)]
    }
  ]

  team_errors = concat(
    [for f in setunion(fileset(path.module, "teams.yml"), fileset(path.module, "teams/*.yml")) : "${f}: name it .yaml, not .yml"],
    [for t, c in local.teams : "teams.yaml: ${t}: team names are lowercase letters and digits, at most 20, starting with a letter"
    if !can(regex("^[a-z][a-z0-9]{0,19}$", t))],
    [for t, c in local.teams : "teams.yaml: ${t}: \"admin\" is the admin workspace's name" if t == "admin"],
    [for t, c in local.teams : "teams.yaml: ${t}: slack_channel_id needs slack_workspace_id in terraform.tfvars"
    if try(c.notifications.slack_channel_id, "") != "" && var.slack_workspace_id == ""],
    [for f in fileset(path.module, "teams/*.yaml") : "${f}: ${trimsuffix(basename(f), ".yaml")} isn't in teams.yaml"
    if !contains(keys(local.teams), trimsuffix(basename(f), ".yaml"))],
    # The team's policies would cover these too.
    [for name, w in local.shared_workspaces : "workspaces.yaml: ${name}: this name belongs to team ${split("-", name)[0]}; move it to teams/${split("-", name)[0]}.yaml"
    if contains(keys(local.teams), split("-", name)[0])],
    [for name, e in local.team_workspaces : "${name} is in more than one file: ${join(", ", e[*].file)}" if length(e) > 1],
    [for u in local.team_uses : "${u.at}: must be named ${u.team}-<name>" if !startswith(u.name, "${u.team}-")],
    [for u in local.team_uses : "${u.at}: account ${u.account} isn't in the team's accounts" if !contains(u.allows.accounts, u.account)],
    [for u in local.team_uses : "${u.at}: account ${u.account} is a production account: approval can't be turned off"
    if contains(u.allows.production_accounts, u.account) && u.approval != "true"],
    [for u in local.team_uses : "${u.at}: repository ${coalesce(u.repository, "(empty)")} isn't in the team's repositories"
    if !contains([for r in u.allows.repositories : lower(r)], lower(u.repository))],
    [for u in local.team_uses : "${u.at}: connection ${u.connection} isn't in the team's connections"
    if u.connection != "" && !contains(u.allows.connections, u.connection)],
    flatten([for u in local.team_uses : [for r in u.roles : "${u.at}: role ${r} isn't in the team's roles"
    if !contains(concat(["TerraRunnerPlan", "TerraRunnerApply"], u.allows.roles), r)]]),
    # State often holds secrets. The pattern refuses wildcards and commas.
    flatten([for u in local.team_uses : [for s in u.state_reads : "${u.at}: may not read the state of ${s}: it isn't one of the team's workspaces, or in its remote_state_read"
    if !can(regex("^[a-z0-9][a-z0-9-]{0,29}$", s)) || !(startswith(s, "${u.team}-") || contains(u.allows.remote_state_read, s))]]),
  )

  team_notifies = { for t, c in local.teams : t => try(c.notifications, null) != null }
}

# A workspace without a target_account deploys to this account.
data "aws_caller_identity" "tooling" {
  count = length(local.teams) > 0 ? 1 : 0
}

# The team's policies (terrarunner-team-<team>-viewer, -operator, -approver and
# -variables) and its notification topics.
resource "aws_cloudformation_stack" "team" {
  for_each     = local.teams
  name         = "terrarunner-team-${each.key}"
  template_url = replace(var.workspace_template_url, "//workspace\\.yaml$/", "/team.yaml")
  capabilities = ["CAPABILITY_NAMED_IAM"]

  parameters = {
    CoreStackName     = var.core_stack_name
    Team              = each.key
    ConnectionArns    = join(",", local.team_allows[each.key].connections)
    NotificationEmail = try(each.value.notifications.email, "")
    SlackChannelId    = try(each.value.notifications.slack_channel_id, "")
    SlackWorkspaceId  = try(each.value.notifications.slack_channel_id, "") == "" ? "" : var.slack_workspace_id
  }

  tags = {
    "terrarunner:team" = each.key
  }

  lifecycle {
    precondition {
      condition     = length(local.team_errors) == 0
      error_message = "Team rules:\n- ${join("\n- ", local.team_errors)}"
    }
  }
}

# Also when nothing else would be planned, e.g. an unknown team's empty file.
output "teams" {
  value = { for t, s in aws_cloudformation_stack.team : t => s.outputs }

  precondition {
    condition     = length(local.team_errors) == 0
    error_message = "Team rules:\n- ${join("\n- ", local.team_errors)}"
  }
}
