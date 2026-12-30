---
name: verify-sync-convergence
description: Model-checks, with TLA+ and TLC, that one task edited on two Apple devices ends with the newest edit on both devices and the server, so a change can't silently lose an edit or leave a device stuck on an old copy. Use when a change touches SyncEngine.swift (pull, land, landEvent, push, sync, pushNow, applyRealtime, requeueFailed), LWW.swift, SyncCursor.swift, SyncQueueRepository.swift (raiseEdits included), TaskRepository.swift (upsert with queueing, upsertIfUnchanged, restampIfUnchanged), EditStamp.swift, TaskStore.swift (upsertEnqueued, or any place it sets updatedAt), TaskWireMapper.swift (toWire with current), PocketBaseTaskList.swift, PocketBaseTaskWrite.swift, TopThree.pushFocus, or when SyncCoordinator.swift starts a sync.
---

# Verify sync convergence

The model lives in `docs/formal/sync-convergence/`. It follows one task on two devices (A and B) and the PocketBase server. It covers the push queue, the pull cursor, last-write-wins, the server's version check, realtime events, and the far-future hold-off.

## The property and the harm

The property: once nothing is left to send or receive, both devices and the server hold the same copy of the task, and it's the newest edit by `client_updated_at`.

The harm when it breaks: an edit you made shows on one device and never reaches the other. The queue is empty, so nothing on screen says so.

"Quiet" means each device has an empty queue, no run or save under way, no realtime event on its way, and a next pull that would change nothing. So a break is a split that lasts until someone edits the task again. The model checks three rules:

| Rule | In plain words |
|---|---|
| `QuietMeansSameCopy` | Once both devices are quiet, both show the server's copy. |
| `QuietMeansNewestEdit` | Once both devices are quiet, the server holds the newest edit, with its placement (Saved and the top three pick). |
| `UnsentEditStays` | An unsent edit stays on screen until a newer edit replaces it. A fast clock's copy never replaces it. |

## Run it

```sh
bash docs/formal/sync-convergence/check.sh
```

It needs Java 11 or later. It runs each config through `scripts/tlc.sh`, which pins TLC 1.7.4, checks its hash, and downloads it once to `~/.cache/gsd-tlc`. The full run takes about a minute, two configs at a time. It exits 0 only when every result matches the table. Name configs to run only those: `bash docs/formal/sync-convergence/check.sh SyncConvergence FailedWrites`. The last lines print the folder that holds TLC's output, counterexamples included.

Expected result at the sync commit:

| Config | Expected | What it adds to the code |
|---|---|---|
| `SyncConvergence` | holds (1,768,366 states) | Nothing: three edits, syncs that stop partway, refused pushes, other tasks' records, lost realtime events |
| `FailedWrites` | holds (150,722) | Writes that fail until the row is marked failed, and the sync that revives it |
| `LostReplies` | holds (1,907,298) | Writes that land while the device sees an error |
| `FastClockLaterEdit` | holds (770,856) | A client more than 5 minutes fast saves the task once, with time for an edit well after it |
| `FindingClockBehind` | holds (449,819) | B's clock runs 20 seconds ahead of A's (finding 1, fixed) |
| `FindingFastClock` | holds (487,957) | A client more than 5 minutes fast saves the task once, with up to 2 edits waiting (finding 2, fixed) |
| `FindingRemoteSaveOverEdit` | holds (136,024) | Each remote save takes two steps, so an edit can land inside it (finding 3, fixed) |
| `FindingOlderEventOverPull` | holds (349,246) | An event's save takes two steps, so a pull can land inside it (finding 4, fixed) |
| `BrokenEditStampIgnoresRow` | breaks `QuietMeansSameCopy` | An edit takes the clock's time even over a row stamped later (finding 1) |
| `BrokenSaveSkipsCheck` | breaks `QuietMeansNewestEdit` | A remote save doesn't check the row it was judged by (finding 3) |
| `BrokenEventSaveSkipsCheck` | breaks `QuietMeansSameCopy` | The same, for an event's save (finding 4) |
| `BrokenEditSavesInTwoWrites` | breaks `QuietMeansSameCopy` | An edit's queue row and task row are two writes (finding 5) |
| `BrokenCapFollowsDeviceClock` | breaks `QuietMeansSameCopy` | Each device limits a far-future stamp by its own clock (finding 2) |
| `BrokenPushKeepsOldStamp` | breaks `QuietMeansSameCopy` | A push over a far-future copy keeps the edit's own older stamp (finding 2) |
| `BrokenRaiseRevivesLostEdit` | breaks `UnsentEditStays` | A push over a far-future copy raises an edit the row had already replaced |
| `BrokenPushOverwritesNewer` | breaks `QuietMeansNewestEdit` | Push drops its `isRemoteNewer` check |
| `BrokenPushWithoutCompare` | breaks `QuietMeansNewestEdit` | The server saves without comparing `expected_version` |
| `BrokenRefusedPushDropsRow` | breaks `QuietMeansNewestEdit` | A 412 removes the queue row |
| `BrokenFailedRowDropped` | breaks `QuietMeansNewestEdit` | A row out of retries is deleted, not kept as failed |
| `BrokenCursorFollowsClientStamps` | breaks `QuietMeansSameCopy` | The cursor follows `client_updated_at`, not the server's `updated` |
| `BrokenCursorMovesBeforeApply` | breaks `QuietMeansSameCopy` | The cursor moves when the listing arrives, not when the run finishes |
| `BrokenApplyIgnoresStamps` | breaks `UnsentEditStays` | Pull and realtime skip the strictly-newer check |
| `BrokenNoHoldOff` | breaks `UnsentEditStays` | `hasQueuedWriteHoldingOff` always says no |

The broken variants change the code's logic through the `Variant` constant, and they prove each rule can fail. Six of them are the code before a fix, whole or in part, so each finding has one that shows it can still fail. A broken variant that starts to hold means the model stopped checking that rule. Look into it before you call it a pass.

Read every result with pstack's `/statechart` skill. Give it `SyncConvergence.tla`, the config, and the labels in `docs/formal/sync-convergence/view.mjs`. It tells each counterexample as its shortest path in plain words. The configs that hold are too large to draw, so expect a list of the rules that hold.

## Sync commit

`50d3f28` (fix(sync): judge a fast clock's stamp by the server's time). At that commit, the model describes every function in the coverage record. The server's half was read at `40a8bc5b` in `gsd-taskmanager`, the last change to `docker/pb_hooks/task-write-contract.js`.

To see what changed since, uncommitted edits included:

```sh
git diff --stat 50d3f28 -- GSDKit/Sources/GSDSync/{SyncEngine,LWW,SyncCursor}.swift \
  GSDKit/Sources/GSDStore/{TaskStore,TaskRepository,SyncQueueRepository,SyncQueueItem}.swift \
  GSDKit/Sources/GSDWire/{TaskWireMapper,PocketBaseTaskList,PocketBaseTaskWrite}.swift \
  GSDKit/Sources/GSDModel/{TopThree,EditStamp}.swift App/Sync/SyncCoordinator.swift
```

Move the sync commit forward only after you've read those diffs and confirmed that the model describes the code at the new commit.

## Coverage record

Each comment in `SyncConvergence.tla` names the function its step models. Paths are under `GSDKit/Sources/` unless they say otherwise.

| Model part | File | Function |
|---|---|---|
| `YouEdit` | `GSDStore/TaskStore.swift`, `GSDStore/TaskRepository.swift` | `upsertEnqueued`, and each mutation that sets `updatedAt = clock()`; `upsert(_:queueing:)`, one write for both rows |
| `EditStamp` | `GSDModel/EditStamp.swift` | `next(after:clock:)` |
| `Saves`, `RowWriteLands` | `GSDStore/TaskRepository.swift` | `upsertIfUnchanged`, which saves only over the row the copy was judged by |
| `SyncStarts`, `Revived` | `GSDSync/SyncEngine.swift`, `App/Sync/SyncCoordinator.swift` | `sync`, `requeueFailed`, `isSyncing`; the triggers in `runSync` |
| `CursorStamp`, the listing | `GSDWire/PocketBaseTaskList.swift`, `GSDSync/SyncCursor.swift` | `listTasks` (`updated >= cursor`), `load` |
| `PullApplies`, and `"pull"` in `Split` | `GSDSync/SyncEngine.swift` | The loop in `pull`, with `maxApplied`; `land`: `fetch`, compare, `upsertIfUnchanged` |
| `Finishes`, `Rewind` | `GSDSync/SyncEngine.swift`, `GSDSync/SyncCursor.swift` | The end of `sync`; `advance`, which takes off 5 seconds |
| `Trusted`, `StampOf`, `SavedAt` | `GSDSync/LWW.swift` | `RemoteStamp`, from `client_updated_at` and the server's `updated` |
| `HoldsOff` | `GSDSync/SyncEngine.swift` | `hasQueuedWriteHoldingOff`, and the same check in `landEvent` |
| `RemoteNewer`, `Guarded`, `Takes` | `GSDSync/LWW.swift` | `isRemoteNewer`, `guardedVersion`, `resolve` |
| `PushLists`, `Pending`, `Trying` | `GSDSync/SyncEngine.swift`, `GSDStore/SyncQueueRepository.swift` | `push`, `pushNow`, `isDue`, `remoteIndex`, `pending` |
| `PushRaises`, `RaisedAt` | `GSDSync/SyncEngine.swift`, `GSDStore/SyncQueueRepository.swift` | `raiseEditsPastFastClocks`, `raiseEdits` |
| `PushDrops`, `PushSends`, `PushRefused` | `GSDSync/SyncEngine.swift`, `GSDWire/PocketBaseTaskWrite.swift` | The loop in `push`, `updateTaskGuarded`, the 412 branch |
| `PushFails`, `PushUnheard`, `Charged` | `GSDSync/SyncEngine.swift` | `recordFailedAttempt` (5 tries, then `.failed`) |
| `p` in `ServerSaves` | `GSDWire/TaskWireMapper.swift`, `GSDModel/TopThree.swift` | `toWire(_:current:owner:deviceId:recordId:defaultReminder:)`, `pushFocus` |
| `row'` in `PushSends` | `GSDStore/TaskRepository.swift` | `restampIfUnchanged` |
| `VersionMatches` | `docker/pb_hooks/task-write-contract.js` in `gsd-taskmanager` | `conditionalWrite` |
| `EventArrives`, `EventLost`, and `"event"` in `Split` | `GSDSync/SyncEngine.swift`, `App/Sync/SyncCoordinator.swift` | `applyRealtime` and its `device_id` echo filter; `landEvent`; `startSSE` |

## Check a change

1. Run the `git diff` from the sync commit section. If no covered file changed, run the check, and you're done.
2. Read the diff. For each changed function, find its row in the coverage record and its step in `SyncConvergence.tla`.
3. If the change alters what that step does, change the step's `"code"` path to match the new code. Do this before you run anything. Keep one code step as one model step: two database calls with an `await` between them are two steps.
4. Run `bash docs/formal/sync-convergence/check.sh`.
5. Every line matches: the change keeps the property within these bounds. Move the sync commit forward.
6. A line doesn't match: read that config's result with `/statechart`, then decide whether it's a real bug or a modeling error.

This procedure was proven once on a scratch break at `0bfba3a`: the 412 branch in `push` removed the queue row. After the matching change to `PushRefused`, `SyncConvergence`, `FailedWrites`, and `LostReplies` broke `QuietMeansSameCopy`. The counterexample showed the server refusing B's newer edit and B dropping it.

## A real bug or a modeling error

Replay the counterexample against the real engine and store, one step per model step. `GSDKit/Tests/GSDSyncTests/SyncConvergenceTests.swift` does this for each finding. It has two devices, an in-memory server that enforces the version check, and a gate that lands one write between another write's decision and its save. Add your replay there and run it:

```sh
(cd GSDKit && swift test --filter SyncConvergenceTests)
```

Assert the property, so the replay fails while its bug is real, and give it a control case without the step that triggers the bug. If you commit a replay before its fix, wrap the check in Swift Testing's `withKnownIssue`. The suite then passes until the fix lands, and fails to remind you to take the wrapper off.

If the replay doesn't show the bug, treat the model as wrong until you show it isn't. Fix the step that doesn't match the code. Never weaken a rule, loosen `Quiet`, or narrow a config to make it hold.

## Update the model for an intended change

When the code changes on purpose, update its step and its row in the coverage record. If the change adds behavior the model lacks, add a step, and add a broken variant that shows the rule can still fail.

If the change fixes a finding, update the step the fix changed. Its config should then hold. Change its line in `check.sh` and in the table above to `holds`, and keep the old behavior as a broken variant, so the check would catch the fix being undone. Take `withKnownIssue` off its replay. Then mark the finding below as fixed, run the check, and move the sync commit forward.

## Findings

Each finding was replayed against the real engine and store at `0bfba3a`. Each replay ended with empty queues and a split that two more syncs on each device didn't repair. All five are fixed: findings 1, 3, 4, and 5 in `80ed90f`, and finding 2 in `50d3f28`.

1. **An edit made on a device whose clock was behind could stay on that device** (`FindingClockBehind`). B's clock runs 20 seconds ahead. B edits the task, and A pulls that edit. Another task's save moves A's cursor past it. A edits the task a few seconds later, and `TaskStore` stamped the edit from A's clock, earlier than the stamp already on the row. `push` read B's copy as newer and dropped A's edit. Fixed: `EditStamp.next` stamps an edit after the row it replaces.
2. **A fast clock's save could stick on a device that took it** (`FindingFastClock`). A client more than 5 minutes fast saves the task. A device with nothing queued took that copy, and `LWW.capped` stamped it 5 minutes ahead. Another device then sends an ordinary edit, which the server accepts. The first device compared that edit with its capped stamp and kept the fast clock's copy. Fixed: `RemoteStamp` puts the copy at the server's `updated`, the same on every device, and `raiseEdits` moves queued edits past it before a push. While that fix was being written, the model also caught it bringing back an edit that had already lost (`BrokenRaiseRevivesLostEdit`).
3. **A move to Saved could be lost while a remote copy was being saved** (`FindingRemoteSaveOverEdit`). `pull` and `applyRealtime` read the row, decided, and then saved with no second look. An edit that landed in between was replaced on the row. The push still sent its content from the queue, but it read Saved and the top three pick from the row. Fixed: `upsertIfUnchanged` saves only over the row the copy was judged by.
4. **An older event could replace a newer pulled copy** (`FindingOlderEventOverPull`). The same gap, with a pull landing inside an event's save. The same change fixes it.
5. **A push could send an edit without its placement** (`BrokenEditSavesInTwoWrites`). `upsertEnqueued` queued the edit before it saved the row. A push that landed in between took the content from the queue and the old placement from the row. Fixed: `upsert(_:queueing:)` writes both rows in one transaction, so the code no longer has that gap to model.

## Bounds, assumptions, and what's left out

Bounds: one task, two devices, one server. One tick is 5 seconds, the cursor's rewind, except in finding 4's two configs, where it's longer. Time runs to tick 4 at most, with at most 3 edits in `SyncConvergence` and 2 in the other configs that hold. Each device queues at most 2 rows. A row gets 1 or 2 tries before it's marked failed, where the code allows 5. A pass covers these bounds, not every run of the app.

Assumptions:

- Each edit gets its own tick, so no two edits share a stamp.
- Every clock agrees, except where `Skew` or `FastClock` says otherwise.
- A remote save is two steps in the code: the row's read, then the checked save. `FindingRemoteSaveOverEdit` and `FindingOlderEventOverPull` model both. The other configs that hold treat them as one step.
- Two clocks are at most 5 minutes apart. `EditStamp.next` doesn't follow a row stamped further ahead than that, so an edit made that far behind can still be dropped.
- An edit reaches the server after the moment it's stamped, so the server's `updated` is later. A clock a little fast breaks that: an edit it stamps ahead of `updated`, saved just before the fast clock's save, can stay on a device that shows it.
- `QuietMeansNewestEdit` isn't checked when the fast clock saves, because its save isn't counted as an edit. The order of one device's own edits behind that save is covered by `fastClockOverTwoEdits`, not by the model.
- "Another task's record" is one another client saved at the moment of the listing.
- `sync` and `pushNow` never overlap on a device, and realtime events are applied one at a time.
- An edit replaces the whole task. Two devices editing different fields still means the newer edit wins whole.
- Backoff only delays a row, so the model lets a row that has failed be skipped or tried at any time.

Left out:

- Creates, deletes, archive, Trash, `reconcileDeletions`, and resurrect on sight.
- The first-sync seed, and the backfill pull after a contract version bump.
- Sign-in, sign-out, the session fence, and account switches.
- Fields that stay on the device, such as time entries and reminder state.
- Records with a missing or unreadable `client_updated_at` or `updated`.
- A device whose own clock is more than 5 minutes fast, as opposed to another client's. Its own rows keep its stamps, so it can still miss an edit.
- A fast clock's copy with a missing or unreadable `updated`, which falls back to the device's clock.
- The web and Android apps, except as the source of another task's record or of the fast clock. The web has its own model in `gsd-taskmanager`.
- Whether a quiet state ever comes. The rules say only what's true once it does.

## Keeping it in step

If covered code changed after the sync commit and nobody rechecked the model, use pstack's `/maintain-formal-verification-skill` to bring the model, the coverage record, and this file back in line.
