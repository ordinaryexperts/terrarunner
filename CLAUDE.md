# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project status

Phase 1 (foundations) is implemented and tested in a single-account sandbox install and a cross-account install (a tooling account running workspaces in several AWS Organization member accounts). All user-facing documentation is in `README.md` (install, usage, security model, CLI and agents, migration): keep it up to date when behaviour changes. Record user-visible changes in the top section of `CHANGELOG.md` (Keep a Changelog format; mark breaking changes **Breaking**, with upgrade steps).

## Commands

- `make package`: writes `build/runner.zip` and `build/templates/*.yaml` (version, runner hash and buildspecs filled in). Deploy only the files in `build/templates/`: the ones in `src/templates/` contain placeholders.
- `make lint`: cfn-lint on the packaged templates, shellcheck on `src/scripts`, and tflint on `examples/`. shellcheck and tflint run in Docker if they aren't installed.
- `make publish`: uploads the runner bundle and templates to the core stack's runner bucket. Uses `AWS_PROFILE`/`AWS_REGION`; `CORE_STACK` defaults to `terrarunner-core`; override the version with `VERSION=...`.
- `make test`: offline tests of the templates' policies, the notifications, the gate, verify, the admin workspace's team rules (`tests/teams_test.sh`), and the runner's plan and apply steps with real Terraform and OpenTofu (`tests/runner_test.sh terraform|opentofu` for one). They don't cover IAM, bucket policies or CodePipeline.
- `make test-emulator`: the pipeline definitions (which runs wait, apply, skip or fail) and the CLI on AWS Emulator, in Docker, in about 90 seconds. The builds are stand-ins, and it can't test permissions: `tests/emulator/adapt.py` says what differs. Run it after changing a stage, a condition, an approval or the CLI.
- `make test-aws`: permissions and real builds, on real AWS, in about 10 minutes (set `AWS_PROFILE`, `AWS_REGION` and `TEST_REPOSITORY`; see the top of `tests/aws_test.sh`; `TOOL=opentofu` for OpenTofu). It creates and deletes a throwaway workspace with its own topics. `tests/aws/infra/probe.sh` runs inside its builds and tries what must be refused: add a probe there for every new deny. Run it before a release and after changing a policy, a role or the pipeline. It uses the deployed core stack, so update that first when `core.yaml` changes.

## Layout

- `src/templates/`: `core.yaml` (one per installation), `target-account.yaml` (each target account), `workspace.yaml` (one stack per workspace), `team.yaml` (one per team: policies and topics), `ci-access.yaml` (an OIDC role for one repository's pull-request CI, check pipelines only).
- `src/buildspecs/`: put inline into `workspace.yaml` by `tools/package.py`.
- `src/scripts/`: `terrarunner.sh` (plan/apply runner), `gate.sh` (decides whether a run needs approval; must never run code from the repository), `verify.sh` (checks the state and the plan's results before an approval or apply, and sends the approval message; same rule), `notify.sh` (email and Slack messages, and the failed-run notify build) and `install-iac.sh` (verified Terraform/OpenTofu install). Shipped as a runner bundle pinned by SHA-256.
- `src/keys/`: pinned HashiCorp and OpenTofu release-signing keys.
- `examples/`: `basic` and `admin-workspace` (the `workspaces.yaml`-driven admin workspace; `teams.tf` holds the team rules).
- `bin/terrarunner`: client CLI (runs on the user's machine; AWS CLI and jq), documented in the README. `skills/terrarunner/`: Claude Code skill for agents using it.
- `bin/terrarunner-pr-check`: plans a pull request's affected workspaces from CI and reports on the pull request (Bitbucket Code Insights or a GitHub comment). `make publish` uploads both scripts to `s3://<runner bucket>/cli/<version>/`. `examples/ci/` has the Bitbucket Pipelines and GitHub Actions files.
- Each workspace stack has a main pipeline `terrarunner-<ws>` and a check (plan-only) pipeline `terrarunner-<ws>_check`, plus viewer, operator and approver policies. With a drift schedule it also has `terrarunner-<ws>_drift`, a scheduled plan-only pipeline.

Template rules learned the hard way:
- No YAML anchors or aliases (CloudFormation rejects them).
- `Fn::Join` delimiters must be literal strings.
- Never change the `Description` of a named resource that CloudFormation replaces on description changes (e.g. `AWS::IAM::ManagedPolicy`): the replacement fails because the name already exists, and existing stacks can't be upgraded.
- Write IAM `Condition` blocks in block style, not flow style `{ ... }` with keys like `aws:SourceAccount`: the Terraform AWS provider's YAML parser rejects them when the admin workspace reads a stack's template back.

## What TerraRunner is

TerraRunner is an open-source, AWS-native way to run a Terraform/OpenTofu plan → approve → apply workflow from Ordinary Experts (MIT license). Describe what it does; don't compare it with other products in the README or announcements. Don't describe it as a "Terraform Cloud alternative" or "replacement": Terraform releases after 1.5.7 are under the BUSL license, which restricts products that compete with HashiCorp's paid offerings. Migrating off Terraform Cloud is a supported use case.

## Architectural constraints (from the spec)

- **No persistent compute.** No servers, containers, app servers or custom web UI. Use AWS managed services only. Avoid custom Lambda or other application code unless native AWS features can't do the job.
- **Install with CloudFormation.** The deliverables are reusable CloudFormation templates plus CodeBuild buildspecs.
- **Service mapping:** CodePipeline V2 (orchestration, manual approval, QUEUED execution mode), CodeBuild (Terraform execution), S3 (state, versioned and encrypted, with native S3 lockfiles from Terraform 1.10+), CodeConnections (Bitbucket/GitHub/GitLab, with no provider-specific API credentials), Secrets Manager or SSM (secrets), IAM roles (auth, with no long-lived credentials), CloudWatch Logs, SNS. EventBridge Scheduler starts drift checks.
- **Workspace = one pipeline + one S3 state key.** The workspace configuration format and how workspaces are provisioned are still open design decisions.
- **Plan integrity:** save the binary plan and a human-readable plan as encrypted artifacts. Apply must run that exact saved plan. Reject stale plans. Treat plans as sensitive data.
- **Security:** a central tooling account assumes cross-account deployment roles, with separate plan and apply roles where practical. Production approvals are restricted through IAM. Terraform versions and execution environments are pinned.
- **Neutral between Terraform and OpenTofu.** Both are first-class from the MVP on, and neither is the preferred default. Each workspace picks the binary (`terraform` or `tofu`) and pins a version for each workspace. Buildspecs, docs and examples must work with either, and names should say "Terraform/OpenTofu" (or something neutral like "IaC version") rather than assume one. Use standard CLI flags and S3 backends that both support: native S3 lockfiles need 1.10+ on either tool.
- Optional auto-apply for non-production environments. Support manual pipeline runs.

## MVP scope

The MVP is the plan, approval and apply pipeline with any CodeConnections provider (Bitbucket Cloud, GitHub, GitLab), plus: run options on manual runs (targeted `-target` and `-replace` plans), check pipelines and the client CLI, state backend provisioning, cross-account support, an example Terraform project, automated integration tests, installation and migration documentation, and a license. Don't build features listed as future enhancements (PR plans and comments, monorepo support, policy, cost estimation, Marketplace) unless asked. Don't try to reproduce every Terraform Cloud feature.
