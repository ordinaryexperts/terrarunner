#!/usr/bin/env python3
"""Adapt the packaged templates to what AWS Emulator supports: adapt.py OUT_DIR.

Kept: every role, project, stage, condition, approval, variable and event rule.
Changed:
  - the core and team stacks have no Slack channel resource (their topics stay)
  - sources come from S3, not a repository connection
  - every build is a stand-in: the emulator imitates a small shell, without the
    AWS CLI or jq. run.env in the source says what the builds report
  - no artifact bucket policy: the emulator refuses plan artifacts that AWS
    allows. aws_test.sh tests that policy
  - no HTTPS-only rule on the topics: the emulator applies it to HTTPS requests too
  - timeouts passed as parameters are plain numbers
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
OUT = pathlib.Path(sys.argv[1])

def build(exports="", commands=(), files=()):
    lines = ["version: 0.2"]
    if exports:
        lines += ["env:", f"  exported-variables: [{exports}]"]
    lines += ["phases:", "  build:", "    commands:"] + [f"      - {c}" for c in (". ./run.env", *commands)]
    if files:
        lines += ["artifacts:", f"  files: [{', '.join(files)}]"]
    return "\n".join(lines) + "\n"


PLAN = build(
    "PLAN_SHA256, INPUTS_SHA256, HAS_CHANGES, STATE_VERSION, SUMMARY, SUMMARY_SHA256",
    ["cat plan.log", 'test "$PLAN_OK" = true'],
    ["run.env", "summary.json"],
)
BUILDS = {
    "GateProject": build("MANUAL_RUN, RUN_SOURCE, RUN_OPTIONS"),
    "PlanProject": PLAN,
    "CheckProject": PLAN,
    "VerifyProject": build("SUMMARY, PLAN_SHA256, INPUTS_SHA256, BUILD_URL", ['test "$VERIFY_OK" = true']),
    "ApplyProject": build(commands=['echo "APPLIED $EXPECTED_PLAN_SHA256 $EXPECTED_INPUTS_SHA256"']),
}


def replace(text, pattern, new, count):
    text, n = re.subn(pattern, new, text, flags=re.M)
    if n != count:
        sys.exit(f"adapt.py: {pattern!r} matched {n} times, not {count}: the template changed")
    return text


def spec(text, project, body):
    """Replace a CodeBuild project's inline buildspec."""
    start = text.index(f"  {project}:\n    Type: AWS::CodeBuild::Project")
    at = text.index("        BuildSpec: |\n", start) + len("        BuildSpec: |\n")
    end = at + re.match(r"(?:(?:          .*)?\n)*", text[at:]).end()
    return text[:at] + "".join(f"          {line}\n" for line in body.splitlines()) + "\n" + text[end:]


core = (ROOT / "build/templates/core.yaml").read_text()
team = (ROOT / "build/templates/team.yaml").read_text()
team = replace(team, r"^  SlackChannel:\n(?:(?:    .*)?\n)*?(?=  # ---- Who)", "", 1)
core = replace(core, r"^  SlackChannel:\n(?:(?:    .*)?\n)*?(?=  # ---- Source)", "", 1)
INSECURE = (
    r"^          - Sid: DenyInsecureTransport\n            Effect: Deny\n            Principal: \"\*\"\n            Action: sns:Publish\n"
    r"(?:            .*\n)+"
)
PUBLISH = '          - { Sid: Publish, Effect: Allow, Principal: { AWS: !Ref AWS::AccountId }, Action: sns:Publish, Resource: "*" }\n'
core = replace(core, INSECURE, PUBLISH, 2)
team = replace(team, INSECURE, PUBLISH, 2)
(OUT / "team.yaml").write_text(team)
core = replace(core, r"^  ArtifactBucketPolicy:\n(?:(?:    .*)?\n)*?(?=  # Runner bundle)", "", 1)
(OUT / "core.yaml").write_text(core)

ws = (ROOT / "build/templates/workspace.yaml").read_text()
ws = replace(ws, r"TimeoutInMinutes: !Ref Apply(?:Build)?TimeoutMinutes", "TimeoutInMinutes: 60", 1)
ws = replace(ws, r"TimeoutInMinutes: !Ref ApprovalTimeoutMinutes", "TimeoutInMinutes: 60", 2)
ws = replace(
    ws,
    r'Provider: CodeStarSourceConnection, Version: "1" \}\n( +)Configuration:\n(?:\1  .*\n)+',
    r'Provider: S3, Version: "1" }\n\1Configuration: '
    r'{ S3Bucket: terrarunner-test-source, S3ObjectKey: !Sub "${WorkspaceName}.zip", PollForSourceChanges: false }\n',
    4,
)
ws = replace(ws, r"^      Triggers:\n(?:        .*\n)+", "", 1)
for project, body in BUILDS.items():
    ws = spec(ws, project, body)
(OUT / "workspace.yaml").write_text(ws)
