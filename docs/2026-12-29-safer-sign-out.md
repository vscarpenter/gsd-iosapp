# Sign-out says what it leaves behind, and can end every session

Branch: `feat/safer-sign-out`, paired with the same branch in `gsd-android`. Items I5 and A3 in the
workspace plan `plans/2026-12-19-parity-tail.md`. Vinny approved the design and the wording on
2026-12-29, which settles decision D10.

## The gap

Sign Out acted at once, whatever was waiting to sync. Edits survive that. The next sign-in queues
every task on the device again, so they upload. Deletes don't: the next sign-in drops the ones
queued before it (resurrect on sight, section 5), so a deleted task comes back when the account
still lists it. Nothing told the user either way.

The web and Linux apps could also end every session for an account, for a lost phone or a leaked
assistant token. This app couldn't.

## Sign Out

`SyncEngine.unsyncedCount()` counts every queued change, including the ones that failed.
`pendingCount()` leaves those out. If a change can't be read, it counts the tasks with changes
instead, because a zero would skip the warning. At zero, Sign Out acts at once, as before. Above
zero it asks:

> **3 changes haven't synced**
> Edits stay on this device and upload the next time you sign in. Tasks you deleted may come back.
> Sync Now · Sign Out Anyway · Cancel

Sync Now syncs and stays signed in. The count is read when the user taps, so an open dialog can't
count down to zero.

The account-switch prompt shows the same count, because Start Fresh erases those changes.

## Sign Out Everywhere

This always asks, because it ends sessions the user can't see from here. AI assistants set up with
a token from the account are among them. `AuthService.signOutEverywhere()` sends
`DELETE /api/gsd/sessions`, and the server changes the account's token key. That ends every token
issued before it. The answer decides what the app may claim:

| Answer | Result |
|---|---|
| 2xx | Signed out here and everywhere |
| 404 | The server has no such route. Signed out here only, and Settings says so |
| 401 on an unexpired token | The key has already changed, so signed out here and everywhere |
| Anything else, offline included | Still signed in, and Settings says so |

The 401 row covers a lost reply. The first try works, the phone never hears, and the retry is
refused because it worked. An expired token is refused either way, so its 401 proves nothing and
the user stays signed in. The web's `signOutEverywhere` follows the same rules.

"You're still signed in" shows only while that's true. After a lost reply, the next sync's 401 ends
the session, and the failure text goes with it.

Changing the key also makes the server refuse a sync that is already out. When that refusal lands
after the sign-out, the run reports "not signed in", the same as any run a sign-out stops. It shows
no sync error and leaves no history row.

The web discards its queue on sign-out. This app keeps the queue, so its dialog adds the unsynced
count.

## The server route

`docker/pb_hooks/session_revoke.pb.js` in the web repo holds the route. On 2026-12-29 it passed on a
local PocketBase 0.41.1, beside the hooks `api.vinny.io` runs. Both of one account's sessions ended,
another account's didn't, and the sign-in hooks still answered.

## Where the tests are

- `SignOutEverywhereTests`: every row of the table, and a signed-out device that asks nothing.
- `SignOutCopyTests`: the wording.
- `SyncEngineSessionRejectedTests.aRefusalAfterASignOutIsNotASyncError`: the late refusal.
- `SyncEngineHealthTests`: the count, with failed changes and with one that can't be read.
