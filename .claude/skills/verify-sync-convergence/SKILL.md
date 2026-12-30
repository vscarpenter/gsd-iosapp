---
name: verify-sync-convergence
description: Model-checks, with TLA+ and TLC, that one task edited on two Apple devices ends with the newest edit on both devices and the server, so a change can't silently lose an edit or leave a device stuck on an old copy. Use when a change touches SyncEngine.swift (pull, push, sync, pushNow, applyRealtime, requeueFailed), LWW.swift, SyncCursor.swift, SyncQueueRepository.swift, TaskRepository.swift (upsert, restampIfUnchanged), TaskStore.swift (upsertEnqueued, or any place it sets updatedAt), TaskWireMapper.swift (toWire with current), PocketBaseTaskList.swift, PocketBaseTaskWrite.swift, TopThree.pushFocus, or when SyncCoordinator.swift starts a sync.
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

It needs Java 11 or later. It runs each config through `scripts/tlc.sh`, which pins TLC 1.7.4, checks its hash, and downloads it once to `~/.cache/gsd-tlc`. The full run takes about 45 seconds, two configs at a time. It exits 0 only when every result matches the table. Name configs to run only those: `bash docs/formal/sync-convergence/check.sh SyncConvergence FailedWrites`. The last lines print the folder that holds TLC's output, counterexamples included.

Expected result at the sync commit:

| Config | Expected | What it adds to the code |
|---|---|---|
| `SyncConvergence` | holds (1,487,536 states) | Nothing: three edits, syncs that stop partway, refused pushes, other tasks' records, lost realtime events |
| `FailedWrites` | holds (147,026) | Writes that fail until the row is marked failed, and the sync that revives it |
| `LostReplies` | holds (1,488,026) | Writes that land while the device sees an error |
| `FastClockHoldOff` | holds (333,288) | A client more than 5 minutes fast saves the task once. Checks only `UnsentEditStays` |
| `FindingClockBehind` | breaks `QuietMeansSameCopy` | B's clock runs 20 seconds ahead of A's (finding 1) |
| `FindingFastClock` | breaks `QuietMeansSameCopy` | A client more than 5 minutes fast saves the task once (finding 2) |
| `FindingRemoteSaveOverEdit` | breaks `QuietMeansNewestEdit` | An edit lands while a remote copy is being saved (finding 3) |
| `FindingOlderEventOverPull` | breaks `QuietMeansSameCopy` | A pull lands while an older realtime event is being saved (finding 4) |
| `FindingPushBeforeRowSave` | breaks `QuietMeansSameCopy` | A push lands between an edit's queue write and its row write (finding 5) |
| `BrokenPushOverwritesNewer` | breaks `QuietMeansNewestEdit` | Push drops its `isRemoteNewer` check |
| `BrokenPushWithoutCompare` | breaks `QuietMeansNewestEdit` | The server saves without comparing `expected_version` |
| `BrokenRefusedPushDropsRow` | breaks `QuietMeansNewestEdit` | A 412 removes the queue row |
| `BrokenFailedRowDropped` | breaks `QuietMeansNewestEdit` | A row out of retries is deleted, not kept as failed |
| `BrokenCursorFollowsClientStamps` | breaks `QuietMeansSameCopy` | The cursor follows `client_updated_at`, not the server's `updated` |
| `BrokenCursorMovesBeforeApply` | breaks `QuietMeansSameCopy` | The cursor moves when the listing arrives, not when the run finishes |
| `BrokenApplyIgnoresStamps` | breaks `UnsentEditStays` | Pull and realtime skip the strictly-newer check |
| `BrokenNoHoldOff` | breaks `UnsentEditStays` | `hasQueuedWriteHoldingOff` always says no |

The broken variants change the code's logic through the `Variant` constant, and they prove each rule can fail. A finding that starts to hold means someone fixed it. A broken variant that starts to hold means the model stopped checking that rule. Look into either one before you call it a pass.

Read every result with pstack's `/statechart` skill. Give it `SyncConvergence.tla`, the config, and the labels in `docs/formal/sync-convergence/view.mjs`. It tells each counterexample as its shortest path in plain words. The configs that hold are too large to draw, so expect a list of the rules that hold.

## Sync commit

`0bfba3a` (feat(settings): warn before an unsynced sign-out and add sign out everywhere). At that commit, the model describes every function in the coverage record. The server's half was read at `40a8bc5b` in `gsd-taskmanager`, the last change to `docker/pb_hooks/task-write-contract.js`.

To see what changed since, uncommitted edits included:

```sh
git diff --stat 0bfba3a -- GSDKit/Sources/GSDSync/{SyncEngine,LWW,SyncCursor}.swift \
  GSDKit/Sources/GSDStore/{TaskStore,TaskRepository,SyncQueueRepository,SyncQueueItem}.swift \
  GSDKit/Sources/GSDWire/{TaskWireMapper,PocketBaseTaskList,PocketBaseTaskWrite}.swift \
  GSDKit/Sources/GSDModel/TopThree.swift App/Sync/SyncCoordinator.swift
```

Move the sync commit forward only after you've read those diffs and confirmed that the model describes the code at the new commit.

## Coverage record

Each comment in `SyncConvergence.tla` names the function its step models. Paths are under `GSDKit/Sources/` unless they say otherwise.

| Model part | File | Function |
|---|---|---|
| `YouEdit`, and `"edit"` in `Split` | `GSDStore/TaskStore.swift` | `upsertEnqueued` (queue row, then task row, in two writes), and each mutation that sets `updatedAt = clock()` |
| `Saves`, `RowWriteLands` | `GSDStore/TaskRepository.swift` | `upsert`, which saves with no check of the row it replaces |
| `SyncStarts`, `Revived` | `GSDSync/SyncEngine.swift`, `App/Sync/SyncCoordinator.swift` | `sync`, `requeueFailed`, `isSyncing`; the triggers in `runSync` |
| `CursorStamp`, the listing | `GSDWire/PocketBaseTaskList.swift`, `GSDSync/SyncCursor.swift` | `listTasks` (`updated >= cursor`), `load` |
| `PullApplies`, and `"pull"` in `Split` | `GSDSync/SyncEngine.swift` | The loop in `pull`: `fetch`, compare, `upsert`, and `maxApplied` |
| `Finishes`, `Rewind` | `GSDSync/SyncEngine.swift`, `GSDSync/SyncCursor.swift` | The end of `sync`; `advance`, which takes off 5 seconds |
| `HoldsOff` | `GSDSync/SyncEngine.swift` | `hasQueuedWriteHoldingOff`, and the same check in `applyRealtime` |
| `PastCeiling`, `Capped`, `RemoteNewer`, `Guarded`, `Takes` | `GSDSync/LWW.swift` | `isPastCeiling`, `capped`, `isRemoteNewer`, `guardedVersion`, `resolve` |
| `PushLists`, `Pending`, `Trying` | `GSDSync/SyncEngine.swift`, `GSDStore/SyncQueueRepository.swift` | `push`, `pushNow`, `isDue`, `remoteIndex`, `pending` |
| `PushDrops`, `PushSends`, `PushRefused` | `GSDSync/SyncEngine.swift`, `GSDWire/PocketBaseTaskWrite.swift` | The loop in `push`, `updateTaskGuarded`, the 412 branch |
| `PushFails`, `PushUnheard`, `Charged` | `GSDSync/SyncEngine.swift` | `recordFailedAttempt` (5 tries, then `.failed`) |
| `p` in `ServerSaves` | `GSDWire/TaskWireMapper.swift`, `GSDModel/TopThree.swift` | `toWire(_:current:owner:deviceId:recordId:defaultReminder:)`, `pushFocus` |
| `row'` in `PushSends` | `GSDStore/TaskRepository.swift` | `restampIfUnchanged` |
| `VersionMatches` | `docker/pb_hooks/task-write-contract.js` in `gsd-taskmanager` | `conditionalWrite` |
| `EventArrives`, `EventLost`, and `"event"` in `Split` | `GSDSync/SyncEngine.swift`, `App/Sync/SyncCoordinator.swift` | `applyRealtime` and its `device_id` echo filter; `startSSE` |

## Check a change

1. Run the `git diff` from the sync commit section. If no covered file changed, run the check, and you're done.
2. Read the diff. For each changed function, find its row in the coverage record and its step in `SyncConvergence.tla`.
3. If the change alters what that step does, change the step's `"code"` path to match the new code. Do this before you run anything. Keep one code step as one model step: two database calls with an `await` between them are two steps.
4. Run `bash docs/formal/sync-convergence/check.sh`.
5. Every line matches: the change keeps the property within these bounds. Move the sync commit forward.
6. A line doesn't match: read that config's result with `/statechart`, then decide whether it's a real bug or a modeling error.

This procedure was proven once on a scratch break at `0bfba3a`: the 412 branch in `push` removed the queue row. After the matching change to `PushRefused`, `SyncConvergence`, `FailedWrites`, and `LostReplies` broke `QuietMeansSameCopy`. The counterexample showed the server refusing B's newer edit and B dropping it.

## A real bug or a modeling error

Replay the counterexample against the real engine and store, one step per model step. `docs/formal/sync-convergence/SyncConvergenceReplayTests.swift` already does this for each finding. It has two devices, an in-memory server that enforces the version check, and a gate that lands one write between another write's decision and its save. Add your replay there. To run it, copy it into the test target, then move the copy back out:

```sh
cp docs/formal/sync-convergence/SyncConvergenceReplayTests.swift GSDKit/Tests/GSDSyncTests/
(cd GSDKit && swift test --filter SyncConvergenceReplayTests)
mv GSDKit/Tests/GSDSyncTests/SyncConvergenceReplayTests.swift "$(mktemp -d)/"
```

At the sync commit, all five tests fail, each only on the case that triggers its finding. Their control cases pass. Assert the property, so a replay fails while its bug is real, and give it a control without the step that triggers the bug. Never commit a failing replay under `GSDKit/Tests`.

If the replay doesn't show the bug, treat the model as wrong until you show it isn't. Fix the step that doesn't match the code. Never weaken a rule, loosen `Quiet`, or narrow a config to make it hold.

## Update the model for an intended change

When the code changes on purpose, update its step and its row in the coverage record. If the change adds behavior the model lacks, add a step, and add a broken variant that shows the rule can still fail.

If the change fixes a finding, update the step the fix changed. Its config should then hold. Change its line in `check.sh` and in the table above to `holds`, and keep it as a regression guard. Move its replay into the package suite as a real test, since it now passes. Then note the fixing commit in the finding below, run the check, and move the sync commit forward.

## Findings at the sync commit

Each finding was replayed against the real engine and store at `0bfba3a`. Each replay ended with empty queues and a split that two more syncs on each device didn't repair.

1. **An edit made on a device whose clock is behind can stay on that device** (`FindingClockBehind`). B's clock runs 20 seconds ahead. B edits the task, and A pulls that edit. Another task's save moves A's cursor past it. A edits the task a few seconds later, and `TaskStore` stamps the edit from A's clock, which is earlier than the stamp already on the row. `push` reads B's copy as newer and removes A's row from the queue. A shows its edit, and B and the server never get it. If no other task moved the cursor, the next pull puts B's edit back over A's. The clocks only have to differ by more than the time between the two edits.
2. **A fast clock's save sticks on a device that took it** (`FindingFastClock`). A client more than 5 minutes fast saves the task. A device with nothing queued takes that copy, and `LWW.capped` stamps it 5 minutes ahead. Another device then sends an ordinary edit, which the server accepts. The first device compares that edit with its capped stamp and keeps the fast clock's copy.
3. **A move to Saved can be lost while a remote copy is being saved** (`FindingRemoteSaveOverEdit`). `pull` and `applyRealtime` read the row, decide, and then call `upsert`. If your edit lands in between, the older remote copy replaces it on the row. The push still sends your edit's content from the queue, but it reads Saved and the top three pick from the row. The server gets your edit without its placement, and every device follows. The gap is milliseconds long.
4. **An older event can replace a newer pulled copy** (`FindingOlderEventOverPull`). `applyRealtime` reads the row for an older event. A pull saves the newer copy, and then the event's `upsert` lands on top of it. If the newer event is lost and another task moved the cursor, no later pull repairs the row. It needs all three to happen together, so it's the least likely of the five.
5. **A push can send an edit without its placement** (`FindingPushBeforeRowSave`). `upsertEnqueued` queues the edit before it saves the row. A push that lands in between takes the content from the queue and the old placement from the row. Both copies carry the same stamp, so `LWW.resolve` treats them as equal, and the devices disagree about Saved until the next edit. The gap is milliseconds long.

Findings 3 and 4 share a cause: the compare and the save aren't one database write.

## Bounds, assumptions, and what's left out

Bounds: one task, two devices, one server. One tick is 5 seconds, the cursor's rewind. Time runs to tick 4 at most, with at most 3 edits in `SyncConvergence` and 2 in the other configs that hold. Each device queues at most 2 rows. A row gets 1 or 2 tries before it's marked failed, where the code allows 5. A pass covers these bounds, not every run of the app.

Assumptions:

- Each edit gets its own tick, so no two edits share a stamp.
- Every clock agrees, except where `Skew` or `FastClock` says otherwise.
- In the configs that hold, a read, its compare, and its save land as one step. In the code they're two. `Split` separates them, and findings 3, 4, and 5 are what that shows.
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
- A fast clock's stamp that comes inside the 5-minute window as time passes.
- The web and Android apps, except as the source of another task's record or of the fast clock. The web has its own model in `gsd-taskmanager`.
- Whether a quiet state ever comes. The rules say only what's true once it does.

## Keeping it in step

If covered code changed after the sync commit and nobody rechecked the model, use pstack's `/maintain-formal-verification-skill` to bring the model, the coverage record, and this file back in line.
