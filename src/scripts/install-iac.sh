#!/usr/bin/env bash
# Install a pinned Terraform or OpenTofu release after verifying it.
#
# Usage: install-iac.sh <terraform|opentofu> <version> [dest_dir]
#   dest_dir defaults to /usr/local/bin. The binary is installed as
#   `terraform` or `tofu`.
#
# Verification, in order (any failure aborts before anything is installed):
#   1. The release's SHA256SUMS file carries a valid detached GPG signature
#      made by the pinned key fingerprint below (not just "some key in the
#      keyring"), checked against a throwaway keyring holding only that key.
#   2. The downloaded zip's SHA-256 matches its line in SHA256SUMS.
#
# Environment:
#   TERRARUNNER_KEYS_DIR  directory holding hashicorp.asc and opentofu.asc
#                         (default: ../keys relative to this script)
#   IAC_ARCH              amd64 or arm64 (default: from `uname -m`)

set -euo pipefail

HASHICORP_FPR="C874011F0AB405110D02105534365D9472D7468F"
OPENTOFU_FPR="E3E6E43D84CB852EADB0051D0C0AF313E5FD9F80"

die() { echo "install-iac: $*" >&2; exit 1; }

[[ $# -ge 2 ]] || die "usage: install-iac.sh <terraform|opentofu> <version> [dest_dir]"
tool="$1"
version="${2#v}"
dest="${3:-/usr/local/bin}"

[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be exact (X.Y.Z), got '$2'"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
keys_dir="${TERRARUNNER_KEYS_DIR:-$script_dir/../keys}"

if [[ -z "${IAC_ARCH:-}" ]]; then
  case "$(uname -m)" in
    x86_64) IAC_ARCH=amd64 ;;
    aarch64 | arm64) IAC_ARCH=arm64 ;;
    *) die "unsupported architecture $(uname -m)" ;;
  esac
fi

case "$tool" in
  terraform)
    binary=terraform
    base="https://releases.hashicorp.com/terraform/${version}"
    zip="terraform_${version}_linux_${IAC_ARCH}.zip"
    sums="terraform_${version}_SHA256SUMS"
    sig="${sums}.sig"
    key="$keys_dir/hashicorp.asc"
    fpr="$HASHICORP_FPR"
    ;;
  opentofu)
    binary=tofu
    base="https://github.com/opentofu/opentofu/releases/download/v${version}"
    zip="tofu_${version}_linux_${IAC_ARCH}.zip"
    sums="tofu_${version}_SHA256SUMS"
    sig="${sums}.gpgsig"
    key="$keys_dir/opentofu.asc"
    fpr="$OPENTOFU_FPR"
    ;;
  *) die "tool must be 'terraform' or 'opentofu', got '$tool'" ;;
esac

[[ -f "$key" ]] || die "signing key not found: $key"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for f in "$zip" "$sums" "$sig"; do
  curl -fsSL --retry 3 --proto '=https' --tlsv1.2 -o "$work/$f" "$base/$f" \
    || die "download failed: $base/$f"
done

# 1. Signature on SHA256SUMS, by the pinned fingerprint only.
export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --import "$key" 2>/dev/null || die "could not import $key"
status="$(gpg --batch --status-fd 1 --verify "$work/$sig" "$work/$sums" 2>/dev/null || true)"
# VALIDSIG <signing-key-fpr> ... <primary-key-fpr> (last field)
signer="$(awk '$2 == "VALIDSIG" { print $NF }' <<<"$status")"
[[ "$signer" == "$fpr" ]] \
  || die "SHA256SUMS signature check failed for $tool $version (signer '${signer:-none}', expected $fpr)"

# 2. Zip hash against the signed SHA256SUMS.
expected="$(awk -v f="$zip" '$2 == f { print $1 }' "$work/$sums")"
[[ -n "$expected" ]] || die "$zip is not listed in $sums"
actual="$(sha256sum "$work/$zip" | awk '{ print $1 }')"
[[ "$actual" == "$expected" ]] || die "checksum mismatch for $zip (got $actual, expected $expected)"

unzip -q -o "$work/$zip" "$binary" -d "$work/bin"
install -m 0755 "$work/bin/$binary" "$dest/$binary"
echo "install-iac: installed $tool $version ($IAC_ARCH) to $dest/$binary, signature by $fpr verified"
