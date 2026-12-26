# Contributing to TerraRunner

Thanks for helping. Bug reports, docs fixes and pull requests are all welcome. For larger changes, please open an issue first so we can agree on the approach.

## Ground rules

These come from the design. The README's [How it works](README.md#how-it-works) and [Security model](README.md#security-model) sections summarize it.

- **AWS managed services only.** No servers, containers, databases or custom web UI. Avoid Lambda or other application code unless native AWS features can't do the job.
- **Installed with CloudFormation.** The deliverables are templates, buildspecs and the runner bundle.
- **Terraform and OpenTofu are equal.** Everything must work with both, and neither is the default. Use neutral names, such as "IaC version" rather than "Terraform version".
- **Plan integrity.** Apply runs only the saved, approved plan. Never re-plan at apply or pass extra flags there.
- **Plans and state are sensitive.** Never log or export attribute values.

## Development

```sh
make package   # build/runner.zip and build/templates/*.yaml
make lint      # cfn-lint, shellcheck, tflint (Docker is used if shellcheck/tflint aren't installed)
make test      # offline tests; needs terraform and tofu (1.10 or later) installed
make test-emulator  # pipelines and the CLI on AWS Emulator, in Docker (about 90 seconds)
make test-aws  # real pipelines and permissions in a sandbox AWS account (about 10 minutes)
make publish   # upload to your core stack's runner bucket (uses AWS_PROFILE / AWS_REGION)
```

Deploy only the templates in `build/templates/`. The ones in `src/templates/` contain placeholders that `make package` fills in.

`make test` runs the runner's plan and apply steps with real Terraform and OpenTofu, local state and a stand-in AWS CLI (`tests/`). It covers what apply must refuse. It can't cover IAM, KMS, bucket policies or CodePipeline.

`make test-emulator` runs the real pipeline definitions, approvals and CLI on [AWS Emulator](https://github.com/aws/aws-emulator), without an AWS account. The builds are stand-ins, and it doesn't test permissions.

`make test-aws` covers permissions and the real builds. In an AWS account with a core stack, it creates a throwaway workspace, runs its real pipelines, and deletes it. The workspace's code tries what must be refused, from inside the plan, check and apply builds (`tests/aws/infra/probe.sh`). The top of `tests/aws_test.sh` lists what it needs. Use a sandbox account: it briefly creates an apply role that may manage IAM, capped by TerraRunner's permissions boundary. Run it when you change a policy, a role or the pipeline, add a probe for each new deny, and say in the pull request what you ran.

### Template rules learned the hard way

- No YAML anchors or aliases (CloudFormation rejects them).
- `Fn::Join` delimiters must be literal strings.
- Write IAM `Condition` blocks in block style, not flow style `{ ... }`. The Terraform AWS provider's YAML parser rejects flow style when the admin workspace reads a stack's template back.
- Don't change the `Description` of named IAM managed policies. CloudFormation replaces the policy, the replacement fails because the name already exists, and existing stacks can't be upgraded.
- Every resource name derived from a workspace must stay unique across workspaces. Workspace names are `[a-z0-9-]`, so derived names use `_` before a fixed suffix (`terrarunner-<ws>_check`) to stay clear of every workspace name. Don't add a `-suffix` that a workspace name could end with.

## Pull requests

- Keep each change focused, and update the README when behaviour changes.
- Add user-visible changes to the top section of [CHANGELOG.md](CHANGELOG.md). Mark breaking changes **Breaking**, with the upgrade steps.
- `make lint` and `make test` must pass. Add a test for each thing apply must refuse.
- By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
