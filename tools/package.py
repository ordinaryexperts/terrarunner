#!/usr/bin/env python3
"""Package TerraRunner: build the runner bundle and the deployable templates.

Writes, under build/:
  runner.zip               scripts + pinned signing keys (byte-for-byte reproducible)
  runner.key               S3 key the bundle is published under
  templates/<name>.yaml    templates with the version, runner key/hash and
                           buildspecs filled in

The workspace template pins the runner bundle by SHA-256, and every build
checks the hash before running anything from the bundle.
"""
import hashlib
import pathlib
import re
import sys
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "src"
BUILD = ROOT / "build"
FIXED_TIME = (2020, 1, 1, 0, 0, 0)  # constant timestamps -> reproducible zip


def build_runner(version: str) -> tuple[pathlib.Path, str, str]:
    files = [
        (SRC / "scripts/terrarunner.sh", "terrarunner.sh"),
        (SRC / "scripts/install-iac.sh", "install-iac.sh"),
        (SRC / "scripts/notify.sh", "notify.sh"),
        (SRC / "scripts/gate.sh", "gate.sh"),
        (SRC / "scripts/verify.sh", "verify.sh"),
        *[(p, f"keys/{p.name}") for p in sorted((SRC / "keys").glob("*.asc"))],
    ]
    out = BUILD / "runner.zip"
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for path, name in files:
            info = zipfile.ZipInfo(name, FIXED_TIME)
            info.external_attr = 0o755 << 16 if name.endswith(".sh") else 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, path.read_bytes())
    sha = hashlib.sha256(out.read_bytes()).hexdigest()
    key = f"runner/{version}/runner-{sha[:12]}.zip"
    (BUILD / "runner.key").write_text(key + "\n")
    return out, sha, key


def inline_buildspecs(text: str) -> str:
    def repl(m: re.Match) -> str:
        indent, name = m.group(1), m.group(2)
        spec = (SRC / "buildspecs" / f"{name}.yml").read_text().rstrip("\n")
        return "\n".join(indent + line if line else "" for line in spec.splitlines())

    return re.sub(r"^([ \t]*)@@BUILDSPEC:([a-z]+)@@[ \t]*$", repl, text, flags=re.M)


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: package.py <version>", file=sys.stderr)
        return 2
    version = sys.argv[1]
    if not re.fullmatch(r"[0-9A-Za-z._+-]+", version):
        print(f"bad version {version!r}", file=sys.stderr)
        return 2
    (BUILD / "templates").mkdir(parents=True, exist_ok=True)
    _, sha, key = build_runner(version)
    for tpl in sorted((SRC / "templates").glob("*.yaml")):
        text = inline_buildspecs(tpl.read_text())
        text = (text.replace("@@VERSION@@", version)
                    .replace("@@RUNNER_KEY@@", key)
                    .replace("@@RUNNER_SHA256@@", sha))
        left = re.findall(r"@@[A-Z_:a-z]+@@", text)
        if left:
            print(f"{tpl.name}: unreplaced placeholders {sorted(set(left))}", file=sys.stderr)
            return 1
        (BUILD / "templates" / tpl.name).write_text(text)
    print(f"version {version}\nrunner  {key}\nsha256  {sha}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
