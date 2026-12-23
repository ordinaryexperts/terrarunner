# TerraRunner admin workspace: one CloudFormation stack (one pipeline) per
# entry in workspaces.yaml. To add, change or remove a workspace, edit the
# YAML, merge, and approve the admin plan.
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

variable "core_stack_name" {
  type    = string
  default = "terrarunner-core"
}

locals {
  workspaces = yamldecode(file("${path.module}/workspaces.yaml")).workspaces
}

resource "aws_cloudformation_stack" "workspace" {
  for_each     = local.workspaces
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
    RemoteStateReadWorkspaces = join(",", try(each.value.remote_state_read, []))
  }

  tags = {
    "terrarunner:workspace" = each.key
  }

  lifecycle {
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
