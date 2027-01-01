# apple-bridge

The Apple bridge: a Swift package that holds Full Disk Access and Apple's permissions on a Mac and serves Marfa plugins over a local port. It targets macOS 27 only.

- **`docs/protocol.md` is what the bridge promises.** A change to what the bridge answers and the change to that page go together. `BridgeProtocol.version` is the protocol's version.
- **Logs never hold an item's content or a key.**
- **Marfa sends nothing about itself until its owner sets where.** Shipped code here carries no vendor token, name or dependency, and sends nothing by default. `scripts/check-vendor.sh` enforces it; an exception is an exact path in `scripts/vendor-allowlist.txt` with its reason.

## Layout

- **`AppleBridgeControl`** is what an app that looks after the bridge uses in its own process. It holds no Apple data framework and no server; keep it that way.
- **`AppleBridge`** is the bridge itself. `AppleBridgeProgram.main()` is the entry of both the helper app and the command line.
- **`AppleBridgeObjC`** holds every ReminderKit call, and catches the Objective-C exceptions that Swift cannot.
- **`App/`** holds the app's `Info.plist` and entitlements, and `scripts/build-app.sh` builds `Marfa Apple Bridge.app` from them. macOS keeps the permissions people gave by the app's identifier and team, so neither changes.
- **One copy runs, in the bridge's home,** whether the released app or a helper that an app carries installed it. launchd runs that copy, because macOS credits the permissions of a helper nested in an app to that app. `BridgeService` owns installing, updating and putting back the copy. `docs/carrying-the-bridge.md` is how a carrier does it.
- **`docs/command-line.md` is what other programs run and read.** A change to an exit code or to `status --json` and the change to that page go together, and a field or a code never changes its meaning.
- **Change the Notes shortcut only in `scripts/build-notes-shortcut.py`.** Give a changed shortcut a new name there and in `BridgePermission.notesShortcutName`, so a bridge never runs a shortcut it was not built for. Then run the script on a Mac and commit both files it writes.

## Build and test

```sh
swift build --disable-keychain -Xswiftc -warnings-as-errors
swift test --disable-keychain      # add --filter <suite or test> to run some
scripts/lint.sh                    # before every push
```

- Without `--disable-keychain`, SwiftPM reads github.com credentials from the login keychain and can raise a dialog.
- **No test writes Apple's real stores, uses the login keychain or launchd, or raises a permission prompt.** Fixtures are synthetic.
- **Only `RealStoreTests` reads real data,** and only when `APPLE_BRIDGE_REAL_STORE=1` is set. Those tests print counts, never a name or a title, and never run in CI.
- Swift 6 language mode. Swift Testing only, not XCTest: CI reads its verdict from Swift Testing's event stream.

## CI

- A draft runs only the quick Linux jobs. Marking a pull request ready, and every push after, runs everything the change can affect.
- The required checks are `Full CI` and `Pull request description`. On a draft the roll-up job is named `Draft CI`, so `Full CI` stays expected and blocks a merge. Keep that name: skipped jobs count as passed.
- `scripts/ci-changes.sh` decides whether a change runs `Build + test`, the only macOS job. A path it does not name runs the job.
- A test that fails is run once more. One that then passes does not fail the run, and the job summary names it as flaky: fix it.
- CodeQL reads the workflows, not the Swift sources. It is not a required check, so wait for it to finish green before you merge a change to a workflow.
- CI holds every run that Dependabot starts, so its pull request cannot merge untested. To check one, run `gh pr ready --undo <number> && gh pr ready <number>`, or push a commit to its branch. A rerun stays held. Do not close and reopen it: Dependabot then drops the update.
- Workflows use standard GitHub-hosted runners only, and `xcode-27` is one. Never hold back a push or a check to ration runners. The one exception is the Dependabot hold.

## Working here

- American English in code, comments and commits. Scoped Conventional Commits (`feat(bridge):`, `fix(ci):`).
- Make worktrees in `.claude/worktrees/` (`git worktree add .claude/worktrees/<name> -b <branch> origin/main`). Once the work is merged, remove the worktree and its local branch (`git worktree remove`, then `git branch -D`, because git sees a squash-merged branch as unmerged) and run `git pull --ff-only` on `main`. If git refuses a removal, report it rather than forcing it.
- Work reaches `main` only through a pull request from a feature branch. Never push `main`.
- Open a pull request as a draft. Its body carries the sections **Summary**, **Changes**, **Testing**, **Notes for reviewers** and **Checklist**, with every box ticked honestly; a required check reads them.
- A session merges its own pull request once the review its risk calls for is done, with that depth stated on the pull request: squash, branch deleted. It waits for the required checks, except in the cases below.
- Getting finished work to `main` comes first. Update a branch only for a conflict or for something on `main` it needs. When `main` is red, fix it first, in one small pull request.
- No personal details of any machine or person: no absolute paths, hostnames, account names or credentials.
- Removed means gone: no shims, aliases or compatibility paths.

### Merge without waiting for Full CI

In these five cases, merge with `gh pr merge <number> --squash --admin --delete-branch`, and say on the pull request which case applies:

- **Jobs the change cannot affect.**
- **Check bookkeeping** on a head that passed its full checks.
- **A fix for a red `main` that changes only tests,** once its local quick checks pass.
- **A pull request that failed only because `main` was red.** Once `main` is fixed, it merges when the only failed jobs are the ones `main` broke and its local quick checks pass. Do not rebase it and run everything again.
- **A clean update from `main` of a head that passed `Full CI`.** Cancel the run the update starts, and check that `git diff origin/main...HEAD` shows the same change as before the update.

GitHub merges no draft, so mark a draft ready and cancel the run that starts first. Afterward, watch the merged commit's runs on `main`, and fix `main` forward if one fails.

**A change to data, access, a migration or a release always waits for `Full CI` to pass.**

## Versions

- A version is a tag on this repository, where SwiftPM reads it. Each is the previous plus 0.0.1, whatever the change. No one writes a version into a file.
- The session that finishes a logical set of merged work releases it, unless its brief says not to. Once `CI` is green on the head of `main`, push the next tag:

  ```sh
  git fetch origin main --tags
  tag="$(scripts/release.sh version)"
  git tag "$tag" origin/main && git push origin "$tag"
  ```

- The tag starts `release.yml`, which builds, signs, notarizes and attests the app, then publishes the release from a draft. It refuses a tag that isn't on `main`, whose commit has no green `CI` run there, or that isn't the next version. After a failure that isn't the code's, run its failed jobs again. Otherwise, fix `main` and release the next version.
- `gh workflow run release.yml --ref <branch>` is the dry run: it builds and checks the app, signed ad hoc, and publishes nothing. Run it for a change to `App/`, the release scripts or the workflow.
- The release signs with the Developer ID in the `release` environment's secrets, and fails unless its team is `BridgeProgram.teamIdentifier`.

## Writing

- Public prose (README, docs, issues, pull requests) follows the Google developer documentation style guide, with docs organized by Diátaxis: tutorials, how-to guides, reference and explanation kept apart.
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

`scripts/check-comments.sh` catches some of this in added lines, and a DocC paragraph of more than four lines. Review holds the rest.

## Code Review Rules

Report only a real problem: one that breaks the issue's acceptance criteria, a rule written in an instruction file (quote it) or correctness, and say how it fails: the input, state or step, and what goes wrong. If you cannot say how it fails, it is not a finding. Leave formatting, lint and anything CI catches to CI, and skip any convention that is not written down. Check the whole tree, not only the diff, and name each finding by the check it breaks.

- **Done.** The acceptance criteria are met, the change was run for real in the conditions it will meet and not only compiled, new behavior has a test that was seen failing first, and what the pull request claims is true. A test that asserts absence has a witness: the same path with the condition removed produces the thing.
- **True.** A comment, doc, instruction file or contract statement the change touches or leaves untrue is a finding, fixed in the same change. New prose follows the standard under Writing for its kind. A claim of completeness ("all callers updated") is checked by searching, not accepted.
- **Nothing left behind.** Dead code, shims, old names and references to removed things.
- **Comments.** A comment that Comments bans is a finding, and so is an explanation added to answer a review: the answer belongs in the pull request. So is a cut comment that guarded a trap, an outside constraint or a condition a caller needs.
- **Every path.** A permission, check or interpretation of a value holds at every operation, including one the change adds, and in every copy of the logic: the server and the working copy, a fallback, a retry. Nothing is exempted by a name or field someone else controls.
- **Check and write are one step.** A decision is made on the state the write commits, with no wait, retry or asynchronous boundary between. Intent kept for a retry is captured, unchangeable, when it is sent, and announcements follow the order the writes were admitted.
- **Report only what is known.** Success, absence, completeness and current authority are claimed only on evidence that proves them: a refusal does not prove a write never committed, an old receipt does not prove present access, a partial snapshot is not a full inventory. A failure is not cleared by an unrelated operation.
- **Keep what people made.** A refused, failed or uncertain write is kept where the person can get it back, never dropped or rolled over newer work. Clean-up acts only on what it proved gone, and an edit keeps every byte it did not mean to change.
- **Real conditions.** Real clocks and dates, number ranges across languages and SQLite, runtime limits, slow or absent peers, untidy input, other platforms and file systems. One bad item, slow peer or hiccup stays contained and never takes down the batch, the folder or the job.
- **Nothing leaves by default.** A change that makes anything leave the owner's machine with no destination set, or that adds a vendor name, token, setting or dependency to shipped code outside the vendor check's allowlist, is a defect.
- **Flaky tests.** An unexplained flaky test is a finding: reproduce it, or say exactly why it cannot recur.

Mark a finding blocking when it changes how Marfa behaves or breaks a criterion or rule, and a quick fix when it is a name, a stale reference or a wrong count. Keep a problem that was there before the change apart from findings against it, and list it only if it is clearly wrong and would keep coming up.
