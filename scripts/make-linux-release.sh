#!/bin/bash
# Builds the Linux release archive of the toolchain it runs with and checks it on example 8 before it is published.
#
#   scripts/make-linux-release.sh <checkout of xcmutate-action-test at the commit of example 8>
#
# Runs on Linux x86_64 in a swift Docker image (the jobs linux-archive of ci.yml and release.yml, once in swift:6.3
# and once in swift:6.4). The executable is linked to the Swift runtime of that toolchain (/usr/lib/swift/linux) and
# starts only with it, so each toolchain gets its own archive. Writes to .build/linux-release:
#   xcmutate-<version>-linux-x86_64-swift<major.minor>.tar.gz   the executable, LICENSE, THIRD_PARTY_NOTICES.md
#   xcmutate-<version>-linux-x86_64.tar.gz                      with Swift 6.3 only: the same executable under the
#                                                               name of 0.20.0, for downloads written for that release
#   and a .sha256 file (`sha256sum` line) for each.
# Then it installs the archive with the action's install step (action/install.sh, from these files instead of the
# release), checks that the step chose the archive of this toolchain, and runs the action's run step with it on the
# package Shop of example 8, which must give Killed 1, Survived 1. Needs curl (the swift images have none). With TAG
# set (the release workflow), the tag must be v<version of the sources>.
set -euo pipefail
fail() { echo "make-linux-release: $*" >&2; exit 1; }
sample="$(cd "${1:?pass the checkout of example 8}" && pwd)"
cd "$(dirname "$0")/.."
[[ "$(uname -sm)" == "Linux x86_64" ]] || fail "runs on Linux x86_64, not on $(uname -sm)"
version="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/MutatorRunner/ToolInfo.swift)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "no version in Sources/MutatorRunner/ToolInfo.swift"
[[ -z "${TAG:-}" || "$TAG" == "v$version" ]] || fail "the tag is $TAG, the sources say version $version"
toolchain="$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)"
[[ -n "$toolchain" ]] || fail "no Swift version in swift --version"
command -v curl >/dev/null || fail "needs curl, for the action's install step (apt-get install -y curl)"
name="xcmutate-$version-linux-x86_64-swift$toolchain"
out="$PWD/.build/linux-release"
mkdir -p "$out"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swift build -c release --product xcmutate
archive() {   # archive <name>: the executable and the notices in a directory <name>, packed with its .sha256 file
  mkdir "$tmp/$1"
  cp .build/release/xcmutate LICENSE THIRD_PARTY_NOTICES.md "$tmp/$1/"
  tar -czf "$out/$1.tar.gz" -C "$tmp" "$1"
  (cd "$out" && sha256sum "$1.tar.gz" > "$1.tar.gz.sha256" && sha256sum -c "$1.tar.gz.sha256")
}
archive "$name"
if [[ "$toolchain" == 6.3 ]]; then archive "xcmutate-$version-linux-x86_64"; fi
# The action's install step, from these archives: it must choose the one of this toolchain, and its executable must
# start and print the version
TOOL_DIR="$tmp/tool" ACTION_PATH="$PWD" ACTION_REPOSITORY=none/none INPUT_VERSION="$version" RELEASE_BASE_URL="file://$out" \
  GITHUB_PATH="$tmp/path" "$PWD/action/install.sh" install | tee "$tmp/install.log"
grep -q "downloading file://$out/$name.tar.gz\$" "$tmp/install.log" || fail "the install step did not download $name.tar.gz first"
grep -q "downloading file://$out/xcmutate-$version-linux-x86_64.tar.gz" "$tmp/install.log" && fail "the install step went on to the archive without a toolchain"
# Its cache is kept per toolchain, so that a job in another image does not restore this executable
key="$(TOOL_DIR="$tmp/tool" ACTION_PATH="$PWD" ACTION_REPOSITORY=none/none INPUT_VERSION="$version" GITHUB_OUTPUT=/dev/stdout \
  "$PWD/action/install.sh" key | sed -n 's/^key=//p')"
[[ "$key" == "release-$version-swift$toolchain" ]] || fail "the cache key of the install step is $key, not release-$version-swift$toolchain"
bin="$tmp/tool/bin/xcmutate"
[[ "$("$bin" --version)" == "$version" ]] || fail "the installed executable does not print version $version"
ldd "$bin"
if ldd "$bin" | grep -q 'not found'; then fail "a library of the executable is missing"; fi
# The action's run step (action/run.sh), with the installed executable first on the PATH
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
echo "Linux archive $name passed example 8"
