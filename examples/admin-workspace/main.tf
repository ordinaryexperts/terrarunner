# TerraRunner admin workspace: one CloudFormation stack (one pipeline) per
# entry in workspaces.yaml. To add, change or remove a workspace, edit the
# YAML, merge, and approve the admin plan.
#
# With several teams, teams.yaml says what each team may use, and each team
# lists its workspaces in teams/<team>.yaml. teams.tf checks them.
#
# This workspace itself is created once with the CLI (see the README)
# and is not listed in workspaces.yaml.
terraform {
  required_version = ">= 1.10.0"
  backend "s3" {}
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

provider "aws" {}

variable "workspace_template_url" {
  type        = string
  description = "S3 URL of the published TerraRunner workspace.yaml (from `make publish`)."
}

variable "repository" {
  type        = string
  description = "Repository workspaces use unless they set their own, as owner/repo."
}

variable "branch" {
  type        = string
  default     = "main"
  description = "Branch whose pushes start a workspace's pipeline, unless it sets its own."
}

variable "apply_before_merge" {
  type        = bool
  default     = false
  description = "Whether workspaces apply from their branch before merge, unless they set their own (see the README)."
}

variable "drift_schedule" {
  type        = string
  default     = ""
  description = "When workspaces check for drift, unless they set their own, e.g. rate(1 day). Empty: never."
}

variable "slack_workspace_id" {
  type        = string
  default     = ""
  description = "Slack workspace ID for teams' slack_channel_id (the one the core stack uses)."
}

variable "admin_stack_name" {
  type        = string
  default     = "terrarunner-ws-admin"
  description = "This admin workspace's own stack. It isn't managed here, but the plan warns when it falls behind (see check below)."
}

variable "core_stack_name" {
  type    = string
  default = "terrarunner-core"
}

locals {
  # teams.tf adds the teams' workspaces.
  shared_workspaces = yamldecode(file("${path.module}/workspaces.yaml")).workspaces
}

resource "aws_cloudformation_stack" "workspace" {
  for_each     = local.workspaces
  depends_on   = [aws_cloudformation_stack.team] # a team's topics come first
  name         = "terrarunner-ws-${each.key}"
  template_url = var.workspace_template_url
  capabilities = ["CAPABILITY_NAMED_IAM"]

  parameters = {
    CoreStackName             = var.core_stack_name
    WorkspaceName             = each.key
    Directory                 = each.value.directory
    Tool                      = each.value.tool
    IacVersion                = each.value.version
    RepositoryId              = try(each.value.repository, var.repository)
    Branch                    = try(each.value.branch, var.branch)
    ConnectionArn             = try(each.value.connection, "")
    TriggerSubdirectories     = tostring(try(each.value.trigger_subdirectories, true))
    ExtraTriggerPaths         = join(",", try(each.value.extra_trigger_paths, []))
    TargetAccountId           = try(tostring(each.value.target_account), "")
    PlanRoleName              = try(each.value.plan_role, "TerraRunnerPlan")
    ApplyRoleName             = try(each.value.apply_role, "TerraRunnerApply")
    ApprovalRequired          = tostring(try(each.value.approval, true))
    ApprovalTimeoutMinutes    = tostring(try(each.value.approval_timeout_minutes, 1440))
    ApplyBeforeMerge          = tostring(try(each.value.apply_before_merge, var.apply_before_merge))
    CheckVariables            = try(each.value.check_variables, "shared")
    DriftSchedule             = try(each.value.drift_schedule, var.drift_schedule)
    Team                      = try(local.workspace_team[each.key], "")
    TeamNotifications         = tostring(try(local.team_notifies[local.workspace_team[each.key]], false))
    RemoteStateReadWorkspaces = join(",", try(each.value.remote_state_read, []))
  }

  tags = merge(
    { "terrarunner:workspace" = each.key },
    contains(keys(local.workspace_team), each.key) ? { "terrarunner:team" = local.workspace_team[each.key] } : {},
  )

  lifecycle {
    precondition {
      condition     = length(local.team_errors) == 0
      error_message = "Team rules:\n- ${join("\n- ", local.team_errors)}"
    }
    precondition {
      condition     = can(regex("^[a-z0-9][a-z0-9-]{0,29}$", each.key))
      error_message = "workspace ${each.key}: names are lowercase letters, digits and hyphens, at most 30 characters."
    }
    precondition {
      condition     = contains(["terraform", "opentofu"], each.value.tool)
      error_message = "workspace ${each.key}: tool must be terraform or opentofu."
    }
    precondition {
      condition     = !try(each.value.apply_before_merge, var.apply_before_merge) || try(each.value.approval, true)
      error_message = "workspace ${each.key}: apply_before_merge needs approval (leave approval true)."
    }
  }
}

output "pipelines" {
  value = { for k, s in aws_cloudformation_stack.workspace : k => s.outputs["PipelineName"] }
}

# This workspace doesn't manage its own stack: an apply would rebuild the
# pipeline and roles that are running it, and one bad change could leave no
# working admin pipeline to fix it with. Instead, every plan warns (without
# failing) when the stack is behind workspace_template_url, or follows a
# different repository or branch than the defaults here. Update it as the
# README's "Upgrading TerraRunner" says.
locals {
  template_version = try(regex("/templates/([^/]+)/workspace\\.yaml$", var.workspace_template_url)[0], "")
}

check "admin_stack_up_to_date" {
  data "aws_cloudformation_stack" "admin" {
    name = var.admin_stack_name
  }

  assert {
    condition     = local.template_version == "" || try(data.aws_cloudformation_stack.admin.outputs["Version"], "") == local.template_version
    error_message = "The admin workspace's own stack ${var.admin_stack_name} is on TerraRunner ${try(data.aws_cloudformation_stack.admin.outputs["Version"], "unknown")}, but workspace_template_url is ${local.template_version}. It doesn't manage itself: update it with the template URL, keeping its parameters (README, \"Upgrading TerraRunner\")."
  }

  assert {
    condition = (try(data.aws_cloudformation_stack.admin.parameters["RepositoryId"], var.repository) == var.repository
    && try(data.aws_cloudformation_stack.admin.parameters["Branch"], var.branch) == var.branch)
    error_message = "The admin workspace's own stack ${var.admin_stack_name} follows ${try(data.aws_cloudformation_stack.admin.parameters["RepositoryId"], "?")} branch ${try(data.aws_cloudformation_stack.admin.parameters["Branch"], "?")}, not the defaults here (${var.repository} branch ${var.branch}). If that's not intended, update its RepositoryId and Branch parameters (README, \"Changing the branch or repository\")."
  }
}
