#!/usr/bin/env bash
# The workflow expressions below are matched literally.
# shellcheck disable=SC2016
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
classifier="${root}/scripts/ci-changes.sh"
failed=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected $3, got $2"
    failed=1
  fi
}

runs() {
  local what="$1" want="$2"
  shift 2
  if (($# == 0)); then
    check "${what}" "$(: | "${classifier}" -)" "${want}"
  else
    check "${what}" "$(printf '%s\0' "$@" | "${classifier}" -)" "${want}"
  fi
}

runs "a README in a subfolder" false docs/README.md
runs "top-level documentation and the licence" false README.md AGENTS.md LICENSE
runs "a pull request template" false .github/PULL_REQUEST_TEMPLATE.md
runs "the description check's workflow, which its test reads" true .github/workflows/pr-description.yml
runs "Dependabot's settings" false .github/dependabot.yml
runs "agent settings" false .claude/settings.json
runs "Codex's settings" false .codex/config.toml
runs "a skill's script" false .claude/skills/wm-github/helper.py
runs "a Git hook" false .githooks/pre-push
runs "an issue template" false .github/ISSUE_TEMPLATE/bug.yml
runs "a fixture under agent files, which a test could read" true .claude/skills/x/fixtures/input.json
runs "a file that only looks like an agent directory" true Sources/AppleBridge/.claude/helper.swift
runs "a workflow other than the two the job reads" true .github/workflows/pr-description.yml
runs "the release workflow" true .github/workflows/release.yml
runs "agent files beside Swift" true .claude/skills/x/helper.py Sources/AppleBridge/Server.swift
runs "a Swift-only change" true Sources/AppleBridge/Server.swift
runs "a test" true Tests/AppleBridgeTests/ProtocolTests.swift
runs "the workflow" true .github/workflows/ci.yml
runs "a package resource" true "Sources/AppleBridge/Resources/Shortcuts/Apple Bridge Notes 1.shortcut"
runs "the classifier" true scripts/ci-changes.sh
runs "Markdown a test reads as a fixture" true Tests/AppleBridgeTests/fixtures/note.md
runs "a path no rule names" true Tools/new.swift
runs "documentation beside Swift" true README.md Sources/AppleBridge/Server.swift
runs "an empty change" true

workflow="${root}/.github/workflows/ci.yml"
validate_if="$(sed -n '/^  validate:$/,/^    runs-on:/p' "${workflow}")"
check "Build + test runs when the classification failed, or says it can be affected" \
  "$(grep -cF "&& (needs.changes.result != 'success' || needs.changes.outputs.validate != 'false')" <<<"${validate_if}")" 1
check "Build + test is not cancelled into a run" "$(grep -cF '!cancelled()' <<<"${validate_if}")" 1
check "the classifier is not told whether the pull request is a draft" "$(grep -cF 'DRAFT' "${workflow}")" 0
check "the classifier runs in CI" "$(grep -cF "run: scripts/ci-changes.sh" "${workflow}")" 1
check "a push is classified against the commit before it" \
  "$(grep -cF 'BASE: ${{ github.event.pull_request.base.sha || github.event.before }}' "${workflow}")" 1
check "a push is classified up to its own commit" \
  "$(grep -cF 'HEAD: ${{ github.event.pull_request.head.sha || github.sha }}' "${workflow}")" 1
check "the classifier may read the runs of this workflow" "$(grep -cF '      actions: read' "${workflow}")" 1
check "the classifier is handed a token" \
  "$(grep -B4 -F 'run: scripts/ci-changes.sh' "${workflow}" | grep -cF 'GH_TOKEN: ${{ github.token }}')" 1
check "no other step is handed a token" "$(grep -cF 'GH_TOKEN' "${workflow}")" 1
check "the classifier asks about the workflow it is in" "$(grep -cF 'workflows/ci.yml/runs' "${classifier}")" 1

job_steps() { awk -v job="$1" '
  $0 ~ "^  " job ":$" { injob = 1; next }
  injob && /^  [A-Za-z0-9_-]+:$/ { injob = 0 }
  injob && /^      - / { n++ }
  injob { print n "\t" $0 }' "${workflow}"; }
check "Build + test is not started for a draft" "$(grep -cF '!github.event.pull_request.draft' <<<"${validate_if}")" 1
check "Build + test waits for the Linux lint on a pull request" \
  "$(grep -cF "&& (github.event_name != 'pull_request' || needs.lint.result == 'success')" <<<"${validate_if}")" 1
check "Build + test needs the lint" "$(grep -cF 'needs: [changes, lint]' <<<"${validate_if}")" 1
check "no step of Build + test checks for a draft" "$(job_steps validate | grep -v '^	' | grep -cF 'pull_request.draft')" 0
check "no step stops a draft with a failure" "$(grep -cF 'Stop a draft' "${workflow}")" 0
check "the Linux lint runs on Linux, in a container, and leaves out the rule that differs" \
  "$(sed -n '/^  lint:$/,/^  lint-workflows:$/p' "${workflow}" | grep -cE 'runs-on: ubuntu-latest|container: swift:|scripts/lint.sh --portable')" 3
check "the Mac job runs every rule" "$(job_steps validate | grep -cF 'run: scripts/lint.sh')" 1

held="github.event_name == 'pull_request' && github.actor == 'dependabot[bot]'"
check "the last job is named Full CI, Draft CI for a draft, or Held CI for a held run" \
  "$(grep -cF "name: \${{ ${held} && 'Held CI' || (github.event.pull_request.draft && 'Draft CI' || 'Full CI') }}" "${workflow}")" 1
jobs="$(sed -n '/^jobs:$/,$p' "${workflow}" | grep -E '^  [A-Za-z0-9_-]+:$' | tr -d ' :' | grep -vx gate | sort | tr '\n' ' ')"
needs="$(sed -n '/^  gate:$/,$p' "${workflow}" | sed -n 's/^    needs: \[\(.*\)\]$/\1/p' | tr -d ',' | tr ' ' '\n' | sort | tr '\n' ' ')"
check "Full CI waits for every other job" "${needs}" "${jobs}"
check "Full CI runs after a failed job, and is skipped when the run is cancelled or held" \
  "$(sed -n '/^  gate:$/,$p' "${workflow}" | grep -cF "if: \${{ !cancelled() && !(${held}) }}")" 1

check "the workflows a pull request starts" \
  "$(cd "${root}/.github/workflows" && grep -lE '^  pull_request:' ./*.yml | sed 's|^\./||' | sort | tr '\n' ' ')" \
  "ci.yml codeql.yml pr-description.yml "
check "every job of codeql is held for Dependabot" \
  "$(grep -cF "!(${held})" "${root}/.github/workflows/codeql.yml")" \
  "$(sed -n '/^jobs:$/,$p' "${root}/.github/workflows/codeql.yml" | grep -cE '^  [A-Za-z0-9_-]+:$')"
count="$(sed -n '/^jobs:$/,$p' "${workflow}" | grep -cE '^  [A-Za-z0-9_-]+:$')"
guarded="$(sed -n '/^jobs:$/,$p' "${workflow}" | awk '
  /^    if:/ { on = 1; print; next }
  on && /^      / { print; next }
  { on = 0 }' | grep -cF "!(${held})" || true)"
check "every job of ci is held for Dependabot" "${guarded}" "${count}"
check "Full CI reads the results of the jobs it needs" \
  "$(sed -n '/^  gate:$/,$p' "${workflow}" | grep -cF "RESULTS: \${{ join(needs.*.result, ' ') }}")" 1
verdict="$(sed -n '/^  gate:$/,$p' "${workflow}" | awk '/^        run: \|$/ { on = 1; next } on { sub(/^          /, ""); print }')"
gate_passes() { RESULTS="$1" bash -c "${verdict}" >/dev/null 2>&1 && echo pass || echo fail; }
check "Full CI passes when every job passed" "$(gate_passes 'success success success')" pass
check "Full CI passes when jobs were skipped" "$(gate_passes 'success skipped skipped')" pass
check "Full CI fails when a job failed" "$(gate_passes 'success failure success')" fail
check "Full CI fails when a job was cancelled" "$(gate_passes 'success success cancelled')" fail
check "Full CI fails when the first job failed" "$(gate_passes 'failure skipped skipped')" fail

check "ci separates a draft pull request from a ready one" "$(grep -cF "github.event.pull_request.draft && 'draft' || 'ready'" "${workflow}")" 1
check "ci gives a push its own group" "$(grep -cF "|| github.run_id }}" "${workflow}")" 1
check "ci cancels only a pull request's run" "$(grep -cF "cancel-in-progress: \${{ github.event_name == 'pull_request' }}" "${workflow}")" 1

repo="$(mktemp -d)"
bin="$(mktemp -d)"
trap 'rm -rf "${repo}" "${bin}"' EXIT

git_in_repo() {
  git -C "${repo}" -c user.email=fixture@example.invalid -c user.name=Fixture -c commit.gpgsign=false "$@"
}

commit() {
  local message="$1" path
  shift
  for path in "$@"; do
    if [[ "${path}" == *'=>'* ]]; then
      mkdir -p "$(dirname "${repo}/${path#*=>}")"
      git_in_repo mv "${path%%=>*}" "${path#*=>}"
    else
      mkdir -p "$(dirname "${repo}/${path}")"
      echo "${message}" >>"${repo}/${path}"
      git_in_repo add "${path}"
    fi
  done
  git_in_repo commit -q --allow-empty -m "${message}"
  git_in_repo rev-parse HEAD
}

git_in_repo init -q
base="$(commit base)"
docs="$(commit docs README.md)"
agents="$(commit agents AGENTS.md .claude/skills/x/helper.py .codex/config.toml .githooks/pre-push)"
swift="$(commit swift Sources/AppleBridge/Server.swift)"
manifest="$(commit manifest Package.swift)"
flow="$(commit workflow .github/workflows/ci.yml)"
out="$(commit "move out of an agent directory" .claude/skills/x/helper.py=\>Sources/AppleBridge/helper.py)"
into="$(commit "move into an agent directory" Sources/AppleBridge/Server.swift=\>.claude/Server.swift)"
git_in_repo checkout -q -b elsewhere "${base}"
elsewhere="$(commit "documentation on a line of history without the Swift change" NOTES.md)"

cat >"${bin}/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${FAKE_GH_LOG}"
if [[ "${FAKE_RUNS}" == error ]]; then exit 1; fi
echo "${FAKE_RUNS}"
STUB
chmod +x "${bin}/gh"

ci() {
  local output="${repo}/output"
  : >"${output}"
  : >"${bin}/log"
  (cd "${repo}" && PATH="${bin}:${PATH}" GITHUB_REPOSITORY=example/repository FAKE_GH_LOG="${bin}/log" \
    FAKE_RUNS="${5:-1}" GITHUB_EVENT_NAME="$1" BASE="$2" HEAD="$3" DRAFT="${4:-}" GITHUB_OUTPUT="${output}" \
    "${classifier}" >/dev/null 2>&1)
  cat "${output}"
}

check "a documentation-only pull request skips the job" "$(ci pull_request "${base}" "${docs}")" validate=false
check "agent files alone, in a pull request, skip it" "$(ci pull_request "${docs}" "${agents}")" validate=false
check "a Swift change in a pull request runs it" "$(ci pull_request "${agents}" "${swift}")" validate=true
check "a manifest change in a pull request runs it" "$(ci pull_request "${swift}" "${manifest}")" validate=true
check "a workflow change in a pull request runs it" "$(ci pull_request "${manifest}" "${flow}")" validate=true
check "a move out of an agent directory runs it" "$(ci pull_request "${flow}" "${out}")" validate=true
check "a move into an agent directory runs it, for the file it left" "$(ci pull_request "${out}" "${into}")" validate=true
check "a pull request over several commits runs it when one needs it" "$(ci pull_request "${base}" "${agents}")" validate=false
check "a pull request over several commits, one of them Swift" "$(ci pull_request "${base}" "${swift}")" validate=true
check "an unreadable diff runs it" "$(ci pull_request invalid "${docs}")" validate=true
check "an unknown commit runs it" "$(ci pull_request 1111111111111111111111111111111111111111 "${docs}")" validate=true
check "a documentation-only draft skips it, as any pull request does" "$(ci pull_request "${base}" "${docs}" true)" validate=false
check "a draft with a Swift change runs it, to the lint" "$(ci pull_request "${agents}" "${swift}" true)" validate=true
check "a documentation-only pull request that is no draft skips it" "$(ci pull_request "${base}" "${docs}" false)" validate=false

check "documentation alone, on a green commit, skips the push" "$(ci push "${base}" "${docs}" "" 1)" validate=false
check "agent files alone, on a green commit, skip the push" "$(ci push "${docs}" "${agents}" "" 3)" validate=false
check "documentation on a commit with no green run runs the push" "$(ci push "${base}" "${docs}" "" 0)" validate=true
check "documentation after a failed API call runs the push" "$(ci push "${base}" "${docs}" "" error)" validate=true
check "documentation after an unreadable answer runs the push" "$(ci push "${base}" "${docs}" "" none)" validate=true
check "a Swift change on a green commit runs the push" "$(ci push "${agents}" "${swift}" "" 1)" validate=true
check "a manifest change on a green commit runs the push" "$(ci push "${swift}" "${manifest}" "" 1)" validate=true
check "a workflow change on a green commit runs the push" "$(ci push "${manifest}" "${flow}" "" 1)" validate=true
check "a push to a new branch (no commit before) runs it" "$(ci push 0000000000000000000000000000000000000000 "${docs}" "" 1)" validate=true
check "a push that rewrites history runs it" "$(ci push "${docs}" "${base}" "" 1)" validate=true
check "a push that does not descend from the commit before it runs it" "$(ci push "${swift}" "${elsewhere}" "" 1)" validate=true
check "a push with an unreadable diff runs it" "$(ci push invalid "${docs}" "" 1)" validate=true
check "an empty push runs it" "$(ci push "${docs}" "${docs}" "" 1)" validate=true

ci push "${base}" "${docs}" "" 1 >/dev/null
asked="$(cat "${bin}/log")"
check "the push asks about the commit before it" "$([[ "${asked}" == *"head_sha=${base}&"* ]] && echo yes)" yes
check "the push asks about push runs on main that succeeded" \
  "$([[ "${asked}" == *"event=push&branch=main&status=success"* ]] && echo yes)" yes

ci pull_request "${base}" "${docs}" >/dev/null
check "a pull request does not ask the API" "$(wc -c <"${bin}/log" | tr -d ' ')" 0
check "a scheduled run runs the job" "$(ci schedule "${base}" "${docs}")" validate=true
check "a manual run runs the job" "$(ci workflow_dispatch "${base}" "${docs}")" validate=true

exit "${failed}"
