# A session the server ends says so

Branch: `fix/rejected-session-signs-out`, stacked on `fix/cursor-follows-account`. Found in the
2026-12-19 four-surface parity review (item I4 in the workspace plan
`plans/2026-12-19-parity-tail.md`). It mirrors the web's `SessionRejectedError` and
`forgetRefusedToken`.

## The bug

PocketBase reads a token it refuses as a guest. A guest lists `tasks` as 200 with no items, so
the only request that says "this token is dead" is auth-refresh, which answers 401. The engine
already asks it before it acts on a missing task, and a 401 there ended the run.

Nothing else happened. The token stayed in the Keychain, so every run failed the same way. The
toolbar showed "Sync error" and Settings showed a signed-in account with a Sync Now button that
couldn't work. `AuthService` forgets a refused token only when it refreshes one, and it refreshes
only in the last seven days of a 14-day token. A session revoked on day one showed a bare error
for a week.

The refresh path had its own gap. It did forget the token, and then said nothing: the next launch
showed sign-in buttons with no reason given.

## The fix

A 401 on a sync or a push-only run ends the session:

1. **The token goes, and only that token.** The engine hands the token the run used to
   `AuthService.forget(refusedToken:)`, which clears the Keychain only while that token is still
   the stored one. A sign-in that landed while the request was out keeps its newer token.
2. **Nothing else goes.** The cursor, the queue, and every task stay. This isn't a sign-out, so
   the next sign-in drops no queued delete (resurrect on sight, section 7, owner decision D-2).
   The cursor is also why this branch sits on the cursor fix: if another account signs in next,
   the cursor is forgotten there.
3. **The device says why.** `SyncCursor` stores a session-ended mark beside the cursor.
   `SyncHealth` puts "Your session ended. Sign in again to keep syncing." ahead of every other
   message, because no other message's advice can work first. The toolbar chip shows it, and
   Settings repeats it above the sign-in buttons with a line that the tasks are still here.
4. **The mark outlives the app.** A relaunch has no token, so no sync runs to report anything.
   `SyncCoordinator.start` asks the engine instead.

The mark is spent when a run starts with a token, or when the user signs out. Health also ignores
it while a token is stored, so a stale mark can't show beside a live session.

A token refused during the pre-run refresh gets the same mark. `AuthService.refresh` forgets a
token on a 401 or a 403 there, and the device is signed out either way.

## What a 403 means

Inside a run, a 403 still ends the run and still keeps the session. PocketBase answers a refused
token with a 401. A 403 more likely comes from something in front of the server, and the web
reads it the same way (`isSessionRefusal` in `lib/sync/error-categorizer.ts`).

## Evidence

- `SyncEngineSessionRejectedTests`: on `main` a refused token left the token stored and reported
  only an error string, on a full sync and on a push-only run. Four of its tests failed against a
  build with the new names and no behavior. The two that spend the notice failed once the mark
  was written and nothing cleared it. The rest are controls: a 403 or a 500 keeps the session, a
  failed refresh that keeps its token leaves no notice, and a refusal for an older token leaves
  a newer session alone.
- `AuthServiceTests.forgettingARefusedTokenClearsOnlyThatToken` and
  `SyncHealthTests.anEndedSessionOutranksEveryOtherWarning`, each seen failing first.
- `swift test` passes.

## Not verified here

The `App/` half is wiring: one argument in `GSDApp.swift`, the ended-session state in
`SyncCoordinator.swift`, and one line in `SettingsView.swift`. The package tests don't compile
`App/`, so it needs the three app builds and a look at the chip and Settings on a device.

## Accepted edges

- **Erase everywhere.** A 401 during the remote erase reports a failed erase and doesn't end the
  session. The next sync does.
- **An empty device.** With no tasks and an empty queue, nothing asks auth-refresh, so a dead
  token still reads as a clean sync of an empty account. The pre-run refresh catches it in the
  token's last week. Web and Android share this.
- **The account-switch dialog.** While it's open after a new sign-in, the chip can still hold
  the old notice behind the dialog. Any choice clears it.
- **The demo harness.** It runs with no token and reads the same App Group defaults. If the
  installed app's session has ended and nobody has signed in since, harness screenshots show
  the chip too.
