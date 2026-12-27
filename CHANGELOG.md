# Changelog

All notable changes to TerraRunner are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/). Before 1.0, a minor version can contain breaking changes: they're marked **Breaking**, with what to do.

## [0.2.0] - 2026-12-26

### Added

- Scheduled drift detection: `drift_schedule` in `workspaces.yaml` or the admin workspace's `terraform.tfvars` (`DriftSchedule` on the workspace stack). A plan-only pipeline, `terrarunner-<ws>_drift`, runs on the schedule and sends a message when something changed outside TerraRunner. Off by default.
- Team support in the admin workspace example (`teams.tf`): `teams.yaml` says which accounts, repositories, connections, roles and states each team may use, and each team lists its workspaces in `teams/<team>.yaml`. The plan fails when an entry breaks a rule.
- `team.yaml`, a stack for each team, with viewer, operator, approver and variables policies for all of its workspaces, and its own email and Slack notifications.
- `terrarunner list --team <team>`.
- `ProtectTerraRunner` and the permissions boundary also cover EventBridge Scheduler schedules named `terrarunner-*`.

### Upgrading

1. Update the core stack, then each `target-account.yaml` stack, then the admin workspace's own stack.
2. Copy the new `main.tf` and `teams.tf` of `examples/admin-workspace` into your admin workspace, keeping your own changes, and set `workspace_template_url` to the new version. Without `teams.yaml` or a `drift_schedule`, workspaces behave as before.
3. Update the CLI.

## [0.1.1] - 2026-12-26

Corrections to the install guide, from following it in an empty AWS account. The templates and scripts are the same as in 0.1.0, so there's no need to upgrade.

### Fixed

- The core stack command now sets `ConnectionProviderType`. Without it, the stack creates a Bitbucket connection, which GitHub and GitLab users can't use. If that happened to you, update the core stack with `ConnectionProviderType=GitHub` (or `GitLab`): it replaces the connection, which you then authorize.
- The pull-request setup commands (`ci-access.yaml`) now include the required `WorkspacePattern`.

## [0.1.0] - 2026-12-26

The first release: a plan → approve → apply pipeline for Terraform and OpenTofu, built only from AWS managed services.

### Added

- CloudFormation templates: `core.yaml` (state, artifact and runner buckets, KMS keys, logs, notifications, repository connection), `target-account.yaml` (plan and apply roles) and `workspace.yaml` (one stack per workspace).
- Terraform and OpenTofu on equal terms, with exact pinned versions (1.10 or later) checked against the vendor's signature and SHA-256 sums.
- Saved, encrypted plans pinned by SHA-256. Apply refuses a plan whose hash or state version has changed, or whose workspace variables (SSM) have changed since the plan.
- Apply also verifies the source and every file of the plan artifact against a digest taken at plan time, before using any of them.
- Plan and check builds can read only pipeline sources in the artifacts bucket, not saved plans. Plan builds can write only plans, and check builds write nothing. The roles and the bucket policy both enforce it. **Breaking** for installs of an earlier development version: update the core stack and every workspace stack together (checks fail in workspaces that are behind the core stack), and start again any run that was planned before the update.
- A gate build, which runs no code from the repository, decides whether a run needs approval and describes its commit and run options in the approval. It reads the branch's head from its own clone. Each main-pipeline run has one more short build, beside the plan.
- The verify build has its own role, checks the form of the plan build's results, and sends the approval message. Plan builds can no longer send notifications.
- Check, gate and verify builds log to their own streams (`<ws>_check/`, `<ws>_gate/`). The CI role can read only check pipelines' runs and logs. Update workspace stacks before CI access stacks.
- Builds can use the repository connection only to read their workspace's own repository.
- Plans can read the workspace's state and take its lock, but no longer write the state.
- `CheckVariables: separate` (`check_variables` in `workspaces.yaml`) gives check runs their own variables, under `/terrarunner/<ws>/check/`, instead of the workspace's.
- `RequirePermissionsBoundary` and `ProtectedPrincipalArns` on the target-account stack: an opt-in permissions boundary for apply roles that may create IAM roles in the tooling account.
- The core stack's `RunnerPublisherArns` limits who can publish templates and the CLI. TerraRunner's own, target and CI roles never can.
- `ci-access.yaml`: **Breaking**: `WorkspacePattern` has no default any more; set it (`*` for every workspace). New `GitHubOwnerId` and `GitHubRepositoryId`.
- A plan warns when the workspace has no committed `.terraform.lock.hcl`.
- Slack messages escape text that comes from commits, plans and people. The CLI removes terminal control characters from logs.
- Target plan roles are denied reading TerraRunner's variables, state, saved plans and logs. `ProtectTerraRunner` also covers CI roles, branch locks and event rules. Update each target-account stack.
- Notifications say the outcome first: `APPROVAL NEEDED`, `APPLY SUCCEEDED`, `PLAN FAILED`, `APPLY FAILED` or `APPROVAL REJECTED`, and whether anything was applied.
- `make test`: offline tests of the runner, the gate, verify, the notifications, the CLI and the templates' policies, with Terraform and OpenTofu.
- `make test-emulator`: a test of the pipelines and the CLI on AWS Emulator, in Docker, also run in CI.
- `make test-aws`: a test on real AWS. A throwaway workspace runs real pipelines whose code tries what the build roles, bucket policies and permissions boundary must refuse.
- Push-triggered runs from Bitbucket Cloud, GitHub or GitLab through AWS CodeConnections, filtered to each workspace's directory and any extra paths. Each workspace sets its own repository and branch.
- Cross-account runs with a read-only plan role and a separate apply role. Credentials fail closed: Terraform/OpenTofu sees only the target role's credentials.
- Approvals through IAM, with viewer, operator and approver policies for each workspace. Optional auto-apply for plain push-triggered runs.
- Run options: `-target` and `-replace` addresses on runs started by hand.
- Runs of a commit that isn't the head of the workspace's branch (another branch, a tag or an older commit) are flagged `NOT THE HEAD OF <branch>` in the approval message, `terrarunner show` and the plan log.
- Check pipelines (`terrarunner-<ws>_check`): plan-only runs of any pushed commit, with read-only state access.
- Variables and secrets from SSM Parameter Store.
- Notifications, the same message by email (`terrarunner-notifications` topic) and Slack (`terrarunner-chat` topic): plan waiting for approval (change list, hash, links, approve command) from the verify build, plan applied from the apply build, and run failed (where and why: the rejection and its comment, TerraRunner's own error, or the source error) from a notify build that each workspace's EventBridge rule starts. Runs with no changes send nothing. No CodeStar notification rule, so its service-linked role is no longer a prerequisite.
- Plans whose only changes are data sources read again at apply time (such as scoped data sources in `check` blocks) count as no changes: they don't wait for approval or run Apply.
- The admin workspace: manage all workspaces from one `workspaces.yaml`.
- The `bin/terrarunner` CLI with JSON output. `--ref` takes a full commit SHA, or a branch or tag name looked up with `git ls-remote`.
- A Claude Code skill for agents that use the CLI.
- Pull-request plans in CI: `bin/terrarunner-pr-check` plans every workspace a pull request changes in the check pipelines and reports on the pull request (Bitbucket Code Insights reports, or a GitHub comment). `ci-access.yaml` makes the OIDC role it uses, which can only run checks. `terrarunner affected` lists the workspaces a set of changed files triggers. `make publish` also uploads the CLI to `s3://<runner bucket>/cli/<version>/`. Examples in `examples/ci/`.
- Apply before merge: `apply_before_merge: true` (the workspace stack's `ApplyBeforeMerge`) applies changes from their branch before merge. A branch must contain the head of the workspace's branch, a branch apply locks the workspace to that branch until it's merged (or removed with the new `terrarunner unlock`), and `terrarunner status` shows the lock. The main pipeline's source becomes a full clone for these workspaces.
- The README explains how to install the CLI.
- The admin workspace example warns in every plan when its own stack is behind `workspace_template_url`, or follows a different repository or branch; the README's upgrade steps now include updating that stack.
- Workspaces on more than one provider or organization: `workspace.yaml` takes an optional `ConnectionArn` (`connection` in the admin workspace's `workspaces.yaml`); without it, a workspace uses the core stack's connection.
- A README section on multi-team installs: how to keep teams apart today, and the planned team support.
- A README section on applying before merge: the risks of applying from a branch by hand, and `apply_before_merge` workspaces.

### Upgrading a pre-release (0.1.0-dev) install

- **Breaking:** the core stack no longer has `DefaultRepositoryId` or `DefaultBranch`. Each workspace stack takes its own `RepositoryId` (required) and `Branch` (default `main`), because CloudFormation can't change a value that other stacks import. To upgrade: set `repository` and `branch` in the admin workspace's `terraform.tfvars`, update the admin workspace's own stack with `RepositoryId` and `Branch`, point `workspace_template_url` at the new version and approve the admin plan, then update the core stack.
- **Breaking:** check pipelines and their roles end in `_check` (they ended in `-check` in some builds). Update each target account's `target-account.yaml` stack before the workspace stacks, so the plan role trusts the new check role names.
- The main pipeline has a second source action, `BranchHead`, and the plan build gets a `BRANCH` variable. Scripts that read a run's commit should pick the `Source` action's revision, not the first one.
- Runs planned before the upgrade and applied after it fail with "the saved plan has no variables fingerprint": start them again.
- The viewer policy can read the source connection and its host (`GetConnection`, `GetHost`), which the CLI needs for `--ref` with a name. It still can't use the connection.

[0.2.0]: https://github.com/ordinaryexperts/terrarunner/releases/tag/v0.2.0
[0.1.1]: https://github.com/ordinaryexperts/terrarunner/releases/tag/v0.1.1
[0.1.0]: https://github.com/ordinaryexperts/terrarunner/releases/tag/v0.1.0
