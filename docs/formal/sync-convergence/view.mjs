// Reader-facing labels for the sync convergence model. Pure functions of their arguments.
export const title = "One task on two Apple devices: does everyone end up with the newest edit?";

const DEVICES = ["A", "B"];
// A TLA+ sequence arrives as an object keyed from 1, or empty.
const rows = (seq) => Object.values(seq ?? {});
// Device edits are named by their tick (at most 4). The fast clock's is past the 60-tick ceiling.
const isFast = (copy) => copy.v > 60;
const sameCopy = (a, b) => a.v === b.v && a.p === b.p;
const isSaving = (v, d, who) => v.saving[d][who].at >= 0;
const changed = (from, to, key, d) => JSON.stringify(from[key][d]) !== JSON.stringify(to[key][d]);

// An untrusted stamp counts as the time the server saved it: halfway into that 8-stamp tick.
const stampOf = (r) => (isFast(r) ? 8 * r.upd + 4 : r.at);
const nextPullChanges = (v, d) =>
  v.server.upd >= v.cursor[d] && stampOf(v.server) > v.row[d].at && !sameCopy(v.row[d], v.server);

const quiet = (v) =>
  DEVICES.every(
    (d) =>
      rows(v.queue[d]).length === 0 &&
      v.phase[d] === "idle" &&
      !["pull", "event", "edit"].some((who) => isSaving(v, d, who)) &&
      rows(v.events[d]).length === 0 &&
      !nextPullChanges(v, d),
  );

function device(v, d) {
  let label;
  if (rows(v.queue[d]).some((r) => r.st === "pending")) label = "has an unsent edit";
  else if (rows(v.queue[d]).length > 0) label = "stopped retrying an edit until its next launch";
  else if (sameCopy(v.row[d], v.server)) label = "shows the server's copy";
  else if (v.row[d].v === v.server.v) label = "shows the same edit in a different place";
  else if (isFast(v.row[d])) label = "shows the fast clock's copy";
  else label = "shows a different edit than the server";
  if (isSaving(v, d, "edit")) label += ", with your edit queued but not on its row yet";
  if (isSaving(v, d, "pull") || isSaving(v, d, "event")) label += ", about to save a remote copy over its row";
  return `${d} ${label}`;
}

function server(v) {
  if (isFast(v.server)) return "the server has the fast clock's copy";
  if (v.server.v !== v.newest.v) return "the server has an older edit than the newest";
  return v.server.p === v.newest.v
    ? "the server has the newest edit"
    : "the server has the newest edit in its old place";
}

export const state = (v) => `${quiet(v) ? "Quiet" : "Syncing"}: ${device(v, "A")}; ${device(v, "B")}; ${server(v)}`;
export const group = (v) => (quiet(v) ? "Quiet" : "Syncing");
export const colors = { Quiet: "teal", Syncing: "tan" };

// The device whose value of one of `keys` the step changed.
function mover(from, to, keys) {
  for (const key of keys) for (const d of DEVICES) if (changed(from, to, key, d)) return d;
  return "a device";
}

export const step = (action, from, to) => {
  const by = (...keys) => mover(from, to, keys);
  switch (action) {
    case "YouEdit": return `you edit on ${by("queue")}`;
    case "TimePasses": return "time passes";
    case "RowWriteLands": {
      const d = by("saving");
      return changed(from, to, "row", d) ? `${d} finishes saving over its row` : `${d} finds its row changed, so it saves nothing and judges the copy again`;
    }
    case "SyncStarts": return `${by("phase", "queue")} starts a sync and lists what changed`;
    case "PullApplies": {
      const d = by("listed");
      return changed(from, to, "row", d) ? `${d} takes the listed copy` : `${d} checks the listed copy`;
    }
    case "PushLists": return `${by("phase")} lists the server's versions before sending`;
    case "PushRaises": return `${by("phase")} restamps its unsent edits after the fast clock's save`;
    case "PushDrops": return `${by("queue")} drops its edit as older than the server's`;
    case "PushSends": return `${by("queue")} sends its edit`;
    case "PushRefused": return `the server refuses ${by("todo", "queue")}'s write, and the edit stays queued`;
    case "PushFails": return `${by("queue")}'s send fails`;
    case "PushUnheard": return `${by("queue")}'s send lands, but the reply is lost`;
    case "PushDone": return `${by("phase")} finishes its sync`;
    case "SyncFails": return `${by("phase")}'s sync stops partway`;
    case "EventArrives": return `a realtime event reaches ${by("events")}`;
    case "EventLost": return `${by("events")} misses a realtime event`;
    case "FastClockSaves": return "a client with a fast clock saves the task";
    default: return action;
  }
};
