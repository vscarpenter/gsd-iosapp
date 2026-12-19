# An import never takes a task the user still has

Branch: `fix/import-safety`, from `e41dfad`. Found in the 2026-12-19 four-surface parity review
(items I2 and I3 in the workspace plan `plans/2026-12-19-parity-tail.md`). The backup envelope
doesn't change.

## Bug 1: a Merge pulled live tasks back into the archive or trash

`GRDBArchiveRepository.archive(_:at:)` and `GRDBTrashRepository.trash(_:at:)` each save their row
and delete the live task with the same id, in one write. That's right when the user archives or
deletes a task. The import called the same methods for every archive and trash row in a backup,
with no check on what the device held.

A backup is older than the device restoring it. So this sequence lost work:

1. Archive task A, then export a backup.
2. Restore A from the archive and edit it.
3. Merge-import the backup.

The import archived A again, with the backup's old content, and deleted the edited live copy. The
server still held A, so other devices kept showing it. The same import overwrote the device's own
archive and trash rows, which reset a trashed task's 30-day clock to the backup's stamp. It also
let a backup task keep an id that already sat in the archive or trash, so one id lived in two
tables.

### The rule

An id lives in one lifecycle table: live, archive, or trash. These are the web's rules from
ADR 0013 and ADR 0015 (`applyTasks`, `applyArchivedTasks`, and `applyTrashedTasks` in
`lib/tasks/import-export.ts`):

- **The live copy wins.** A backup's archive or trash row is skipped when its id is live. Under
  Replace, "live" is what the backup itself restored, so a backup that lists one id as both live
  and archived restores it live.
- **Under Merge, the device's own row wins next.** A backup's archive row is skipped when the id
  is already archived or trashed here. A trash row is skipped when the id is already trashed or
  archived here.
- **Under Merge, an archived or trashed id is taken.** A backup task that collides with one gets
  a new id, as a collision with a live task always did.
- **A Replace removes an archive or trash row for an id it restores as live.** This matters for
  a backup from before archive and trash travelled, which leaves both stores in place.

## Bug 2: a Replace deleted a task the backup listed

Replace deletes the tasks a backup leaves out, here and on the server. The importer skips a task
that fails `TaskValidator` or doesn't decode, and counted it. The replace then saw an existing
task with that id as left out, deleted the row, and queued a server delete.

The device can hold a row its own validator rejects, because a pull stores what the server sends.
So a user's own backup could delete their task on every device.

### The rule

"Left out" means absent from the file. `ImportResult.skippedTaskIDs` carries the ids the backup
lists and the parse skipped, read on their own so a row that doesn't decode still names its
task. `replaceAll(_:queueing:sparing:deletingLeftOut:)` leaves those rows and their queue rows
exactly as they are, inside the same single write. A skipped task with no row here stays
skipped. A task absent from the backup is still deleted. The skipped count the UI shows is
unchanged.

The copy Replace keeps can sit in any table. A skipped task's only copy may be in the archive,
which is local only: archiving deleted the server record. So Replace clears the archive and the
trash except for a skipped task's row. A skipped archive or trash row names its task as well.
Unreported, Replace deleted this device's live copy of it everywhere and archived nothing.

## A file with no readable row is refused

Sparing the skipped rows wasn't enough for one file: a `tasks` array where every row is skipped.
Another app's export looks like that. Replace then imported nothing and still deleted every task
the file didn't name, here and on the server. The result line read "Imported 0 tasks".

The owner decided on 2026-12-19 to refuse it (decision D12 in the workspace plan):

- A Replace of a file that lists rows, and yields none the app can import, throws
  `ImportError.malformed`. The parse throws it, so no write starts and nothing is deleted. The
  app shows what it shows for any file it can't read.
- The count spans the live, archived, and trashed lists. One readable row in any of them makes
  the file a backup, and its skipped rows keep this device's copies as above.
- A file that lists no rows at all is still a backup of nothing, and Replace still clears the
  device.
- Merge is unchanged. It deletes nothing, so it still reports "Imported 0 tasks (N skipped)".

## Evidence

- `ImportLifecycleTests`: 11 of its 12 tests failed on `main`, each with the loss it names. The
  twelfth is a control (a Merge still adds rows the device doesn't have).
- `ImportSkippedTaskTests`: five of its seven tests failed on `main`. The other two are controls.
- The four archive and trash cases in `ImportLifecycleTests` failed before their fix, which a
  review of the Android twin prompted. Four mutations of that fix each fail a test.
- `TaskImporterTests` also pins that a file with no `tasks` array is refused. Android read one
  as a backup of nothing until its own fix.
- The refusal: two new `TaskImporterTests` and one `ImportSkippedTaskTests` case failed before
  it. Five mutations each fail a test: no refusal, an empty backup refused, only live rows
  counted, Merge refusing too, and a refusal whenever any row is skipped. Eight older tests used
  a backup of nothing but skipped rows, so each gained one readable row.
- `swift test` passes: 306 store tests and 385 model tests. The cross-platform fixture tests
  pass untouched.

## Not in this change

- **The message for a refused file.** `ImportError` has no description of its own, so the app
  shows the system's generic text after "Import failed:". That's true of every unreadable file
  today, and it's worth its own change.
- **Settings on Merge.** iOS applies a backup's settings under Merge; web and Android apply them
  under Replace only. That's decision D3 in the workspace plan.
- **Android.** It replaces the device's archive or trash row on a Merge collision and has a test
  pinning that (decision D2). Its Replace has Bug 2 as well, fixed on its own branch.
