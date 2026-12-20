#!/bin/bash
# Step of the GitHub Action (action.yml): puts the xcmutate executable into $TOOL_DIR/bin and that on the PATH.
#
#   install.sh key      prints what the tool's cache is keyed by (to $GITHUB_OUTPUT as `key`)
#   install.sh install  uses the cached executable, or downloads the release binary, or builds from the sources
#
# Environment: INPUT_VERSION ("" | "source" | <version>), ACTION_REF (the ref the action was called with),
# ACTION_PATH (the checkout of the action; default $GITHUB_ACTION_PATH), ACTION_REPOSITORY (<owner>/<name>), TOOL_DIR
# (default $RUNNER_TEMP/xcmutate-tool), GH_TOKEN (optional), RELEASE_BASE_URL (optional: where the release's files are,
# default https://github.com/<ACTION_REPOSITORY>/releases/download/v<version>; scripts/make-linux-release.sh points it
# at the archives it has just built).
set -euo pipefail

MODE="${1:-install}"
ACTION_PATH="${ACTION_PATH:-${GITHUB_ACTION_PATH:?}}"
TOOL_DIR="${TOOL_DIR:-${RUNNER_TEMP:?}/xcmutate-tool}"
VERSION="${INPUT_VERSION:-}"
VERSION="${VERSION#v}"                 # "v0.13.0" and "0.13.0" are the same version
REF="${ACTION_REF:-}"
# A version that the workflow names must be that version, or the step fails. Only a version that was not named
# (the action was called by a tag) may be built from the action's own sources instead: they are that tag's.
NAMED=0
if [[ -n "$VERSION" && "$VERSION" != "source" ]]; then NAMED=1; fi
if [[ -z "$VERSION" ]]; then
  # The action was called by a release tag: that release. Anything else (a branch, a commit): the sources.
  if [[ "$REF" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then VERSION="${REF#v}"; else VERSION="source"; fi
fi

# The release archive of this platform, and the commands that differ on Linux
platform=macos-universal
swift_command=(xcrun swift)
checksum=(shasum -a 256)
if [[ "$(uname -s)" == Linux ]]; then
  platform="linux-$(uname -m)"
  swift_command=(swift)
  checksum=(sha256sum)
fi
# The archives to try, in order. On Linux the executable is linked to the Swift runtime of one toolchain: after 0.20.0
# a release has one archive per toolchain (linux-x86_64-swift6.3, linux-x86_64-swift6.4), the one of the runner's
# `swift --version` first; then the archive without a toolchain in its name (0.20.0: built with Swift 6.3).
platforms=("$platform")
if [[ "$platform" == linux-* ]]; then
  toolchain="$({ swift --version 2>/dev/null || true; } | sed -n 's/.*Swift version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)"
  if [[ -n "$toolchain" ]]; then platforms=("$platform-swift$toolchain" "$platform"); fi
fi

# What the sources of the action's checkout are (it is an unpacked archive, not a git clone)
source_hash() {
  (cd "$ACTION_PATH" && find Package.swift Package.resolved Sources -type f -print0 | sort -z | xargs -0 "${checksum[@]}" | "${checksum[@]}" | cut -c1-16)
}

if [[ "$MODE" == "key" ]]; then
  if [[ "$VERSION" == "source" ]]; then
    # No Swift on the runner is said by the install step (require_swift), not here
    key="source-$(source_hash)-$({ "${swift_command[@]}" --version 2>/dev/null || true; } | "${checksum[@]}" | cut -c1-8)"
  else
    key="release-$VERSION"
    # A Linux executable runs with its own toolchain's runtime only: jobs on another toolchain keep another cache
    if [[ -n "${toolchain:-}" ]]; then key="$key-swift$toolchain"; fi
  fi
  echo "key=$key" >>"$GITHUB_OUTPUT"
  echo "bin=$TOOL_DIR/bin" >>"$GITHUB_OUTPUT"   # the directory that the cache step keeps
  echo "xcmutate: $VERSION (cache key $key)"
  exit 0
fi

BIN="$TOOL_DIR/bin"
mkdir -p "$BIN"

# The sources need Swift 6.3 or newer (Package.swift). Said before the build starts, with what the runner has: the
# error of the package manager names the tools version and not what to do about it.
require_swift() {
  local version major minor
  version="$({ "${swift_command[@]}" --version 2>/dev/null || true; } | sed -n 's/.*Swift version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)"
  major="${version%%.*}"; minor="${version#*.}"
  if [[ "$platform" == linux-* ]]; then
    if [[ -z "$version" ]] || (( major < 6 || (major == 6 && minor < 3) )); then
      echo "::error::xcmutate: building the tool from its sources needs Swift 6.3 or newer (swift --version: ${version:-no Swift toolchain}). Run the job in a container such as swift:6.3, or install a Swift toolchain before this step."
      exit 2
    fi
    return
  fi
  if [[ -z "$version" ]]; then
    echo "::error::xcmutate: no Swift toolchain was found on this runner (xcrun swift --version). Building the tool from its sources needs Swift 6.3 or newer (checked with Xcode 26.6 and 27.2); name a release with the input \"version\" to download the binary instead."
    exit 2
  fi
  if (( major < 6 || (major == 6 && minor < 3) )); then
    echo "::error::xcmutate: this runner has Swift $version ($(xcodebuild -version 2>/dev/null | head -1)); building the tool from its sources needs Swift 6.3 or newer. Name a release with the input \"version\" (its binary is downloaded and needs no build), or select a newer Xcode before this step (sudo xcode-select -s /Applications/Xcode_<version>.app; installed: $(ls /Applications 2>/dev/null | grep -i '^xcode' | tr '\n' ' '))."
    exit 2
  fi
}

build_from_source() {
  require_swift
  echo "xcmutate: building from the sources of the action ($ACTION_PATH)"
  swift build -c release --product xcmutate --package-path "$ACTION_PATH" --scratch-path "$TOOL_DIR/build"
  cp "$TOOL_DIR/build/release/xcmutate" "$BIN/xcmutate"
}

# Downloads, checks and unpacks the archive of one platform name, and keeps its executable if it starts here
download_archive() {
  local name="xcmutate-$VERSION-$1"
  local base="${RELEASE_BASE_URL:-https://github.com/$ACTION_REPOSITORY/releases/download/v$VERSION}"
  local temp
  temp="$(mktemp -d)"
  local auth=()
  # A private repository serves release assets only to an authenticated request
  if [[ -n "${GH_TOKEN:-}" && -z "${RELEASE_BASE_URL:-}" ]]; then auth=(-H "Authorization: Bearer $GH_TOKEN"); fi
  echo "xcmutate: downloading $base/$name.tar.gz"
  curl -fsSL --retry 3 ${auth[@]+"${auth[@]}"} -o "$temp/$name.tar.gz" "$base/$name.tar.gz" || return 1
  curl -fsSL --retry 3 ${auth[@]+"${auth[@]}"} -o "$temp/$name.tar.gz.sha256" "$base/$name.tar.gz.sha256" || return 1
  (cd "$temp" && "${checksum[@]}" -c "$name.tar.gz.sha256") || { echo "xcmutate: the checksum of $name.tar.gz does not match" >&2; return 1; }
  tar -xzf "$temp/$name.tar.gz" -C "$temp" || return 1
  # The Linux executable is linked to the Swift runtime of one toolchain's images (/usr/lib/swift/linux); on a runner
  # without it the executable does not start
  if ! "$temp/$name/xcmutate" --version >/dev/null; then
    echo "xcmutate: the executable of $name.tar.gz does not start on this runner" >&2
    return 1
  fi
  cp "$temp/$name/xcmutate" "$BIN/xcmutate" || return 1
  rm -rf "$temp"
}

download_release() {
  if ! command -v curl >/dev/null; then
    echo "xcmutate: curl is not installed on this runner, so the release cannot be downloaded (the swift Docker images have no curl)" >&2
    return 1
  fi
  local candidate
  for candidate in "${platforms[@]}"; do
    if download_archive "$candidate"; then return 0; fi
  done
  return 1
}

CACHED=""
if [[ -x "$BIN/xcmutate" ]]; then CACHED="$("$BIN/xcmutate" --version 2>/dev/null || true)"; fi
if [[ -n "$CACHED" && "$VERSION" != "source" && "$CACHED" != "$VERSION" ]]; then
  # A cache that holds another version than the one asked for is not used
  echo "xcmutate: the cached executable is version $CACHED, not $VERSION; installing again"
  mv "$BIN/xcmutate" "$BIN/xcmutate.other"
  CACHED=""
fi
if [[ -n "$CACHED" ]]; then
  echo "xcmutate: using the cached executable"
elif [[ "$VERSION" == "source" ]]; then
  build_from_source
elif ! download_release; then
  if [[ "$NAMED" == 1 ]]; then
    echo "::error::xcmutate $VERSION could not be downloaded from the releases of $ACTION_REPOSITORY, or it does not start on this runner (the messages above say which). The input \"version\" names a release (with or without a leading v); leave it empty to use the version of the action's own ref, or set it to \"source\" to build the action's sources."
    exit 1
  fi
  echo "::notice::xcmutate $VERSION could not be downloaded as a release binary, or it does not start on this runner; building from the sources of the action's ref ($REF) instead."
  build_from_source
fi

echo "xcmutate $("$BIN/xcmutate" --version)"
echo "$BIN" >>"$GITHUB_PATH"
