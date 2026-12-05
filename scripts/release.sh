#!/usr/bin/env bash
# The decision of .github/workflows/release.yml.
#
#   scripts/release.sh version   # the next tag: the latest v<x>.<y>.<z> plus 0.0.1, or v0.0.1
#
# Acts on the repository in the current directory.
set -euo pipefail

version() {
  local latest
  latest="$(git tag --list 'v*' |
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
  *)
    echo "usage: scripts/release.sh version" >&2
    exit 2
    ;;
esac
