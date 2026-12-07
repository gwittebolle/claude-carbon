#!/usr/bin/env bash
# run-replay-tests.sh: a fork, or a resume into a new session id, starts with a copy of the
# older session's messages (same message.id and requestId, same timestamps, at the head of
# the new transcript). Assert that each copied message is counted once, in the older
# session: by the Stop hook (persist-session.sh), the status line's first turn, and the
# rescan (backfill.sh), which also repairs rows recorded before; that a fork of a fork, a
# copy that starts after a compaction and a session that is nothing but replay are found;
# that frozen rows, partial transcripts and a purged parent keep their figure; and that
# CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 turns it all off.
#
# Each copied message stays counted by exactly one session: a session leaves a copy out only
# while another counts it, checked in its write (the guard).
#
# Every case runs against throwaway dirs (CLAUDE_CONFIG_DIR, CLAUDE_CARBON_DB, TMPDIR); the
# real ~/.claude is never read or written.
#
# bash 3.2 compatible (macOS default): no associative arrays, no mapfile.
# Dependencies: sqlite3, jq, awk.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
PERSIST="${REPO_DIR}/scripts/persist-session.sh"
BACKFILL="${REPO_DIR}/scripts/backfill.sh"
STATUSLINE="${REPO_DIR}/scripts/statusline.sh"

for c in sqlite3 jq awk; do
  command -v "$c" >/dev/null 2>&1 || { echo "FAIL: $c is required" >&2; exit 1; }
done

# shellcheck source=scripts/portable-lib.sh
. "${REPO_DIR}/scripts/portable-lib.sh"
TMPROOT="$(mktemp -d "$(cc_tmpdir)/claude-carbon-replay-tests.XXXXXX")"
TMPROOT="$(cd "$TMPROOT" && pwd -P)"

# Only ever delete a path we just created under a temp root, never an arbitrary variable.
cleanup() {
  case "$TMPROOT" in
    */claude-carbon-replay-tests.*) rm -rf "$TMPROOT" ;;
    *) echo "refusing to clean unexpected path: $TMPROOT" >&2 ;;
  esac
}
trap cleanup EXIT

PASSED=0
FAILED=0
check() {
  if [ "$2" = "$3" ]; then
    PASSED=$((PASSED + 1)); echo "PASS $1"
  else
    FAILED=$((FAILED + 1)); echo "FAIL $1"; echo "       expected: $2"; echo "       actual:   $3"
  fi
}

# The schema before this change: no replay_n, no session_starts (the scripts migrate it)
SCHEMA="CREATE TABLE sessions (session_id TEXT PRIMARY KEY, project TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER DEFAULT 0, cache_creation_tokens INTEGER DEFAULT 0, cost_usd REAL, co2_grams REAL, started_at TEXT, ended_at TEXT, source TEXT DEFAULT 'live', methodology_version INTEGER DEFAULT 1, excluded INTEGER DEFAULT 0, git_branch TEXT DEFAULT '', cache_creation_1h_tokens INTEGER DEFAULT 0, output_context_sum INTEGER DEFAULT 0);"

# msg <n>: the API call n (n x 100 x MSG_SCALE input tokens, n output tokens), at minute n,
# on MSG_MODEL (claude-opus-5 by default)
msg() {
  printf '{"type":"user","cwd":"/tmp/rp","timestamp":"2026-11-01T%02d:%02d:00Z","message":{"role":"user","content":"q%s"}}\n' $(( $1 / 60 )) $(( $1 % 60 )) "$1"
  printf '{"type":"assistant","cwd":"/tmp/rp","requestId":"req_%s","timestamp":"2026-11-01T%02d:%02d:05Z","message":{"id":"msg_%s","model":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":%s}}}\n' \
    "$1" $(( $1 / 60 )) $(( $1 % 60 )) "$1" "${MSG_MODEL:-claude-opus-5}" $(( $1 * 100 * ${MSG_SCALE:-1} )) "$1"
}
# compact: a compaction boundary, as Claude Code writes it
compact() {
  printf '{"type":"system","subtype":"compact_boundary","cwd":"/tmp/rp","timestamp":"2026-11-01T23:00:00Z","compactMetadata":{"trigger":"auto"}}\n'
}
# transcript <file> <n|c>...: a main transcript holding those calls (c: a compaction)
transcript() {
  local f="$1" x
  shift
  mkdir -p "$(dirname "$f")"
  : > "$f"
  for x in "$@"; do
    if [ "$x" = "c" ]; then compact >> "$f"; else msg "$x" >> "$f"; fi
  done
}

# setup <name>: a fresh config folder with an empty old-schema database
setup() {
  CFG="${TMPROOT}/$1"
  PROJ="${CFG}/projects/-tmp-rp"
  DB="${CFG}/claude-carbon/carbon.db"
  mkdir -p "$PROJ" "${CFG}/claude-carbon"
  sqlite3 "$DB" "$SCHEMA"
}
q() { sqlite3 "$DB" "$1" 2>/dev/null; }
# stop <session id>: the Stop hook for that session
stop() {
  jq -n --arg s "$1" --arg t "${PROJ}/$1.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/rp"}' \
    | TMPDIR="$TMPROOT" CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
}
rescan() { TMPDIR="$TMPROOT" CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" bash "$BACKFILL" 2>&1; }
out_of() { q "SELECT output_tokens FROM sessions WHERE session_id='$1';"; }
replay_of() { q "SELECT COALESCE(replay_n, 'null') FROM sessions WHERE session_id='$1';"; }

P=11111111-0000-4000-8000-000000000001
F=11111111-0000-4000-8000-000000000002
F2=11111111-0000-4000-8000-000000000003
R=11111111-0000-4000-8000-000000000004
U=11111111-0000-4000-8000-000000000005
C=11111111-0000-4000-8000-000000000006
CF=11111111-0000-4000-8000-000000000007

# ---------------------------------------------------------------- 1. the Stop hook
setup live
transcript "${PROJ}/${P}.jsonl" 1 2 3
stop "$P"
check "parent: counted whole" "6" "$(out_of "$P")"
check "parent: no older session starts where it does, left for the rescan" "null" "$(replay_of "$P")"
check "parent: its start key recorded" "msg_1|req_1|0" "$(q "SELECT start_key || '|' || pos FROM session_starts WHERE session_id='$P';")"

# The fork: the parent's three calls copied at its head, then two of its own
transcript "${PROJ}/${F}.jsonl" 1 2 3 11 12
stop "$F"
check "fork: only its own calls" "23" "$(out_of "$F")"
check "fork: its own input only" "2300" "$(q "SELECT input_tokens FROM sessions WHERE session_id='$F';")"
check "fork: three replayed calls found" "3" "$(replay_of "$F")"
check "fork: per-model rows hold the same" "23" "$(q "SELECT SUM(output_tokens) FROM session_models WHERE session_id='$F';")"
check "parent untouched by the fork" "6" "$(out_of "$P")"
msg 13 >> "${PROJ}/${F}.jsonl"
stop "$F"
check "fork, next turn: the replay still left out" "36|3" "$(out_of "$F")|$(replay_of "$F")"

# A fork of the fork replays the parent's calls and the fork's own
transcript "${PROJ}/${F2}.jsonl" 1 2 3 11 12 13 21
stop "$F2"
check "fork of a fork: only its own call" "21|6" "$(out_of "$F2")|$(replay_of "$F2")"

# A session resumed into a new id and closed at once is nothing but replay
transcript "${PROJ}/${R}.jsonl" 1 2 3
stop "$R"
check "pure replay: no tokens" "0|3" "$(out_of "$R")|$(replay_of "$R")"

# An unrelated session: one lookup, nothing found, nothing left out
transcript "${PROJ}/${U}.jsonl" 31 32
stop "$U"
check "unrelated session: counted whole, not settled yet" "63|null" "$(out_of "$U")|$(replay_of "$U")"

# A copy that starts after the older session's compaction
transcript "${PROJ}/${C}.jsonl" 41 42 c 43 44
stop "$C"
check "compacted session: two start keys" "msg_41|req_41,msg_43|req_43" "$(q "SELECT group_concat(start_key, ',') FROM (SELECT start_key FROM session_starts WHERE session_id='$C' ORDER BY pos);")"
transcript "${PROJ}/${CF}.jsonl" 43 44 51
stop "$CF"
check "copy after a compaction: only its own call" "51|2" "$(out_of "$CF")|$(replay_of "$CF")"

# The rescan settles what is left and changes nothing else
TOTAL_BEFORE="$(q "SELECT SUM(output_tokens) FROM sessions;")"
OUT="$(rescan)"
check "rescan: every session settled" "0" "$(q "SELECT COUNT(*) FROM sessions WHERE replay_n IS NULL;")"
check "rescan: parent and unrelated session settled at 0" "0|0" "$(replay_of "$P")|$(replay_of "$U")"
check "rescan: no figure moved" "$TOTAL_BEFORE" "$(q "SELECT SUM(output_tokens) FROM sessions;")"
check "rescan: nothing said about replays" "" "$(printf '%s\n' "$OUT" | grep 'replay an older' || true)"
check "each call counted once over all sessions" "$((1+2+3+11+12+13+21+31+32+41+42+43+44+51))" "$(q "SELECT SUM(output_tokens) FROM sessions;")"

# Off: nothing left out, nothing looked for, what was found kept
msg 14 >> "${PROJ}/${F}.jsonl"
jq -n --arg s "$F" --arg t "${PROJ}/${F}.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/rp"}' \
  | TMPDIR="$TMPROOT" CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
check "off: the fork counts its copy again, and says it was not looked at" "56|null" "$(out_of "$F")|$(replay_of "$F")"
stop "$F"
check "on again: the copy found and left out" "50|3" "$(out_of "$F")|$(replay_of "$F")"

# ---------------------------------------------------------------- 2. the status line
# The first turn of a fork, before its row exists: its own calls only, as its row will be
FS=11111111-0000-4000-8000-000000000008
# Large calls, so the two figures differ once rounded to the gram
FP=11111111-0000-4000-8000-000000000009
MSG_SCALE=1000 transcript "${PROJ}/${FP}.jsonl" 61 62 63
stop "$FP"
MSG_SCALE=1000 transcript "${PROJ}/${FS}.jsonl" 61 62 63 71
OWN_CO2="$(CC_REPLAY_SKIP=3 cc_session_usage "${REPO_DIR}/data/factors.json" "${REPO_DIR}/data/prices.json" "${PROJ}/${FS}.jsonl" | awk -F'\t' '$1 == "T" { printf "%.0f", $8 }')"
ALL_CO2="$(cc_session_usage "${REPO_DIR}/data/factors.json" "${REPO_DIR}/data/prices.json" "${PROJ}/${FS}.jsonl" | awk -F'\t' '$1 == "T" { printf "%.0f", $8 }')"
SL="$(jq -n --arg s "$FS" --arg t "${PROJ}/${FS}.jsonl" '{session_id: $s, transcript_path: $t, model: {id: "claude-opus-5"}, cost: {total_cost_usd: 0.5}, workspace: {current_dir: "/tmp/rp"}}' \
  | TMPDIR="$TMPROOT" CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_LOCALE=en bash "$STATUSLINE" --segment 2>/dev/null)"
check "status line: the two figures differ" "yes" "$([ "$OWN_CO2" != "$ALL_CO2" ] && echo yes || echo no)"
check "status line, a fork's first turn: own calls only (${OWN_CO2} g, not ${ALL_CO2} g)" "${OWN_CO2}gCO₂" "$(printf '%s' "$SL" | grep -oE '[0-9]+gCO₂' | head -n 1)"
check "status line: read-only, no row written" "0" "$(q "SELECT COUNT(*) FROM sessions WHERE session_id='$FS';")"

# ---------------------------------------------------------------- 3. the rescan repairs history
# Rows recorded before this change counted the copy: the Stop hook with the switch off, then
# the database as an older version left it (no replay_n, no start keys)
setup history
H=22222222-0000-4000-8000-000000000001
HF=22222222-0000-4000-8000-000000000002
transcript "${PROJ}/${H}.jsonl" 1 2 3
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
for s in "$H" "$HF"; do
  jq -n --arg s "$s" --arg t "${PROJ}/${s}.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/rp"}' \
    | TMPDIR="$TMPROOT" CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
  sleep 1
done
q "UPDATE sessions SET replay_n = NULL; DELETE FROM session_starts;"
check "before: the fork counted the copy" "29" "$(out_of "$HF")"
OUT="$(rescan)"
check "rescan: the fork rebuilt without the copy" "23|3" "$(out_of "$HF")|$(replay_of "$HF")"
check "rescan: its per-model rows follow" "23" "$(q "SELECT SUM(output_tokens) FROM session_models WHERE session_id='$HF';")"
check "rescan: the parent keeps its calls" "6|0" "$(out_of "$H")|$(replay_of "$H")"
check "rescan: says it once, with the CO2 before and after" "1" "$(printf '%s\n' "$OUT" | grep -c "Rebuilt 1 session(s) that replay an older session's messages")"
OUT="$(rescan)"
check "second rescan: nothing to do" "0|23" "$(printf '%s\n' "$OUT" | grep -c 'replay an older')|$(out_of "$HF")"

# An older Stop hook still running in a session opened before the update rewrites the row
# without replay_n: the next rescan looks again
q "UPDATE sessions SET replay_n = NULL, output_tokens = 29, input_tokens = 2900 WHERE session_id='$HF';"
rescan >/dev/null
check "a row an older hook rewrote: rebuilt again" "23|3" "$(out_of "$HF")|$(replay_of "$HF")"

# A row holding more than its transcripts still give (a file purged since): kept
q "UPDATE sessions SET replay_n = NULL, output_tokens = 5029 WHERE session_id='$HF';"
rescan >/dev/null
check "partial transcripts: the figure kept, which counts everything" "5029|0" "$(out_of "$HF")|$(replay_of "$HF")"

# ---------------------------------------------------------------- 4. history with no rows yet
# A first install: both transcripts on disk, no row. Whatever the order they are read in,
# each call is counted once.
setup fresh
transcript "${PROJ}/${H}.jsonl" 1 2 3
sleep 1
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
rescan >/dev/null
check "first install: each call counted once" "29" "$(q "SELECT SUM(output_tokens) FROM sessions;")"
check "first install: read oldest first, the fork leaves the copy out" "6|0|23|3" "$(out_of "$H")|$(replay_of "$H")|$(out_of "$HF")|$(replay_of "$HF")"

# ---------------------------------------------------------------- 5. frozen rows
setup frozen
transcript "${PROJ}/${H}.jsonl" 1 2 3
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
q "INSERT INTO sessions (session_id, input_tokens, output_tokens, co2_grams, started_at, ended_at, methodology_version) VALUES ('$H', 600, 6, 1, '2026-11-01T00:00:00Z', '2026-11-01T00:10:00Z', 2), ('$HF', 2900, 29, 5, '2026-11-02T00:00:00Z', '2026-11-02T00:10:00Z', 2);"
q "ALTER TABLE sessions ADD COLUMN frozen INTEGER DEFAULT 0; UPDATE sessions SET frozen = 1 WHERE session_id='$HF';"
rescan >/dev/null
check "a frozen fork is left exactly as it is" "29|null|5.0" "$(out_of "$HF")|$(replay_of "$HF")|$(q "SELECT co2_grams FROM sessions WHERE session_id='$HF';")"
setup frozen-parent
transcript "${PROJ}/${H}.jsonl" 1 2 3
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
q "INSERT INTO sessions (session_id, input_tokens, output_tokens, co2_grams, started_at, ended_at, methodology_version) VALUES ('$H', 600, 6, 1, '2026-11-01T00:00:00Z', '2026-11-01T00:10:00Z', 2), ('$HF', 2900, 29, 5, '2026-11-02T00:00:00Z', '2026-11-02T00:10:00Z', 2);"
q "ALTER TABLE sessions ADD COLUMN frozen INTEGER DEFAULT 0; UPDATE sessions SET frozen = 1 WHERE session_id='$H';"
rescan >/dev/null
check "a frozen parent: its start keys recorded, its row untouched" "1|6|null" "$(q "SELECT COUNT(*) FROM session_starts WHERE session_id='$H';")|$(out_of "$H")|$(replay_of "$H")"
check "its fork never relies on a frozen row: it keeps the copy" "29|0" "$(out_of "$HF")|$(replay_of "$HF")"

# A frozen parent resumed in its own id after it was frozen: its row does not hold the calls
# added since, so a fork of it must count them
setup frozen-resumed
transcript "${PROJ}/${H}.jsonl" 1 2 3 4 5
transcript "${PROJ}/${HF}.jsonl" 1 2 3 4 5 11
q "INSERT INTO sessions (session_id, input_tokens, output_tokens, co2_grams, started_at, ended_at, methodology_version) VALUES ('$H', 600, 6, 1, '2026-11-01T00:00:00Z', '2026-11-01T00:10:00Z', 2);"
q "ALTER TABLE sessions ADD COLUMN frozen INTEGER DEFAULT 0; UPDATE sessions SET frozen = 1 WHERE session_id='$H';"
rescan >/dev/null
check "a frozen parent written to since: its fork counts every call" "26" "$(out_of "$HF")"

# ---------------------------------------------------------------- 6. a purged parent
setup purged
transcript "${PROJ}/${H}.jsonl" 1 2 3
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
stop "$H"
sleep 1
q "UPDATE sessions SET replay_n = NULL;"
rm -f "${PROJ}/${H}.jsonl"
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
jq -n --arg s "$HF" --arg t "${PROJ}/${HF}.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/rp"}' \
  | TMPDIR="$TMPROOT" CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
q "UPDATE sessions SET replay_n = NULL WHERE session_id='$HF';"
rescan >/dev/null
check "the parent's transcript gone: the fork keeps its figure" "29|0" "$(out_of "$HF")|$(replay_of "$HF")"

# ---------------------------------------------------------------- 7. the rescan before the fork's first Stop
# The daily rescan runs while a fork's first turn is still going: it records the fork, the
# newest session, without the copy the parent counts, and the Stop hook then agrees
setup rescan-first
transcript "${PROJ}/${H}.jsonl" 1 2 3
stop "$H"
sleep 1
rescan >/dev/null
check "parent settled from an earlier day" "6|0" "$(out_of "$H")|$(replay_of "$H")"
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
rescan >/dev/null
check "rescan first: the new fork leaves the copy out" "23|3" "$(out_of "$HF")|$(replay_of "$HF")"
check "rescan first: it starts at its first call of its own" "2026-11-01T00:11:05Z" "$(q "SELECT started_at FROM sessions WHERE session_id='$HF';")"
stop "$HF"
check "then its Stop hook agrees, the parent keeps its calls" "23|3|6|0" "$(out_of "$HF")|$(replay_of "$HF")|$(out_of "$H")|$(replay_of "$H")"

# A fork an older rescan recorded whole, with its parent's first timestamp as its start: the
# newest is settled first, and each call is counted once
setup old-rescan-row
transcript "${PROJ}/${H}.jsonl" 1 2 3
stop "$H"
sleep 1
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
q "INSERT INTO sessions (session_id, input_tokens, output_tokens, co2_grams, started_at, ended_at, methodology_version, source) VALUES ('$HF', 2900, 29, 5, '2026-11-01T00:01:05Z', '2026-11-01T00:12:05Z', 2, 'backfill');"
q "UPDATE sessions SET replay_n = NULL;"
rescan >/dev/null
check "a row with a copied start: each call counted once" "29" "$(q "SELECT SUM(output_tokens) FROM sessions;")"
check "the newest transcript leaves the copy out" "23|3|6|0" "$(out_of "$HF")|$(replay_of "$HF")|$(out_of "$H")|$(replay_of "$H")"

# ---------------------------------------------------------------- 8. compaction in history
# A session compacted before this change, and a resume that copied what followed the
# compaction: the rescan records the start after the compaction and finds the copy
setup compact-history
transcript "${PROJ}/${C}.jsonl" 41 42 c 43 44
transcript "${PROJ}/${CF}.jsonl" 43 44 51
for s in "$C" "$CF"; do
  jq -n --arg s "$s" --arg t "${PROJ}/${s}.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/rp"}' \
    | TMPDIR="$TMPROOT" CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
  sleep 1
done
q "UPDATE sessions SET replay_n = NULL; DELETE FROM session_starts;"
rescan >/dev/null
check "history: the start after the compaction recorded" "msg_41|req_41,msg_43|req_43" "$(q "SELECT group_concat(start_key, ',') FROM (SELECT start_key FROM session_starts WHERE session_id='$C' ORDER BY pos);")"
check "history: the copy after a compaction left out" "51|2" "$(out_of "$CF")|$(replay_of "$CF")"

# A start key recorded late (the compaction happened after the copy was settled at 0): the
# trigger sends the copy back to the rescan
q "UPDATE sessions SET replay_n = 0, output_tokens = 138, input_tokens = 13800 WHERE session_id='$CF'; DELETE FROM session_starts WHERE session_id='$C' AND pos > 0;"
q "INSERT INTO session_starts (start_key, session_id, pos) VALUES ('msg_43|req_43', '$C', 1);"
check "trigger: a shared start recorded late puts the settled copy back" "null" "$(replay_of "$CF")"
rescan >/dev/null
check "then the rescan leaves it out" "51|2" "$(out_of "$CF")|$(replay_of "$CF")"

# ---------------------------------------------------------------- 9. two decisions at once
# The guard: a session leaves the copy out only while the other still counts it
setup guard
transcript "${PROJ}/${H}.jsonl" 1 2 3
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
stop "$H"
q "UPDATE sessions SET replay_n = NULL;"
FOUND="$(cc_replay_detect "$DB" "$HF" "${PROJ}/${HF}.jsonl" "msg_1|req_1")"
check "detect: the copy and a guard on the parent" "3" "${FOUND%%$'\n'*}"
GUARD="${FOUND#*$'\n'}"
check "guard holds while the parent counts the copy" "1" "$(q "SELECT ($GUARD);")"
q "UPDATE sessions SET replay_n = 3 WHERE session_id='$H';"
check "guard fails once the parent left it out meanwhile" "0" "$(q "SELECT ($GUARD);")"

# ---------------------------------------------------------------- 10. errors and exclusions
# A transcript that cannot be read (one written by another user) does not hold the others up
setup errors
transcript "${PROJ}/${H}.jsonl" 1 2 3
transcript "${PROJ}/${HF}.jsonl" 1 2 3 11 12
for s in "$H" "$HF"; do
  jq -n --arg s "$s" --arg t "${PROJ}/${s}.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/rp"}' \
    | TMPDIR="$TMPROOT" CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
  sleep 1
done
q "UPDATE sessions SET replay_n = NULL; DELETE FROM session_starts;"
transcript "${PROJ}/${U}.jsonl" 31 32
chmod 000 "${PROJ}/${U}.jsonl"
if [ -r "${PROJ}/${U}.jsonl" ]; then
  echo "SKIP unreadable transcript: this system still reads a mode-000 file"
else
  rescan >/dev/null
  check "an unreadable transcript elsewhere: the fork still rebuilt" "23|3" "$(out_of "$HF")|$(replay_of "$HF")"
fi
chmod 644 "${PROJ}/${U}.jsonl"

# A session left out of the reports (a local model) is never relied on to count a copy
setup excluded
MSG_MODEL=llama-local transcript "${PROJ}/${H}.jsonl" 1 2
msg 3 >> "${PROJ}/${H}.jsonl"
MSG_MODEL=llama-local msg 4 >> "${PROJ}/${H}.jsonl"
stop "$H"
check "a mostly local session is excluded" "1" "$(q "SELECT excluded FROM sessions WHERE session_id='$H';")"
{ MSG_MODEL=llama-local msg 1; MSG_MODEL=llama-local msg 2; msg 3; MSG_MODEL=llama-local msg 4; msg 11; msg 12; } > "${PROJ}/${HF}.jsonl"
stop "$HF"
check "its fork does not rely on it: the Claude call it copies stays counted" "33|null" "$(out_of "$HF")|$(replay_of "$HF")"

# A row the rescan records takes its exclusion from what it counts, the copy left out
setup excluded-new
MSG_MODEL=llama-local transcript "${PROJ}/${H}.jsonl" 1 2 3
stop "$H"
q "UPDATE sessions SET excluded = 0 WHERE session_id='$H';"
sleep 1
{ MSG_MODEL=llama-local msg 1; MSG_MODEL=llama-local msg 2; MSG_MODEL=llama-local msg 3; msg 11; msg 12; } > "${PROJ}/${HF}.jsonl"
rescan >/dev/null
check "a new row's exclusion follows its own calls" "3|0|claude-opus-5" "$(replay_of "$HF")|$(q "SELECT excluded FROM sessions WHERE session_id='$HF';")|$(q "SELECT model FROM sessions WHERE session_id='$HF';")"

# ---------------------------------------------------------------- 11. the schema
check "replay_n and session_starts added to an older database" "1|1" "$(q "SELECT COUNT(*) FROM pragma_table_info('sessions') WHERE name = 'replay_n';")|$(q "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'session_starts';")"
check "a few start rows per session, never one per message" "1" "$(q "SELECT MAX(c) FROM (SELECT COUNT(*) c FROM session_starts GROUP BY session_id);")"

echo ""
echo "${PASSED} passed, ${FAILED} failed"
[ "$FAILED" -eq 0 ]
