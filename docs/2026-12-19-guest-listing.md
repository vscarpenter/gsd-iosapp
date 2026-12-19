# A refused token lists as an empty account

Date: 2026-12-19

## The rule

PocketBase reads a token it refuses as a guest. `tasks` lists as 200 with zero items, and only
auth-refresh answers 401. So an empty listing proves nothing until auth-refresh has confirmed
whose token it is. Deletion reconcile and resurrect on sight already ask
(`SyncEngine.confirmIdentity`). Two other places trusted the listing.

## Erase everywhere

`eraseAllRemote` listed the account, deleted each record, cleared the queue, and reported a clean
result. The App wipes the device on a clean result (`SyncCoordinator.eraseEverywhere`).

With a dead token the listing was empty. Nothing was deleted, the queue was cleared, and the
result was clean. Settings said "All data erased." with every task still on the server. The
device was then empty, so nothing ever asked auth-refresh, and it kept reading as signed in.

The erase now confirms the token after the listing and before the first delete. A refusal, or a
token the server reads as another account's, is an error. The App already refuses the local wipe
on an error, and the queue stays for the retry.

## The one-time full pull

A contract bump owes one full pull that merges same-version rows
(`docs/2026-10-27-synced-field-backfill.md`). The run stamped the new version right after that
pull. If the first run of a new build met a dead token, the pull came back empty, the version was
stamped, and the run then failed at reconcile's auth-refresh. After the next sign-in nothing owed
the merge. Rows an older build had pulled never got `saved_at`, `focus_date`, or `focus_rank`, and
a later edit pushed them empty.

The version is now stamped at the end of a run that finished, beside the cursor. A guest's run
can't get that far when there are rows to repair: reconcile finds them unlisted, asks
auth-refresh, and stops. The web stamps its version at the same point.

The cost: a run that fails after the pull, for any reason, repeats the full pull next time. The
merge is idempotent, and the web has always worked this way.

## Evidence

- `SyncEngineGuestListingTests`, seven tests. Three failed on `main`: the erase reported success
  on a guest listing, the erase sent a delete before the token was confirmed, and a refused pull
  spent the backfill so the row never got `saved_at`.
- Four mutations of the two fixes each fail a test: no end-of-run stamp, the stamp back after the
  pull, and the erase with no confirmation.
- Two older erase test servers now answer auth-refresh. Their assertions didn't change.
- `swift test` passes.

## Not in this change

- An empty device. With no tasks and an empty queue, a sync asks no auth-refresh, so a dead token
  still reads as a clean sync of an empty account. Nothing is lost, and the token's last week
  catches it.
- Android's `eraseRemote` and its contract stamp. Check them against the same rule.
