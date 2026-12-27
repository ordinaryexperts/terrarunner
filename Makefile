# TerraRunner build, lint and publish.
#
#   make package        build/runner.zip + build/templates/*.yaml
#   make lint           cfn-lint, shellcheck, tflint (shellcheck and tflint run in Docker
#                       unless installed locally)
#   make test           offline runner tests with Terraform and OpenTofu (both must be installed)
#   make test-emulator  pipelines and CLI on AWS Emulator, in Docker (about a minute)
#   make test-aws       real pipelines and permissions in a sandbox AWS account (about 10 minutes)
#   make publish        upload the runner, templates and CLI (for CI) to the core stack's runner bucket
#   make urls           print template URLs and console quick-create links
#
# AWS commands use the usual AWS_PROFILE / AWS_REGION environment variables.

SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c

CORE_STACK ?= terrarunner-core
GIT_SHA := $(shell git rev-parse --short HEAD 2>/dev/null)
GIT_DIRTY := $(shell git status --porcelain 2>/dev/null | head -c1)
# A clean checkout of the release's tag is that version; anything else says which commit.
RELEASED := $(if $(GIT_DIRTY),,$(shell git tag --points-at HEAD 2>/dev/null | grep -Fx "v$$(cat VERSION)"))
VERSION ?= $(shell cat VERSION)$(if $(RELEASED),,$(if $(GIT_SHA),+$(GIT_SHA),-dev)$(if $(GIT_DIRTY),.dirty,))

SHELLCHECK ?= $(if $(shell command -v shellcheck),shellcheck,docker run --rm -v "$(CURDIR)":/mnt -w /mnt koalaman/shellcheck:v0.10.0)
TFLINT ?= $(if $(shell command -v tflint),tflint,docker run --rm -v "$(CURDIR)":/data -w /data ghcr.io/terraform-linters/tflint:v0.55.1)
SCRIPTS := src/scripts/terrarunner.sh src/scripts/install-iac.sh src/scripts/notify.sh src/scripts/gate.sh src/scripts/verify.sh bin/terrarunner bin/terrarunner-pr-check
TESTS := tests/runner_test.sh tests/notify_test.sh tests/gate_test.sh tests/verify_test.sh tests/cli_test.sh tests/teams_test.sh tests/aws_test.sh tests/emulator_test.sh tests/aws/infra/probe.sh tests/bin/aws tests/bin/iac
CLI := bin/terrarunner bin/terrarunner-pr-check

.PHONY: package lint lint-cfn lint-sh lint-tf test test-templates test-notify test-gate test-verify test-cli test-teams test-terraform test-opentofu test-emulator test-aws publish urls clean version

version:
	@echo $(VERSION)

package:
	python3 tools/package.py "$(VERSION)"

lint: lint-cfn lint-sh lint-tf

lint-cfn: package
	cfn-lint build/templates/*.yaml

lint-sh:
	$(SHELLCHECK) -x $(SCRIPTS) $(TESTS)

lint-tf:
	@for d in examples/*/; do echo "tflint $$d"; $(TFLINT) --chdir="$$d"; done

# No AWS account needed: real Terraform/OpenTofu, local state, a stand-in AWS CLI.
test: test-templates test-notify test-gate test-verify test-cli test-teams test-terraform test-opentofu

test-templates:
	tests/templates_test.py

# The admin workspace's team rules: TOOL=terraform (default) or opentofu.
test-teams:
	tests/teams_test.sh $(TOOL)

test-cli:
	tests/cli_test.sh

test-verify:
	tests/verify_test.sh

test-gate:
	tests/gate_test.sh

test-notify:
	tests/notify_test.sh

test-terraform test-opentofu: test-%:
	tests/runner_test.sh $*

# The pipelines and the CLI on AWS Emulator, in Docker. No AWS account needed.
test-emulator:
	tests/emulator_test.sh $(ARGS)

# On real AWS, in a sandbox account: see the top of the script.
test-aws:
	tests/aws_test.sh $(ARGS)

runner_bucket = $(shell aws cloudformation describe-stacks --stack-name $(CORE_STACK) \
  --query "Stacks[0].Outputs[?OutputKey=='RunnerBucket'].OutputValue" --output text)

publish: package
	@bucket="$(runner_bucket)"; [[ -n "$$bucket" && "$$bucket" != None ]] || { echo "core stack $(CORE_STACK) not found"; exit 1; }; \
	key="$$(cat build/runner.key)"; \
	aws s3 cp --only-show-errors build/runner.zip "s3://$$bucket/$$key"; \
	for t in build/templates/*.yaml; do \
	  aws s3 cp --only-show-errors "$$t" "s3://$$bucket/templates/$(VERSION)/$$(basename "$$t")"; \
	done; \
	for c in $(CLI); do \
	  aws s3 cp --only-show-errors "$$c" "s3://$$bucket/cli/$(VERSION)/$$(basename "$$c")"; \
	done; \
	echo "published $(VERSION) to s3://$$bucket"; \
	$(MAKE) --no-print-directory urls

urls:
	@bucket="$(runner_bucket)"; region="$$(aws configure get region || echo "$${AWS_REGION:-}")"; \
	base="https://$$bucket.s3.$$region.amazonaws.com/templates/$(VERSION)"; \
	for t in core target-account workspace team ci-access; do echo "$$t: $$base/$$t.yaml"; done; \
	echo "workspace quick-create: https://$$region.console.aws.amazon.com/cloudformation/home?region=$$region#/stacks/quickcreate?templateURL=$$base/workspace.yaml&stackName=terrarunner-ws-"

clean:
	rm -rf build
