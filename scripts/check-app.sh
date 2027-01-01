#!/usr/bin/env bash
# Holds a built app to what a release promises. Signs and installs nothing.
#
#   scripts/check-app.sh <app> <version> signed|adhoc
#
# `signed` also holds it to WithMarfa's Developer ID, its notarization and the requirement macOS keeps permissions by.
set -euo pipefail

if (($# != 3)) || [[ "$3" != signed && "$3" != adhoc ]]; then
  echo "usage: scripts/check-app.sh <app> <version> signed|adhoc" >&2
  exit 2
fi
app="$1" version="$2" mode="$3"
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
failed=0

fail() {
  echo "::error::$1"
  failed=1
}

key() { plutil -extract "$1" raw -o - "$2" 2>/dev/null || true; }

info="${app}/Contents/Info.plist"
for expected in CFBundleIdentifier=so.marfa.apple-bridge CFBundleExecutable=apple-bridge \
  "CFBundleShortVersionString=${version}" "CFBundleVersion=${version}"; do
  got="$(key "${expected%%=*}" "${info}")"
  [[ "${got}" == "${expected#*=}" ]] || fail "${expected%%=*} is \"${got}\", not \"${expected#*=}\"."
done

codesign --verify --strict --deep "${app}" || fail "The signature doesn't verify."
details="$(codesign -dvv "${app}" 2>&1)"
grep -q '^CodeDirectory .*flags=0x[0-9a-f]*([^)]*runtime' <<<"${details}" || fail "The hardened runtime is off."
codesign -d --entitlements - --xml "${app}" 2>/dev/null | plutil -convert json -o "${work}/held.json" -
plutil -convert json -o "${work}/wanted.json" "${root}/App/AppleBridge.entitlements"
cmp -s "${work}/held.json" "${work}/wanted.json" || fail "The entitlements aren't those in App/AppleBridge.entitlements."
archs="$(lipo -archs "${app}/Contents/MacOS/apple-bridge")"
[[ "${archs}" == arm64 ]] || fail "The program is built for ${archs}, not arm64 alone."

if [[ "${mode}" == signed ]]; then
  team="$(sed -n 's/.*teamIdentifier = "\([A-Z0-9]*\)"$/\1/p' "${root}/Sources/AppleBridgeControl/BridgeProgram.swift")"
  # The designated requirement of every Developer ID copy already installed. A copy that doesn't meet it loses the
  # permissions people gave.
  requirement="identifier \"so.marfa.apple-bridge\" and anchor apple generic"
  requirement+=" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]"
  requirement+=" and certificate leaf[subject.OU] = \"${team}\""
  codesign --verify -R="${requirement}" "${app}" || fail "The app isn't signed by the Developer ID of team ${team}."
  grep -q '^Timestamp=' <<<"${details}" || fail "The signature has no secure timestamp."
  xcrun stapler validate "${app}" || fail "The app has no notarization ticket stapled."
  spctl --assess --type execute --verbose "${app}" || fail "Gatekeeper refuses the app."
fi

# Run from another folder, so anything it finds only by the path it was built at is missing.
moved="${work}/Moved here/Marfa Apple Bridge.app"
mkdir -p "$(dirname "${moved}")"
ditto "${app}" "${moved}"
if "${moved}/Contents/MacOS/apple-bridge" status --json >"${work}/status.json"; then
  shortcut="$(key permissions.2.allowURL "${work}/status.json")"
  [[ "${shortcut}" == file://*/Moved%20here/*/apple-bridge_AppleBridge.bundle/*.shortcut ]] ||
    fail "The moved app finds its Notes shortcut at \"${shortcut}\", not inside itself."
else
  fail "The moved app doesn't run."
fi

((failed == 0)) || exit 1
echo "$(basename "${app}") ${version} is as a release promises (${mode})."
