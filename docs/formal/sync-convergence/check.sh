#!/usr/bin/env bash
# Checks the sync convergence model: runs every config through scripts/tlc.sh
# and compares each result with the outcome it should have.
#
# Usage: bash docs/formal/sync-convergence/check.sh [CONFIG ...]
#   With no arguments it runs every config below. Name configs (without .cfg)
#   to run only those.
#
# Prints one line per config and exits 0 only when every result matches.
# Two configs run at a time at low priority, so the Mac stays usable. TLC's full
# output for each config, counterexamples included, stays in the folder printed
# at the end.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
spec="$here/SyncConvergence.tla"

# config name, then the outcome it should have: "holds", or the rule TLC should
# report as broken. The slow ones come first so the short ones fill in beside them.
expected() {
  cat <<'LIST'
SyncConvergence holds
LostReplies holds
FastClockLaterEdit holds
FindingFastClock holds
FindingOlderEventOverPull holds
FindingClockBehind holds
BrokenEventSaveSkipsCheck QuietMeansSameCopy
FailedWrites holds
FindingRemoteSaveOverEdit holds
BrokenCapFollowsDeviceClock QuietMeansSameCopy
BrokenPushKeepsOldStamp QuietMeansSameCopy
BrokenRaiseRevivesLostEdit UnsentEditStays
BrokenEditStampIgnoresRow QuietMeansSameCopy
BrokenSaveSkipsCheck QuietMeansNewestEdit
BrokenEditSavesInTwoWrites QuietMeansSameCopy
BrokenPushOverwritesNewer QuietMeansNewestEdit
BrokenPushWithoutCompare QuietMeansNewestEdit
BrokenRefusedPushDropsRow QuietMeansNewestEdit
BrokenFailedRowDropped QuietMeansNewestEdit
BrokenCursorFollowsClientStamps QuietMeansSameCopy
BrokenCursorMovesBeforeApply QuietMeansSameCopy
BrokenApplyIgnoresStamps UnsentEditStays
BrokenNoHoldOff UnsentEditStays
LIST
}

picks=" $* "
out_dir="$(mktemp -d "${TMPDIR:-/tmp}/ios-sync-convergence.XXXXXX")"

selected=()
while read -r name want; do
  if [ "$picks" = "  " ] || [[ "$picks" == *" $name "* ]]; then selected+=("$name $want"); fi
done < <(expected)
if [ "${#selected[@]}" -eq 0 ]; then
  echo "check.sh: no config matched: $*" >&2
  exit 2
fi

# Checks one "name want" entry and writes its result line to $out_dir/NAME.line.
# A config that should hold is searched in full, so it gets three threads. One that
# should break gets one, because only that gives the shortest counterexample.
check_config() {
  local name="${1%% *}" want="${1#* }"
  local out="$out_dir/$name.out" workers=1 status states got verdict=FAIL
  [ "$want" != "holds" ] || workers=3
  set +e
  TLC_WORKERS="$workers" nice -n 10 bash "$repo/scripts/tlc.sh" "$spec" "$here/$name.cfg" >"$out" 2>&1
  status=$?
  set -e
  states="$(grep -Eo '[0-9,]+ distinct states found' "$out" | tail -1 | cut -d' ' -f1)"
  case "$status" in
    0) got="holds" ;;
    12) got="$(grep -Eo 'Invariant [A-Za-z]+ is violated' "$out" | head -1 | cut -d' ' -f2)" ;;
    *) got="error(exit $status)" ;;
  esac
  [ "$got" != "$want" ] || verdict="ok  "
  printf '%s %-32s expected %-21s got %-21s %s states\n' \
    "$verdict" "$name" "$want" "$got" "${states:-?}" >"$out_dir/$name.line"
}

export here repo spec out_dir
export -f check_config
printf '%s\0' "${selected[@]}" | xargs -0 -n 1 -P 2 "$BASH" -c 'check_config "$1"' _ || true

failures=0
for entry in "${selected[@]}"; do
  name="${entry%% *}"
  line="$(cat "$out_dir/$name.line" 2>/dev/null || true)"
  [ -n "$line" ] || line="FAIL $name did not report a result"
  printf '%s\n' "$line"
  [ "${line%% *}" = "ok" ] || failures=$((failures + 1))
done

echo "TLC output: $out_dir"
if [ "$failures" -gt 0 ]; then
  echo "check.sh: $failures of ${#selected[@]} configs did not match" >&2
  exit 1
fi
echo "check.sh: all ${#selected[@]} configs match"
