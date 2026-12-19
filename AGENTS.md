# apple-bridge

The Apple bridge: a Swift package that holds Full Disk Access and Apple's permissions on a Mac and serves Marfa plugins over a local port. It targets macOS 27 only.

## The bridge

The design reference is `docs/protocol.md`.

## Layout and build

- `Package.swift` declares the library `AppleBridgeControl` (`Sources/AppleBridgeControl`), which a carrying app uses in its own process and which holds no Apple data framework and no server; the library `AppleBridge` (`Sources/AppleBridge`), the bridge itself, whose `AppleBridgeProgram.main()` is the entry of the helper app and of the command line; the Objective-C target `AppleBridgeObjC` (`Sources/AppleBridgeObjC`) that holds every ReminderKit call and catches Objective-C exceptions, the command-line tool `apple-bridge` (target `AppleBridgeCLI`, `Sources/AppleBridgeCLI`) and the test target `AppleBridgeTests` (`Tests/AppleBridgeTests`). `BridgeProtocol.version` in the library is the version of the protocol.
- The bridge has no app of its own. An app carries it as a signed helper app, and the package installs a copy of that helper in the bridge's home and runs the copy with launchd, because macOS credits the permissions of a helper nested in an app, run by launchd, to that app. `docs/carrying-the-bridge.md` is how a carrier does it. The Notes shortcut is a package resource, in `Sources/AppleBridge/Resources/Shortcuts/`.
- `swift build` and `swift test` build and test the package. Swift Testing is the only test framework.
- No test reads or writes Apple's real stores, the login keychain or launchd, or raises a permission prompt; fixtures are synthetic.
- Logs never hold an item's content or a key.
- Marfa sends nothing about itself until its owner sets where: no vendor token, name or dependency in this repository's shipped code, and nothing sent by default. The rule is in withmarfa/marfa's `AGENTS.md`; `scripts/check-vendor.sh`, run by `ci.yml`'s `Lint workflows` on every change, enforces it here. It fails on the vendor's name or project key in a path or file outside Markdown and agent files, which also finds an SDK in `Package.swift` or `Package.resolved`, and on an entry of `scripts/vendor-allowlist.txt` (exact paths, each with its reason) that no longer exists.
- `scripts/lint.sh` is the format lint. Run it before a push. `ci.yml`'s `Lint Swift` runs `scripts/lint.sh --portable` on Linux, in the Swift release's container, so a format mistake fails a pull request in seconds without a Mac, and `Build + test` does not start until it passes. `--portable` leaves out `BeginDocumentationCommentWithOneLineSummary`, which splits a comment into sentences differently on Linux; `Build + test` runs every rule.
- `ci.yml`'s `Lint workflows` runs actionlint on every workflow and shellcheck on `scripts/` for every pull request and push, whatever it changes, with the tests of the scripts. It also fails when `Sources/AppleBridge/Resources/Shortcuts/` holds an unsigned Notes shortcut other than the one `scripts/build-notes-shortcut.py` builds; run the script on a Mac after changing it, and commit both files it writes.

## CI and merging

- `ci.yml`'s `Build + test` runs on `xcode-27`: every format rule, `swift build -Xswiftc -warnings-as-errors` and the tests. A test that fails is run once more (`swift test --repeat-until pass --maximum-repetitions 2`), and `scripts/test-verdict.sh` decides the result from the event stream, since `swift test` exits 1 even when the second try passed: a test whose last try passed does not fail the run, and the job summary and a warning name it as flaky, so fix it; one whose last try failed fails the run. A failed run keeps its build and test logs for three days.
- A draft pull request runs only the quick checks on Linux: `Lint workflows` and `Lint Swift`. It starts no `Build + test`, and so no Mac. The last job, `Full CI`, waits for every other job and fails if any failed or was cancelled; a skipped job counts as passed. On a draft it is named `Draft CI`, so the required `Full CI` stays expected, and blocks a merge, until the run that marking the pull request ready starts has finished. Without that, skipped jobs would let a pull request merge in the moment between marking it ready and the first full run. Marking it ready for review, and every push after, runs everything. `Full CI` and `Pull request description` are the required checks, since a merge waits only on required checks.
- `scripts/ci-changes.sh` decides whether a pull request, or a push to `main`, runs `Build + test`: Markdown anywhere, `LICENSE`, `.claude/`, `.codex/`, `.githooks/` and `.github/` other than `workflows/` do not, and an unnamed path, a fixture, a workflow and an empty or unreadable diff do. A draft is classified like any other pull request, and when the answer is true its `Build + test` still does not start. A push is classified only when the commit before it has a green `ci.yml` push run, and runs in full otherwise, so a documentation commit never shows green over one that was red or unchecked. A skipped job passes its required check; `scripts/ci-changes.test.sh` pins the rules.
- `codeql.yml` analyzes the workflows with CodeQL on Linux, on every ready pull request, push to `main` and once a week. It is not a required check, so wait for it to finish green before merging a change to a workflow. It does not analyze the Swift sources, which needs a Mac.

## Versions

- A version is a tag on this repository, which is where SwiftPM reads versions from, created when a logical set of merged work is ready, by the session that finishes that set unless its brief says not to, each the previous plus 0.0.1 whatever the change, as `v0.0.1`, `v0.0.2` and so on. No one writes a version into a file.
- `.github/workflows/release.yml`, run from `main`, makes a release. With `dry_run`, the default, it names the next version, builds and tests. Without it, it also tags `main`'s head and publishes a GitHub release with generated notes, from the `release` environment, which only `main` can deploy to. A release has no binary assets. `scripts/release.sh` holds the version decision and `scripts/release.test.sh` pins it.

## Writing

- Public prose (README, docs, issues, pull requests) follows the Google developer documentation style guide, in American English, with docs organized by Diátaxis: tutorials, how-to guides, reference and explanation kept apart.
- Words people read in an app follow the Writing section of Apple's Human Interface Guidelines, with the Apple Style Guide for terms.

## Comments

The code is the source of truth. Code that reads well matters more than explanation around it. A comment says only what the code cannot, and when in doubt, it goes.

A comment stays for these four reasons only, each in as few lines as it needs:

1. **A constraint from outside:** a platform, library or protocol behavior we cannot change. Check the claim for the version in use before you write it (the SDK's `.swiftinterface`, current docs or a quick test), and name the version or link the source. A claim that cannot be settled cheaply is not written, unless it guards working code. Then one line says what not to replace that code with, and the claim goes to an issue.
2. **A trap the code cannot carry:** an ordering, a lock, a retry, a wait or a workaround that a competent agent reading only the code would "fix" and break. Try a name, a type, an assertion or a test first. In tests, this includes why a wait, an isolation or a sentinel is needed, and the witness of a test that asserts absence.
3. **Public DocC:** the only documentation app developers get. Each doc is a one-line summary, then a refusal or a non-obvious condition a caller needs. A name that says everything gets no doc. Keep it true against `docs/protocol.md`. `internal`, `package` and `private` items get no doc comment; a trap there is a plain `//` line.
4. **A comment a tool requires,** such as a lint suppression with its reason.

Everything else has a better home, and one fact lives in one place:

| What | Where |
| --- | --- |
| What the code does | The code: names, types and structure |
| What must stay true | A type, an assertion or a test |
| What the bridge promises | `docs/protocol.md` |
| Why it was built, and what is left to do | The issue |
| How a change was made, and a reviewer's question answered | The pull request and its commits |
| A convention or trap across the repository | This file |

So never: narration or restating, history ("previously", "no longer", "used to"), our issue numbers, people, `TODO` or `FIXME` (file an issue), a paragraph where one line does, or text repeated between a type and its members.

`scripts/check-comments.sh`, run by `ci.yml`'s `Lint workflows`, fails a change whose added whole-line comments carry one of our issue or pull request numbers, `TODO` or `FIXME`, "previously" or "used to be", or that leave a DocC paragraph of more than four `///` lines. Lists and code blocks do not count as paragraphs. Markdown and agent files are not checked, and `scripts/check-comments.test.sh` pins the rules. A pattern cannot catch everything this section bans, so review holds the rest.

## Working here

- American English in code, comments and commits. Scoped Conventional Commits (`feat(bridge):`, `fix(ci):`).
- Make worktrees in `.claude/worktrees/` (`git worktree add .claude/worktrees/<name> -b <branch> origin/main`). Once the work is merged, remove the worktree and its local branch (`git worktree remove`, then `git branch -D`, because git sees a squash-merged branch as unmerged) and run `git pull --ff-only` on `main`. If git refuses a removal, report it rather than forcing it.
- Feature branches and pull requests; never push `main`. A session merges its own pull request once the review its risk calls for is done, with that depth stated on the pull request: squash, branch deleted. It waits for every required check, except as the next point allows.
- Getting finished work to `main` comes first. Branches need not be up to date with `main`, so update one only for a conflict or for something on `main` it needs. When `main` is red, fix it first in one small pull request, because a red `main` fails every open pull request's checks. An admin merge (`gh pr merge <number> --squash --admin --delete-branch`) goes ahead without waiting for `Full CI` in five cases, and the pull request says which: jobs the change cannot affect; check bookkeeping on a head that passed its full checks; a fix for a red `main` that changes only tests, once its local quick checks pass; a pull request that failed only because `main` was red, once `main` is fixed, when the only failed jobs are the ones `main` broke and its local quick checks pass, with no rebase and full rerun; and a clean update from `main` of a head that passed `Full CI`, once the run the update starts is cancelled and `git diff origin/main...HEAD` shows the same change as before the update. GitHub merges no draft, so mark one ready and cancel the run that starts first. After an admin merge, watch the merged commit's runs on `main` and fix `main` forward if one fails. A change to data, access, a migration or a release always waits for `Full CI` to pass.
- Workflows use standard GitHub-hosted runners only. Never hold back a push or a check to ration runners. The one exception is the Dependabot hold below.
- A run that Dependabot starts (it opens, pushes to or rebases a pull request) is held: every job a pull request starts is skipped, no Mac included, and the skipped gate is never named `Full CI`, so the required `Full CI` stays expected and blocks a merge. To check a Dependabot pull request, start a run yourself with `gh pr ready --undo <number> && gh pr ready <number>`, or push a commit to its branch. Rerunning a held run leaves it held. Don't close and reopen the pull request, because closing it makes Dependabot drop the update. `scripts/ci-changes.test.sh` pins the hold.
- No personal details of any machine or person: no absolute paths, hostnames, account names or credentials.
- Removed means gone: no shims, aliases or compatibility paths.
- Swift 6 language mode; Swift Testing, not XCTest.

## Code Review Rules

Report only a real problem: one that breaks the issue's acceptance criteria, a rule written in this file (quote it) or correctness, and say how it fails: the input, state or step, and what goes wrong. If you cannot say how it fails, it is not a finding. Leave formatting, lint and anything CI catches to CI, and skip any convention that is not written down. Check the whole tree, not only the diff, and name each finding by the check it breaks.

- **Done.** The acceptance criteria are met, the change was run for real in the conditions it will meet and not only compiled, new behavior has a test that was seen failing first, and what the pull request claims is true. A test that asserts absence has a witness: the same path with the condition removed produces the thing.
- **True.** A comment, doc, instruction file or contract statement the change touches or leaves untrue is a finding, fixed in the same change. New prose follows the standard under Writing for its kind. A claim of completeness ("all callers updated") is checked by searching, not accepted.
- **Nothing left behind.** Dead code, shims, old names and references to removed things.
- **Comments.** A comment that Comments bans is a finding, and so is an explanation added to answer a review: the answer belongs in the pull request. So is a cut comment that guarded a trap, an outside constraint or a condition a caller needs.
- **Every path.** A permission, check or interpretation of a value holds at every door, including one the change adds, and in every copy of the logic: the server and the working copy, a fallback, a retry. Nothing is exempted by a name or field someone else controls.
- **Check and write are one step.** A decision is made on the state the write commits, with no wait, retry or asynchronous boundary between. Intent kept for a retry is captured, unchangeable, when it is sent, and announcements follow the order the writes were admitted.
- **Report only what is known.** Success, absence, completeness and current authority are claimed only on evidence that proves them: a refusal does not prove a write never committed, an old receipt does not prove present access, a partial snapshot is not a full inventory. A failure is not cleared by an unrelated operation.
- **Keep what people made.** A refused, failed or uncertain write is kept where the person can get it back, never dropped or rolled over newer work. Clean-up acts only on what it proved gone, and an edit keeps every byte it did not mean to change.
- **Real conditions.** Real clocks and dates, number ranges across languages and SQLite, runtime limits, slow or absent peers, untidy input, other platforms and file systems. One bad item, slow peer or hiccup stays contained and never takes down the batch, the folder or the job.
- **Nothing leaves by default.** A change that makes anything leave the owner's machine with no destination set, or that adds a vendor name, token, setting or dependency to shipped code outside the vendor check's allowlist, is a defect.
- **Flaky tests.** An unexplained flaky test is a finding: reproduce it, or say exactly why it cannot recur.

Mark a finding blocking when it changes how Marfa behaves or breaks a criterion or rule, and a quick fix when it is a name, a stale reference or a wrong count. Keep a problem that was there before the change apart from findings against it, and list it only if it is clearly wrong and would keep coming up.
