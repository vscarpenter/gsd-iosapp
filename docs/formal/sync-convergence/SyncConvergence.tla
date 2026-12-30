--------------------------- MODULE SyncConvergence ---------------------------
\* One task, two Apple devices (A and B), and the PocketBase server, as this app
\* syncs them. The task was created and synced before the model starts.
\*
\* A copy of the task is [at, v, p]. `at` is the client_updated_at stamp it
\* carries. `v` names the edit its content came from. `p` names the edit its
\* placement came from (Saved and the top three pick), because push takes the
\* content from the queued payload and the placement from the row.
\*
\* One tick is 5 seconds, the pull cursor's rewind. A stamp is eight times a tick,
\* and the numbers in between are the milliseconds after it: EditStamp.next,
\* LWW.guardedVersion, and raiseEdits each go one past the stamp they follow. The
\* server's `updated` falls halfway into its tick, because an edit is stamped
\* before the server can save it.
\*
\* Code, under GSDKit/Sources: GSDSync/SyncEngine.swift, GSDSync/LWW.swift,
\* GSDSync/SyncCursor.swift, GSDModel/EditStamp.swift, GSDStore/TaskStore.swift,
\* GSDStore/TaskRepository.swift, GSDStore/SyncQueueRepository.swift,
\* GSDWire/TaskWireMapper.swift, GSDWire/PocketBaseTaskList.swift,
\* GSDWire/PocketBaseTaskWrite.swift. When sync runs: App/Sync/SyncCoordinator.swift.
\* The server's half: docker/pb_hooks/task-write-contract.js in gsd-taskmanager.
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
  MaxTime,      \* the last tick the model reaches
  EditTicks,    \* the ticks you may edit in, on either device
  MaxQueue,     \* the most rows one device's syncQueue holds
  MaxRetries,   \* the retryCount that marks a row failed (5 in recordFailedAttempt)
  Rewind,       \* the 5 seconds SyncCursor.advance takes off, in ticks. 0 makes a tick
                \* longer than the rewind, so the next tick's record is already past it
  Ceiling,      \* EditStamp.maxClockSkew in ticks (5 minutes is 60)
  OtherTasks,   \* TRUE: a listing can also hold another task's record, saved just now
  Failures,     \* TRUE: a write can fail, which costs its row a retry
  LostReplies,  \* TRUE: a write can land while its device sees an error
  FastClock,    \* TRUE: a client whose clock runs over 5 minutes fast saves the task once
  Skew,         \* how many ticks B's clock runs ahead of A's and the server's
  Split,        \* which remote saves are two steps, as in the code, so another write
                \* can land between them:
                \*   "pull"  land's row read, then its upsertIfUnchanged
                \*   "event" landEvent's row read, then its upsertIfUnchanged
  Variant       \* "code", or one broken variant (each is named where it changes a step)

Devices == {"A", "B"}
Savers == {"pull", "event", "edit"}
Tick == 8                              \* stamps in a tick
Far == MaxTime + Ceiling + Skew + 1    \* the fast clock's tick: past the ceiling at every tick
NoSave == [at |-> 0 - 1, v |-> 0 - 1, p |-> 0 - 1, raw |-> 0 - 1, upd |-> 0 - 1, base |-> 0 - 1]
Unlisted == [at |-> 0 - 1, upd |-> 0 - 1]

VARIABLES
  now,      \* the server's clock, and A's
  server,   \* the server's record: a copy, plus `upd`, the tick the server saved it
  row,      \* each device's row in `tasks`
  queue,    \* each device's syncQueue rows, oldest first: [at, v, st, tries]
  cursor,   \* each device's pull cursor (gsd.sync.lastServerUpdated), in ticks
  phase,    \* each device's engine: "idle", "apply", "list", "raise", or "send"
  listed,   \* the record the pull's listing returned and has yet to land
  mark,     \* maxApplied: the newest `updated` this run's pull has seen, or -1
  index,    \* the version this push listed for the task, and when the server saved it
  todo,     \* the queue rows (by stamp) this push has yet to try
  saving,   \* a save whose row write hasn't landed yet, by who is saving: the copy, its
            \* client_updated_at as it came (raw), when the server saved it (upd), and
            \* the row's stamp it was judged by (base)
  events,   \* realtime events on their way to each device, each one a server record
  newest,   \* ghost: the edit with the newest stamp
  fastDone  \* ghost: the fast clock has saved the task

vars == <<now, server, row, queue, cursor, phase, listed, mark, index, todo,
          saving, events, newest, fastDone>>
engine == <<phase, listed, mark, index, todo>>    \* what one sync or push run holds

\* -------------------------------------------------------------------------
\* Clocks and last-write-wins (LWW.swift)

SkewOf(d) == IF d = "B" THEN Skew ELSE 0
Clock(d) == now + SkewOf(d)

Max(a, b) == IF a > b THEN a ELSE b
Remove(s, i) == [j \in 1..(Len(s) - 1) |-> IF j < i THEN s[j] ELSE s[j + 1]]
CopyOf(r) == [at |-> r.at, v |-> r.v, p |-> r.p]

\* RemoteStamp: a client_updated_at more than 5 minutes past the server's `updated`
\* isn't trusted, and the copy counts as an edit made when the server saved it. The
\* broken variant judges by the device's own clock and comes down to its limit.
SavedAt(r) == Tick * r.upd + Tick \div 2
Trusted(d, r) ==
  r.at <= IF Variant = "cap-follows-device-clock" THEN Tick * (Clock(d) + Ceiling)
                                                  ELSE SavedAt(r) + Tick * Ceiling
StampOf(d, r) ==
  IF Trusted(d, r) THEN r.at
  ELSE IF Variant = "cap-follows-device-clock" THEN Tick * (Clock(d) + Ceiling) ELSE SavedAt(r)
\* LWW.isRemoteNewer: an untrusted stamp is never newer.
RemoteNewer(d, r, mine) == Trusted(d, r) /\ r.at > mine
\* LWW.guardedVersion: a stamp equal to the listed one goes out a millisecond later.
Guarded(outgoing, expected) == IF outgoing = expected THEN outgoing + 1 ELSE outgoing
\* EditStamp.next: the clock, or a millisecond after a later row it can trust.
EditStamp(clock, replaced) ==
  IF replaced > clock + Tick * Ceiling \/ Variant = "edit-stamp-ignores-row"
  THEN clock ELSE Max(clock, replaced + 1)

\* -------------------------------------------------------------------------

\* A real write's stamp is at most the fast clock's.
Stamps == 0..(Tick * Far + Tick - 1)
Copy == [at : Stamps, v : 0..Far, p : 0..Far]
Record == [at : Stamps, v : 0..Far, p : 0..Far, upd : 0..MaxTime]
NoRecord == [at |-> 0 - 1, v |-> 0 - 1, p |-> 0 - 1, upd |-> 0 - 1]
Save == [at : Stamps, v : 0..Far, p : 0..Far, raw : Stamps, upd : 0..MaxTime, base : Stamps]
QueueRow == [at : Stamps, v : 0..MaxTime, st : {"pending", "failed"}, tries : 0..MaxRetries]

TypeOK ==
  /\ now \in 0..MaxTime
  /\ server \in Record
  /\ \A d \in Devices :
       /\ row[d] \in Copy
       /\ Len(queue[d]) <= MaxQueue
       /\ \A i \in 1..Len(queue[d]) : queue[d][i] \in QueueRow
       /\ cursor[d] \in (0 - Rewind)..(MaxTime + Skew)
       /\ phase[d] \in {"idle", "apply", "list", "raise", "send"}
       /\ listed[d] = NoRecord \/ listed[d] \in Record
       /\ mark[d] \in (0 - 1)..(MaxTime + Skew)
       /\ index[d] = Unlisted \/ index[d] \in [at : Stamps, upd : 0..MaxTime]
       /\ \A at \in todo[d] : at \in Stamps
       /\ \A w \in Savers : saving[d][w] = NoSave \/ saving[d][w] \in Save
       /\ \A c \in events[d] : c \in Record
  /\ newest.v \in 0..MaxTime
  /\ fastDone \in BOOLEAN

Init ==
  /\ now = 0
  /\ server = [at |-> 0, v |-> 0, p |-> 0, upd |-> 0]
  /\ row = [d \in Devices |-> [at |-> 0, v |-> 0, p |-> 0]]
  /\ queue = [d \in Devices |-> << >>]
  /\ cursor = [d \in Devices |-> 0 - Rewind]
  /\ phase = [d \in Devices |-> "idle"]
  /\ listed = [d \in Devices |-> NoRecord]
  /\ mark = [d \in Devices |-> 0 - 1]
  /\ index = [d \in Devices |-> Unlisted]
  /\ todo = [d \in Devices |-> {}]
  /\ saving = [d \in Devices |-> [w \in Savers |-> NoSave]]
  /\ events = [d \in Devices |-> {}]
  /\ newest = [at |-> 0, v |-> 0]
  /\ fastDone = FALSE

Other(d) == CHOOSE e \in Devices : e # d

\* hasQueuedWriteHoldingOff, and the same check in landEvent. queue.all()
\* includes failed rows, so any row holds an untrusted copy off.
HoldsOff(d, r) == Variant # "no-hold-off" /\ ~Trusted(d, r) /\ queue[d] # << >>

\* LWW.resolve on the stamp the copy counts as: only a strictly newer remote is taken.
Takes(d, r) ==
  /\ ~HoldsOff(d, r)
  /\ \/ StampOf(d, r) > row[d].at
     \/ Variant = "apply-ignores-stamps"

\* land and landEvent save the copy they judged: at once, or as a second step
\* that finds whatever the row holds by then.
Saves(d, who, r) ==
  IF who \in Split
  THEN /\ saving' = [saving EXCEPT ![d][who] =
            [at |-> StampOf(d, r), v |-> r.v, p |-> r.p, raw |-> r.at, upd |-> r.upd, base |-> row[d].at]]
       /\ UNCHANGED row
  ELSE /\ row' = [row EXCEPT ![d] = [at |-> StampOf(d, r), v |-> r.v, p |-> r.p]]
       /\ UNCHANGED saving

\* -------------------------------------------------------------------------
\* You edit the task. TaskRepository.upsert(_:queueing:) stamps the edit after the
\* row it replaces, then writes the queue row and the task row in one transaction.
YouEdit(d) ==
  /\ now + 1 \in EditTicks /\ Len(queue[d]) < MaxQueue
  /\ saving[d]["edit"] = NoSave
  /\ now' = now + 1
  /\ LET stamp == EditStamp(Tick * (now + 1 + SkewOf(d)), row[d].at)
         copy == [at |-> stamp, v |-> now + 1, p |-> now + 1]
     IN /\ queue' = [queue EXCEPT ![d] = Append(@, [at |-> stamp, v |-> now + 1, st |-> "pending", tries |-> 0])]
        /\ IF Variant = "edit-saves-in-two-writes"
           THEN /\ saving' = [saving EXCEPT ![d]["edit"] =
                     [at |-> stamp, v |-> now + 1, p |-> now + 1, raw |-> stamp, upd |-> now + 1, base |-> row[d].at]]
                /\ UNCHANGED row
           ELSE /\ row' = [row EXCEPT ![d] = copy]
                /\ UNCHANGED saving
        /\ newest' = IF stamp > newest.at THEN [at |-> stamp, v |-> now + 1] ELSE newest
  /\ UNCHANGED <<server, cursor, engine, events, fastDone>>

\* The second half of a split save. upsertIfUnchanged saves only if the row still
\* has the stamp the copy was judged by. Otherwise nothing is saved, and the
\* record or the event is judged again.
RowWriteLands(d, who) ==
  LET save == saving[d][who]
      lands == row[d].at = save.base \/ who = "edit" \/ Variant = "save-skips-check"
  IN
  /\ save # NoSave
  /\ saving' = [saving EXCEPT ![d][who] = NoSave]
  /\ row' = IF lands THEN [row EXCEPT ![d] = CopyOf(save)] ELSE row
  /\ phase' = IF who = "pull" /\ lands THEN [phase EXCEPT ![d] = "list"] ELSE phase
  /\ listed' = IF who = "pull" /\ lands THEN [listed EXCEPT ![d] = NoRecord] ELSE listed
  /\ events' = IF who = "event" /\ ~lands
               THEN [events EXCEPT ![d] = @ \cup {[at |-> save.raw, v |-> save.v, p |-> save.p, upd |-> save.upd]}]
               ELSE events
  /\ UNCHANGED <<now, server, queue, cursor, mark, index, todo, newest, fastDone>>

TimePasses ==
  /\ now < MaxTime /\ now' = now + 1
  /\ UNCHANGED <<server, row, queue, cursor, engine, saving, events,
                 newest, fastDone>>

\* -------------------------------------------------------------------------
\* sync(): one run at a time per device (isSyncing). requeueFailed runs first on
\* launch, foreground, Sync Now, and a regained network, never on the timer.
\* Then pull() lists every record with updated >= cursor in one request.
HasFailed(d) == \E i \in 1..Len(queue[d]) : queue[d][i].st = "failed"
Revived(q) == [i \in 1..Len(q) |->
  IF q[i].st = "failed" THEN [q[i] EXCEPT !.st = "pending", !.tries = 0] ELSE q[i]]

\* What the cursor compares and follows. The code uses the server's `updated`.
CursorStamp(r) == IF Variant = "cursor-follows-client-stamps" THEN r.at \div Tick ELSE r.upd

SyncStarts(d, other, revive) ==
  /\ phase[d] = "idle"
  /\ other => OtherTasks
  /\ revive => HasFailed(d)
  /\ queue' = IF revive THEN [queue EXCEPT ![d] = Revived(@)] ELSE queue
  /\ LET lists == CursorStamp(server) >= cursor[d]
         seen == Max(IF other THEN now ELSE 0 - 1, IF lists THEN CursorStamp(server) ELSE 0 - 1)
     IN /\ listed' = [listed EXCEPT ![d] = IF lists THEN server ELSE NoRecord]
        /\ phase' = [phase EXCEPT ![d] = IF lists THEN "apply" ELSE "list"]
        /\ mark' = [mark EXCEPT ![d] = IF other THEN now ELSE 0 - 1]
        /\ cursor' = IF Variant = "cursor-moves-before-apply" /\ seen >= 0
                     THEN [cursor EXCEPT ![d] = seen - Rewind] ELSE cursor
  /\ UNCHANGED <<now, server, row, index, todo, saving, events, newest, fastDone>>

\* pull()'s loop body for this task: land judges the record and saves it, then
\* maxApplied moves. A held-off record doesn't move maxApplied, though another task's can.
PullApplies(d) ==
  /\ phase[d] = "apply" /\ listed[d] # NoRecord /\ saving[d]["pull"] = NoSave
  /\ LET r == listed[d] IN
     /\ mark' = IF HoldsOff(d, r) THEN mark ELSE [mark EXCEPT ![d] = Max(@, CursorStamp(r))]
     /\ IF Takes(d, r)
        THEN Saves(d, "pull", r)
        ELSE UNCHANGED <<row, saving>>
     /\ IF Takes(d, r) /\ "pull" \in Split
        THEN UNCHANGED <<phase, listed>>
        ELSE /\ phase' = [phase EXCEPT ![d] = "list"]
             /\ listed' = [listed EXCEPT ![d] = NoRecord]
  /\ UNCHANGED <<now, server, queue, cursor, index, todo, events, newest, fastDone>>

\* -------------------------------------------------------------------------
\* push(): one listing of the server's versions, then the pending rows in order.
\* sync() gets here after its pull. pushNow(), the push 1.5 seconds after an
\* edit, starts here and pulls nothing.
Pending(d) == {i \in 1..Len(queue[d]) : queue[d][i].st = "pending"}

\* The run is over: cursor.advance(maxApplied), which does nothing without one.
Finishes(d) ==
  /\ phase' = [phase EXCEPT ![d] = "idle"]
  /\ cursor' = IF mark[d] >= 0 /\ Variant # "cursor-moves-before-apply"
               THEN [cursor EXCEPT ![d] = mark[d] - Rewind] ELSE cursor
  /\ mark' = [mark EXCEPT ![d] = 0 - 1]
  /\ index' = [index EXCEPT ![d] = Unlisted]
  /\ todo' = [todo EXCEPT ![d] = {}]

\* remoteIndex(). When the listed copy isn't trusted, the queued edits move past it
\* next. Otherwise queue.pending() is read, and an edit queued between those two
\* reads acts the same as one queued just before. With nothing to send, the run
\* finishes here.
Attempts(d, q) == {q[i].at : i \in {j \in 1..Len(q) : q[j].st = "pending"}}
Listed == [at |-> server.at, upd |-> server.upd]
PushLists(d) ==
  /\ phase[d] = "list" \/ (phase[d] = "idle" /\ Pending(d) # {})
  /\ IF Pending(d) = {}
     THEN Finishes(d)
     ELSE /\ index' = [index EXCEPT ![d] = Listed]
          /\ IF Trusted(d, Listed)
             THEN /\ phase' = [phase EXCEPT ![d] = "send"]
                  /\ todo' = [todo EXCEPT ![d] = Attempts(d, queue[d])]
             ELSE /\ phase' = [phase EXCEPT ![d] = "raise"]
                  /\ UNCHANGED todo
          /\ UNCHANGED <<cursor, mark>>
  /\ UNCHANGED <<now, server, row, queue, listed, saving, events, newest, fastDone>>

\* raiseEditsPastFastClocks: one write stamps every queued edit after the time the
\* server saved the untrusted copy, oldest first, and restamps the row with the edit
\* it shows. When the row is newer than the last edit, that edit already lost to it
\* and carries the row's copy from here on. Then queue.pending() is read.
RECURSIVE RaisedAt(_, _, _)
RaisedAt(q, i, past) == IF i = 0 THEN past ELSE Max(q[i].at, RaisedAt(q, i - 1, past) + 1)
PushRaises(d) ==
  /\ phase[d] = "raise"
  /\ LET lost == row[d].at > queue[d][Len(queue[d])].at /\ Variant # "raise-revives-lost-edit"
         q == IF lost THEN [queue[d] EXCEPT ![Len(queue[d])] = [@ EXCEPT !.at = row[d].at, !.v = row[d].v]]
              ELSE queue[d]
         raised == IF Variant = "push-keeps-old-stamp" THEN q
                   ELSE [i \in 1..Len(q) |-> [q[i] EXCEPT !.at = RaisedAt(q, i, SavedAt(index[d]))]]
         shows == {i \in 1..Len(q) : q[i].at = row[d].at}
     IN /\ queue' = [queue EXCEPT ![d] = raised]
        /\ row' = IF shows = {} THEN row ELSE [row EXCEPT ![d].at = raised[CHOOSE i \in shows : TRUE].at]
        /\ todo' = [todo EXCEPT ![d] = Attempts(d, raised)]
  /\ phase' = [phase EXCEPT ![d] = "send"]
  /\ UNCHANGED <<now, server, cursor, listed, mark, index, saving, events, newest, fastDone>>

\* The loop takes rows oldest first. isDue skips a row that is waiting out its
\* backoff, which only a row that has failed before can be.
Trying(d, i) ==
  /\ phase[d] = "send" /\ i \in 1..Len(queue[d])
  /\ queue[d][i].st = "pending" /\ queue[d][i].at \in todo[d]
  /\ \A j \in 1..(i - 1) : queue[d][j].at \in todo[d] => queue[d][j].tries > 0
Later(d, i) == [todo EXCEPT ![d] = {at \in @ : at > queue[d][i].at}]

\* The payload guard: the listed version is newer, so the row is dropped unsent.
Stale(d, i) ==
  /\ RemoteNewer(d, index[d], queue[d][i].at)
  /\ Variant # "push-overwrites-newer"

\* conditionalWrite in the server's hook compares expected_version with the
\* stored version in the transaction that saves.
VersionMatches(d) == server.at = index[d].at \/ Variant = "push-without-compare"

PushDrops(d, i) ==
  /\ Trying(d, i) /\ Stale(d, i)
  /\ queue' = [queue EXCEPT ![d] = Remove(@, i)]
  /\ todo' = Later(d, i)
  /\ UNCHANGED <<now, server, row, cursor, phase, listed, mark, index, saving,
                 events, newest, fastDone>>

\* The server saves the payload, stamped by guardedVersion, with the placement of
\* the row as it is now (TaskWireMapper.toWire(_:current:)). Only the other device
\* gets the event: applyRealtime drops an event carrying its own device_id.
ServerSaves(d, i) ==
  LET sent == Guarded(queue[d][i].at, index[d].at)
      saved == [at |-> sent, v |-> queue[d][i].v, p |-> row[d].p, upd |-> now]
  IN /\ server' = saved
     /\ events' = [events EXCEPT ![Other(d)] = @ \cup {saved}]

\* updateTaskGuarded returns 204: the index takes the new version, restampIfUnchanged
\* gives a bumped stamp to the row if it's still that edit, and the row leaves the queue.
PushSends(d, i) ==
  /\ Trying(d, i) /\ ~Stale(d, i) /\ VersionMatches(d)
  /\ ServerSaves(d, i)
  /\ LET at == queue[d][i].at
         sent == Guarded(at, index[d].at)
     IN /\ index' = [index EXCEPT ![d] = [at |-> sent, upd |-> now]]
        /\ row' = IF row[d].at = at THEN [row EXCEPT ![d].at = sent] ELSE row
  /\ queue' = [queue EXCEPT ![d] = Remove(@, i)]
  /\ todo' = Later(d, i)
  /\ UNCHANGED <<now, cursor, phase, listed, mark, saving, newest, fastDone>>

\* 412: another device wrote after the listing. The row stays, uncharged.
PushRefused(d, i) ==
  /\ Trying(d, i) /\ ~Stale(d, i) /\ ~VersionMatches(d)
  /\ queue' = IF Variant = "refused-push-drops-row" THEN [queue EXCEPT ![d] = Remove(@, i)] ELSE queue
  /\ todo' = Later(d, i)
  /\ UNCHANGED <<now, server, row, cursor, phase, listed, mark, index, saving,
                 events, newest, fastDone>>

\* recordFailedAttempt: one retry spent, and the row is marked failed at the last one.
Charged(d, i) ==
  LET tries == queue[d][i].tries + 1 IN
  IF tries >= MaxRetries /\ Variant = "failed-row-dropped"
  THEN [queue EXCEPT ![d] = Remove(@, i)]
  ELSE [queue EXCEPT ![d][i] = [@ EXCEPT !.tries = tries,
                                          !.st = IF tries >= MaxRetries THEN "failed" ELSE "pending"]]

\* The write fails and nothing lands: no network, a 5xx, an unreadable version.
PushFails(d, i) ==
  /\ Failures
  /\ Trying(d, i) /\ ~Stale(d, i)
  /\ queue' = Charged(d, i)
  /\ todo' = Later(d, i)
  /\ UNCHANGED <<now, server, row, cursor, phase, listed, mark, index, saving,
                 events, newest, fastDone>>

\* The write lands, but its reply is lost, so the device charges the row anyway.
PushUnheard(d, i) ==
  /\ LostReplies
  /\ Trying(d, i) /\ ~Stale(d, i) /\ VersionMatches(d)
  /\ ServerSaves(d, i)
  /\ queue' = Charged(d, i)
  /\ todo' = Later(d, i)
  /\ UNCHANGED <<now, row, cursor, phase, listed, mark, index, saving, newest, fastDone>>

\* The loop is out of rows to try, or a 429 ended it. Either way the run goes on
\* to the reconcile, which leaves a task the server lists alone, and finishes.
PushDone(d) ==
  /\ phase[d] = "send"
  /\ Finishes(d)
  /\ UNCHANGED <<now, server, row, queue, listed, saving, events, newest, fastDone>>

\* Anything that throws out of the run: a listing that fails, a 401, a sign-out.
\* The cursor stays where the last finished run left it.
SyncFails(d) ==
  /\ phase[d] # "idle" /\ saving[d]["pull"] = NoSave
  /\ phase' = [phase EXCEPT ![d] = "idle"]
  /\ listed' = [listed EXCEPT ![d] = NoRecord]
  /\ mark' = [mark EXCEPT ![d] = 0 - 1]
  /\ index' = [index EXCEPT ![d] = Unlisted]
  /\ todo' = [todo EXCEPT ![d] = {}]
  /\ UNCHANGED <<now, server, row, queue, cursor, saving, events, newest, fastDone>>

\* -------------------------------------------------------------------------
\* applyRealtime. SyncCoordinator's stream loop hands it one event at a time.
\* It never moves the cursor.
EventArrives(d) ==
  \E c \in events[d] :
    /\ saving[d]["event"] = NoSave
    /\ events' = [events EXCEPT ![d] = @ \ {c}]
    /\ IF Takes(d, c) THEN Saves(d, "event", c) ELSE UNCHANGED <<row, saving>>
    /\ UNCHANGED <<now, server, queue, cursor, engine, newest, fastDone>>

\* The stream runs only in the foreground and has no replay, so an event sent
\* while the app is away, offline, or reconnecting never arrives.
EventLost(d) ==
  \E c \in events[d] :
    /\ events' = [events EXCEPT ![d] = @ \ {c}]
    /\ UNCHANGED <<now, server, row, queue, cursor, engine, saving, newest, fastDone>>

\* Another client, its clock more than 5 minutes fast, saves the task.
FastClockSaves ==
  /\ FastClock /\ ~fastDone
  /\ LET saved == [at |-> Tick * Far, v |-> Far, p |-> Far, upd |-> now] IN
     /\ server' = saved
     /\ events' = [d \in Devices |-> events[d] \cup {saved}]
  /\ fastDone' = TRUE
  /\ UNCHANGED <<now, row, queue, cursor, engine, saving, newest>>

Next ==
  \/ \E d \in Devices : YouEdit(d)
  \/ \E d \in Devices, who \in Savers : RowWriteLands(d, who)
  \/ TimePasses
  \/ \E d \in Devices, other \in BOOLEAN, revive \in BOOLEAN : SyncStarts(d, other, revive)
  \/ \E d \in Devices : PullApplies(d)
  \/ \E d \in Devices : PushLists(d)
  \/ \E d \in Devices : PushRaises(d)
  \/ \E d \in Devices, i \in 1..MaxQueue : PushDrops(d, i)
  \/ \E d \in Devices, i \in 1..MaxQueue : PushSends(d, i)
  \/ \E d \in Devices, i \in 1..MaxQueue : PushRefused(d, i)
  \/ \E d \in Devices, i \in 1..MaxQueue : PushFails(d, i)
  \/ \E d \in Devices, i \in 1..MaxQueue : PushUnheard(d, i)
  \/ \E d \in Devices : PushDone(d)
  \/ \E d \in Devices : SyncFails(d)
  \/ \E d \in Devices : EventArrives(d)
  \/ \E d \in Devices : EventLost(d)
  \/ FastClockSaves

Spec == Init /\ [][Next]_vars

\* The device's next pull would replace its copy with the server's.
NextPullChanges(d) ==
  /\ CursorStamp(server) >= cursor[d] /\ Takes(d, server)
  /\ row[d].v # server.v \/ row[d].p # server.p

\* Both devices are quiet: nothing left to send, not even a failed row, no run or
\* save under way, no event on its way, and another sync would change nothing. A
\* split that is still here stays until someone edits the task again.
Quiet == \A d \in Devices :
  /\ queue[d] = << >>
  /\ phase[d] = "idle"
  /\ \A who \in Savers : saving[d][who] = NoSave
  /\ events[d] = {}
  /\ ~NextPullChanges(d)

\* Once both devices are quiet, both hold the server's copy of the task.
QuietMeansSameCopy == Quiet =>
  \A d \in Devices : row[d].v = server.v /\ row[d].p = server.p

\* Once both devices are quiet, the server holds the newest edit, whole.
QuietMeansNewestEdit == Quiet => server.v = newest.v /\ server.p = newest.v

\* An edit not yet sent stays on your screen until an edit newer by
\* client_updated_at replaces it. A fast clock's copy never does.
UnsentEditStays == \A d \in Devices : \A i \in 1..Len(queue[d]) :
  \/ saving[d]["edit"].at = queue[d][i].at
  \/ row[d].v # Far /\ row[d].at >= queue[d][i].at

=============================================================================
