#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
release="${root}/scripts/release.sh"
failed=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected $3, got $2"
    failed=1
  fi
}

repo="$(mktemp -d)"
trap 'rm -rf "${repo}"' EXIT
git -C "${repo}" init -q
git -C "${repo}" -c user.email=fixture@example.invalid -c user.name=Fixture -c commit.gpgsign=false \
  commit -q --allow-empty -m base

next() { (cd "${repo}" && "${release}" version); }
tag() { git -C "${repo}" tag "$1"; }

check "no tags start at v0.0.1" "$(next)" v0.0.1
tag pre-rebase-1245
tag 0.9.0
check "tags that are not v<x>.<y>.<z> do not count" "$(next)" v0.0.1
tag v0.0.1
check "a release adds 0.0.1" "$(next)" v0.0.2
tag v0.0.9
tag v0.0.10
check "the patch compares as a number" "$(next)" v0.0.11
tag v0.1.0
tag v0.2.0-rc.1
check "the latest counts, whatever came before; a prerelease does not" "$(next)" v0.1.1
tag v01.0.0
check "a leading zero is not a version" "$(next)" v0.1.1

checks() { (cd "${repo}" && "${release}" check "$@" >/dev/null) && echo yes || echo no; }
check "the next version is taken before its tag is there" "$(checks v0.1.1)" yes
tag v0.1.1
check "the next version is taken once its tag is there" "$(checks v0.1.1)" yes
check "a version left out is refused" "$(checks v0.1.3)" no
check "an earlier version is refused" "$(checks v0.0.10)" no
check "a tag that is not a version is refused" "$(checks v0.2.0-rc.1)" no
check "no tag is refused" "$(checks)" no

out="$(cd "${repo}" && "${release}" bogus 2>&1)" && status=0 || status=$?
check "an unknown step is refused with usage" "${status}:${out}" "2:usage: scripts/release.sh version | check <tag>"

exit "${failed}"
