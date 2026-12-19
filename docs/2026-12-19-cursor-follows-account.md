# The pull cursor belongs to one account

Branch: `fix/cursor-follows-account`, from `e41dfad`. Found in the 2026-12-19 four-surface
parity review (item I1 in the workspace plan `plans/2026-12-19-parity-tail.md`).

## The bug

The pull cursor is one string in App Group defaults. Nothing recorded whose account it came from.
Sign-out clears it (`SyncCoordinator.signedOut`), and that was the only thing keeping one
account's cursor away from another's.

A session the server ends never runs sign-out. `AuthService.refresh` clears the token on a 401 or
403 and leaves the cursor, on purpose: a re-sign-in to the same account should drop nothing, and
its queued deletes should still push (`docs/2026-11-07-resurrect-on-sight.md`, section 7).

So this sequence deleted every synced task on the device:

1. The device syncs as account A. The cursor is set, and no task has a queue row.
2. The server ends the session ("Sign out of all devices", a revoked token, a deleted account).
3. The user signs in as account B and picks "Keep my tasks."
4. `sync()` sees a cursor, so it skips the first-sync seed. The pull starts at A's cursor.
5. Reconcile lists B's account, finds none of the kept tasks, confirms the token is B's, and
   deletes each one as "deleted on another device." They don't go to Trash.

The same cursor also hid B's older records when the device held no tasks, because the pull never
went back past A's stamp.

Android was already safe (`OwnerChange.adopt` clears the cursor and queues every kept task). Web
refuses the second sign-in until the local data is reset.

## The fix

1. **The cursor carries its owner** (`gsd.sync.cursorOwner`). `SyncCursor.adopt(owner:)` runs at
   the top of `sync()` and of the push-only drain, right after the owner is read from the token.
   A cursor stamped for another account is forgotten the way sign-out forgets it: the contract
   version stays, so no backfill is owed. The run then seeds every local task, pulls from the
   beginning, and pushes, which is the path a sign-out followed by a sign-in already took.
2. **It runs before the sign-in drop.** `dropSignedOutDeletes` decides by the cursor, so after a
   switch it now drops the deletes queued for the old account, as it does after a sign-out.
   Three tests pin the order, for the full sync, the push-only run, and the same account's
   return. With the two calls swapped, the old account's delete removed the new account's record.
3. **A cursor with no stamp is kept.** It came from a build before this one. Forgetting it would
   seed and upload every task on the first sync after the upgrade.
4. **The app tells the engine who signed in last.** `SessionStore` has kept `gsd.lastOwnerId`
   since the June account-switch work. `beginSignIn(previousOwner:)` passes it down before a token
   exists, and an unstamped cursor takes that owner. This covers a device whose session ended
   before it ever ran this build. It happens before the token lands, so a foreground sync that
   fires as OAuth returns can't read the cursor first.

Same account, same behavior: a re-sign-in after a rejected token keeps its cursor and its queued
deletes.

## Evidence

- `SyncEngineAccountSwitchTests` runs the sequence through the real `SyncEngine` and GRDB
  repositories against a fake server for account B. On `main`,
  `keptTasksSurviveASwitchAfterAServerEndedSession` failed with an empty task table and no
  uploads. It passes here with both tasks kept and uploaded.
- The suite also pins the pull from the beginning, the push-only drain, the same-account control,
  the unstamped cursor, and the remembered owner at sign-in.
- `SyncCursorTests` pins `adopt` alone, including that the contract version survives.
- `swift test` passes: 482 sync tests, and the other four targets unchanged.

## Accepted edges

- **No remembered owner and no stamp.** A device that never recorded `gsd.lastOwnerId` (signed
  out since before June) and still holds an unstamped cursor is treated as the same account. The
  account-switch dialog makes the same assumption for the same device.
- **The switch dialog is skipped when the device holds no active tasks.** The engine rule doesn't
  depend on the dialog, so that path also pulls the new account from the beginning.
