# A fast clock's save no longer sticks on one device

Branch: `fix/sync-fast-clock-copy`, on top of `fix/sync-lost-edits`. This fixes finding 2 from the
model in `docs/formal/sync-convergence/`. It changes a rule in `spec.md` (sections 7.1, 7.3, and 7.5).

## The problem

A client whose clock runs more than 5 minutes fast saves a task. Sync never trusted a stamp that far
ahead, so a device that took the copy stored it as its own clock plus 5 minutes. Another device then
made an ordinary edit, and the server accepted it. The first device compared that edit with the
stamp it had stored, up to 5 minutes ahead, and kept the fast clock's copy for good.

The limit came from each device's own clock at the moment it pulled. Two devices looking at the same
record stored two different stamps, and neither one matched the server's.

## The rule

The old rule in `spec.md` was that conflict decisions never use the server's `updated`. Now they use
it for one thing: to judge a `client_updated_at`. A stamp more than 5 minutes past `updated` isn't
trusted, and the copy counts as an edit made when the server saved it (`RemoteStamp`). Every device
reads the same `updated`, and it doesn't move as time passes, so they all store the same stamp.

Stamps inside the 5 minutes work as they did. A far-future copy still never beats a queued edit or
brings back an archived or trashed task.

## Pushing over the copy

A queued edit still replaces the fast clock's copy on the server. Devices that took that copy hold
it at `updated`, so an edit stamped before that would lose to it there. The push now moves the
task's queued edits past `updated` before it sends them (`SyncQueueRepository.raiseEdits`).

The replays and the model shaped two details. All the queued edits move in one write, because
raising only the first makes the second look older, and the next sync would drop it. And when
another device's newer edit has already replaced the row, the queued edit carries what the row shows.
Raising it as it was brought an older edit back over a newer one.

## What to know before approving

- A sign-in queues every task on the device, and a queued task beats a fast clock's copy. Before, that
  replaced the copy on the server only. Now it replaces it on every device, even when the signed-out
  copy is older.
- The web and Android still use the device's clock plus 5 minutes. They can keep a fast clock's
  copy the way iOS did.
- An edit the web, Android, or an older iOS build sends over a fast clock's copy keeps its own stamp.
  If that stamp is older than the copy's `updated`, an iPhone that took the copy keeps it.
- A device that runs more than 5 minutes fast stores its own edits with its own clock. It can still
  miss an edit that replaces one of them.
- A clock less than 5 minutes fast is trusted. If it saves an edit just before the fast clock's
  save, a device showing that edit can keep it.

## What we didn't do

- Treat the copy as an ordinary edit made at `updated`. It's less code, and it drops the hold-off and
  the raised stamps. But an edit waiting to sync from before that moment would lose to the fast clock.
- Store the server's `updated` on each row. It needs a schema migration.
- Change the web and Android. This rule would fit both, as a separate piece of work.

## How it's checked

- `SyncConvergenceTests` replays the finding, two edits waiting behind the fast clock's save, and
  an edit that had already lost. Each has a control case.
- `RaiseEditsTests`, `LWWTests`, and `SyncEngineClockSkewTests` cover the write and the rule.
- `check.sh` checks the model. Three broken variants each undo one part of this change.
