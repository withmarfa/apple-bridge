#!/usr/bin/env bash
# Publishes the release of a tag from a draft, once the draft holds exactly the files given and their attestation.
#
#   scripts/publish-release.sh <tag> <folder> <attestation bundle>
#
# The draft is read back and each file in it checked against the bundle, as the connector host does before it runs
# the app. A failure before the release is public deletes the draft and keeps the tag. Needs GH_TOKEN and
# GITHUB_REPOSITORY.
set -euo pipefail

if (($# != 3)); then
  echo "usage: scripts/publish-release.sh <tag> <folder> <attestation bundle>" >&2
  exit 2
fi
tag="$1" folder="$2" bundle="$3"
proof=attestation.sigstore.json
work="$(mktemp -d)"
drafted=false

finish() {
  local status=$?
  if ((status != 0)) && [[ "${drafted}" == true ]]; then
    gh release delete "${tag}" --yes || echo "::error::The draft of ${tag} is still there. Delete it."
  fi
  rm -rf "${work}"
}
trap finish EXIT

if state="$(gh release view "${tag}" --json isDraft --jq .isDraft 2>"${work}/view.txt")"; then
  if [[ "${state}" != true ]]; then
    echo "::error::${tag} is already published, and a release is never replaced."
    exit 1
  fi
  gh release delete "${tag}" --yes
elif ! grep -q "release not found" "${work}/view.txt"; then
  echo "::error::GitHub didn't say whether ${tag} has a release: $(cat "${work}/view.txt")"
  exit 1
fi

mkdir "${work}/files" "${work}/held"
cp "${folder}"/* "${work}/files/"
cp "${bundle}" "${work}/files/${proof}"

drafted=true
# No `--target`: the tag names the commit.
gh release create "${tag}" "${work}/files"/* --draft --verify-tag --title "${tag}" --generate-notes
gh release download "${tag}" --dir "${work}/held"
diff -r "${work}/files" "${work}/held"
for file in "${work}/held"/*; do
  [[ "$(basename "${file}")" == "${proof}" ]] && continue
  gh attestation verify "${file}" --bundle "${work}/held/${proof}" --repo "${GITHUB_REPOSITORY}" \
    --cert-identity "https://github.com/${GITHUB_REPOSITORY}/.github/workflows/release.yml@refs/tags/${tag}" \
    --cert-oidc-issuer https://token.actions.githubusercontent.com \
    --source-ref "refs/tags/${tag}" --deny-self-hosted-runners
done
# After this the release may be public even if the command fails, so it is not deleted.
drafted=false
gh release edit "${tag}" --draft=false --latest
