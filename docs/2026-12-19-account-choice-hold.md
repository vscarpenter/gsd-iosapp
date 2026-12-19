# Nothing syncs as an account nobody accepted

Branch: `fix/hold-sync-until-account-accepted`, from `fix/rejected-session-signs-out`. Item I6 in
the workspace plan `plans/2026-12-19-parity-tail.md`. Found by reading during the 2026-12-19
parity work, and approved by the owner the same day.

## The bug

When a different account signs in on a device that holds tasks, the app asks what to do:
"Keep my tasks", "Start fresh", or "Cancel". The comment beside that state said sync stays parked
until the user answers. Nothing parked it.

Sign-in saves the new account's token first, inside `AuthService.signIn`. The dialog comes after.
Every sync trigger asked only one question, "is there a token?", so each of these could run as
the new account while the dialog was up:

- a return to the foreground, which the sign-in sheet closing can itself cause
- the two-minute timer and a regained network
- the debounced push after any edit
- a background refresh
- Sync Now and pull-to-refresh
- a realtime event

With no cursor, or another account's cursor, the first run seeds every local task for upload.
So the old account's tasks reached the new account before the user chose:

- "Start fresh" erased the device, and the next pull brought those tasks straight back.
- "Cancel" signed out and left them on the new account's server.

Quitting the app with the dialog up did the same. The next launch found a token and no pending
question, and synced.

## The rule

The app keeps one fact: the account it has accepted for the tasks on this device
(`gsd.lastOwnerId`, written by `SessionStore`). It's set when a sign-in proceeds, and when the
user picks "Keep my tasks" or "Start fresh". Sign-out keeps it, which is how the next sign-in
knows the account changed.

The engine now reads that fact before every run. As any other account, it uploads nothing,
deletes nothing, and writes nothing to this device:

- **A sync, a push, a replace flush:** the run returns at once with `awaitingAccountChoice`. It
  also sets `notSignedIn`, so a caller that doesn't know the new flag reads "no session" and
  never "a clean sync". The run records no history.
- **Erase everywhere:** the erase returns an error. It must not return `notSignedIn`: the app
  wipes the device on that answer, and account deletion reads it as an account with nothing to
  erase.
- **A realtime event:** dropped. The first sync after the choice pulls what it missed.

The check runs before the engine touches anything stored. A held run leaves the cursor, the
sign-in drop, the queue, and the ended-session mark as they were, so the accepted run starts
from the same state a sign-in always did.

The check is a fact, not a flag someone sets and clears. A cancelled sign-in, a crash, or a
trigger nobody thought of can't leave it stuck on or off.

## At launch

`SessionStore.resumeAccountChoice()` runs in the launch task, before the launch sync. Sign-in
accepts or asks as soon as the token lands, so an unaccepted account at launch means the app
quit in between:

- The device holds tasks: the dialog comes back, with the email cached at sign-in.
- The device holds none: the account is accepted, and sync starts.

`TaskStore.tasks` is empty until the first snapshot arrives. So the question "does this device
hold tasks?" goes through `TaskStore.hasStoredTasks()`, which reads the database until then.
Sign-in asks the same way now. A failed read counts as "has tasks": asking is safe, and accepting
could upload them.

An older build could quit mid-choice too. It then synced as the new account, because nothing held
it. After this update, that device's first launch asks the question once. "Keep my tasks" carries
on as before. The device can't tell this case from a choice left open a minute ago, so it asks.

## Where the key lives

`AccountSwitch` owns the key. `SessionStore` writes through `AccountSwitch.accept` and reads
through `acceptedOwner`. The engine's wiring in `GSDApp` reads through `isAccepted`. The key is
the one installs already hold, and a test pins its name. Another test pins that the writer and
the reader use the same store by default: if they differed, every signed-in user would be held.

The public `SyncEngine` initializer requires `accountAccepted`, as it requires `rawToken` for the
session fence. A second construction site can't leave the check out.

## Evidence

- `SyncEngineAccountChoiceTests` has 14 tests, built on the initializer the app uses. Nine
  failed before the change: each held entry point sent requests as the unaccepted account. Four
  are controls that show an accepted account still syncs, erases, and takes realtime events.
- Eight mutations each fail a test: each entry point's check removed, a held erase reporting
  "not signed in", the check moved after the cursor and the sign-in drop, and a held sync that
  doesn't read as "no session".
- A blind review found six more mutations that survived. Each now fails a test: the app's
  initializer dropping the check, the reader or the writer using another store, a loaded empty
  device reading as "has tasks", a failed read reading as "none", and the check moved after the
  ended-session mark is cleared.
- `TaskStoreLoadStateTests` has five new tests and `AccountSwitchTests` has five.
- `cd GSDKit && swift test` passes: 543 sync tests and 286 store tests.

## Not verified here

The `App/` half is wiring in `GSDApp.swift` and `SessionStore.swift`. The package tests don't
compile `App/`, so it needs the three app builds. It also needs a run on a device:

- Sign in as a second account, send the app to the background with the dialog up, and check
  that nothing uploads.
- Quit with the dialog up and relaunch. The dialog should come back before any sync. If the
  system dismisses it instead, that reads as Cancel and signs out.

## Not in this change

- The realtime connection still opens while the choice is pending, and the token can still be
  refreshed. Both talk to the server as the new account. Neither carries a task, and the engine
  drops every event that arrives.
- The Share Extension pushes a captured task straight to the server with the stored token. A
  capture made while the dialog is up goes to the new account. It's one new task, not the
  device's existing ones.
- Account deletion's first step calls the server directly and isn't held. The dialog covers
  Settings while it's up, but not during the launch reads before it, or while "Start fresh"
  erases the device.
- A held run shows nothing. The sync chip sits idle, and a held erase reports a generic failure.
  The only known ways into that state are the dialog itself and the "Start fresh" erase, and
  both end it. A status line for it would need new copy.
- Android needs no change. Its coordinator syncs only once the owner is confirmed
  (`SyncCoordinator.confirmOwner`), and realtime and the background worker wait on the same
  flag. A launch that finds an unconfirmed owner asks again and stays signed out.
