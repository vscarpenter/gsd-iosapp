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
only in a token's last seven days. The backend's tokens last 30 days
(`docker/pb_migrations/1793562900_users_auth_token_30_days.js` in the web repo), so a session
revoked on day one showed a bare error for up to 23 days.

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

## Whoever meets the refusal

A sync isn't the only thing that reads the token. The realtime connection reads it, and so do a
health read, a replace flush, and each realtime event. In a token's last seven days every one of
those refreshes first, and `AuthService.refresh` forgets a token that refresh refuses. Foreground
starts three of them together, so the sync is often not the one the server answers first.

So the mark is written in one place: `AuthService` calls `onSessionRefused` at the moment it
forgets a refused token, in `refresh` and in `forget(refusedToken:)`. `GSDApp` points that at
`SyncCursor.markSessionEnded`. Nothing else writes the mark.

- A run that finds no token reports the ended session too, so the coordinator stops whichever
  caller met the refusal.
- `SyncCoordinator.refreshHealth` asks the engine after every health read, which covers a
  refusal that no sync follows (reachability returning, a replace flush).
- The mark is written only when this service forgot the token. If the user signed out while the
  refusal was on its way, the store is already empty, nothing is forgotten, and nothing is
  marked. They ended the session, and there's nothing to tell them.

The mark is spent when a run starts with a token, or when the user signs out. A run with no token
leaves it alone. Health and the engine both ignore it while a token is stored, so a stale mark
can't show beside a live session or stop its sync.

## What a 403 means

Inside a run, a 403 still ends the run and still keeps the session. PocketBase answers a refused
token with a 401. A 403 more likely comes from something in front of the server, and the web
reads it the same way (`isSessionRefusal` in `lib/sync/error-categorizer.ts`).

The refresh call follows the same rule. `AuthService.refresh` used to forget the token on a 401
or a 403. It now forgets it on a 401 only, as the web does (`refreshAuthOutcome` in
`lib/sync/pb-auth.ts`). A 403 answered to a refresh is treated like a failed request: the stored
token is used while it still has life left, and the next token read tries the refresh again.
Android gets the same rule in its own change. The web differs in one detail: it keeps the token
on a 403 too, and it stops that run.

Account deletion keeps its own rule. A 401 or a 403 there still reads as a session that can't
delete anything, and the user is asked to sign in again.

## Evidence

- `SyncEngineSessionRejectedTests` wires the real `AuthService` into the engine, as `GSDApp`
  does. On `main` a refused token stayed stored and the run reported only an error string, on a
  full sync and on a push-only run.
- A second reader found four cases the first version missed, and each has a test that failed
  before the fix: a refusal another caller received, a health read that meets the refusal, a run
  with no token keeping the notice, and a sign-out while the refusal was on its way.
- `AuthServiceSessionRefusedTests` pins when the service reports an ended session, and when it
  doesn't: a failed refresh, a refresh answered with a 403, a sign-out, a refusal for an older
  token. The 403 case failed before its change, here and in the engine's tests.
- Eleven mutations of the new guards each fail at least one test. They cover the stored-token
  guard in `forget`, both halves of the engine's check, the two no-token reports, and the
  push-only run spending the mark.
- `AuthServiceTests.forgettingARefusedTokenClearsOnlyThatToken` and
  `SyncHealthTests.anEndedSessionOutranksEveryOtherWarning`, each seen failing first.
- `swift test` passes.

## Not verified here

The `App/` half is wiring: the shared cursor and two arguments in `GSDApp.swift`, the
ended-session state and the check after each health read in `SyncCoordinator.swift`, and one line
in `SettingsView.swift`. The package tests don't compile
`App/`, so it needs the three app builds and a look at the chip and Settings on a device.

## Accepted edges

- **Erase everywhere.** The remote erase asks no auth-refresh, so a dead token lists as an empty
  account and the erase reports success with every task still on the server. That's a separate
  bug on `main`, and this change doesn't touch it.
- **Any 401 in a run.** The web ends the session only on auth-refresh's 401. Here a 401 from the
  listing or a write ends it too. PocketBase answers a refused token as a guest on those routes,
  so a 401 there still means the session is gone.
- **Settings after a local erase.** With the notice up, Erase All Data leaves "Your tasks are
  still on this device." on screen until the next sign-in.
- **An empty device.** With no tasks and an empty queue, nothing asks auth-refresh, so a dead
  token still reads as a clean sync of an empty account. The pre-run refresh catches it in the
  token's last week. Web and Android share this.
- **The account-switch dialog.** While it's open after a new sign-in, the chip can still hold
  the old notice behind the dialog. Any choice clears it.
