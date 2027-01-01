#!/usr/bin/env bash
# Builds "Marfa Apple Bridge.app" for Apple silicon and signs it.
#
#   scripts/build-app.sh <version> <identity> <folder>
#
# <version> is a release's number, such as 0.0.8. <identity> is a signing identity as `codesign --sign` takes it, or
# `-` to sign ad hoc, for a build that isn't released. The app goes into <folder> and replaces one already there.
# Set SWIFTPM_BUILD_DIR to build somewhere other than .build.
set -euo pipefail

if (($# != 3)) || [[ ! "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo "usage: scripts/build-app.sh <version, such as 0.0.8> <signing identity, or -> <folder>" >&2
  exit 2
fi
version="$1" identity="$2"
mkdir -p "$3"
folder="$(cd "$3" && pwd)"
cd "$(dirname "$0")/.."

build=(swift build --disable-keychain --configuration release --arch arm64 --product apple-bridge)
"${build[@]}"
products="$("${build[@]}" --show-bin-path)"

app="${folder}/Marfa Apple Bridge.app"
rm -rf "${app}"
mkdir -p "${app}/Contents/MacOS" "${app}/Contents/Resources"
cp App/Info.plist "${app}/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion; do
  plutil -insert "${key}" -string "${version}" "${app}/Contents/Info.plist"
done
cp "${products}/apple-bridge" "${app}/Contents/MacOS/"
# The debug map holds the paths of the machine that built it.
strip -S -x "${app}/Contents/MacOS/apple-bridge"
ditto "${products}/apple-bridge_AppleBridge.bundle" "${app}/Contents/Resources/apple-bridge_AppleBridge.bundle"

timestamp=--timestamp
if [[ "${identity}" == - ]]; then timestamp=--timestamp=none; fi
codesign --force --options runtime "${timestamp}" --entitlements App/AppleBridge.entitlements \
  --sign "${identity}" "${app}"
echo "Built ${app}"
