# Release: GSD 4.1.0 (51) to App Store Connect (2026-12-20)

Branch `chore/release-4.1.0-build-50`, off `main` at `de8db7e`. The owner asked for a build and an upload to the iOS and Mac App Stores. Standard tier: the build number through `scripts/bump-version.sh set 4.1.0 50`, then the two `release.sh` runs.

- [x] App Store Connect already holds 4.1.0 builds 48 (iOS) and 49 (Mac). The owner uploaded them on Nov. 27 from a bump that was never committed. Build 47 from #126 is lower than both, so the release is build 50 on both platforms. No 4.1.0 store version exists yet, and 4.0.0 (44) is live on both.
- [x] The owner's `git pull` left a half-applied autostash, with 47 against 49 in `project.yml` and `project.pbxproj`. Both files went back to the commit, and the bump is `22ec423`. The owner's other stashed edits, `whatsnew.txt` and three schemes, are uncommitted in the tree again, byte for byte. `stash@{0}` still holds the original.
- [x] `cd GSDKit && swift test` passes 1,430 tests.
- [x] Release builds with signing off succeed for iOS devices and Mac Catalyst, with no errors. Both apps report 4.1.0 (50). The iOS app embeds the widgets, the share extension, and the watch app. Logs: `build/verify-4.1.0-50-ios.log` and `build/verify-4.1.0-50-mac.log`.
- [x] iOS upload. The owner ran it from a terminal with keychain access, because a Rex pane can't code-sign (`tasks/lessons.md`). The command was typed `--nobump`, which `release.sh` ignores, so the script bumped the build to 51 and uploaded 4.1.0 (51).
- [x] Mac upload: `scripts/release.sh --mac --no-bump`, after the iOS run. It reused 51.
- [x] App Store Connect shows 4.1.0 (51) as VALID on iOS and on the Mac. Build 50 never uploaded. No source file differed from the branch head at build time, and `528f480` records build 51.

## Resuming From Here

- **Done:** both uploads. App Store Connect holds 4.1.0 (51), VALID, on iOS and the Mac. The branch records build 51 in `528f480`.
- **Next (owner):** review and merge #127, and tag `v4.1.0` on the merged `main`. In App Store Connect, create the 4.1.0 version, attach build 51, paste the What's New text, and submit.
- **Blocked:** nothing. Code signing from a Rex pane still fails with `errSecInternalComponent`, so the next release needs the same handoff.
- **Open:** no simulator ran the app, because this Mac has no iOS simulator runtime installed, only watchOS 27.0. `whatsnew.txt` still holds the 4.0 store text. The store never got 4.0.1, so the 4.1.0 store copy should cover its iPad column fix too. The newest tag on the remote is `v3.9.0`: `v4.0` exists only in this clone, and `v4.0.1` doesn't exist.
- **Changed from the plan:** the Nov. 27 archive and export are renamed to `build/GSD-4.1.0-49-mac.xcarchive` and `build/export-4.1.0-49-mac`, so the release script's cleanup deleted nothing. The build is 51, where the plan said 50.
- **Assumption:** the marketing version stays 4.1.0, because the in-app What's New notes name it. Builds 48 and 49 never ship. `release.sh` skips a flag it doesn't know, and a one-line check would make it stop on a typo.

# Release prep: GSD 4.1.0 (47) (2026-12-20)

Branch `chore/release-4.1.0`, off `main` at `a448af9`. Standard tier: the version through `scripts/bump-version.sh set 4.1.0 47`, and the What's New copy. The web side is `chore/release-15.4.0` in `gsd-taskmanager`.

- [x] `project.yml` and the regenerated `project.pbxproj` say 4.1.0 (47). It's a minor bump: the quadrant header band (#108) is a visible change.
- [x] xcodegen 2.49.1 also moved `LastUpgradeCheck` to 1600 and rewrote three schemes. `project.yml` caused none of that, so those changes are discarded, per `tasks/lessons.md`.
- [x] `whats-new.json` is a byte-identical copy of the web authority. It adds Apple 4.1.0, Android 1.0.1, and web 15.4.0, and it catches up the Android 1.0.0 notes this copy was missing.
- [x] `cd GSDKit && swift test` passes.
- [ ] iPhone, iPad, and Mac Catalyst builds. Not run in the session, whose Xcode connection was stale. The owner runs them with `xcodebuild`.

## Resuming From Here

- **Done:** the bump and the notes, open as #126.
- **Next:** the owner's review. Merge the account hold first, #125, because the notes name it. It replaces #124, which closed unmerged when #123's branch was deleted. Then build all three targets and archive.
- **Blocked:** nothing. The app builds are the owner's to run.
- **Assumption:** the account hold ships in 4.1.0. If it stays out, its line comes out of the notes in all three repos.

# Native sync ports: confirm before absence, guarded task writes (2026-11-19)

Two phases, stacked. Phase A is `fix/confirm-before-absence` (`3b67bb5`). Phase B is `fix/guarded-task-writes`, on top of it, from `269910f` through the final fix wave. Spec and plan: `plans/2026-11-19-native-sync-ports.md` in the workspace root. The Android and web halves have their own worktrees. Real-server results for Phase A (both clients, failure on main and pass on the Phase A commits): `plans/2026-11-19-native-sync-ports-real-server.md`.

## Resuming From Here

- **Done:** the push confirms the account once per push before it acts on a task missing from the listing, and re-checks the session after that call. Updates and deletes of listed records go through `/api/gsd/tasks/{id}` with `expected_version` set to the listing's raw string. A 412 stays queued and uncharged, and the push moves on. A listed delete with no usable version is charged and not sent. Commits: `3b67bb5` (A), `269910f`, `625d26e`, `23d0ee1` (B), then `090cfbe`, `1cf5fb3`, `044f74e` and the docs commit (final fix wave).
- **Next (owner):** review both branches, decide the questions below, merge.
- **Blocked:** nothing.
- **Follow-ups for the owner:**
  - An equal-stamp push leaves the device 1 ms behind the server until the next pull, so an archive in that window never reaches the server (D5; decision pending).
  - Erase Everywhere under a refused token reads the guest's empty listing as "nothing to erase" and reports success while the server keeps every task.
  - A 401 from the push's identity check keeps the token, so there is no sign-in prompt.
  - A 403 on a single write ends every push.

# Matrix color pass: header bands and neutral tags (2026-11-16)

Branch `feat/matrix-header-band`, on `main` after the 4.0.1 release (#107) merged. Open as PR #108. Standard tier: seven view files and docs. No model, persistence, sync, or wire change. Record: `docs/2026-11-16-matrix-header-band.md`.

The owner ran `/impeccable colorize` with no target. The audit found the palette sound and its placement off. From three options rendered in the simulator, the owner chose the header band with neutral tags, plus two small fixes.

## Plan

1. Audit the tokens, the web contract, the July critique, and current screens in both themes.
2. Check contrast for each candidate pairing.
3. Render the options from one throwaway build and ask the owner.
4. iPad and Mac pane: the heading on a band in the quadrant's tint.
5. iPhone: the heading moves into the card as a band row.
6. Tag chips neutral on cards, in the editor, and in the onboarding sample.
7. Tide on the two gray prompts, and "Due today" in ink.
8. `swift test`, the iOS and Mac Catalyst builds, renders on iPad and iPhone in both themes, UI tests.
9. The record in `docs/`, the contrast notes, and this file.

## Resuming From Here

- **Done:** all nine steps, in PR #108. `swift test` passes 1,220 tests. The iOS simulator and Mac Catalyst builds succeed. The iPad Air 13-inch and iPhone 17 Pro simulators (iOS 26.5) render the band, the neutral chips, the tide prompts, and the ink "Due today" correctly in light and dark. The capture walk passes all 14 screens on iPhone. On iPad, `EscalationFlowTests`, `SavedFlowTests`, and `EditorSaveShortcutTests` pass. One Saved test failed in the class run and passed twice alone, which matches the known launch flake.
- **Next (owner):** look at it on a real iPhone, an iPad, and the Mac. Answer the open question. Review and merge #108.
- **Blocked:** nothing.
- **Open question:** the Delegate heading is ochre on its band at 4.17:1 in light. It passes AA as large text and no longer clears AAA-large. The web uses a darker ochre, `#74591C`, for this pairing. Should the band's title take it? The default applied is the raw ochre, because the owner declined darker ochre headings in August.
- **Open:** seven UI tests fail on the new iPhone 17 Pro simulator, on the unchanged code too, and the cause isn't diagnosed. One editor test is flaky there. Not rendered: the onboarding sample chip, the iPhone matrix in Edit mode, Mac Catalyst on screen, and anything on iOS 27, whose runtime was unavailable on this Mac. The web still draws "Due today" as a tide chip. The change has no What's New entry or version, and the App Store screenshots show the old matrix.
- **Changed from the plan:** a full-pane wash was the first idea and failed on contrast, so the band replaced it. The iPad capture walk still stops at the sidebar's Archive row, as it did before.
- **Assumptions:** "neutral tags" covers the editor chip and the onboarding sample, not only cards. The plus glyph in the empty prompt stays gray. The pane gets no pigment rule on its top edge.

# Release prep: GSD 4.0.1 (46) (2026-11-15)

Branch `chore/release-4.0.1` here, and the same name in a gsd-taskmanager worktree at `../wt/gsd-taskmanager-apple-4.0.1`. The owner asked for the bump and the What's New update after PR #106 merged, and chose 4.0.1 over a new 4.0.0 build.

## Resuming From Here

- **Done:** bumped to 4.0.1 (46). The web authority, `lib/whats-new/whats-new.json`, has an Apple 4.0.1 entry in web commit `0647099f`. The copy here is byte-identical (md5 `a93fdf6b4efd9bb3dc8fbf30df24516c`) and picks up the web 14.9.0 and 14.9.2 notes. The web gates pass in the worktree: 5,051 tests, typecheck, lint, and build. Here, `swift test` passes 1,220 tests, iPhone, iPad, and Mac Catalyst build clean, and the built app reports 4.0.1 (46). `whatsnew.txt` has the fix added to the owner's in-progress 4.0 text and stays uncommitted with their edits. Both branches are pushed: PR #107 here and gsd-task-manager PR #748. The iOS build is uploaded from this branch with `scripts/release.sh --no-bump`. It printed "UPLOAD SUCCEEDED with no errors", Delivery UUID `4ba31226-bffd-4fa9-84ee-e939933498da`.
- **Next (owner):** tag `v4.0.1` on the merged `main` (`d75e788`). Both PRs merged on 2026-11-16: #748 and #107. In App Store Connect, create the 4.0.1 version, attach build 46, paste `whatsnew.txt`, and submit for review.
- **Blocked:** nothing.
- **Open:** the Mac build isn't uploaded, because the owner asked for iOS only. The Android copy of `whats-new.json` is older and isn't part of this.
- **Changed from the plan:** the bump's project regeneration overwrote the owner's uncommitted `GSDWatch.xcscheme` edit. It's restored byte for byte (blob `eb9829b`), and `tasks/lessons.md` has the rule.
- **Assumption:** the 4.0.1 entry isn't notable, like 3.6.1 and 3.6.3, so no post-update line shows.

# iPad matrix: narrower columns (bug report, 2026-11-15)

Merged 2026-11-16 as `5d35b2b` (PR #106, squash). Built on `fix/ipad-matrix-columns` off `fb7d034`. Standard tier: one model rule, two matrix views, tests, and docs. No persistence, sync, or wire change. Record: `docs/2026-11-15-ipad-narrower-columns.md`.

The owner reported that Columns works on the Mac and does nothing on the iPad. A 13-inch iPad in landscape with the sidebar open gives each quadrant 480 points, and a second column needed 576. The owner approved narrower iPad columns on 2026-11-15.

## Plan

1. Tests first in `MatrixLayoutTests`: the per-platform minimum, column counts at real iPad widths, and when a card keeps its menu button.
2. `MatrixLayout` in GSDModel: a 227-point iPad minimum, the 280-point Mac minimum, and the menu-button rule.
3. `QuadrantCell`: use the platform minimum, and drop the card's menu button under 280 points.
4. `MatrixGridView`: dim the Columns toggle when one column is all that fits.
5. `swift test`, then iPhone, iPad, and Mac Catalyst builds.
6. iPad 13-inch simulator in landscape with the sidebar open: expect two columns.
7. The record in `docs/`, and `spec.md` 6.1.

## Resuming From Here

- **Done:** `MatrixLayout` takes a per-platform minimum, 227 points on iPad and 280 on the Mac. `QuadrantCell` hides the `⋯` button on a card under 280 points and keeps the card a button for VoiceOver. `MatrixGridView` dims the Columns toggle when one column is all that fits. `SwipeRevealMetrics` keeps the iOS 26 swipe row usable on a narrow card. `swift test` passes 1,220 tests. iPhone, iPad, and Mac Catalyst build clean. On the iOS 27 iPad Pro 13-inch simulator in landscape with the sidebar open, each quadrant shows two columns and the capture walk passes. `EscalationFlowTests` passes on iOS 26.5 and iOS 27, and `SavedFlowTests` on iOS 26.5. The owner merged it as PR #106, and `swift test` on the merged `main` passes 1,220 tests.
- **Next (owner):** check a real iPad and the Mac, and answer the two open questions. The fix isn't in 4.0.0 (45), so it ships in the next release.
- **Blocked:** nothing.
- **Open questions:** should a 13-inch iPad in portrait get two columns (a 224-point minimum would do it)? Should the card's metadata row run under the completion disc, so due labels stop truncating on a narrow card?
- **Open:** about half of fresh installs on the iPad simulators launch with the matrix cards deaf to taps, on `main` too (4 of 8 there). The capture walk stops at the sidebar's Archive row on iOS 26.5, and that step wasn't run against `main`. Web parity is still open. The next App Store iPad screenshots will show two columns.
- **Changed from the plan:** the minimum is 227, not the approved 228, because the iOS 26.5 sidebar is 330 points and 228 missed by 2. The swipe-row metrics, the button trait, and the UI test fixes weren't in the plan. The narrow card made each one necessary.
- **Assumption:** portrait stays at one column and the card's layout stays as it is until the owner says otherwise.

# Release 3.9.0 (43) to App Store Connect (2026-11-06)

Branch `chore/release-3.9.0` here and in gsd-taskmanager. 3.7.0 is live on both platforms. 3.8.0 builds 41 and 42 only reached TestFlight, so 3.9.0 is the next App Store version and its notes carry 3.8 too.

## Resuming From Here

- **Done:** gsd-taskmanager #674 adds the Apple 3.9.0 What's New entry, and its test, typecheck, lint, and build gates pass. The copy here is byte-identical (md5 `5e6aa012435964894c3d6704b6140738`). `whatsnew.txt` leads with columns and keeps the 3.8 notes. Bumped to 3.9.0 (43). Both uploads printed "UPLOAD SUCCEEDED with no errors": iOS Delivery UUID `490e1033-cc82-4814-92b3-d8bb95a5b363`, Mac `943df382-0c26-49d4-a02f-6749dd53d9f6`. The App Store Connect API shows both builds VALID. `swift test` passes 328 tests.
- **Next (owner):** merge gsd-taskmanager #674 and this repo's release PR, then tag `v3.9.0` on the merged `main`. In App Store Connect, create the 3.9.0 version on iOS and macOS, attach build 43, paste `whatsnew.txt`, and submit for review.
- **Open:** the Android copy of `whats-new.json` doesn't have the 3.9.0 entry. If #674's wording changes in review, the copy here goes stale until the next build.

# Matrix adaptive columns with a List / Columns toggle (feedback, 2026-11-05)

Merged 2026-11-06 as `3e2a254` (PR #73, squash). Built on `feat/matrix-adaptive-columns` off `d008520`. Non-trivial tier: shared `QuadrantCell`, a new persisted setting. Record: `docs/2026-11-05-matrix-adaptive-columns.md`. Plan: `docs/superpowers/plans/2026-11-05-matrix-adaptive-columns.md`. Mockup: https://claude.ai/artifact/7f79Qky2qJAeKmXFAmeKPc.

## Resuming From Here

- **Done:** `MatrixLayout` in GSDModel with seven tests; `AppGroupDefaults.Key.matrixLayout`; `QuadrantCell` lays cards out in a `LazyVGrid` of as many 280-point columns as fit; a Columns toolbar toggle in `MatrixGridView`, on by default; `spec.md` 6.1 updated. `swift test` passes (328 tests in the largest run). iPhone, iPad, and Mac Catalyst build clean. An iPad simulator smoke on iOS 26.5 showed one column in portrait matching `main`, two in landscape with the sidebar hidden, the toggle switching to the list and back, and a fresh matrix reaching two columns. A fresh Opus review found no Critical issues; its Important items are fixed in the docs or raised to the owner. The owner merged PR #73, and `swift test` on the merged `main` passes 328 tests.
- **Next:** nothing owed in this repo. The change isn't in 3.8.0 (the `v3.8.0` tag is on `d008520`), so it ships in the next release, and the owner decides the What's New line then.
- **Blocked:** nothing.
- **Open:** web parity. The web matrix needs `repeat(auto-fill, minmax(280px, 1fr))` or a line in each repo's `PRODUCT.md` before the next parity audit. Long titles past about 35 characters truncate in a 280-point card. If feedback complains, three title lines in Columns is the suggested fix.
- **Not recorded:** results of the owner's device checks listed in the record.
- **Assumption:** the toggle stays enabled when only one column fits, which is most iPads with the sidebar showing.

# Save the task editor with a keyboard shortcut (issue #39, planned 2026-11-01)

Branch: `feat/editor-save-shortcut` off `origin/main`. Standard tier: about 10 lines of app code, one new UI test file, and docs. No package, sync, or wire change. Record: `docs/2026-11-01-editor-save-shortcut.md`.

## Resuming From Here

- **Done:** ⌘S, `isSaving`, and `canSave` in `TaskEditorView`; `EditorSaveShortcutTests`; the Field Guide row and footnote; `spec.md`. `swift test` 901 tests pass across its five runs. Seven UI tests pass on iPhone 17 Pro Max and iPad Air 13-inch (M4), both iOS 26.5, used because the iPad Pro 13-inch (M5) only has iOS 27.0 here. iPhone, iPad, and Mac Catalyst build clean.
- **Next:** the owner runs the Mac walk (command in the record), hand-checks a real iPad, a held ⌘S, and dead-key composition, then marks the draft PR ready.
- **Blocked:** macOS refused the test runner's UI automation authorization twice ("System authentication is running"), so nothing has run on the Mac beyond a build. `testSavesOnTheFirstPressAfterOpeningByTap` has never run.
- **Open:** the simulators drop the first ⌘ key after a launch, for every shortcut. Cause not diagnosed. Esc does nothing in an edited task editor, though the Field Guide says it closes any sheet.
- **Changed from the plan:** the failing tests answered the unknowns instead of pressing keys by hand, and a failed-save test was added. The plan below stands as written otherwise.
- **Assumption:** the PR is a draft because the Mac is the platform the reporter most likely uses and it's unverified.

## Spec

Pressing ⌘S in the task editor does exactly what tapping Save does, on iPhone with a keyboard, iPad, and Mac Catalyst, with focus in any field.

- Text typed in the tag or subtask field and not yet added gets saved. `save()` already flushes both drafts, so this is the reporter's "after adding a tag" case.
- An empty or whitespace-only title does nothing, matching the disabled button.
- A validation or missing-task failure keeps the sheet open and shows the same message.
- ⌘S does nothing while the "Discard changes?" alert or the dependency picker is up.
- A held or repeated ⌘S saves once.
- The Field Guide lists ⌘S and stops saying something false about typing.

Out of scope: ⌘↩ (see decision), a File menu item, the Saved and smart view editors, and web and Android.

## Decision: ⌘S only (default, owner can change)

The reporter offered either key. ⌘S goes on the visible Save button with one modifier, is the standard Save key on Mac and iPad, and appears in the iPad hold-⌘ overlay. A button takes one shortcut, so ⌘↩ would need a second hidden button, and the Notes field is multi-line, so it has a real chance of conflicting. Adding ⌘↩ later is cheap if anyone asks.

## Plan

1. **Spike the unknowns on iPad and Mac, no commit.** Add the modifier and press it by hand. Record the results in the implementation notes.
   - Does ⌘S reach a toolbar button inside a sheet with focus in Title, Tags, and Notes? If Catalyst doesn't route it, fall back to the hidden-button pattern in `ContentView.swift:132`.
   - Does the default Catalyst File menu already claim ⌘S?
   - Does it fire behind the dependency picker or the discard alert, and does holding it repeat?
   - Does a dead-key or IME composition in progress reach the binding before the save?
   - Report only: do ⌘N and ⌘K fire behind an open editor with edits, and does esc close it? The Field Guide says esc closes any sheet, and Cancel has no `.cancelAction`.
2. **Write the failing test.** Add `ScreenshotTests/EditorSaveShortcutTests.swift`, gated on `TEST_RUNNER_EDITOR_SAVE_SHORTCUT=1`, launching with `--demo-seed`, modeled on `EditorDiscardTests`, and using `app.typeKey("s", modifierFlags: .command)`. Run `xcodegen generate` for the new file. It must fail because the editor stays open.
   - Edit a task, type a tag without Return, press ⌘S: the sheet closes and the tag is there on reopen.
   - ⌘N, type a title, press ⌘S with focus in the title: one new card appears.
   - ⌘N with no title, press ⌘S: the editor stays open.
   - Type in Notes, press ⌘S: the note saved.
   - Discard alert up, and dependency picker up: ⌘S changes nothing.
3. **Implement in `App/Editor/TaskEditorView.swift`.**
   - Add `.keyboardShortcut("s", modifiers: .command)` to the Save button at line 196.
   - Add `isSaving`, as `SavedEditorView` and `SmartViewEditorView` already have.
   - Add `canSave`: non-empty title, not saving, no discard alert, no picker. Use it for `.disabled` and as a `guard` at the top of `save()`.
   - Set `isSaving = false` on all three failure paths in `save()`, including the "no longer exists" return, or a failed save locks the button.
4. **Update the docs.**
   - `App/Help/HelpView.swift`: add a ⌘S row and correct the footnote at line 174, using what the spike found about typing.
   - `spec.md:709`: add ⌘S to the shortcut list.
   - Add `docs/2026-11-01-editor-save-shortcut.md` with the decision and results, like the other dated records.
5. **Verify and open the PR.**
   - `cd GSDKit && swift test`.
   - Build iPhone 17 Pro Max, iPad Pro 13-inch (M5), and Mac Catalyst. Run the new test on both simulators on iOS 26.5, since iOS 27.0 simulators won't boot under Xcode 27.2.
   - Run the new test on Catalyst from an unlocked session. Every `--demo-` launch uses the in-memory store from `docs/2026-10-25-demo-seed-isolation.md`, so it's safe while signed in. Never add this test to `ReleaseReadinessTests`, which uses the live store.
   - Card taps don't register in Mac UI tests (`RefreshBaseline.swift:215`), so on Catalyst the unadded-tag case opens the editor with ⌘N. Saving an edit to an existing task on the Mac gets a hand check with a throwaway task.
   - The PR closes #39.

## Risks

- **No test proves the double-save guard.** A double save wouldn't duplicate the row, because `create` upserts on the same id. It would queue a second sync operation and move `createdAt`. That isn't visible from a UI test and `App/` has no unit test target, so the guard gets a build and a read.
- **The Help footnote may already be wrong.** It says shortcuts are suppressed while typing. ⌘S has to work while typing, and I found no suppression code on the hidden buttons, though I haven't pressed them to confirm.
- **Editors stay inconsistent.** ⌘S won't work in the Saved or smart view editors, which also have a Save button. This follows the issue's scope.
- **Release timing.** This goes out after 3.7.0. It doesn't belong on `chore/whatsnew-3.7.0`.

# Release must-fixes from the Sprint 1 deployment review (2026-10-31)

Branch: `fix/release-must-fixes` off `main` (`b440db8`). Standard tier. Same branch name in `gsd-taskmanager`. Not pushed.

## Resuming From Here

- [x] Reminder Complete and Snooze 1h open the suspended database for their work (`b120ddd`). Proven by a throwaway run against a real suspended file database, one action at a time. Real suspension is process-wide, so the committed tests record the window's order instead.
- [x] Account deletion holds sync throughout and signs out when server tasks were removed (`2b4b800`).
- [x] Version 3.7.0 (40) (`8f9ff31`). Release with `scripts/release.sh --no-bump`, or the script bumps the build again.
- [x] Verify: `swift test` 901 across five runs, iPhone 17 Pro Max, iPad Pro 13-inch (M5), and Mac Catalyst build, nine UI walks on iOS 26.5.
- **Next:** owner pushes and opens the PR, then the hand checks: reminder buttons on a real notification with the app backgrounded, and account deletion with a throwaway account.
- **Not done, by design:** `App/` has no test target, so the sync hold in `SyncCoordinator` and the sign-out in `SessionStore` have a build and a read, no test. `whatsnew.txt` still describes 3.6.3.
- **Assumptions:** 3.7.0 for the version, since this release adds features. On a partial failure the device signs out and signing back in uploads local tasks again before the user retries.
- **Open elsewhere:** web and Android hold no sync during deletion either. From reading only, they have the same shape.

# Matrix card fix and release 3.6.3 (39) to App Store Connect (2026-10-28)

Branch: `chore/release-3.6.3` off `main` (`2854e66`), PR #38. Records: `docs/2026-10-28-matrix-card-stretch.md` and the October 28 section of `docs/2026-10-17-release-readiness.md`.
Source: the owner's review of a Claude desktop fix for a stretched Do First card on iPad and Mac, then the instruction to update the docs, undo the project file changes, refresh the App Store screenshots, bump to 3.6.3 with the next build, push, and upload both platforms. 3.6.1 (38) is live on both.

- [x] Review: the spine overlay and the equal-row grid both hold; lopsided iPad captures in `build/screens/lop-*` show each one's part
- [x] Stray Xcode 27.1 project and scheme changes undone (they carried an app-only 3.6.2 (39) bump)
- [x] Docs: new decision record, superseded note on the 2026-10-25 Duo doc, `QuadrantCell` comments
- [x] Verify: `swift test` 288 green, `xcodegen generate` no change, iPhone 17, iPad Pro 13-inch (M5), and Mac Catalyst builds
- [x] Commits: `f8e57d6` fix, `8e30367` screenshots, `cdf27bf` bump
- [x] Screenshots: 6.5-inch 1284x2778, new 6.3-inch 1206x2622, iPad 13-inch 2752x2064, all without alpha
- [x] Pushed; PR #38 open
- [x] iOS upload: `UPLOAD SUCCEEDED`, delivery `d45686c4-97fb-47e2-a53a-6f952d9be79b`
- [x] Mac upload: `UPLOAD SUCCEEDED`, delivery `2a502031-36f6-4bcd-8c7b-732856d28d90`
- [x] Processing state of build 39 read back from the API: VALID on iOS and macOS
- [x] Release record appended to the readiness doc

## Resuming From Here
- Done: the fix, the docs, the screenshots, the bump, both uploads, and the release record, all on PR #38.
- Next: merge PR #38 and tag `v3.6.3`. Then in App Store Connect, create the 3.6.3 version on iOS and macOS, attach build 39, paste `whatsnew.txt`, upload the iPhone and iPad sets from `screenshots/`, and submit for review.
- Blockers: none.
- Assumptions: branch plus PR rather than a push to `main`; the Mac App Store screenshots were not recaptured; the new screenshots stay local until the owner uploads them.

# Release 3.6.0 (37) to App Store Connect (2026-10-26)

Branch: `chore/release-3.6.0` off `main` (`0114c51`). Record: the October 26 section of `docs/2026-10-17-release-readiness.md`.
Source: the owner's instruction to build both platforms, bump the version and build appropriately, and deploy to the iOS and Mac App Stores. The live version on both is 2.2.0; 3.5.0 build 36 was uploaded on October 25 and never attached to a version. PR #34 (Saved) merged after it, so this is a minor bump.

- [x] Preflight: clean `main` in sync with origin, App Store Connect API key in the environment, Xcode 27.1, 288 package tests pass
- [x] Bump: `scripts/bump-version.sh minor` (project.yml and the regenerated pbxproj) to 3.6.0 (37)
- [x] `whatsnew.txt` leads with Saved on both platforms; the rest stays cumulative since 2.2.0
- [x] iOS: archive, export, upload; `UPLOAD SUCCEEDED`, delivery `879aeed0-d021-44d1-8279-19437b3834a1`
- [x] Mac Catalyst: `scripts/release.sh --mac --no-bump`; `UPLOAD SUCCEEDED`, delivery `0679d942-cf38-4f2c-a775-c729c63a0f57`
- [x] Processing state of build 37 read back from the API: VALID on iOS and macOS
- [x] Release record appended to the readiness doc
- [x] Owner's go-ahead for push and PR: branch and tag `v3.6.0` pushed, PR #35 open

## Resuming From Here
- Done: the bump, both uploads, the What's New copy, and the release record; committed on this branch with the local tag `v3.6.0`.
- Next: merge PR #35, then in App Store Connect: create the 3.6.0 version on iOS and macOS, attach build 37, paste `whatsnew.txt`, submit for review.
- Blockers: none. Both builds already show VALID.
- Assumptions: a minor bump because PR #34 is a new feature; the What's New stays cumulative since 2.2.0 because no 3.x version record exists; builds 35 and 36 stay unused.

# Release 3.5.0 (36) to App Store Connect (2026-10-25)

Branch: `chore/release-3.5.0` off `main` (`86d81ea`). Record: the October 25 section of `docs/2026-10-17-release-readiness.md`.
Source: the owner's instruction to bump to 3.5.0 and release both platforms. The live version on both is 2.2.0; build 35 (3.0.0) was uploaded on October 18 and never submitted.

- [x] Preflight: clean `main` in sync with origin, App Store Connect API key in the environment, Xcode 27.1
- [x] Bump: `scripts/release.sh set 3.5.0 36` (project.yml and the regenerated pbxproj)
- [x] iOS: archive, export, upload; `UPLOAD SUCCEEDED`, delivery `24370c4e-37ef-4c0c-a141-26f61f8e80a0`
- [x] Mac Catalyst: `scripts/release.sh --mac --no-bump`; `UPLOAD SUCCEEDED`, delivery `c0e90ef0-d9d9-4207-9a9a-457a41462e66`
- [x] `whatsnew.txt` rewritten for 3.5, cumulative since 2.2.0
- [x] Release record appended to the readiness doc
- [x] Processing state of build 36 read back from the API: VALID on iOS and macOS
- [x] Owner's go-ahead for push and PR: PR #33 merged as `06dca9b`, tag `v3.5.0` is on origin

## Resuming From Here
- Done: the bump, both uploads, the What's New copy, and the release record; committed on this branch.
- Next: the owner gates (push and PR), then in App Store Connect: create the 3.5.0 version on iOS and macOS, attach build 36, paste `whatsnew.txt`, submit for review.
- Blockers: none for the uploads. The processing check is a read of the API and repeats until both builds show VALID.
- Assumptions: 3.5.0 rather than 3.0.1 on the owner's word; the What's New covers everything since 2.2.0 because no 3.0.0 version record exists; build 35 stays unused.

# iPhone Duo: matrix rows in landscape and a large widget (2026-10-25)

Branch: `fix/duo-matrix-rows-and-large-widget` off `main` (`62f868f`). Decisions: `docs/2026-10-25-iphone-duo-matrix-rows-and-large-widget.md`.
Source: findings 6 and 7 of the iPhone Duo, iOS 27, and new-device readiness review of 2026-10-24.

- [x] Evidence: content-sized cells (220 pt minimum) in one scrolling page; widget families small and medium; snapshot limit 8
- [x] Finding 6: `MatrixGridView` pins two rows below 760 pt of viewport height; `QuadrantCell(pinnedHeight:)` scrolls its own list
- [x] Finding 7: `systemLarge` added; large shows eight rows at subheadline size
- [x] Finding 6 guard: the pinned cell's inner scroll view takes `scrollBounceBehavior(.basedOnSize)`, so a short list leaves the pull to the page's refresh
- [x] Verify: iPad mini (iOS 27.0, landscape) matrix before (`build/screens/duo-matrix-before`, second row below the fold) and after (`duo-matrix-after`, full 2x2 in view); iPad Air unchanged (`duo-matrix-after-air`, 0 px dark and 82 px light against `editor-bar`); `swift test` 283 green; `xcodegen generate` no project change; iPhone 18 Pro, iPad Air 13-inch (M4), and Mac Catalyst builds clean
- [x] Docs, memory; three commits on this branch (finding 6, finding 7, docs)
- [x] Pushed; PR #32 merged as `86d81ea`; local branch removed

## Resuming From Here
- Done: both fixes, the bounce guard, every verification run, the decision record, and memory; committed on this branch.
- Next: the owner's Device Hub look at the open Duo in landscape and the large widget on a Home Screen.
- Blockers: the Duo inner display and the widget render are owner-checked; the iPad mini walk misses the sidebar's Archive and Settings rows (harness, out of scope).
- Assumptions: a 760 pt threshold; the large widget shows the snapshot's eight rows; no snapshot cap change; pull-to-refresh on a pinned cell is reasoned from Apple's bounce default, not measured.

# iPhone Duo: upside-down portrait (2026-10-25)

Branch: `fix/duo-upside-down` off `main` (`67d28d0`). Decisions: `docs/2026-10-25-iphone-duo-upside-down.md`.
Source: finding 5 of the iPhone Duo, iOS 27, and new-device readiness review of 2026-10-24.

- [x] Evidence: iPhone list has three orientations, iPad list four; nothing in the app reads orientation
- [x] Fix: `UIInterfaceOrientationPortraitUpsideDown` added to the iPhone list in `project.yml`; `xcodegen generate`; plist checked (only the spec and the plist changed)
- [x] Verify: Duo, iPad, and Mac Catalyst builds clean; launched on the Duo; `swift test` 283 green; probe: iPhone 18 Pro refuses upside-down with the list, the Duo simulator ignores programmatic turns (owner-run)
- [x] Docs, lessons, memory; committed on this branch
- [ ] Owner's go-ahead for push and PR

## Resuming From Here
- Done: the change, its verification, the probe, and the decision record, committed on this branch.
- Next: the owner gates (push and PR), then the owner's Device Hub turn on `main` first; close the PR if the open phone already follows.
- Blockers: the Duo simulator ignores programmatic turns, so the only Duo measurement is the owner's.
- Assumptions: shipped under stated doubt (Apple says the inner display ignores the list); the one certain effect is on Home-button iPhones.

# DemoSeed isolation (2026-10-25)

Branch: `fix/demo-seed-isolation`, in the worktree `../.worktrees/gsd-iosapp-demo-seed` (another
session owns the main checkout). Decisions: `docs/2026-10-25-demo-seed-isolation.md`. Source: the
2026-10-24 account wipe by the Mac widths harness; the tasks were restored from the Mac's Trash
the next day.

- [x] Red: `DemoFixturesTests` fails to compile on the missing type (refuses a store with a real task, nothing deleted or queued; seeds 24 into an empty store; a second seed leaves 24)
- [x] Green: `GSDStore/DemoFixtures.swift` holds the fixtures and the guarded `seed(into:now:)`; `App/Support/DemoSeed.swift` is the launch wrapper
- [x] `GSDApp.init`: a `--demo-seed` launch opens `AppDatabase.inMemory()` and uses `SignedOutTokenStore`
- [x] `swift test`: 283 tests, 31 suites green
- [x] `xcodegen generate`; iPhone 18 Pro, iPad Air 13-inch (M4), and Mac Catalyst builds pass
- [x] Smoke: `RefreshBaseline.testCaptureEveryScreen` on the iPhone 17 Pro simulator, light and dark, 14 screens each, both passed; the simulator's on-disk `gsd.sqlite` kept its Sept 7 timestamp, so the demo launch never opened it
- [x] Docs and lessons written; code committed as `32063ed`, docs in the commit after it
- [x] Pushed; PR #30 open against main
- [x] Review of PR #30 (12 findings) resolved 2026-10-25: `HarnessLaunch.isIsolated` (any `--demo-` argument) swaps every shared seam (defaults suite, reminders, Spotlight, share outbox, widget snapshot); the seed refuses any non-empty store and lost its delete loop; failures are loud; the legacy screenshot runner launches isolated

## Resuming From Here
- Done: tests, package type, app wiring, three builds, the simulator smoke, decision doc, lesson, both commits, the main merge, and the review fixes.
- Next: merge PR #30, then remove the worktree (`git worktree remove ../.worktrees/gsd-iosapp-demo-seed`).
- Blockers: none; the merge is the owner's call.
- Assumptions: the guard reads live tasks only (the set the seed deletes); the Mac harness is not re-run on this Mac until the owner chooses to.

# iPhone Duo: Field Guide shortcuts follow the width (2026-10-25)

Branch: `fix/duo-help-shortcuts` off `main` (`316cb8c`). Decisions: `docs/2026-10-25-iphone-duo-help-shortcuts.md`.
Source: finding 4 of the iPhone Duo, iOS 27, and new-device readiness review of 2026-10-24.

- [x] Evidence: one idiom check in the app (`HelpView.swift:289`); the sheet is presented once, from `ContentView`; the editor already takes `compactPresenter`
- [x] Fix: `HelpView(compactPresenter:)`, shortcuts shown on a regular presenter (the Mac always); `ContentView` passes its size class
- [x] Test: `testHelpShortcutsFollowTheRootWidth` (green by construction on iPhone and iPad; red only on the open Duo, which the owner runs)
- [x] Verify: `swift test` 283 green; iOS simulator and Mac Catalyst builds clean; the test passes on iPhone 18 Pro (hidden) and iPad Air (shown)
- [x] Docs, memory; committed on this branch
- [ ] Owner's go-ahead for push and PR

## Resuming From Here
- Done: fix, test, docs, and verification; committed on this branch.
- Next: the owner gates (push and PR), then the owner's run of the test on the open Duo.
- Blockers: the red case needs the open Duo (owner).
- Assumptions: one rule (the presenter's width); no connected-keyboard check.

# iPhone Duo: the editor bar on the outer display (2026-10-25)

Branch: `fix/duo-editor-bar`, stacked on `fix/duo-screenshot-harness` (PR #27 was still open on GitHub when this started; rebase onto `main` once it merges). Decisions: `docs/2026-10-25-iphone-duo-editor-bar.md`.
Source: the new finding in PR #27. Once the task editor's form scrolls on the Duo's outer display, the sheet's title, Cancel, and Save vanish.

- [x] Evidence: every failure dump shows the sheet's `NavigationBar` keeping its frame with no children; the iOS 27.1 SwiftUI interface and Apple's docs read (toolbar minimization, vertical bars)
- [x] Red: `ReleaseReadinessTests.testEditorBarSurvivesScroll` fails on the closed Duo (title, Cancel, and Save gone after one scroll; back after scrolling up) and passes on iPhone 18 Pro
- [x] Root cause confirmed by a one-variable test: iOS 27 bar minimization on scroll; `toolbarMinimizationBehavior(.never, for: .navigationBar)` alone turned the Duo test green
- [x] Fix in `TaskEditorView`, guarded for iOS 27; the test is green on the Duo and still green on iPhone 18 Pro
- [x] Verify: `swift test` 283 green; iPhone, iPad, and Mac Catalyst builds clean; the `duo` walk 14 + 14, the iPhone walk 14 + 14, and the iPad walk 12 + 12, all with zero failures
- [x] Docs, lessons, memory; committed on this branch
- [ ] Owner's go-ahead for push and PR (rebase onto `main` once PR #27 merges)

## Resuming From Here
- Done: root cause confirmed, fix applied and committed, every verification run green.
- Next: on the owner's go-ahead, rebase onto `main` (after PR #27 merges) and open the PR.
- Blockers: the owner gates only (push and PR; the PR #27 merge for the rebase).
- Assumptions: the fix lives in `TaskEditorView` only; the empty vertical strip the sheet reserves on the outer display is a separate follow-up.

# iPhone Duo: screenshot harness (2026-10-25)

Branch: `fix/duo-screenshot-harness`. Decisions: `docs/2026-10-25-iphone-duo-screenshot-harness.md`.
Source: finding 3 of the iPhone Duo, iOS 27, and new-device readiness review of 2026-10-24.
Design approved: `duo` (headless, closed pose, outer display) and `duo-open` (owner unfolds in
Device Hub, inner display, portrait); the empty editor bar seen on the outer display is reported,
not fixed here, if it reproduces on a fresh build.

- [x] Red: the unchanged walk on the closed Duo: 13 failures (no `tabBars` element, idiom picks the wrong walk, editor drag scrolls an already large sheet)
- [x] `RefreshBaseline`: pick the walk by what is on screen; `selectTab` falls back to labeled buttons; `goBack` matches `BackButton`; drag the grabber only when the sheet is not already expanded; drag the sheet away if Cancel is missing
- [x] `capture-screens.sh`: `duo` reboots into the closed pose; `duo-open` waits for the inner display (variation, not brightness); display UUIDs discovered per boot; every Duo PNG pixel-verified (size, no alpha); iPad default moved to the 27.0 iPad Air 13-inch (M4)
- [x] Green: fresh build, `duo` light and dark clean (14 + 14, verified 1398x2034, no alpha); iPhone 18 Pro 14 + 14 and iPad Air 12 + 12, zero failures
- [x] Editor bar re-checked on the fresh build: reproduced (scrolling the form empties the sheet's bar on the outer display); reported in the doc, fix deferred to a follow-up
- [ ] `duo-open`: inner display captured at 2007x2853 after the owner unfolds (the first run waited an hour with the phone closed and timed out, as designed)
- [x] Docs, lessons, memory; harness committed as `c2110ae`
- [ ] Owner's go-ahead for push and PR

## Resuming From Here
- Done: harness committed (`c2110ae`); outer display, iPhone 18 Pro, and iPad Air walks are green; the editor-bar finding is in the doc; `duo-open` ran once with `DUO_WAIT=3600` and timed out because the phone stayed closed.
- Next: when the owner opens the Duo in Device Hub (portrait), re-run `bash scripts/capture-screens.sh duo-harness duo-open`, check for 2007x2853 PNGs with no alpha, and record the result in the doc. Then push and open the PR on the owner's go-ahead.
- Blockers: the inner-display walk and the push both wait for the owner.
- Assumptions: portrait for the inner display; the raw captures are the App Store Connect set, composites stay in the launch kit.

# iPhone Duo: fold state and vertical bars (2026-10-24)

Branch: `fix/duo-fold-state-and-vertical-bars`. Decisions: `docs/2026-10-24-iphone-duo-fold-and-bars.md`.
Source: findings 1 and 2 of the iPhone Duo, iOS 27, and new-device readiness review of the same day.

- [x] Red: `RefreshBaseline.testSelectionSurvivesRootSwap` (Mac widths harness) fails on both swaps
- [x] Green: `PaletteController.carryToCompact()` and `carryToRegular()`, applied from `ContentView` on a size-class change (`04b4a21`)
- [x] Branded title omitted on vertical bars: `brandedNavigationTitle(_:)` is a view modifier over `VerticalBarsReader`
- [x] `SyncStatusChip` renders a `Label` in every state
- [x] `axisBehavior(.horizontalOnly)` tried on the text buttons and removed: the title row exists regardless, and nothing overflowed
- [x] Verify: `swift test`, iPhone Duo, iPad, and Mac Catalyst builds, both Mac widths tests, Duo inner-display captures
- [x] Commit the bars change (`966b90b`); push and the PR wait for the owner

## Resuming From Here
- Done: both fixes are in; the root-swap test is green; the Duo inner display confirms the bars change; iPhone 18 Pro and iPad Air still show the branded title.
- Next: merged as PR #26 (`2d9de92`, 2026-10-25). The Device Hub closed-pose checks (close and reopen with Dashboard in view; delete, then Undo) are still owner-owed.
- Blockers: the closed pose cannot be driven from this shell (no Accessibility for Rex Server; the owner chose to set poses by hand).
- Assumptions: the Browse root maps to the Matrix on opening; text buttons keep their text everywhere.

# Parity port: Apple sync safety, editor merge, and archive sync (2026-10-13)

Source of truth: the claude.ai Project "GSD Task Manager Project", `parity/backlog.md`.
Written without a Swift toolchain (the build session couldn't reach download.swift.org),
reviewed by hand, then tested on a Mac before each push.

- [x] B-04, B-05, B-06: merged as #19 (`4e4963e`)
- [x] B-03: merged as #20 (`3976a05`)
- [ ] B-43: `fix/archive-deletes-server-copy`. Archiving now deletes the server copy, as on web
  and Android. Decision: `docs/2026-10-13-archive-sync-parity.md`

## Resuming From Here
- [ ] On `fix/archive-deletes-server-copy`: `cd GSDKit && swift test`, build iPhone and iPad, push, open the PR
- [ ] After merge, mark B-43 fixed in `parity/backlog.md`
- Follow-ups logged in the backlog, not started: B-42 (edit beats a queued delete), B-44
  (far-future clamp), B-45 (index after delete), D-9, D-10

# iOS 27 / macOS 27 refresh (3.0.0)

Branch: `feat/ios27-refresh`. Brief: `../design_handoff_ios27_refresh/gsd-iosapp.md`
(source review: `iOS 27 Refresh Review.dc.html` beside it). Stance: selective Liquid
Glass. System chrome may take glass; `surfaceCard()`, quadrant washes, sheet content, and
the matrix stay opaque. No token changes, no contract changes.

Prior state: the product video shipped on `video/product-demo` (PR #17 open); its plan
lives in git history at `388d7ef`.

## Phase 0: rebuild and baseline (blocking)
- [x] Toolchain: Xcode 27.0 (27A266a), Swift 6.4, iOS 27.0 SDK and simulator runtime
- [x] `project.yml`: 3.0.0 (34). `SWIFT_VERSION` stays "6.0" (a language mode; the compiler rejects 6.4)
- [x] `cd GSDKit && swift test` baseline green (271 Swift Testing tests, 30 suites)
- [x] Build iPhone, iPad, and Catalyst on the 27 SDK (zero errors, zero project warnings, no source change)
- [x] @State macro sweep: nothing to fix; the macro coexists with the wrapper and every `State(initialValue:)` site compiles
- [x] Scene lifecycle audit: scene-based already; removed the dead `AppDelegate.performActionFor` (pre-scene path)
- [x] Baseline screenshots on all three targets (light and dark): iPhone 14/14, iPad 11/12, Mac 3 (matrix, smart view, dashboard)
- [x] Commit `f5c7fb4`

## Phase 1: Liquid Glass, selectively
- [x] `AppAppearance.configure()`: title attributes only; appearance objects dropped (pixel-identical on iPhone)
- [x] Glass slider extremes: simulator Settings has no Display page; analytic AA check in the doc, `GlassSetting.swift` for the owner's device pass
- [x] `PRODUCT.md`: principle 6, editorial surfaces never take glass
- [x] Catalyst pass: selected-row rule unified, sidebar keeps the system material (experiment in the phase2 captures), menu commands unchanged
- [x] Sidebar: Matrix row carries the four-pigment mark; selected row defers to `.primary` (iPad ink pill, Mac neutral fill)
- [x] Commit `e93efdb`

## Phase 2: new SwiftUI APIs
- [x] `.swipeActions` on the iPad matrix cards inside `.swipeActionsContainer()` (iOS 27); `SwipeRevealRow` stays as the iOS 26 fallback because the floor stays at 26
- [x] `reorderContainer` evaluated and rejected (no stored order; a positional field is a three-repo contract change); see the doc
- [x] Toolbar `visibilityPriority` (search high, Show Completed and Edit low) plus `tabBarMinimizeBehavior(.onScrollDown)`
- [x] Commit (with Phase 3.1, one unit)

## Phase 3: resizable iPhone app
- [x] Root swap: selection and Browse path already shared; the editor sheet moved to the root (`PaletteController.editor`), five per-surface sheets removed
- [x] Fixed geometry sweep: undo window as the tab bar accessory on iOS 26.1+ (`UndoDeleteController`), trend picker `fixedSize`; capture bar, detents, rings already fluid
- [ ] Three window widths plus the mid-session swap on the Mac (`--demo-window` hook, `testCaptureWidths`): code in, run blocked by the locked Mac session
- [ ] Commit

## Phase 4: icon and widget
- [x] Layered app icon `App/AppIcon.icon` (check group first, opaque tiles, dark specializations); live on the iPad Home Screen in both appearances; Clear/Tinted need a device look
- [x] Today's Focus: due-state shape markers (filled overdue, half today, outline later), `widgetRenderingMode`-aware tint; sample rows carry due states
- [x] Catalyst menu bar and Mac widget: not applicable (no status item; the widget extension is iOS only)
- [ ] Commit

## Verification gates (every phase)
- `cd GSDKit && swift test`
- `xcodegen generate`, then build iPhone, iPad, and Catalyst
- Screenshot comparison against the Phase 0 baseline for every touched screen

## Resuming from here
- Done: Phases 0, 1, 2, 3.1 committed (`f5c7fb4`, `e93efdb`, `83887f4`); Phase 3b (undo accessory, geometry, Mac width hook) and Phase 4 (icon, widget) applied and compiling on all three targets; `whatsnew.txt` drafted for 3.0.0
- Next: review the `phase3` captures (iPhone, iPad, widget demo), commit Phase 3b then Phase 4, final three-target build, handoff
- Blocked: Mac captures (`phase2 mac`, `phase3 mac`, `widths`) need an unlocked GUI session; the glass slider extremes need a device
- Assumptions: `xcode-select` points at the Command Line Tools on this machine; every
  xcodebuild call sets `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`


# Local App Store readiness pass (2026-10-17)

Scope: inspect release configuration and existing behavior, fix confirmed issues, verify locally.
Preserve architecture, identity, capabilities, and privacy declarations. No commits or uploads.

- [x] Discover project: shared SwiftUI iOS app with Mac Catalyst, GRDB 7.10.0, optional PocketBase sync.
- [x] Baseline: 281 package tests; iOS Simulator and Catalyst Release builds.
- [x] Reproduce backup-validation/counting bug with two failing regression tests, then fix.
- [x] Full suite after fix: 283 tests, 31 suites.
- [x] First-launch capture, cancellation, editing, and relaunch persistence: iPhone and iPad Release UI tests.
- [x] Confirm duplicate View menus at runtime; consolidate commands into the system menu.
- [x] Unsigned iOS device archive; inspect versions, device families, extensions, privacy manifests.
- [x] Expanded iPhone lifecycle: iOS 27.0 and 26.5; final-source iOS 26.5 rerun passed.
- [x] Final unsigned iOS device and Catalyst archives, and final 283-test package suite.
- [x] Dark iPhone screen walk: 14 captures; inspected editor/dashboard/settings/capture.
- [x] Stop the celebration timeline after its burst and when Reduce Motion is enabled.
- [x] Closed October 18: original iPad context-menu lifecycle passed in about five minutes; XCTest idle waits caused the apparent stall.
- [x] Save final evidence ledger with blockers and exact owner validation steps.

Resuming from here: see docs/2026-10-17-release-readiness.md and build/release-readiness/.
Signed Catalyst Debug/Release builds and normal matrix startup were verified on October 18; see the evidence ledger for runtime coverage and remaining distribution gates.
The live privacy policy omits optional third-party shared-link title requests; owner review is required.


# Release-readiness follow-up (2026-10-18)

Owner is handling certificate/profile reconciliation. Continue locally without commits or publication.

- [x] Prepare shared-link title disclosure in the marketing site's privacy policy; static build and edited-file lint pass. Preserve its existing bun.lock and gallery work.
- [x] Diagnose the iPad context-menu automation wait with process samples; original UI passes. Discard ineffective preview experiment.
- [x] Fix reproduced large-text editor crowding: expanded presentation, one-column quadrant picker, and UI regression.
- [x] Final accessibility audits pass after hiding decorative quadrant heading icons flagged on iOS 26.5; iOS 27 iPhone/iPad largest-text reruns also pass.
- [x] Reverify affected app builds/unsigned archives, 283 package tests, and update the evidence ledger.
- [x] Owner resolved certificate profiles; signed Catalyst Debug/Release builds, signatures, matrix startup/relaunch, menus, and Delete/Undo verified.
- [x] Owner authorized committing readiness fixes and opening a PR on October 18.
- Account/provider flows, physical-device VoiceOver, distribution validation, and App Store Connect state remain separate checks.
# Saved on iOS (2026-10-26)

Branch: `feat/saved-tasks`, isolated checkout `../gsd-iosapp-saved` from `06dca9b`.
Contract: `tasks/spec.md`; approved web behavior and the owner's iOS follow-up.

- [x] Add failing model, wire, migration and backup regression tests.
- [x] Implement Saved storage/wire placement and mapper round trips; package suite passes.
- [x] Add failing transition, active-query, reminder and snapshot tests.
- [x] Implement save, short notes and return through the shared TaskStore.
- [x] Build native Saved, task actions, navigation and search with existing tokens.
- [x] Verify package tests, iPhone/iPad/Catalyst builds and isolated UI walks.
- [x] Commit logical units and document evidence and remaining release steps.

## Resuming From Here

- Done: native Saved, short notes, search, reviewed return and web sync. 730 package
  tests: 729 pass, optional localhost system test skipped in that run and passes
  separately with real PocketBase/web/native clients. Light/dark phone/iPad walks,
  save/delete Undo, all three app builds, backup parity and screenshot review pass.
- Next: review PR/CI after the owner-authorized push, and native release work
  if requested. See `docs/2026-10-26-saved-ios.md` for evidence and review questions.
- Blockers: none for local implementation. Xcode CLI verification was used because
  XcodeBuildMCP tools are unavailable. The referenced OpenWiki quickstart is absent.
- Assumptions: Saved belongs in Browse/Library; iOS 26 minimum and current iOS 27
  system chrome remain; no submission or production data writes in this task.

# Synced-field backfill (2026-10-27)

Branch: `fix/synced-field-backfill` from `a1555bb`. Same branch name on the web.
Contract: `docs/2026-10-27-synced-field-backfill.md`.

- [x] Failing tests: `SyncCursorTests` contract cases, `SyncEngineBackfillTests`.
- [x] `SyncCursor.contractVersion` + `needsBackfill`/`markBackfilled`; `sync()` runs one
      epoch pull with `mergeSameVersion` when the cursor predates the contract.
- [x] Full `swift test`: 738 tests across the package suites, all passing (288 in GSDSync,
      including the 8 new cases). `xcodegen generate` left project.pbxproj unchanged.
- [x] Debug builds with CODE_SIGNING_ALLOWED=NO: generic iOS Simulator, iPad Air 13-inch
      (M4) simulator, and Mac Catalyst all succeed.
- [x] Committed on the branch. Push and PR wait for the owner.

## Resuming From Here

- Done: the fix and its tests; the dated doc explains the bug and the contract.
- Next: the owner's push and PR, paired with the web branch of the same name.
- Blockers: none locally.
- Assumptions: no version bump in this PR; the owner's release script bumps at release.

# Release 3.6.1 (38) (2026-10-27)

Branch: `chore/release-2026-10-27` from `4352ce1`. The owner asked to build and deploy
iOS and Mac with the Saved sync fix; the web deploy is the owner's.

- [x] Pre-bump: `swift test` 738 pass. App Store Connect API read showed 3.6.0
      READY_FOR_SALE on both platforms, so a patch bump.
- [x] `scripts/bump-version.sh patch`: 3.6.0 (37) to 3.6.1 (38).
- [x] iOS upload succeeded: delivery `f0778687-3597-4c0e-83e1-d30f95304a41`, 11,206,423 bytes.
- [x] Mac Catalyst upload succeeded: delivery `b9b864bd-03f1-49c2-83b8-82633e9dbe6a`, 13,141,509 bytes.
- [x] `whatsnew.txt` leads with the 3.6.1 fix; the readiness doc records the upload.
- [ ] Commit the record; push and PR on the owner's go-ahead.
- [x] Owner created the 3.6.1 versions, attached build 38, and submitted both for review (WAITING_FOR_REVIEW).

## Resuming From Here

- Done: both uploads succeeded; the record is written.
- Next: the owner's commit (the session's commit hook blocks it), then push and PR for this record.
- Blockers: none locally.
- Assumptions: patch bump because 3.6.0 is live; the recorded times are the upload
  completion times in UTC, taken from the log timestamps.
