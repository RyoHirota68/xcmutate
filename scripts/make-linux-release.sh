#!/bin/bash
# Builds the Linux release archive and checks it on example 8 before it is published.
#
#   scripts/make-linux-release.sh <checkout of xcmutate-action-test at the commit of example 8>
#
# Runs on Linux x86_64 in the swift:6.3 image (the jobs linux-archive of ci.yml and release.yml). Writes to
# .build/linux-release:
#   xcmutate-<version>-linux-x86_64.tar.gz          the executable (linked to the Swift runtime), LICENSE, THIRD_PARTY_NOTICES.md
#   xcmutate-<version>-linux-x86_64.tar.gz.sha256   `sha256sum` line of the archive
# Then it unpacks the archive and runs action/run.sh with it on the package Shop of example 8, which must give
# Killed 1, Survived 1. With TAG set (the release workflow), the tag must be v<version of the sources>.
set -euo pipefail
fail() { echo "make-linux-release: $*" >&2; exit 1; }
sample="$(cd "${1:?pass the checkout of example 8}" && pwd)"
cd "$(dirname "$0")/.."
[[ "$(uname -sm)" == "Linux x86_64" ]] || fail "runs on Linux x86_64, not on $(uname -sm)"
version="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/MutatorRunner/ToolInfo.swift)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no version in Sources/MutatorRunner/ToolInfo.swift"
[[ -z "${TAG:-}" || "$TAG" == "v$version" ]] || fail "the tag is $TAG, the sources say version $version"
name="xcmutate-$version-linux-x86_64"
out="$PWD/.build/linux-release"
mkdir -p "$out"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swift build -c release --product xcmutate
mkdir "$tmp/$name"
cp .build/release/xcmutate LICENSE THIRD_PARTY_NOTICES.md "$tmp/$name/"
tar -czf "$out/$name.tar.gz" -C "$tmp" "$name"
(cd "$out" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256" && sha256sum -c "$name.tar.gz.sha256")
mkdir "$tmp/check"
tar -xzf "$out/$name.tar.gz" -C "$tmp/check"
bin="$tmp/check/$name/xcmutate"
[[ "$("$bin" --version)" == "$version" ]] || fail "the unpacked executable does not print version $version"
ldd "$bin"
if ldd "$bin" | grep -q 'not found'; then fail "a library of the executable is missing"; fi
# The action's run step (action/run.sh), with the unpacked executable first on the PATH
action="$PWD/action"
cd "$sample"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$sample"
export PATH="$(dirname "$bin"):$PATH"
GITHUB_OUTPUT="$tmp/outputs" INPUT_SINCE=none INPUT_PACKAGE=Shop INPUT_FILES=Shop/Sources/Shop/Shipping.swift \
  INPUT_WORK_DIR="$tmp/work" INPUT_REPORT_DIRECTORY="$tmp/reports" "$action/run.sh"
for line in exit-code=0 undetected=1 score=0.5000; do
  grep -qx "$line" "$tmp/outputs" || fail "the outputs of action/run.sh have no line $line: $(tr '\n' ' ' <"$tmp/outputs")"
done
swift - "$tmp/reports/mutation.json" <<'SWIFT'
import Foundation
struct Report: Decodable {
    struct Result: Decodable { let status: String }
    let results: [Result]
}
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments.last!))
let report = try JSONDecoder().decode(Report.self, from: data)
precondition(report.results.map { $0.status }.sorted() == ["Killed", "Survived"])
SWIFT
echo "Linux archive passed example 8"
