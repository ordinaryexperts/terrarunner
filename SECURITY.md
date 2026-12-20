# Security policy

TerraRunner handles infrastructure state, saved plans and cloud credentials, so we take security reports seriously.

## Reporting a vulnerability

Please **don't open a public issue**. Instead, use GitHub's private vulnerability reporting: go to the repository's **Security** tab and choose **Report a vulnerability**.

Include what you found, how to reproduce it, and the version (the `Version` output of your workspace or core stack). We aim to acknowledge reports within a few business days.

## Supported versions

TerraRunner is pre-1.0. Security fixes go into the latest release only.

## Scope

Examples of what we want to hear about:
- Ways to apply a plan other than the approved one, or to skip approval.
- Ways for a workspace, check run or the people who can start runs to read or change state, saved plans or variables they shouldn't.
- Ways for workload code to escalate through TerraRunner's roles.
- Secrets or plan values showing up in logs, exported variables or notifications.

Some things are documented as part of the trust model rather than treated as vulnerabilities:
- Anyone who can edit a workspace's stack, pipeline or CodeBuild projects effectively has its apply rights.
- Code planned in a check run can read that workspace's variables and anything its plan role can read.
