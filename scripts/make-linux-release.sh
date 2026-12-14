#!/bin/bash
# Run in swift:6.3 on Linux. The argument is the checkout of example 8.
set -euo pipefail
sample="$(cd "${1:?pass the sample repository directory}" && pwd)"
cd "$(dirname "$0")/.."
[[ "$(uname -sm)" == "Linux x86_64" ]]
version="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/MutatorRunner/ToolInfo.swift)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ -z "${TAG:-}" || "$TAG" == "v$version" ]]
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
[[ "$("$bin" --version)" == "$version" ]]
ldd "$bin"
# Exercise the same argument construction as the composite action, using only the unpacked binary.
action="$PWD/action"
cd "$sample"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$sample"
export PATH="$(dirname "$bin"):$PATH"
GITHUB_OUTPUT="$tmp/outputs" INPUT_SINCE=none INPUT_PACKAGE=Shop INPUT_FILES=Shop/Sources/Shop/Shipping.swift \
  INPUT_WORK_DIR="$tmp/work" INPUT_REPORT_DIRECTORY="$tmp/reports" "$action/run.sh"
grep -qx 'exit-code=0' "$tmp/outputs"
grep -qx 'undetected=1' "$tmp/outputs"
grep -qx 'score=0.5000' "$tmp/outputs"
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
