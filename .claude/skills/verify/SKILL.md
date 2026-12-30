---
name: verify
description: Build, launch, and drive the GSD app on iPhone, iPad, and Mac, and prove a change works with test results and screenshots. Use before every commit that changes GSDKit, the app, the widgets, the share extension, or the watch app, and whenever you're asked to verify, prove, or smoke-test a change.
---

# verify

`swift test` proves the logic. This skill proves the app. It needs a Mac with Xcode, so in a cloud session without one, run step 1 if Swift is available, report the rest as DEFERRED, and stop.

## Keep real data safe

On October 24, 2026, a harness run on the Mac deleted the owner's real tasks through sync. `docs/2026-10-25-demo-seed-isolation.md` has the full story. These rules follow from it:

- Launch with a `--demo-` argument whenever you drive the app. Any of them turns on `HarnessLaunch.isIsolated`: an in-memory store, signed out, and no shared App Group.
- Never launch a dev-signed Mac build without a `--demo-` argument. It opens the same database and session as the installed app.
- Tests behind `RELEASE_QA=1` use the live store on purpose. Run them only on a disposable simulator, never on the Mac.

## 1. Test the package

```bash
(cd GSDKit && swift test)
```

If the change touches sync (`GSDSync`, the task or queue repositories, or any place `TaskStore` sets `updatedAt`), also run the `verify-sync-convergence` skill. It checks orderings the package tests don't reach.

If the change is only in `GSDKit` and nothing on screen depends on it, stop here and report.

## 2. Build every target you affect

Run `xcodegen generate` first if `project.yml` changed. iPhone and iPad are co-equal, so UI work needs both.

```bash
xcrun simctl list devices available     # pick names that exist on this Mac
xcodebuild -project GSD.xcodeproj -scheme GSD \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
xcodebuild -project GSD.xcodeproj -scheme GSD \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' build
```

For shared UI or an extension, also run the Mac Catalyst build in `CLAUDE.md`.

## 3. Drive the behavior

Use the UI test that covers the change. Each class skips itself unless its variable is set, and `xcodebuild` needs the `TEST_RUNNER_` prefix to pass it through.

| Behavior | Test class | Variable |
|---|---|---|
| Discarding an edit | `EditorDiscardTests` | `EDITOR_DISCARD=1` |
| Saving from the keyboard | `EditorSaveShortcutTests` | `EDITOR_SAVE_SHORTCUT=1` |
| Due times | `DueTimeEditorTests` | `DUE_TIME=1` |
| Escalation and Mark Urgent | `EscalationFlowTests` | `ESCALATION=1` |
| Saved | `SavedFlowTests` | `SAVED=1` |

```bash
TEST_RUNNER_EDITOR_DISCARD=1 xcodebuild test -project GSD.xcodeproj -scheme GSDScreenshots \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -only-testing:GSDScreenshotTests/EditorDiscardTests
```

**A skipped test looks like a pass.** Read the log and confirm the test ran. If it says skipped, the variable didn't reach it.

If no class covers the change, add one that launches with `--demo-seed --demo-clock 1789146000 --demo-appearance light`. For a quick look without a test:

```bash
xcrun simctl launch --terminate-running-process booted dev.vinny.gsd \
  --demo-seed --demo-clock 1789146000 --demo-appearance light
xcrun simctl io booted screenshot build/verify.png
```

Install the build from step 2 with `xcrun simctl install` before you launch, or you'll check old code.

## 4. Look at it

For a visual change, capture every screen in light and dark:

```bash
bash scripts/capture-screens.sh verify iphone ipad
```

Set `IPHONE_UDID` and `IPAD_UDID` if the script's defaults don't exist on this Mac. The script prints "reported failures" and still exits 0 when a test fails, so read its output and check the screen counts. Then open the PNGs in `build/screens/verify/`. A file on disk isn't proof until you've looked at it.

## 5. What this can't prove

Report these as not checked, and leave them to the owner:

- The Mac share extension at runtime. It needs a signed build in `/Applications`.
- Signed-in sync against the live server. `swift test` covers the engine.
- Notifications, widgets, and Spotlight. A `--demo-` launch turns them off or redirects them.

## Report

```
Verification: <the change in one line>
Package tests: PASS / FAIL (<count>)
Built: iPhone / iPad / Mac
Driven: <test class or steps>, <ran, not skipped>
Looked at: <PNG paths, light and dark>
Not checked: <list>
Verdict: PASS / FAIL / DEFERRED
```

Never make a failing check pass with a retry, a sleep, or a skip.
