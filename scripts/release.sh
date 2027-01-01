#!/usr/bin/env bash
# Which version a release is.
#
#   scripts/release.sh version       # the next tag: the latest v<x>.<y>.<z> plus 0.0.1, or v0.0.1
#   scripts/release.sh check <tag>   # fails unless <tag>, which may be there already, is the next one
#
# Acts on the repository in the current directory.
set -euo pipefail

# The next tag, as if the tag given, if any, were not there yet.
version() {
  local latest
  latest="$(git tag --list 'v*' | grep -vxF "${1:-none}" |
    grep -E '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' |
    sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 || true)"
  if [[ -z "${latest}" ]]; then
    echo v0.0.1
    return
  fi
  local major minor patch
  IFS=. read -r major minor patch <<<"${latest}"
  echo "v${major}.${minor}.$((patch + 1))"
}

case "${1:-}" in
  version) version ;;
  check)
    next="$(version "${2:-}")"
    if [[ "${2:-}" != "${next}" ]]; then
      echo "::error::The next version is ${next}, and the tag is ${2:-missing}."
      exit 1
    fi
    ;;
  *)
    echo "usage: scripts/release.sh version | check <tag>" >&2
    exit 2
    ;;
esac
