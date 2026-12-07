#!/usr/bin/env bash
# run-dedup-tests.sh: a session forked or resumed from another starts with a copy of the other's
# messages (same message.id and requestId, new uuids). Each API call must be counted once, in the
# session that had it first (message_owner), not once per transcript that holds it.
# Assert that:
#   1. cc_session_usage leaves out of a fork the messages its parent owns, says how many tokens
#      that was, and counts everything when the ledger is off, absent or has no table;
#   2. the Stop hook claims a session's messages with its row, a fork stores only its own, a
#      session that grows keeps counting its own, and the total is each call once;
#   3. the ledger outlives the parent's transcript (Claude Code purges transcripts);
#   4. a frozen row is not rewritten and claims nothing;
#   5. a session of 450 messages claims and skips them all (claims go in batches);
#   6. a database that cannot be read fails the call: the writer keeps its row and counts again
#      at its next turn, it does not count the replay;
#   7. backfill.sh rebuilds a row recorded before the ledger existed, oldest transcript first,
#      says so once, and does not parse it again; a fork that began at the same moment as its
#      parent goes after it; a database of 2,000 sessions is still read whole; a row whose
#      transcripts are gone or partial keeps its figure and only claims.
#
# Throwaway dirs only (CLAUDE_CONFIG_DIR, CLAUDE_CARBON_DB); the real ~/.claude is never
# read or written. bash 3.2 compatible.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
PERSIST="${REPO_DIR}/scripts/persist-session.sh"
BACKFILL="${REPO_DIR}/scripts/backfill.sh"
FACTORS="${REPO_DIR}/data/factors.json"
PRICES="${REPO_DIR}/data/prices.json"

for c in sqlite3 jq awk; do
  command -v "$c" >/dev/null 2>&1 || { echo "FAIL: $c is required" >&2; exit 1; }
done

# shellcheck source=scripts/portable-lib.sh
. "${REPO_DIR}/scripts/portable-lib.sh"
TMPROOT="$(mktemp -d "$(cc_tmpdir)/claude-carbon-dedup-tests.XXXXXX")"
TMPROOT="$(cd "$TMPROOT" && pwd -P)"
cleanup() {
  case "$TMPROOT" in
    */claude-carbon-dedup-tests.*) rm -rf "$TMPROOT" ;;
    *) echo "refusing to clean unexpected path: $TMPROOT" >&2 ;;
  esac
}
trap cleanup EXIT

PASSED=0
FAILED=0
has() { case "$2" in *"$1"*) echo yes ;; *) echo no ;; esac; }
check() {
  if [ "$2" = "$3" ]; then
    PASSED=$((PASSED + 1)); echo "PASS $1"
  else
    FAILED=$((FAILED + 1)); echo "FAIL $1"; echo "       expected: $2"; echo "       actual:   $3"
  fi
}

SESSIONS_DDL="CREATE TABLE sessions (session_id TEXT PRIMARY KEY, project TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER DEFAULT 0, cache_creation_tokens INTEGER DEFAULT 0, cost_usd REAL, co2_grams REAL, started_at TEXT, ended_at TEXT, source TEXT DEFAULT 'live', methodology_version INTEGER DEFAULT 1, excluded INTEGER DEFAULT 0, git_branch TEXT DEFAULT '', cache_creation_1h_tokens INTEGER DEFAULT 0, output_context_sum INTEGER DEFAULT 0);"

# new_env <name>: a fresh config dir, project dir and database; sets CFG PROJ DB and the q helper
new_env() {
  CFG="${TMPROOT}/$1"
  PROJ="${CFG}/projects/-tmp-dedupproj"
  DB="${CFG}/claude-carbon/carbon.db"
  mkdir -p "$PROJ" "${CFG}/claude-carbon"
  sqlite3 "$DB" "$SESSIONS_DDL"
  cc_ensure_schema "$DB"
}
q() { sqlite3 "$DB" "$1" 2>/dev/null; }
tokens() { q "SELECT input_tokens||'|'||output_tokens FROM sessions WHERE session_id='$1';"; }
owned() { q "SELECT COUNT(*) FROM message_owner WHERE session_id='$1';"; }

# Message n: n*100 input tokens and n output tokens, one second after message n-1. The same n
# is the same API call (same ids) in any session; the uuid, as in a fork, is the session's own.
msg() {
  printf '{"type":"assistant","uuid":"%s-%s","requestId":"r%s","timestamp":"2026-10-15T10:%02d:%02dZ","cwd":"/tmp/dedupproj","message":{"id":"m%s","model":"claude-opus-5-5","usage":{"input_tokens":%s,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":%s}}}\n' \
    "$1" "$2" "$2" "$(( $2 / 60 ))" "$(( $2 % 60 ))" "$2" "$(( $2 * 100 ))" "$2"
}
# transcript <sid> <first> <last>: messages first..last, as that session's own lines
transcript() {
  local n="$2"
  : > "${PROJ}/$1.jsonl"
  while [ "$n" -le "$3" ]; do msg "${1%%-*}" "$n" >> "${PROJ}/$1.jsonl"; n=$((n + 1)); done
}
# expect <first> <last>: the input|output tokens of messages first..last
expect() { awk -v a="$1" -v b="$2" 'BEGIN { for (n = a; n <= b; n++) { i += n * 100; o += n } printf "%d|%d", i, o }'; }
payload() { jq -n --arg s "$1" --arg t "${PROJ}/$1.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/dedupproj"}'; }
persist() { payload "$1" | CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"; }
rescan() { CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" bash "$BACKFILL" 2>&1; }
# usage_in_out <sid>: input|output of cc_session_usage on the session's transcript (T line)
usage_in_out() { cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/$1.jsonl" | awk -F'\t' '$1 == "T" { printf "%d|%d", $2, $6 }'; }
# claim <sid>: what a writer does with the keys cc_session_usage reports
claim() {
  local keys="${TMPROOT}/keys.txt"
  CC_DEDUP_DB="$DB" CC_DEDUP_KEYS_FILE="$keys" cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/$1.jsonl" >/dev/null
  sqlite3 -bail "$DB" <<<"BEGIN; $(cc_claim_sql "$1" "$keys"); COMMIT;"
}

# Parent aaaa… has messages 1-3, its fork bbbb… the same three and two of its own
P="aaaaaaaa-0000-0000-0000-000000000001"
F="bbbbbbbb-0000-0000-0000-000000000002"

# ---------------------------------------------------------------- 1. cc_session_usage
new_env lib
transcript "$P" 1 3
transcript "$F" 1 5
check "parent: counts its three messages" "$(expect 1 3)" "$(CC_DEDUP_DB="$DB" usage_in_out "$P")"
claim "$P"
check "parent: claimed its three messages" "3" "$(owned "$P")"
check "fork: counts only its own two messages" "$(expect 4 5)" "$(CC_DEDUP_DB="$DB" usage_in_out "$F")"
check "fork: says what it left out" "D	600	0	6" \
  "$(CC_DEDUP_DB="$DB" cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/${F}.jsonl" | grep '^D')"
check "fork: its session start is its first message of its own" "2026-10-15T10:00:04Z" \
  "$(CC_DEDUP_DB="$DB" cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/${F}.jsonl" | awk -F'\t' '$1 == "S" { print $4 }')"
check "no ledger: the fork counts the replay too" "$(expect 1 5)" "$(usage_in_out "$F")"
check "off-switch: the fork counts the replay too" "$(expect 1 5)" \
  "$(CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CC_DEDUP_DB="$DB" usage_in_out "$F")"
claim "$F"
check "fork: claimed its own two messages" "2" "$(owned "$F")"
check "parent: still counts its own after the fork claimed" "$(expect 1 3)" "$(CC_DEDUP_DB="$DB" usage_in_out "$P")"
check "fork: counts the same again" "$(expect 4 5)" "$(CC_DEDUP_DB="$DB" usage_in_out "$F")"
BARE="${TMPROOT}/bare.db"
sqlite3 "$BARE" "$SESSIONS_DDL"
check "a database without the table: nothing is skipped" "$(expect 1 5)" "$(CC_DEDUP_DB="$BARE" usage_in_out "$F")"
check "a database that is not there: nothing is skipped" "$(expect 1 5)" "$(CC_DEDUP_DB="${TMPROOT}/none.db" usage_in_out "$F")"
# A key file left by an earlier call is never claimed for the next one
KEYS="${TMPROOT}/keys-stale.txt"
echo "stale|key" > "$KEYS"
CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CC_DEDUP_DB="$DB" CC_DEDUP_KEYS_FILE="$KEYS" cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/${P}.jsonl" >/dev/null
check "off-switch: the key file is emptied" "0" "$(wc -c < "$KEYS" | tr -d ' ')"
OWNTMP="${TMPROOT}/tmp"
mkdir -p "$OWNTMP"
payload "$F" | TMPDIR="$OWNTMP" CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
payload "$F" | TMPDIR="$OWNTMP" CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
TMPDIR="$OWNTMP" CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" bash "$BACKFILL" >/dev/null 2>&1
check "no key file is left behind, with the ledger on or off" "0" "$(find "$OWNTMP" -name 'claude-carbon-keys.*' | wc -l | tr -d ' ')"

# ---------------------------------------------------------------- 1b. a database that cannot be read
new_env locked
transcript "$P" 1 3
transcript "$F" 1 5
claim "$P"
{ echo "BEGIN EXCLUSIVE;"; sleep 5; echo "COMMIT;"; } | sqlite3 "$DB" >/dev/null 2>&1 &
LOCKER=$!
sleep 1
check "locked database: the call fails, it does not count the replay" "" "$(CC_DEDUP_DB="$DB" usage_in_out "$F")"
wait "$LOCKER"
check "locked database: counted once the lock is gone" "$(expect 4 5)" "$(CC_DEDUP_DB="$DB" usage_in_out "$F")"

# ---------------------------------------------------------------- 2. the Stop hook
new_env hook
transcript "$P" 1 3
transcript "$F" 1 5
persist "$P"
check "stop hook: the parent's row" "$(expect 1 3)" "$(tokens "$P")"
persist "$F"
check "stop hook: the fork's row holds only its own messages" "$(expect 4 5)" "$(tokens "$F")"
check "stop hook: each message once over both rows" "$(expect 1 5)" \
  "$(q "SELECT SUM(input_tokens)||'|'||SUM(output_tokens) FROM sessions;")"
check "stop hook: the fork's per-model rows match its row" "$(expect 4 5)" \
  "$(q "SELECT SUM(input_tokens)||'|'||SUM(output_tokens) FROM session_models WHERE session_id='${F}';")"
check "stop hook: claims" "3|2" "$(owned "$P")|$(owned "$F")"
persist "$F"
check "stop hook: the fork's next turn changes nothing" "$(expect 4 5)" "$(tokens "$F")"
msg "${P%%-*}" 6 >> "${PROJ}/${P}.jsonl"
persist "$P"
check "stop hook: a session that grew counts its new message" "$(expect 1 3 | awk -F'|' '{ printf "%d|%d", $1 + 600, $2 + 6 }')" "$(tokens "$P")"
check "stop hook: the fork is not touched" "$(expect 4 5)" "$(tokens "$F")"

# ---------------------------------------------------------------- 3. the parent's transcript is gone
rm -f "${PROJ}/${P}.jsonl"
G="cccccccc-0000-0000-0000-000000000003"
transcript "$G" 1 3
msg "${G%%-*}" 7 >> "${PROJ}/${G}.jsonl"
persist "$G"
check "purged parent: a second fork still leaves its messages out" "$(expect 7 7)" "$(tokens "$G")"

# ---------------------------------------------------------------- 4. frozen rows
H="dddddddd-0000-0000-0000-000000000004"
transcript "$H" 1 5
q "INSERT INTO sessions (session_id, project, model, input_tokens, output_tokens, cost_usd, co2_grams, started_at, ended_at, methodology_version, frozen) VALUES ('${H}', 'dedupproj', 'claude-opus-5-5', 12345, 67, 1.0, 2.0, '2026-10-15T10:00:00Z', '2026-10-15T10:00:30Z', 2, 1);"
persist "$H"
check "frozen: the row is as it was" "12345|67" "$(tokens "$H")"
check "frozen: it claims nothing" "0" "$(owned "$H")"

# ---------------------------------------------------------------- 5. 450 messages
new_env many
BIG="eeeeeeee-0000-0000-0000-000000000005"
BIGFORK="ffffffff-0000-0000-0000-000000000006"
transcript "$BIG" 1 450
transcript "$BIGFORK" 1 451
persist "$BIG"
check "450 messages: all claimed" "450" "$(owned "$BIG")"
persist "$BIGFORK"
check "450 messages: the fork counts only its 451st" "$(expect 451 451)" "$(tokens "$BIGFORK")"

# ---------------------------------------------------------------- 6. backfill: rows recorded before the ledger
# rows_before_ledger: persist both with the ledger off, as an earlier version did: the fork's
# row counts the replay too, and nothing is claimed
rows_before_ledger() {
  CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 persist "$1"
  CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 persist "$2"
  q "UPDATE sessions SET started_at='$3' WHERE session_id='$1'; UPDATE sessions SET started_at='$4' WHERE session_id='$2';"
}
new_env repair
transcript "$P" 1 3
transcript "$F" 1 5
rows_before_ledger "$P" "$F" "2026-10-15T10:00:00Z" "2026-10-15T10:00:30Z"
check "repair: before, the fork's row counts the replay" "$(expect 1 5)" "$(tokens "$F")"
check "repair: before, nothing is claimed" "0" "$(q "SELECT COUNT(*) FROM message_owner;")"
OUT="$(rescan)"
check "repair: the fork's row now holds its own messages" "$(expect 4 5)" "$(tokens "$F")"
check "repair: the parent's row is as it was" "$(expect 1 3)" "$(tokens "$P")"
check "repair: each message once over both rows" "$(expect 1 5)" \
  "$(q "SELECT SUM(input_tokens)||'|'||SUM(output_tokens) FROM sessions;")"
check "repair: claims" "3|2" "$(owned "$P")|$(owned "$F")"
check "repair: its per-model rows match" "$(expect 4 5)" \
  "$(q "SELECT SUM(input_tokens)||'|'||SUM(output_tokens) FROM session_models WHERE session_id='${F}';")"
check "repair: said once" "yes" "$(has "Rebuilt 1 session(s) that replay another session's messages" "$OUT")"
check "repair: the fork keeps its start and source" "2026-10-15T10:00:30Z|live" "$(q "SELECT started_at||'|'||source FROM sessions WHERE session_id='${F}';")"
SHIM="${TMPROOT}/shim"
mkdir -p "$SHIM"
printf '#!/usr/bin/env bash
case "$*" in *--slurpfile*) echo x >> "%s" ;; esac
exec "%s" "$@"
' "${TMPROOT}/jq-calls" "$(command -v jq)" > "${SHIM}/jq"
chmod +x "${SHIM}/jq"
: > "${TMPROOT}/jq-calls"
OUT="$(PATH="${SHIM}:$PATH" rescan)"
check "repair: nothing said on the next rescan" "no" "$(has "Rebuilt" "$OUT")"
check "repair: no parse on the next rescan" "0" "$(wc -l < "${TMPROOT}/jq-calls" | tr -d ' ')"
check "repair: the rows are the same" "$(expect 1 3)|$(expect 4 5)" "$(tokens "$P")|$(tokens "$F")"

# A session resumed and not continued is nothing but replay: its row is rebuilt to nothing, once
new_env replay
transcript "$P" 1 3
transcript "$F" 1 3
rows_before_ledger "$P" "$F" "2026-10-15T10:00:00Z" "2026-10-15T10:00:30Z"
check "pure replay: before, its row counts everything" "$(expect 1 3)" "$(tokens "$F")"
OUT="$(rescan)"
check "pure replay: its row is rebuilt to nothing" "0|0" "$(tokens "$F")"
check "pure replay: its per-model rows are gone" "0" "$(q "SELECT COUNT(*) FROM session_models WHERE session_id='${F}';")"
check "pure replay: the parent keeps its row" "$(expect 1 3)" "$(tokens "$P")"
check "pure replay: said" "yes" "$(has "Rebuilt 1 session(s) that replay another session's messages" "$OUT")"
: > "${TMPROOT}/jq-calls"
OUT="$(PATH="${SHIM}:$PATH" rescan)"
check "pure replay: nothing said on the next rescan" "no" "$(has "Rebuilt" "$OUT")"
check "pure replay: no parse on the next rescan" "0" "$(wc -l < "${TMPROOT}/jq-calls" | tr -d ' ')"

# Oldest first, by the transcripts: the fork's name sorts first, and its row starts earlier
# (a live row starts at its first Stop, a row the rescan added at its first message)
new_env order
P2="bbbbbbbb-1111-0000-0000-000000000001"
F2="aaaaaaaa-1111-0000-0000-000000000002"
transcript "$P2" 1 3
transcript "$F2" 2 5
rows_before_ledger "$P2" "$F2" "2026-10-15T10:00:30Z" "2026-10-15T10:00:02Z"
rescan >/dev/null
check "order: the transcript that begins first keeps the messages, whatever the names and rows" "$(expect 1 3)|$(expect 4 5)" "$(tokens "$P2")|$(tokens "$F2")"

# 2,000 sessions that claimed already: their starts are looked up without a pipe that could break
new_env bigdb
transcript "$P" 1 3
transcript "$F" 1 5
rows_before_ledger "$P" "$F" "2026-10-15T10:00:00Z" "2026-10-15T10:00:30Z"
C="cccccccc-3333-0000-0000-000000000003"
transcript "$C" 100 101
persist "$C"
q "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000)
   INSERT INTO sessions (session_id, project, model, input_tokens, output_tokens, cost_usd, co2_grams, started_at, ended_at, methodology_version)
   SELECT printf('99999999-0000-0000-0000-%012d', i), 'other', 'claude-opus-5-5', 1, 1, 0, 0, '2026-10-01T00:00:00Z', '2026-10-01T00:00:01Z', 2 FROM n;
   WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000)
   INSERT INTO message_owner (msg_key, session_id) SELECT 'k' || i, printf('99999999-0000-0000-0000-%012d', i) FROM n;"
rescan >/dev/null
check "2,000 sessions: the fork is still repaired" "$(expect 1 3)|$(expect 4 5)" "$(tokens "$P")|$(tokens "$F")"

# A fork starts with its parent's first message: the same start, so the older file wins, else the name
new_env tie
P3="bbbbbbbb-2222-0000-0000-000000000001"
F3="aaaaaaaa-2222-0000-0000-000000000002"
transcript "$P3" 1 3
sleep 1
transcript "$F3" 1 5
rows_before_ledger "$P3" "$F3" "2026-10-15T10:00:01Z" "2026-10-15T10:00:01Z"
rescan >/dev/null
if [ "$(cc_birth "${PROJ}/${P3}.jsonl")" != "0000000000" ]; then
  check "tie: the older file keeps the messages, whatever the names" "$(expect 1 3)|$(expect 4 5)" "$(tokens "$P3")|$(tokens "$F3")"
else
  check "tie: without file creation times the names decide" "$(expect 4 5)|$(expect 1 3)" "$(tokens "$P3")|$(tokens "$F3")"
fi

# The parent's transcript is gone and it never claimed: nothing is known about its messages
new_env gone
transcript "$P" 1 3
transcript "$F" 1 5
rows_before_ledger "$P" "$F" "2026-10-15T10:00:00Z" "2026-10-15T10:00:30Z"
rm -f "${PROJ}/${P}.jsonl"
rescan >/dev/null
check "parent gone: the fork keeps its figure" "$(expect 1 5)" "$(tokens "$F")"
check "parent gone: the fork claims its messages" "5" "$(owned "$F")"

# The fork's own transcript is partly gone: its row holds more than what is left, so it stays
new_env partial
transcript "$P" 1 3
transcript "$F" 1 5
rows_before_ledger "$P" "$F" "2026-10-15T10:00:00Z" "2026-10-15T10:00:30Z"
q "UPDATE sessions SET input_tokens = input_tokens + 5000, output_tokens = output_tokens + 50 WHERE session_id='${F}';"
OUT="$(rescan)"
check "partial transcript: the row keeps its figure" "$(expect 1 5 | awk -F'|' '{ printf "%d|%d", $1 + 5000, $2 + 50 }')" "$(tokens "$F")"
check "partial transcript: not said" "no" "$(has "Rebuilt" "$OUT")"
check "partial transcript: it claims what it counted" "2" "$(owned "$F")"

# A frozen row is not rebuilt by the rescan either
new_env frozen
transcript "$P" 1 3
transcript "$F" 1 5
rows_before_ledger "$P" "$F" "2026-10-15T10:00:00Z" "2026-10-15T10:00:30Z"
q "UPDATE sessions SET frozen = 1 WHERE session_id='${F}';"
rescan >/dev/null
check "frozen row: not rebuilt" "$(expect 1 5)" "$(tokens "$F")"

echo
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
