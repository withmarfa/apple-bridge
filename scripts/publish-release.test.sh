#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
failed=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected $3, got $2"
    failed=1
  fi
}

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/bin" "${work}/files"
echo app >"${work}/files/marfa-apple-bridge-0.0.8.zip"
echo sums >"${work}/files/checksums.txt"
echo proof >"${work}/bundle.jsonl"

cat >"${work}/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$1 $2" >>"${FAKE}/log"
case "$1 $2" in
  "release view")
    case "${EXISTING}" in
      none) echo "release not found" >&2; exit 1 ;;
      unknown) echo "HTTP 502" >&2; exit 1 ;;
      *) echo "${EXISTING}" ;;
    esac
    ;;
  "release create")
    shift 3
    rm -rf "${FAKE}/release"
    mkdir "${FAKE}/release"
    for file in "$@"; do [[ -f "${file}" ]] && cp "${file}" "${FAKE}/release/"; done
    [[ "${BROKEN}" != upload ]] || echo changed >"${FAKE}/release/checksums.txt"
    ;;
  "release download") cp "${FAKE}/release"/* "$5/" ;;
  "attestation verify") [[ "${BROKEN}" != proof ]] ;;
  "release edit") [[ "${BROKEN}" != edit ]] ;;
esac
STUB
chmod +x "${work}/bin/gh"

# Prints how it ended, then the changes it asked GitHub for.
publish() {
  : >"${work}/log"
  local ended=published
  FAKE="${work}" EXISTING="$1" BROKEN="$2" GITHUB_REPOSITORY=example/repository PATH="${work}/bin:${PATH}" \
    "${root}/scripts/publish-release.sh" v0.0.8 "${work}/files" "${work}/bundle.jsonl" >/dev/null 2>&1 || ended=failed
  echo "${ended}:$(grep -E 'create|edit|delete|verify' "${work}/log" | sed 's/^[a-z]* //' | tr '\n' ' ')"
}

check "each file is verified before the release is public" "$(publish none no)" "published:create verify verify edit "
check "the release holds the files and the bundle under its name" \
  "$(cd "${work}/release" && echo *)" "attestation.sigstore.json checksums.txt marfa-apple-bridge-0.0.8.zip"
check "a draft a stopped run left is replaced" "$(publish true no)" "published:delete create verify verify edit "
check "a published release is left alone" "$(publish false no)" "failed:"
check "nothing is published on a guess" "$(publish unknown no)" "failed:"
check "a proof that doesn't hold withdraws the draft" "$(publish none proof)" "failed:create verify delete "
check "a file that changed on the way withdraws the draft" "$(publish none upload)" "failed:create delete "
check "a release that may be public is not deleted" "$(publish none edit)" "failed:create verify verify edit "

exit "${failed}"
