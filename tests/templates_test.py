#!/usr/bin/env python3
"""Offline checks of the templates' policies (needs PyYAML, which cfn-lint installs).

With --policies DIR, also writes the target account policies as plain JSON,
for `aws iam simulate-custom-policy`.
"""
import json
import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
ACCOUNT = "111122223333"


class Loader(yaml.SafeLoader):
    pass


def tag(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode):
        value = loader.construct_scalar(node)
        return value if suffix == "Sub" else {suffix: value}
    if isinstance(node, yaml.SequenceNode):
        return {suffix: loader.construct_sequence(node, True)}
    return {suffix: loader.construct_mapping(node, True)}


Loader.add_multi_constructor("!", tag)


def load(name):
    return yaml.load((ROOT / "src/templates" / name).read_text(), Loader)["Resources"]


def plain(doc):
    """The policy with optional statements on and the pseudo parameters filled in."""
    doc = dict(doc, Statement=[s["If"][1] if "If" in s else s for s in doc["Statement"]])
    text = json.dumps(doc).replace('{"Ref": "ProtectedPrincipalArns"}', f'["arn:aws:iam::{ACCOUNT}:role/Admin"]')
    for k, v in {"${AWS::Partition}": "aws", "${AWS::AccountId}": ACCOUNT, "${RoleNameSuffix}": ""}.items():
        text = text.replace(k, v)
    return json.loads(text)


def strings(x):
    if isinstance(x, str):
        yield x
    elif isinstance(x, (dict, list)):
        for v in x.values() if isinstance(x, dict) else x:
            yield from strings(v)


def main():
    failed = False

    def check(name, ok):
        nonlocal failed
        print(("ok   " if ok else "FAIL ") + name)
        failed = failed or not ok

    target = load("target-account.yaml")
    protect = plain(target["ProtectPolicy"]["Properties"]["PolicyDocument"])
    boundary = plain(target["BoundaryPolicy"]["Properties"]["PolicyDocument"])
    plan = plain(target["PlanRole"]["Properties"]["Policies"][0]["PolicyDocument"])
    check("the boundary has every deny of ProtectPolicy",
          all(s in boundary["Statement"] for s in protect["Statement"]))
    for name, doc in (("ProtectPolicy", protect), ("BoundaryPolicy", boundary)):
        check(f"{name} fits a managed policy", len(json.dumps(doc, separators=(",", ":"))) < 5800)

    # Workspace code runs in plan and check builds.
    ws = load("workspace.yaml")
    for role, writes in (("PlanBuildRole", ["*/PlanOutput/*"]), ("CheckBuildRole", [])):
        found = []
        for s in ws[role]["Properties"]["Policies"][0]["PolicyDocument"]["Statement"]:
            s = s["If"][1] if "If" in s else s
            actions = s["Action"] if isinstance(s["Action"], list) else [s["Action"]]
            if any(a.startswith(("s3:Put", "s3:Delete", "s3:*")) for a in actions):
                found.append(s["Resource"]["Sub"][0].split("${Bucket}/")[1])
        check(f"{role} writes only {writes or 'nothing'}", found == writes)
    for name, res in ws.items():
        for p in res["Properties"].get("Policies", []) if res["Type"] == "AWS::IAM::Role" else []:
            for s in p["PolicyDocument"]["Statement"]:
                s = s["If"][1] if "If" in s else s
                if name != "PipelineRole" and "UseConnection" in str(s.get("Action")):
                    check(f"{name} {s['Sid']} uses the connection to read one repository only",
                          "FullRepositoryId" in str(s.get("Condition")) and "read_only" in str(s.get("Condition")))

    for role in ("PlanBuildRole", "CheckBuildRole"):
        check(f"{role} can't send notifications", "sns:" not in json.dumps(ws[role]))
    # They come from a build that runs workspace code: verify checks them and
    # passes them on.
    check("no plan build value goes into another action's settings",
          not any("#{Plan." in str(v) for p in ("Pipeline", "CheckPipeline")
                  for v in strings(ws[p]) if not v.startswith("#{Plan.HAS_CHANGES}")))
    check("only the schedule starts drift checks", all(
        "_drift" not in json.dumps(s["Resource"]) and "DriftPipeline" not in json.dumps(s["Resource"])
        for s in ws["OperatorPolicy"]["Properties"]["PolicyDocument"]["Statement"]))
    # Every resource a team's policies name is under the team's prefix.
    team = load("team.yaml")
    shared = ("ListPipelines", "Connection", "TeamConnections", "ConnectionHost", "LogsKey")
    for name in ("ViewerPolicy", "OperatorPolicy", "ApproverPolicy", "VariablesPolicy"):
        doc = team[name]["Properties"]["PolicyDocument"]
        rest = [s for s in (s["If"][1] if "If" in s else s for s in doc["Statement"]) if s["Sid"] not in shared]
        check(f"a team's {name} covers only the team's workspaces",
              all("${Team}-*" in r for s in rest for r in strings(s["Resource"])))
    for role in ("PlanStateRole", "CheckStateRole"):
        text = json.dumps([s for s in ws[role]["Properties"]["Policies"][0]["PolicyDocument"]["Statement"]
                           if "s3:Put" in str(s["Action"]) and not str(s["Resource"]).count(".tflock")])
        check(f"{role} can't write state", text == "[]")
    if sys.argv[1:2] == ["--policies"]:
        out = pathlib.Path(sys.argv[2])
        for name, doc in (("protect", protect), ("boundary", boundary), ("plan", plan)):
            (out / f"{name}.json").write_text(json.dumps(doc, separators=(",", ":")))
    return failed


sys.exit(main())
