# TerraRunner

**Plan → approve → apply for Terraform and OpenTofu, built only from AWS managed services.**

TerraRunner runs your infrastructure-as-code workflow inside your own AWS account with CodePipeline, CodeBuild, S3, IAM, KMS and CloudWatch. There are no servers, containers or databases to run, and no SaaS control plane. You install it with CloudFormation, and each workspace is a pipeline that plans on every merge, waits for an approver, and then applies exactly the plan that was approved.

Moving workspaces off Terraform Cloud / HCP Terraform is a supported use case (see [Migrating from Terraform Cloud](#migrating-from-terraform-cloud)).

> **Status: early release (0.1).** Tested with Terraform and OpenTofu in a single-account install (the tooling account is also the target account) and in a cross-account install in an AWS Organization: a separate tooling account running workspaces in several member accounts. A Terraform Cloud inventory tool is still to come. Expect breaking changes before 1.0.

## Contents

- [Features](#features)
- [How it works](#how-it-works)
- [Security model](#security-model)
- [Installation](#installation)
- [Day-to-day use](#day-to-day-use)
- [Multi-team installs](#multi-team-installs)
- [Drift detection](#drift-detection)
- [Applying before merge](#applying-before-merge)
- [Command line, scripts and AI agents](#command-line-scripts-and-ai-agents)
- [Migrating from Terraform Cloud](#migrating-from-terraform-cloud)
- [Known issues](#known-issues)
- [Contributing](#contributing) · [License](#license)

## Features

- **Terraform and OpenTofu on equal terms.** Each workspace picks its tool and pins an exact version (1.10 or later). Binaries are checked against the vendor's GPG signature and SHA-256 sums before use.
- **Apply exactly what was approved.** The binary plan is saved encrypted and pinned by SHA-256. Apply refuses a plan whose hash or state version has changed.
- **Merges trigger runs.** Bitbucket Cloud, GitHub and GitLab connect through AWS CodeConnections, and only changes under a workspace's directory (plus any extra paths you list) start its pipeline. A workspace whose directory contains other workspaces can trigger on its own files only (`trigger_subdirectories: false`).
- **No-change runs end without asking anyone to approve.**
- **Cross-account.** A tooling account assumes a read-only plan role and a separate apply role in each target account.
- **Locked-down state.** There's one versioned, KMS-encrypted state bucket with S3 native locking. Only TerraRunner's roles and the state admins you name can read state or saved plans.
- **Approvals through IAM.** Each workspace has viewer, operator and approver policies to attach to people, SSO permission sets or automation.
- **Optional auto-apply** for non-production workspaces. Only push-triggered full runs apply without a person.
- **Run options.** Start a run with `-target` or `-replace` addresses. You still get approval and plan pinning.
- **Apply before merge (optional).** Apply a change from its branch and merge it afterwards. The branch must be up to date, and the workspace stays locked to it until it's merged.
- **Check pipelines.** Plan any pushed commit, e.g. a feature branch before merge. They have read-only state access and no apply stage.
- **Pull-request plans in CI.** Bitbucket Pipelines or GitHub Actions plan every workspace a pull request changes and report the results on the pull request, through an OIDC role that can only run checks.
- **Variables and secrets** come from SSM Parameter Store.
- **Notifications** by email, Slack or both, with the same message on each: when a plan is waiting for approval (with its changes and the approve command), when it's applied, and when a run fails (with where and why). Runs with no changes send nothing.
- **Drift detection (optional).** Plan a workspace on a schedule and get a message when something changed outside TerraRunner.
- **Teams (optional).** Say which accounts and repositories each team may use. Each team gets its own workspace file, access policies and notifications.
- **The admin workspace.** Manage all workspaces from one `workspaces.yaml` that TerraRunner itself plans and applies.
- **A CLI for people, scripts and AI agents** (`bin/terrarunner`), with JSON output.

## How it works

```
 Bitbucket / GitHub / GitLab
        │ push to the workspace's branch, under its directory
        ▼
 ┌──────────── CodePipeline: terrarunner-<workspace> ─────────────┐
 │ Source ─▶ Plan ─▶ [skipped if no changes]                       │
 │                   Verify ─▶ Approval ─▶ Apply (saved plan only) │
 └─────────────────────────────────────────────────────────────────┘
        │ CodeBuild assumes                     │
        ▼                                       ▼
 state role (one S3 key)          plan role / apply role in the target account
```

There are three CloudFormation templates:

| Template | Where | How many | Creates |
|---|---|---|---|
| `core.yaml` | tooling account | once | state, artifact and runner buckets; data and logs KMS keys; log group; SNS topics for email and Slack (both optional); repository connection |
| `target-account.yaml` | each target account | once per account (more for different permissions) | `TerraRunnerPlan` (read-only by default) and `TerraRunnerApply` roles |
| `workspace.yaml` | tooling account | once per workspace | the main pipeline `terrarunner-<ws>`, the check pipeline `terrarunner-<ws>_check`, CodeBuild projects, IAM roles, failed-run rule and notify build, viewer/operator/approver policies |

**A run, step by step:**
1. **Plan.** Plan records the state's S3 version, runs `plan -detailed-exitcode -out=tfplan`, and saves the plan and lock file as an encrypted artifact. It exports `SUMMARY`, `HAS_CHANGES`, `PLAN_SHA256`, `RUN_OPTIONS`, `RUN_SOURCE` and `BUILD_URL`.
2. **Apply stage.** If there are changes, the Apply stage runs:
   - **Verify** checks that the state hasn't changed since the plan and that the plan build's results have the expected form. If the run then waits for a person, it sends the approval message. It runs no code from the repository.
   - **Approval** shows the summary, run options, commit and plan hash, with a link to the plan log. A commit that isn't the head of the workspace's branch is flagged (see *Applying another commit*).
   - **Apply** checks the plan hash, and that the workspace's variables haven't changed since the plan, then runs `apply tfplan`.
3. **Stale plans.** Terraform and OpenTofu also refuse a stale saved plan themselves.

Pipelines run in queued mode, so runs never overtake each other.

**Credentials.** The CodeBuild role has no direct access to state or the target account. The runner writes two AWS profiles with `credential_source = EcsContainer`:
- one for the workspace's state role, used by the backend
- one for the target role, used by the providers

They refresh themselves, so long applies aren't cut off at an hour. Provider blocks without explicit credentials work unchanged.

**One account or several.** A separate tooling account is recommended, but everything also works in a single account, with the tooling account as the target. Plan and apply still use separate roles. In a single account, keep `ProtectTerraRunner=true` (the default) so the apply role can't directly modify TerraRunner itself. It isn't a full boundary: an apply role that may create IAM roles can create one without these denies. If your workspaces manage IAM, use a separate tooling account, or set `RequirePermissionsBoundary=true` on the target stack.

## Security model

- **Plan integrity.** Only the approved, hash-pinned saved plan is applied. Run options (`-target`, `-replace`) apply only at plan time, so they can narrow a plan but never change what was approved.
- **Who can read state.** State and saved plans are readable only by TerraRunner's roles (`role/terrarunner/*`) and the principals in `StateAdminPrincipalArns`, through bucket policies and the KMS key policy. Account admins are included only if you list them, but anyone who may change those policies can add themselves.
- **Per-workspace roles.** Each workspace has its own build roles and a state role limited to its own key. It can also read the state of workspaces listed in `remote_state_read`.
- **Target roles.** Target roles trust only TerraRunner's build roles from the tooling account, optionally limited to some workspaces with `AllowedWorkspaces`. With `ProtectTerraRunner=true`, the apply role is denied changes to TerraRunner's roles, buckets, keys, pipelines, stacks, event rules and `/terrarunner/` SSM variables. An apply role that may create IAM roles can get around this through a new role: keep such workspaces out of the tooling account, or set `RequirePermissionsBoundary=true` (below). Plan roles are denied reading TerraRunner's variables, state, saved plans and plan logs, whatever `PlanPolicyArns` allows.
- **The approval decision.** Whether a run needs a person, and how the approval describes its commit and run options, come from a separate gate build that runs no code from the repository. The approval message is sent by the verify build, which runs none either: plan and check builds can't send notifications. The change counts, the change list and the plan log come from the plan build, which runs the code being planned (providers, modules, `external` data sources). Code written to deceive could falsify those, so review the commit before you approve a run of unreviewed code.
- **Approving your own run.** TerraRunner doesn't stop one person from starting a run and approving it. For a two-person rule, don't give anyone both the operator and the approver policy.
- **Credentials fail closed.** Terraform/OpenTofu runs with only the target role's credentials. The CodeBuild role's own credentials and instance metadata are hidden from it. A provider that can't use the target role fails with no credentials, instead of planning as the build role in the tooling account. Each run also checks before it starts that the target credentials belong to the target role's account.
- **Access policies.** Each workspace stack creates three managed policies. None of them grants access to state or saved plans.
  - `terrarunner-<ws>-viewer`: read runs, plan results and build logs, and the source connection's details (provider and host, for the CLI's `--ref`).
  - `terrarunner-<ws>-operator`: start runs (with run options or a chosen commit), and start, stop and retry check runs.
  - `terrarunner-<ws>-approver`: approve or reject applies.
- **Auto-apply.** Workspaces with `approval: false` apply only plain push-triggered runs by themselves. Runs started by hand, with run options or for another commit, and a new pipeline's first run all wait for approval in the `ManualRunApproval` stage.
- **Check runs** plan unmerged code. They use a separate build role with a read-only state role and no state lock, and the check pipeline has no apply stage. The code being checked can still read the workspace's variables and anything the read-only plan role can read. So anyone who can start a check (the operator policy, or a CI role from `ci-access.yaml`, which anyone who can open a pull request can use) can read that too. Give the plan role only what plans need, and use `WorkspacePattern` to keep a repository's CI to its own workspaces.
- **Logs and notifications.** Variable values are never printed. Plan output in logs has sensitive values masked by Terraform/OpenTofu. TerraRunner's own change lists contain only addresses and actions.
- **The pipeline is part of the trust boundary.** Anyone who can edit a workspace's stack, pipeline or CodeBuild projects effectively has its apply rights. Guard those permissions like the apply role.
- **So are the workspace's variables.** Variables are loaded at plan time and again at apply time, because providers configured from `env/` variables need them. Apply refuses to run if any variable under `/terrarunner/<ws>/` changed since the plan (the plan artifact keeps a fingerprint of them), so a change after approval can't reach the apply. A change made before the plan still applies with it, though, and the approver doesn't see variable values. The runner refuses `AWS_*`, `TF_*`, `CODEBUILD_*`, `PATH` and `HOME` in `env/`, but other environment variables can still change how a run behaves, e.g. another provider's credentials, a proxy, or settings read by git or the shell. So anyone who can write SSM parameters under `/terrarunner/<ws>/` effectively has the workspace's apply rights: grant that write access as you would the approver policy.

Report vulnerabilities privately: see [SECURITY.md](SECURITY.md).

## Installation

**Terms:**
- **Tooling account:** runs the TerraRunner core, all pipelines and the central state. It can be a dedicated account, or one of your existing accounts, such as prod in a dev + prod setup.
- **Target account:** an account that workspaces plan and apply into. The tooling account can also be a target.

### 0. Prerequisites (once per tooling account)

- Bash, Python 3, `make`, the AWS CLI v2, jq and `cfn-lint`. Docker is used for shellcheck and tflint unless they're installed.
- **CodeBuild concurrency.** New accounts often allow only 1 concurrent build. Request an increase to the "Concurrently running builds for Linux/Small environment" quota before onboarding many workspaces.

### 1. Core stack (tooling account)

```sh
git clone --branch v0.2.0 https://github.com/ordinaryexperts/terrarunner.git && cd terrarunner
make package
aws cloudformation deploy --stack-name terrarunner-core \
  --template-file build/templates/core.yaml --capabilities CAPABILITY_IAM \
  --parameter-overrides ConnectionProviderType=<Bitbucket, GitHub or GitLab> \
    StateAdminPrincipalArns=<ARN pattern of your break-glass/admin role> \
    NotificationEmail=<optional address> \
    SlackWorkspaceId=<optional> SlackChannelId=<optional>
```

- **The connection.** Without `ConnectionArn`, the stack creates a connection to `ConnectionProviderType` (default Bitbucket; also `GitHubEnterpriseServer` and `GitLabSelfManaged`) in **Pending** state. To finish it, go to **Developer Tools → Settings → Connections**, open the connection, choose **Update pending connection**, and install or choose the Bitbucket, GitHub or GitLab app.
- **More than one provider or organization.** The core stack's connection is the default for every workspace. For repositories elsewhere (another provider, or another GitHub organization or Bitbucket workspace), create another connection in the same region, finish it the same way, and give those workspaces its ARN (`connection` in `workspaces.yaml`, or the workspace stack's `ConnectionArn` parameter). One installation can then run Bitbucket, GitHub and GitLab workspaces side by side.
- **Notifications.** Email and Slack get the same messages, from TerraRunner's own builds:
  - **`APPROVAL NEEDED`** (from the verify build): the workspace and change counts in the subject, then the changed resources (addresses and actions only), the run, the plan's SHA-256, links to the plan log and the approval, and the `terrarunner approve` command.
  - **`APPLY SUCCEEDED`** (from the apply build): what was added, changed and destroyed, with the same details.
  - **`PLAN FAILED`**, **`APPLY FAILED`**, **`APPROVAL REJECTED`** and so on: whether anything was applied. Each workspace's EventBridge rule starts a small notify build (`terrarunner-<ws>-notify`) that says where the run failed and why: who rejected it and their comment, TerraRunner's own error (a stale plan, a branch lock), or the source error. Errors from Terraform/OpenTofu stay in the build log, because they can contain values.
  - Plans with no changes, check runs and pull-request checks send nothing.
- **Email.** `NotificationEmail` subscribes one address to the `terrarunner-notifications` topic; confirm the subscription from the email AWS sends. Add more subscribers to that topic as needed.
- **Slack.** In the AWS console, open Amazon Q Developer in chat applications (formerly AWS Chatbot; the console may now send you through Kiro), choose **Configure new client → Slack**, and allow it for your Slack workspace. Slack may ask a Slack admin to approve the app. Then pass the workspace ID (shown on the client's page) and the channel ID (in Slack, the channel's details, at the bottom). For a private channel, type `/invite @Amazon Q` in it. The channel gets the messages through the `terrarunner-chat` topic.
- **`StateAdminPrincipalArns`.** These principals, plus TerraRunner's own roles, are the only ones that can read or write state and saved plans. Use this list for break-glass repairs such as `terraform untaint` or `state rm`, and for migrating state in.

Then publish the runner bundle and the templates to the core stack's runner bucket. This prints the template URLs and a console quick-create link:

```sh
make publish
```

### 2. Target account roles (each target account)

```sh
aws cloudformation deploy --stack-name terrarunner-target \
  --template-file build/templates/target-account.yaml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides ToolingAccountId=<tooling account id> \
    ApplyPolicyArns=<comma-separated managed policy ARNs>
```

- The plan role defaults to `ReadOnlyAccess`. The apply role gets only the policies you list.
- With `ProtectTerraRunner=true` (the default), the apply role can't change TerraRunner itself.
- If the target is the tooling account and its workspaces create IAM roles or users, also set `RequirePermissionsBoundary=true`. The apply role can then create or change only roles and users that carry the stack's `BoundaryPolicyArn` output as their `permissions_boundary`, so every one in your code needs it, including those inside modules. List the account's existing administrators in `ProtectedPrincipalArns`: the apply role can never change, pass or assume them. Existing roles need the boundary before you can change their policies.
- For workspaces that need different permissions, deploy another copy with `RoleNameSuffix=<Name>`, and set `plan_role` and `apply_role` in `workspaces.yaml`.

**Admin roles (tooling account only).** The admin workspace creates IAM roles and pipelines. So it gets its own unprotected role pair, limited to the admin workspace:

```sh
aws cloudformation deploy --stack-name terrarunner-target-admin \
  --template-file build/templates/target-account.yaml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides ToolingAccountId=<tooling account id> RoleNameSuffix=Admin \
    ApplyPolicyArns=arn:aws:iam::aws:policy/AdministratorAccess \
    ProtectTerraRunner=false AllowedWorkspaces=admin
```

### 3. Admin workspace (once)

1. Copy [`examples/admin-workspace/`](examples/admin-workspace) into your repository, for example as `terrarunner/admin/`. In `terraform.tfvars`, set `workspace_template_url` to the URL printed by `make publish`, and `repository` (`owner/repo`) and `branch` to the defaults for your workspaces. List your workspaces in `workspaces.yaml` (its header documents every field). Workspace names are lowercase letters, digits and hyphens, at most 30 characters.
2. Push it to the branch first. A push that *creates* a branch doesn't start file-path-filtered pipelines.
3. Create the admin workspace's pipeline:
   ```sh
   aws cloudformation deploy --stack-name terrarunner-ws-admin \
     --template-file build/templates/workspace.yaml --capabilities CAPABILITY_NAMED_IAM \
     --s3-bucket terrarunner-runner-<tooling account>-<region> --s3-prefix deploy \
     --parameter-overrides WorkspaceName=admin Directory=terrarunner/admin \
       Tool=terraform IacVersion=1.17.3 ApplyRoleName=TerraRunnerApplyAdmin \
       RepositoryId=<owner>/<repo> Branch=main
   ```
   The template is too big to send directly, so this uploads it to the runner bucket first.
4. The pipeline runs once by itself. Approve its plan, and every workspace pipeline is created. Each new pipeline then runs its first plan.

You can also create single workspaces without the admin workspace: deploy `workspace.yaml` once per workspace, as in step 3.

### Workspace code

A workspace's code needs only an empty S3 backend block. The bucket, key, locking, encryption and credentials all come from the pipeline (see [`examples/basic`](examples/basic)):

```hcl
terraform {
  backend "s3" {}
}

provider "aws" {} # region and credentials come from the pipeline
```

## Day-to-day use

- **Add, change or remove a workspace.** Edit `workspaces.yaml`, merge, then approve the admin plan. Removing a workspace deletes its pipelines and roles. It does **not** destroy the resources it managed, or its state object: destroy those first if that's what you want. Detach its viewer, operator and approver policies from people and roles first: IAM won't delete a policy that is still attached, and the workspace stack's deletion fails.
- **Uninstalling.** Delete the workspace stacks first (the note above applies), then the `terrarunner-target` stacks in each target account, then the core stack. Empty the artifacts and runner buckets first, every object version included, or the core stack can't delete them. The core stack keeps the state bucket and its KMS key on purpose: delete them yourself once you no longer need the state. KMS waits at least 7 days before deleting a key. A connection you passed in as `ConnectionArn` isn't part of the stack and stays.
- **Variables.** Parameters under `/terrarunner/<ws>/vars/<name>` become `TF_VAR_<name>`. Parameters under `/terrarunner/<ws>/env/<NAME>` become environment variables, e.g. for provider credentials. Use `SecureString` for secrets. Variables are loaded at plan time and again at apply time, and their values are never printed. Apply refuses to run if they changed after the plan: start a new run after changing a variable.
  - Checks run unmerged code with these variables too. If they hold credentials that can change things, set `check_variables: separate` on the workspace. Its checks then get only the parameters under `/terrarunner/<ws>/check/vars/` and `/terrarunner/<ws>/check/env/`, and can't read the others.
- **Access.** Attach the workspace's managed policies to people, groups, SSO permission sets or automation roles. People who approve usually get viewer, operator and approver. Scripts and AI agents get viewer and operator only.
- **Approving.** Approve in the CodePipeline console (the approval links to the plan log), or with `bin/terrarunner approve`. Approvals time out after `approval_timeout_minutes` (default 1 day).
- **Applying another commit** (a feature branch, a tag or an older commit). Run `bin/terrarunner run <ws> --ref <branch>`, or **Release change** in the console with a source revision override. Such runs always wait for approval, even in auto-apply workspaces.
  - The main pipeline also fetches the head of the workspace's branch when a run starts. If the run's commit isn't that head, the plan log and the approval message start `Run: ...; NOT THE HEAD OF <branch> (head is <commit>): ...`.
  - After the apply, state matches that commit, not the branch. The next run from the branch plans to undo the changes, and in an auto-apply workspace it applies that without a person. Merge the change soon, or start a run from the branch to go back.
  - A push that lands while an older push's run is queued also makes that older run "not the head". The flag means the commit isn't the branch's latest; it doesn't say which branch the commit is on.
  - For a branch that gets several pushes over a while, you can instead set that workspace's `branch` in `workspaces.yaml`. Its pipelines then follow that branch, and pushes to it start runs (which auto-apply if the workspace has `approval: false`). Set it back after merging.
- **Checking a branch before merge.** Each workspace's check pipeline `terrarunner-<ws>_check` plans any pushed commit. Start it with `bin/terrarunner check <ws> --ref <branch>`, or in the console with **Release change** and a source revision override.
- **Targeted runs and replacing resources (run options).** To apply only some of a plan's changes, start the main pipeline by hand with run options:
  - **Console:** choose **Release change**, then in **Pipeline variables** set `TARGETS` (for `-target`) and/or `REPLACE` (for `-replace`). Use resource addresses separated by spaces or commas, e.g. `module.vpc aws_ssm_parameter.extra["a"]`. Leave a variable as `none` to not use it.
  - **CLI:** `bin/terrarunner run <ws> --target 'module.vpc'`. With the AWS CLI, use JSON syntax for `--variables`, because the shorthand can't hold quotes.
  - The plan covers only those resources and what they depend on. The approval message starts with `Run: TARGETED: ...` or `REPLACE: ...`, and apply runs exactly that saved plan.
  - Values that aren't resource addresses fail the plan. Push-triggered runs never use run options.
  - Targeting is for exceptional cases (Terraform and OpenTofu both warn about it). After a targeted apply, the next full run shows the remaining changes.
- **Upgrading TerraRunner.** Check out the new release's tag and run `make publish`. If `core.yaml` changed, update the core stack first (`aws cloudformation update-stack --stack-name terrarunner-core --template-url <the new core.yaml URL> --capabilities CAPABILITY_IAM` with the same parameter list as below): workspace stacks import its outputs, such as the Slack topic. Then point `workspace_template_url` at the new version, and approve the admin plan, which shows N to change. Then update the admin workspace's own stack, which it doesn't manage (an apply would rebuild the pipeline running it). Keep its parameters; new parameters take their defaults:
  ```sh
  aws cloudformation update-stack --stack-name terrarunner-ws-admin \
    --template-url <the new workspace_template_url> --capabilities CAPABILITY_NAMED_IAM \
    --parameters $(aws cloudformation describe-stacks --stack-name terrarunner-ws-admin \
      --query 'Stacks[0].Parameters[].ParameterKey' --output text | xargs -n1 printf 'ParameterKey=%s,UsePreviousValue=true ')
  ```
  Until you do, every admin plan warns that the admin stack is behind (a `check` in the example's `main.tf`, which also warns when the stack follows a different repository or branch than `terraform.tfvars`). If `target-account.yaml` changed, update those stacks too, from the local `build/templates/target-account.yaml` as in the install steps: other accounts can't read the template URL in the tooling account's runner bucket.
- **Changing the branch or repository.** Change `branch` or `repository` in the admin workspace's `terraform.tfvars` (or one workspace's entry in `workspaces.yaml`) and approve the admin plan. Each workspace's pipelines then follow the new branch. Update the admin workspace's own stack with the CLI (its `Branch` and `RepositoryId` parameters), because it doesn't manage itself. Push the admin change to the branch the admin pipeline follows at that moment.

## Multi-team installs

One installation can serve many teams, each running and approving only its own workspaces. Three layers keep teams apart:

1. **Target accounts** decide which workspaces may deploy into them. This holds even if a workspace is defined wrongly.
2. **IAM in the tooling account** decides who can view, run and approve each workspace's pipelines.
3. **The admin workspace** is the only way to create or change a workspace, and the platform team approves its plans.

### Rules

- **Name workspaces `<team>-<name>`, e.g. `payments-api-prod`.** Team names are lowercase letters and digits, with no hyphens. Then `<team>-*` never matches another team's workspaces (`pay-*` doesn't match `payments-api`), and every permission below can be written as a name wildcard. Workspace names, prefix included, are at most 30 characters.
- **Each team's target accounts trust only that team's workspaces.** Deploy `target-account.yaml` there with `AllowedWorkspaces=<team>-*`. A workspace of another team, or one put in the wrong account by mistake, can't assume the roles.
- **Teams get only TerraRunner's viewer, operator and approver permissions in the tooling account.** Anyone who can change a workspace's stack, pipeline or CodeBuild projects has its apply rights (see [Security model](#security-model)). So teams never get CloudFormation access to `terrarunner-ws-*` stacks, `codepipeline:UpdatePipeline`, `codebuild:StartBuild` or `codebuild:UpdateProject` (a build started directly can override its commands and run them as the apply role), or `iam:PassRole` on TerraRunner's roles.
- **Writing a workspace's variables is part of its apply rights.** A run applies with the variables its plan was made with, and `env/` variables can change how providers authenticate and how the run behaves (see [Security model](#security-model)). Give a team write access to `/terrarunner/<team>-*` only, and only to people you'd let approve.
- **Separate starting from approving where it matters.** For production workspaces, give the approver permission to a different group (e.g. team leads) than the operator permission.
- **The platform team approves admin plans.** Teams propose workspace changes by pull request. The admin plan shows every team's changes together.

### Setting it up today

1. **Name** each team's workspaces with its prefix in `workspaces.yaml`.
2. **Target accounts:** deploy the team's target account stacks with `AllowedWorkspaces=<team>-*`:
   ```sh
   aws cloudformation deploy --stack-name terrarunner-target \
     --template-file build/templates/target-account.yaml --capabilities CAPABILITY_NAMED_IAM \
     --parameter-overrides ToolingAccountId=<tooling account id> AllowedWorkspaces='payments-*' \
       ApplyPolicyArns=<comma-separated managed policy ARNs>
   ```
3. **Access:** make one IAM Identity Center permission set per team and role (e.g. `payments-operator`, `payments-approver`) in the tooling account.
   - With a few workspaces per team, attach each workspace's `terrarunner-<ws>-viewer`, `-operator` and `-approver` policies.
   - With more, a permission set runs out of policy attachments. Write the same permissions once with the team's prefix instead (an inline policy, with `REGION` and `TOOLING` filled in):
     ```json
     {
       "Version": "2012-10-17",
       "Statement": [
         { "Sid": "View", "Effect": "Allow", "Action": ["codepipeline:Get*", "codepipeline:List*"],
           "Resource": ["arn:aws:codepipeline:REGION:TOOLING:terrarunner-payments-*",
                        "arn:aws:codepipeline:REGION:TOOLING:terrarunner-payments-*/*"] },
         { "Sid": "ListPipelines", "Effect": "Allow", "Action": "codepipeline:ListPipelines", "Resource": "*" },
         { "Sid": "Builds", "Effect": "Allow",
           "Action": ["codebuild:BatchGetBuilds", "codebuild:ListBuildsForProject", "codebuild:BatchGetProjects"],
           "Resource": "arn:aws:codebuild:REGION:TOOLING:project/terrarunner-payments-*" },
         { "Sid": "Logs", "Effect": "Allow", "Action": "logs:GetLogEvents",
           "Resource": "arn:aws:logs:REGION:TOOLING:log-group:/terrarunner/codebuild:log-stream:payments-*" },
         { "Sid": "Run", "Effect": "Allow",
           "Action": ["codepipeline:StartPipelineExecution", "codepipeline:StopPipelineExecution", "codepipeline:RetryStageExecution"],
           "Resource": "arn:aws:codepipeline:REGION:TOOLING:terrarunner-payments-*" }
       ]
     }
     ```
     Add the logs key and connection statements from a workspace's viewer policy. The approver's statement is `codepipeline:PutApprovalResult` on `arn:aws:codepipeline:REGION:TOOLING:terrarunner-payments-*/*/Approval`. `StopPipelineExecution` above also lets the team stop main pipeline runs; leave it out to allow stopping only checks (`terrarunner-payments-*_check`).
   - `ListPipelines` can't be limited, so teams see every pipeline's name, but nothing else about other teams' pipelines.
4. **Variables:** grant `ssm:PutParameter`, `ssm:GetParameter*` and `ssm:DeleteParameter` on `arn:aws:ssm:REGION:TOOLING:parameter/terrarunner/payments-*`, plus `kms:Encrypt` on the key used for `SecureString` parameters.
5. **Workspace definitions:** teams propose changes to `workspaces.yaml` by pull request, and the platform team reviews and approves the admin plan.

### Team files

With `teams.yaml`, the admin workspace checks these rules and creates each team's policies and notifications. Without it, everything works from `workspaces.yaml` alone.

- **`teams.yaml`**, owned by the platform team, next to the admin workspace's `main.tf`, says what each team may use:
  ```yaml
  teams:
    payments:
      accounts: ["111111111111", "222222222222"]
      production_accounts: ["222222222222"] # workspaces here must use approval
      repositories: ["acme/payments-infra"]
      # Optional:
      connections: ["arn:aws:codeconnections:us-west-2:111122223333:connection/…"] # besides the core stack's
      roles: ["TerraRunnerApplyData"]       # besides TerraRunnerPlan and TerraRunnerApply
      remote_state_read: ["network-prod"]   # other teams' or shared workspaces whose state it may read
      notifications: { email: payments-infra@example.com, slack_channel_id: C0123456789 }
  ```
  A Slack channel also needs `slack_workspace_id` in `terraform.tfvars`. A team without `notifications` uses the core stack's.
- **`teams/<team>.yaml`** lists that team's workspaces, with the same fields as `workspaces.yaml`. The admin plan fails, naming the file and entry, when an entry:
  - isn't named `<team>-<name>`, or is in two files
  - targets an account that isn't in the team's `accounts`. Without `target_account`, that's the tooling account
  - uses a repository, connection or role the team isn't allowed
  - turns approval off in one of the team's `production_accounts`
  - reads the state of a workspace that isn't the team's or in its `remote_state_read`
- **A team stack**, `terrarunner-team-<team>`, holds the policies `terrarunner-team-<team>-viewer`, `-operator`, `-approver` and `-variables`, which cover all of the team's workspaces, present and future, and the team's own notification topics. Attach the policies to the team's permission sets, instead of the inline policy above. Give `-variables` only to people who may approve.
- **`terrarunner list --team <team>`** lists a team's workspaces.

To move an existing workspace to a team, move its entry from `workspaces.yaml` to `teams/<team>.yaml`. Its name must already start with `<team>-`: a new name is a new workspace, with an empty state.

**Protect the admin directory.** Whoever can change `teams.yaml` or the `.tf` files there can change the rules. Give those files to the platform team and each `teams/<team>.yaml` to its team in `CODEOWNERS` (or your provider's equivalent), and require the owners' review. The platform team still approves every admin plan, and each target account's `AllowedWorkspaces` stays the final check.

### Scale and separate installs

Each workspace creates 6 IAM roles, 3 managed policies, 2 pipelines and 1 stack in the tooling account (with a drift schedule, one more role and pipeline). The default quota of 1,000 IAM roles per account allows about 160 workspaces. Ask for a quota increase before that, and check the CodePipeline and CloudFormation quotas too.

You can also give each team or business unit its own installation in its own tooling account, with target accounts that trust only that account. Teams are then fully independent, including quotas and upgrades. But each installation needs its own core stack and connection, and whoever administers a tooling account can change its pipelines and skip their approvals. Use separate installations when teams need that independence. Keep one shared installation, run by a platform team, when a central group must keep control of production approvals.

## Drift detection

A workspace with a drift schedule is planned regularly against the head of its branch, and you get a message when the plan isn't empty: someone changed the infrastructure outside TerraRunner, or a merged change was never applied.

Set `drift_schedule` for a workspace in `workspaces.yaml`, or for all of them in the admin workspace's `terraform.tfvars` (the `DriftSchedule` parameter of a workspace stack). It's off by default.

```yaml
drift_schedule: rate(1 day)              # or cron(0 6 ? * MON-FRI *), in UTC; "" turns it off
```

- Checks run in a pipeline of their own, `terrarunner-<ws>_drift`. It has only the check roles and no apply stage, so it can't change anything. Checks start within 15 minutes of the scheduled time.
- The `DRIFT FOUND` message lists the changes a run would make. To undo the drift, start a run (`terrarunner run <ws>`) and approve it; to keep it, change the code to match. The message comes with every check until one or the other is done.
- If a run is in progress or waiting for approval, the message says so: the changes may be its own.
- There's no message when nothing changed, or while a branch applied before merge locks the workspace. A check that fails sends `DRIFT CHECK FAILED`.
- With `check_variables: separate`, drift checks use the check variables, so different values there show up as drift.
- Each check costs about two short builds.

## Applying before merge

By default a change is merged first, and the run on the workspace's branch applies it. Some teams apply from the feature branch instead, and merge only after the apply succeeds. When an apply fails even though its plan looked right, the fix goes on the same branch, so the main branch doesn't need a series of follow-up hotfixes, and it only ever receives code that has applied.

Any workspace can apply a branch with `terrarunner run <ws> --ref <branch>` (see *Applying another commit* in [Day-to-day use](#day-to-day-use)); the approval message flags it `NOT THE HEAD OF <branch>`. On its own that isn't safe as a routine workflow:

- **Branches can undo each other.** While branch A is applied but not merged, a run from branch B, or from the main branch, plans to undo A's changes. In an auto-apply workspace a push to the main branch applies that without a person.
- **Nothing checks that the branch is up to date.** If B was branched before A merged and wasn't rebased, applying B undoes A even after A has merged.
- **An applied branch can be abandoned**, leaving state and the main branch different with no end date.

`apply_before_merge` workspaces enforce the rules that make it safe.

### `apply_before_merge` workspaces

Set `apply_before_merge: true` on a workspace in `workspaces.yaml`, or for every workspace in the admin workspace's `terraform.tfvars` (a workspace's own setting wins). It's the workspace stack's `ApplyBeforeMerge` parameter. The workflow is then:

1. Push a branch. Optionally plan it with `terrarunner check <ws> --ref <branch>`, or let [pull-request plans](#pull-request-plans-in-ci) do it.
2. `terrarunner run <ws> --ref <branch>`: plan, approval, apply, as for any run. The approval message says `BRANCH APPLY of <branch>`.
3. If the apply fails, push a fix to the same branch and run it again.
4. Merge. The run that the merge starts on the workspace's branch plans no changes, and removes the lock.

The pipeline enforces these rules:

- **Up to date.** A run of any commit other than the head of the workspace's branch must contain that head, or its plan is refused ("merge or rebase `<branch>` into it first"). That includes older commits of the branch.
- **Locked after a branch apply.** A successful branch apply locks the workspace to that branch: the commit, its branch names and the run. While it's locked:
  - more runs from the same branch can apply, to fix forward. A commit counts as the same branch if it contains the locked commit or has one of its branch names, so a rebased branch still counts.
  - runs from any other branch are refused at plan time, with the lock's branch and commit. Plan them in the check pipeline, which ignores the lock.
  - runs from the workspace's branch that plan changes are refused, because they would undo the branch's apply.
- **Unlocked by the merge.** A run from the workspace's branch removes the lock when the branch contains the locked commit (a merge commit or fast-forward), or when it plans no changes (a squash merge).
- **No auto-apply.** `apply_before_merge` needs `approval: true`. Runs from the workspace's branch normally have nothing to apply. When they do (say a change was merged without a branch apply), they wait for approval like any other run.
- **Abandoned branches.** `terrarunner unlock <ws>` (approver policy) removes a lock, e.g. when a branch is dropped after its apply. Then run the workspace's branch, and approve it, to put state back.
- **Visible.** `terrarunner status <ws>` shows the lock, and the run log says why a run was refused or what it did to the lock.

How it works:

- **Git history in the builds.** The main pipeline's source is CodePipeline's full clone (`OutputArtifactFormat: CODEBUILD_CLONE_REF`) instead of a zip, so the plan can compare commits with `git merge-base --is-ancestor` and find the branch names pointing at a commit. The clone's remote is a CodeConnections proxy, and no repository credentials are left in the build. The plan and apply build roles get `codeconnections:UseConnection`. Full clone isn't available in every region, and each build downloads the repository's whole history. The check pipeline keeps the zip.
- **The lock** is an SSM parameter, `/terrarunner-locks/<ws>`. Only the workspace's apply build writes it, only its plan build and the approver policy delete it, and the viewer policy reads it. Anyone who can write that parameter can lock or unlock the workspace; treat that access like the approver policy.
- **Triggers don't change.** Pushes to the workspace's branch start runs, and branch runs are started with the CLI or the console. [Pull-request plans in CI](#pull-request-plans-in-ci) work alongside it unchanged: they plan a branch in the check pipeline and never apply.
- **Turning it off** leaves any lock parameter in place, unused. Remove it with `terrarunner unlock <ws>` first.

## Command line, scripts and AI agents

TerraRunner has no API of its own: everything is standard AWS (CodePipeline, CodeBuild, CloudWatch Logs). `bin/terrarunner` wraps the calls in a few commands with stable JSON output. It needs bash, the AWS CLI v2 and jq (plus git for `--ref` with a branch or tag name), and it uses your normal credentials (`AWS_PROFILE`, `AWS_REGION`). Add `--json` to any command.

**Installing it.** The CLI is one bash script: put it on your `PATH`. Either copy `bin/terrarunner` from this repository, or download the copy `make publish` put in the runner bucket, which matches your installation's version:
```sh
aws s3 cp s3://terrarunner-runner-<tooling account>-<region>/cli/<version>/terrarunner ~/.local/bin/terrarunner
chmod +x ~/.local/bin/terrarunner
```
Downloading needs read access to the runner bucket's `cli/` folder, which the viewer policy doesn't give; an administrator can copy it out for you instead.

| Command | What it does |
|---|---|
| `terrarunner list [--team TEAM]` | workspace names, or one team's |
| `terrarunner status WS` | stages, runs waiting for approval, recent runs |
| `terrarunner check WS [--ref REF] [--target A]... [--replace A]...` | plan-only run of a pushed commit (default: the branch head); prints the execution id |
| `terrarunner run WS [--ref REF] [--target A]... [--replace A]...` | real run: plan → approval → apply |
| `terrarunner wait WS ID [--timeout S]` | waits; exit 0 succeeded, 2 waiting for approval, 1 failed, 3 timed out |
| `terrarunner show WS ID` | plan summary, run source, plan hash, changes and errors |
| `terrarunner show WS ID --plan` / `--log` | the plan text / the whole plan build log |
| `terrarunner approve WS ID --sha HASH [--reject]` | approver only; refuses unless the run's plan hash is `HASH` |
| `terrarunner unlock WS` | apply-before-merge workspaces: remove a branch lock (approver policy) |
| `terrarunner affected [--repo OWNER/REPO] FILE... \| -` | workspaces whose push trigger matches the changed files (paths from the repository root; `-` reads stdin) |

`--ref` takes a full commit SHA, or a branch or tag name. The CLI looks a name up in the workspace's repository with `git ls-remote`, so it gets the pushed commit and works from any directory. It tries the current checkout's remotes for that repository first, then the provider's SSH and HTTPS URLs with your git credentials, and never prompts. A name that is both a branch and a tag is refused.

`show --json` returns:

```json
{
  "workspace": "network", "kind": "check", "execution_id": "…", "status": "Succeeded",
  "plan_status": "Succeeded",
  "plan": {"SUMMARY": "1 to add, 2 to change, 0 to destroy", "HAS_CHANGES": "true",
           "PLAN_SHA256": "…", "RUN_OPTIONS": "full plan",
           "RUN_SOURCE": "commit 01f592d8d254, started by StartPipelineExecution (arn:…)", "BUILD_URL": "…"},
  "changes": [{"action": "update", "address": "aws_ssm_parameter.extra[\"a\"]"},
              {"action": "create", "address": "aws_ssm_parameter.extra[\"c d\"]"}],
  "errors": []
}
```

The `action` values are `create`, `update`, `delete`, `replace`, `read`, `move`, `import` and `forget`. Changes carry only addresses and actions, never attribute values.

### AI agents

Give an agent its own IAM role with the **viewer and operator** policies, never approver. Then:
- the agent can't approve its own changes
- a run it starts never applies without a person, even in auto-apply workspaces
- it can't read state or saved plans

A typical agent loop:
1. Edit the code on a branch and push it. A branch push doesn't start the workspace pipeline.
2. Run `terrarunner check WS --ref <branch>`, then `terrarunner wait WS <id>`.
3. Run `terrarunner show WS <id> --json`. Fix any `errors` and check again. Otherwise make sure `changes` touches only what was intended.
4. Open a pull request with the summary and change list.
5. After the merge, follow the run with `status` and `wait`, and tell a person when it's waiting for approval (`wait` exits 2).

[`skills/terrarunner/SKILL.md`](skills/terrarunner/SKILL.md) is a Claude Code skill that teaches this loop. Copy the folder into `.claude/skills/` in your infrastructure repository, or into `~/.claude/skills/`, and put `bin/terrarunner` on the agent's `PATH`.

### Pull-request plans in CI

Your CI can plan every pull request and show the results on it. `bin/terrarunner-pr-check` runs in a pull-request job:
1. It lists the files the pull request changes and finds the workspaces that use them (`terrarunner affected`, with each pipeline's own file filters).
2. It starts a check of the pull request's commit in each of those workspaces and waits for them.
3. It reports the results on the pull request (see below). Each result has the summary, the changes, the check run's ID and the plan hash.
4. The job fails if any plan fails, so you can make it a required check before merging. A plan that destroys or replaces resources doesn't fail the job: the reviewer sees those changes in bold.

Nothing is applied, and TerraRunner keeps no token for your Git provider: Bitbucket's pipeline proxy or GitHub's job token posts the results. A pull request that changes no workspace's files gets no plans and passes.

**What it looks like:**
- **Bitbucket:** one Code Insights report per workspace, named "TerraRunner: \<workspace>", in the pull request's Reports panel and on the pipeline run. It passes or fails with the plan and shows To add, To change and To destroy, the check run and the plan's SHA-256, with the changes in its details.
- **GitHub:** one comment on the pull request, updated on every push (it's also the job summary):
  ```markdown
  ### TerraRunner plans for `5ed38d2f30a2`

  - **network**: 1 to add, 0 to change, 0 to destroy (check `a21736b7-…`, plan sha256 `260351284338…`)
    - `create` aws_ssm_parameter.test

  Plan-only checks: nothing was applied. Read a plan with `terrarunner show <workspace> <check id> --plan`.
  ```

**Setup.** The infrastructure repository needs one CI file; nothing else in it changes, and the workspaces don't change either.
1. Publish TerraRunner with `make publish`. Besides the templates, it uploads the CLI and `terrarunner-pr-check` to `s3://<runner bucket>/cli/<version>/`.
2. In the tooling account, deploy `ci-access.yaml` once for each repository:
   ```sh
   # Bitbucket: the values are under Repository settings > Pipelines > OpenID Connect (UUIDs without braces).
   aws cloudformation deploy --stack-name terrarunner-ci-<repo> \
     --template-file build/templates/ci-access.yaml --capabilities CAPABILITY_NAMED_IAM \
     --parameter-overrides Provider=Bitbucket BitbucketWorkspace=<workspace> \
       BitbucketWorkspaceUuid=<uuid> BitbucketRepositoryUuid=<uuid> RoleName=terrarunner-ci-<repo> \
       WorkspacePattern='<pattern>'
   # GitHub:
   aws cloudformation deploy --stack-name terrarunner-ci-<repo> \
     --template-file build/templates/ci-access.yaml --capabilities CAPABILITY_NAMED_IAM \
     --parameter-overrides Provider=GitHub GitHubRepository=<owner>/<repo> RoleName=terrarunner-ci-<repo> \
       WorkspacePattern='<pattern>'
   ```
   - The stack creates the account's OIDC provider for that issuer. If the account already has one (for example for GitHub Actions), add `CreateOidcProvider=false`.
   - `WorkspacePattern` (required) is which workspaces the repository's CI can check, for example `payments-*`. Anyone who can open a pull request can read those workspaces' check logs (not the main pipelines' logs), so use `*` only if this repository holds all of them.
   - GitHub: if the repository's OIDC subject contains IDs, set `GitHubOwnerId` and `GitHubRepositoryId` too, so a later owner of the same name can't use the role.
   - Its outputs are `RoleArn` and `CliLocation`, the two values the CI file needs.
3. Add the CI file to the repository's default branch, with the region, `RoleArn` and `CliLocation` filled in:
   - **Bitbucket:** copy [`examples/ci/bitbucket-pipelines.yml`](examples/ci/bitbucket-pipelines.yml) to `bitbucket-pipelines.yml` (or add its step to your existing file, under `pipelines: pull-requests:`), and enable Pipelines under Repository settings > Pipelines > Settings. It runs only on pull requests, so pushes use no build minutes.
   - **GitHub:** copy [`examples/ci/github-actions.yml`](examples/ci/github-actions.yml) to `.github/workflows/terrarunner.yml`.
4. Open a pull request that changes a workspace's files. The results appear in about the time of a plan plus a minute.
5. Optional: require the check before merging, with a Bitbucket merge check ("Minimum number of successful builds") or a GitHub branch-protection rule requiring the `plans` job.

To upgrade TerraRunner, change the version in `CliLocation` in the CI file once the new version is published.

**What the CI role can do:** read the TerraRunner pipelines that match `WorkspacePattern`, start and stop their check pipelines, and read the check builds and their logs. It can't start a real run, approve, or read state or saved plans. Only this repository's pull-request jobs can assume it: GitHub `pull_request` jobs (with either the `repo:owner/repo` subject or the newer form with IDs, `repo:owner@<id>/repo@<id>`), or any Bitbucket Pipelines step of this repository.

A check runs the pull request's code with the workspace's plan role, as `terrarunner check` does. With CI, anyone who can push a branch and open a pull request can do that. See the security model.

Pull requests from forks aren't planned. GitHub gives fork pull requests no OIDC token, the GitHub example skips them, and a fork's commits aren't in the repository that TerraRunner reads.

### Without the CLI

Everything the CLI does is a public AWS call:
- `codepipeline start-pipeline-execution`, using `--variables` (JSON syntax) and `--source-revisions actionName=Source,revisionType=COMMIT_ID,revisionValue=<sha>`
- `codepipeline get-pipeline-execution`, `get-pipeline-state` and `list-action-executions` (the `Plan` action's `outputVariables`)
- `codebuild batch-get-builds` for the log location, then `logs get-log-events`

In the build log:
- the plan text sits between `TERRARUNNER: PLAN BEGIN` and `TERRARUNNER: PLAN END`
- each change is a `TERRARUNNER: CHANGE <action> <address>` line
- runner errors start with `TERRARUNNER: ERROR:`

The viewer policy allows `GetLogEvents` on the workspace's own log streams but not `FilterLogEvents`, because that would cover every workspace's logs.

## Migrating from Terraform Cloud

One workspace at a time:

1. **Inventory** the Terraform Cloud workspaces: working directory, VCS branch, Terraform version and variables. Terraform Cloud never returns **sensitive variable values**, so plan to re-enter those as SSM `SecureString` parameters.
2. **Create the TerraRunner workspace** with approval required (the default). CloudFormation starts a run as soon as it creates the pipeline. That run either fails (the code still has `cloud {}`) or plans against empty state and proposes creating everything. **Never approve a run started before step 4.** Reject it or let it time out.
3. **Lock the Terraform Cloud workspace.**
4. **Move the state.**
   - Replace `cloud {}` with `backend "s3" {}`.
   - As one of the `StateAdminPrincipalArns`, run `init -migrate-state` with these backend settings:
     - `bucket=terrarunner-state-<account>-<region>`
     - `key=<ws>/terraform.tfstate`
     - `use_lockfile=true`
     - `encrypt=true`

     Or download the state version and `state push` it.
   - Keep the downloaded state as a backup.
5. **Merge.** The run should produce a **no-change plan**, so the Apply stage is skipped. Check that a run actually started: a push that creates a branch doesn't trigger file-path-filtered pipelines. If no run started, start one (`terrarunner run <ws>`).
6. **Decommission** the Terraform Cloud workspace.

### From your own S3 backends

For code that already plans and applies from a laptop or another CI system with an `s3` backend:

- **Copy the state, don't move it.** Copy each state object to `<ws>/terraform.tfstate` in the TerraRunner state bucket. The original stays as a backup until you cut over. The pipeline passes its own `bucket`, `key` and `region` with `-backend-config`, so a backend block that still names the old bucket works unchanged.
- **Leave `profile` and `assume_role` out of the provider and backend blocks.** The pipeline supplies the credentials.
- **State last written by Terraform 0.12** uses legacy provider addresses that Terraform 0.14+ and OpenTofu refuse ("Invalid legacy provider address"). Fix the copy once: `terraform state replace-provider registry.terraform.io/-/aws registry.terraform.io/hashicorp/aws`.
- **Pin module versions.** An unpinned registry module resolves to its newest release on the pipeline's first `init`, and that release may not work with the provider version your code pins.
- **A workspace whose directory contains other workspaces** should set `trigger_subdirectories: false`, so changes to the nested workspaces don't start its pipeline.
- **Start with check runs** (`terrarunner check <ws>`) and expect them to find drift, including changes made in the console that your local plans never showed.

## Known issues

- **Workspace stacks must use templates the Terraform AWS provider can parse.** The admin workspace re-reads each stack's template, and the provider's YAML parser rejects some valid YAML, such as flow mappings with keys like `aws:SourceAccount`. TerraRunner's templates avoid this. If you edit them, run `make lint` and keep IAM conditions in block style.
- **The provider can't read old templates.** If a stack was ever created from a template the provider can't parse, update that stack once with the CLI to a newly published version, then `untaint` it in the admin state.
- **The first push to a new branch doesn't start a run.** That's how CodePipeline's file-path filters behave. Start the first run by hand.

## Requirements

- An AWS account. A separate tooling account is recommended, not required.
- Terraform 1.10+ or OpenTofu 1.10+, for S3 native state locking.
- To build and publish: bash, Python 3, `make`, the AWS CLI v2, jq and `cfn-lint`. Docker is used for shellcheck and tflint if they aren't installed.

TerraRunner downloads Terraform or OpenTofu inside your account. It doesn't include or redistribute either. Terraform releases after 1.5.7 are under the Business Source License, so check that your use of Terraform fits it. OpenTofu is MPL-2.0.

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md). For security problems, see [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE) © 2026 Robomakery Inc. DBA Ordinary Experts
