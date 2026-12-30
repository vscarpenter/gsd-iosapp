# Edits that one device kept to itself

Branch: `fix/sync-lost-edits`, on top of `chore/verify-sync-convergence`. The model in
`docs/formal/sync-convergence/` found five ways for an edit to end up different on two devices. Each
one also happened in the real `SyncEngine` and `TaskStore` with an in-memory server, and two more
syncs on each device didn't repair it. This branch fixes four. The fifth, a save from a clock more
than 5 minutes fast, changes a rule in `spec.md`, so it gets its own branch.

## An edit made behind another clock

The iPad's clock runs 20 seconds ahead of the iPhone's. An edit on the iPad reaches the iPhone, and
a few seconds later the task is edited there. The iPhone stamped that edit from its own clock, so
it looked older than the copy it replaced. The push read the server's copy as newer and dropped the
edit, and only the iPhone kept it.

`EditStamp.next(after:clock:)` now stamps an edit with the clock's time, or one millisecond after
the row it replaces when that is later. `TaskRepository.upsert(_:queueing:)` applies it inside the
write, because a pulled copy can land between the store's read and its save. Import Replace uses the
same rule for each task that is already on the device.

A row stamped more than 5 minutes past the clock isn't followed. That is the limit sync already uses
for a stamp it can't trust, and following one would pass a bad clock's stamp from edit to edit. So
two clocks more than 5 minutes apart can still lose an edit.

## A remote copy saved over a newer row

Pull and realtime read the row, compared stamps, and then saved without a second look. An edit that
landed in between was replaced. The push still sent the edit's content from the queue, but it read
Saved and the top three pick from the replaced row, so a move to Saved was lost. An older realtime
event could also replace a newer copy that a pull had just saved.

`TaskRepository.upsertIfUnchanged(_:since:)` saves a remote copy only if the row still has the stamp
it was compared with, in the same write. If the row changed, nothing is saved, and the engine
compares the record again.

## An edit saved in two writes

The store queued an edit before it saved the row, so a new task always had its queue row when
deletion reconcile looked (Fix E, 2026-06-10). A push that landed between the two writes took the
content from the queue and the old placement from the row. `upsert(_:queueing:)` now writes both rows
in one transaction. Fix E still holds, and a failed write leaves neither row.

One behavior changes with it. Before, a failed queue write was ignored and the edit was saved
anyway. Now the edit fails with it, and the caller gets the error. Both rows are in the same
database, so one rarely fails alone.

## What we didn't do

- Compare a version counter in place of the stamp. It needs a schema migration, and `EditStamp`
  already gives every edit a stamp later than its row's.
- Lock the engine for a whole pull. A slow request would then block edits, and the app must stay
  usable offline.
- Change the web or Android apps. The web also stamps an edit from the device's clock, so it may
  have the first problem too. Nobody has tested that yet.

## How it's checked

- `SyncConvergenceTests` replays each counterexample against the real engine and store, with a
  control case beside it.
- `EditStampTests` and `TaskRepositoryEditTests` cover the stamp and both checked saves.
- `docs/formal/sync-convergence/check.sh` checks every order of steps within the model's bounds.
  Four of its broken variants are the code before these fixes, so the check fails if one is undone.
