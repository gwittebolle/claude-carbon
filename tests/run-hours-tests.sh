#!/usr/bin/env bash
# run-hours-tests.sh: a session's CO2 is dated by the hour each message ran (session_hours),
# not all on the day it started. Assert that the hour rows add up to the session (tokens to
# the unit, CO2 and cost within rounding, per model as session_models), whoever writes them
# (the Stop hook, the rescan's new row, refresh, replay rebuild, recompute); that a message
# goes to the UTC hour of its timestamp (a subagent's by its own, one without a usable
# timestamp to the session's first hour, a replayed copy nowhere); that hours-history.tsv
# carries them; that an older writer, which does not know the hours, sends the row back to
# its start (timed 0); that the rescan dates a row recorded before, when it spans several
# local days, spread to its stored CO2, and marks one it cannot date; that frozen rows are
# never touched; and that the heal puts back at its start a row whose hours no longer add up.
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
RECOMPUTE="${REPO_DIR}/scripts/recompute.sh"
FACTORS="${REPO_DIR}/data/factors.json"
PRICES="${REPO_DIR}/data/prices.json"

for c in sqlite3 jq awk; do
  command -v "$c" >/dev/null 2>&1 || { echo "FAIL: $c is required" >&2; exit 1; }
done

# shellcheck source=scripts/portable-lib.sh
. "${REPO_DIR}/scripts/portable-lib.sh"
TMPROOT="$(mktemp -d "$(cc_tmpdir)/claude-carbon-hours-tests.XXXXXX")"
TMPROOT="$(cd "$TMPROOT" && pwd -P)"

# Only ever delete a path we just created under a temp root, never an arbitrary variable.
cleanup() {
  case "$TMPROOT" in
    */claude-carbon-hours-tests.*) rm -rf "$TMPROOT" ;;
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

SCHEMA="CREATE TABLE sessions (session_id TEXT PRIMARY KEY, project TEXT, model TEXT, input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER DEFAULT 0, cache_creation_tokens INTEGER DEFAULT 0, cost_usd REAL, co2_grams REAL, started_at TEXT, ended_at TEXT, source TEXT DEFAULT 'live', methodology_version INTEGER DEFAULT 1, excluded INTEGER DEFAULT 0, git_branch TEXT DEFAULT '', cache_creation_1h_tokens INTEGER DEFAULT 0, output_context_sum INTEGER DEFAULT 0);"

# msg <key> <timestamp or -> <model> <input> <cache write> <cache read> <output>
msg() {
  local ts=""
  [ "$2" = "-" ] || ts="\"timestamp\":\"$2\","
  printf '{"type":"assistant","cwd":"/tmp/hp","requestId":"req_%s",%s"message":{"id":"msg_%s","model":"%s","usage":{"input_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s,"output_tokens":%s}}}\n' \
    "$1" "$ts" "$1" "$3" "$4" "$5" "$6" "$7"
}

setup() {
  CFG="${TMPROOT}/$1"
  PROJ="${CFG}/projects/-tmp-hp"
  DB="${CFG}/claude-carbon/carbon.db"
  mkdir -p "$PROJ" "${CFG}/claude-carbon"
  sqlite3 "$DB" "$SCHEMA"
}
q() { sqlite3 "$DB" "$1" 2>/dev/null; }
stop() {
  jq -n --arg s "$1" --arg t "${PROJ}/$1.jsonl" '{session_id: $s, transcript_path: $t, cwd: "/tmp/hp"}' \
    | TMPDIR="$TMPROOT" CLAUDE_CONFIG_DIR="$CFG" bash "$PERSIST"
}
rescan() { TMPDIR="$TMPROOT" CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" bash "$BACKFILL" 2>&1; }
timed_of() { q "SELECT COALESCE(timed, 'null') FROM sessions WHERE session_id='$1';"; }
hours_of() { q "SELECT group_concat(strftime('%Y-%m-%dT%H', hour_start, 'unixepoch') || ' ' || model || ' ' || output_tokens, ',') FROM (SELECT * FROM session_hours WHERE session_id='$1' ORDER BY hour_start, model);"; }
# INVARIANT: the rows dated by the hour whose hours do not add up to them (0 when all do)
INVARIANT="SELECT COUNT(*) FROM sessions s WHERE COALESCE(s.timed, 0) = 1 AND NOT EXISTS (SELECT 1 FROM (SELECT SUM(input_tokens) i, SUM(cache_creation_tokens) cw, SUM(cache_creation_1h_tokens) c1, SUM(cache_read_tokens) cr, SUM(output_tokens) o, SUM(co2_grams) g, SUM(cost_usd) c FROM session_hours h WHERE h.session_id = s.session_id) x WHERE x.i = s.input_tokens AND x.cw = s.cache_creation_tokens AND x.c1 = s.cache_creation_1h_tokens AND x.cr = s.cache_read_tokens AND x.o = s.output_tokens AND ABS(x.g - s.co2_grams) <= 0.0002 AND ABS(x.c - s.cost_usd) <= 0.000002)"
# PER_MODEL: hour rows whose tokens per model differ from session_models (0 when none)
PER_MODEL="SELECT COUNT(*) FROM (SELECT h.session_id, h.model, SUM(h.input_tokens) i, SUM(h.cache_read_tokens) cr, SUM(h.output_tokens) o FROM session_hours h GROUP BY h.session_id, h.model) x JOIN session_models m ON m.session_id = x.session_id AND m.model = x.model WHERE x.i <> m.input_tokens OR x.cr <> m.cache_read_tokens OR x.o <> m.output_tokens"

A=33333333-0000-4000-8000-000000000001
B=33333333-0000-4000-8000-000000000002
C=33333333-0000-4000-8000-000000000003
D=33333333-0000-4000-8000-000000000004
E=33333333-0000-4000-8000-000000000005
F=33333333-0000-4000-8000-000000000006

# ---------------------------------------------------------------- 1. the Stop hook
setup live
{
  msg a1 2026-11-01T22:10:00.000Z claude-opus-5 1000 200 5000 100
  msg a2 2026-11-01T22:50:00Z claude-haiku-4-5 300 0 1000 30
  msg a3 2026-11-02T09:05:00Z claude-opus-5 2000 0 9000 400
  msg a4 - claude-opus-5 10 0 0 1
  msg a5 2026-11-02T11:00:00+02:00 claude-opus-5 20 0 0 2
} > "${PROJ}/${A}.jsonl"
mkdir -p "${PROJ}/${A}/subagents"
msg ag 2026-11-02T10:00:00Z claude-sonnet-4-5 500 0 0 50 > "${PROJ}/${A}/subagents/agent-x.jsonl"
stop "$A"
check "Stop hook: the row is dated by the hour" "1" "$(timed_of "$A")"
check "each message under its UTC hour, a subagent by its own, no usable timestamp at the first hour" \
  "2026-11-01T22 claude-haiku-4-5 30,2026-11-01T22 claude-opus-5 103,2026-11-02T09 claude-opus-5 400,2026-11-02T10 claude-sonnet-4-5 50" "$(hours_of "$A")"
check "the hours add up to the session" "0" "$(q "$INVARIANT")"
check "per model, the hours add up to session_models" "0" "$(q "$PER_MODEL")"
check "an hour starts on the hour" "0" "$(q "SELECT COUNT(*) FROM session_hours WHERE hour_start % 3600 <> 0;")"

# The cache gives the same hours as a full read
U1="$(CC_USAGE_CACHE_DIR="${TMPROOT}/ucache" cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/${A}.jsonl" "${PROJ}/${A}/subagents/agent-x.jsonl" | grep '^Y')"
U2="$(CC_USAGE_CACHE_DIR="${TMPROOT}/ucache" cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/${A}.jsonl" "${PROJ}/${A}/subagents/agent-x.jsonl" | grep '^Y')"
U3="$(CLAUDE_CARBON_NO_USAGE_CACHE=1 cc_session_usage "$FACTORS" "$PRICES" "${PROJ}/${A}.jsonl" "${PROJ}/${A}/subagents/agent-x.jsonl" | grep '^Y')"
check "cache: the same hours cold, warm and without it" "yes" "$([ "$U1" = "$U2" ] && [ "$U2" = "$U3" ] && echo yes || echo no)"

# A model left out of accounting keeps its tokens at 0 CO2, as its R line
{
  msg b1 2026-11-03T08:00:00Z claude-opus-5 1000 0 0 100
  msg b2 2026-11-03T09:00:00Z llama-local 5000 0 0 500
} > "${PROJ}/${B}.jsonl"
stop "$B"
check "an excluded model: its hour at 0 g" "0.0" "$(q "SELECT ROUND(co2_grams, 4) FROM session_hours WHERE session_id='$B' AND model='llama-local';")"
check "the hours still add up" "0" "$(q "$INVARIANT")"

# The export: one line per session dated by the hour and hour, models summed
cc_export_sessions "$DB"
HF="${CFG}/claude-carbon/hours-history.tsv"
check "hours-history.tsv: one line per session and hour, models summed" "3" "$(grep -c "^${A}	" "$HF")"
check "hours-history.tsv: 8 fields" "8" "$(awk -F'\t' 'NR == 1 { print NF }' "$HF")"
check "hours-history.tsv: the grams add up to the session" "yes" "$(awk -F'\t' -v s="$A" '$1 == s { g += $3 } END { print g }' "$HF" | awk -v t="$(q "SELECT co2_grams FROM sessions WHERE session_id='$A';")" '{ d = $1 - t; if (d < 0) d = -d; print (d <= 0.0005 ? "yes" : "no") }')"
check "hours-history.tsv: an hour in epoch seconds" "$(q "SELECT CAST(strftime('%s', '2026-11-01T22:00:00') AS INTEGER);")" "$(awk -F'\t' -v s="$A" '$1 == s { print $2; exit }' "$HF")"

# An older Stop hook, which does not know the hours, rewrites the row: back at its start
q "INSERT OR REPLACE INTO sessions (session_id, project, model, input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens, cost_usd, co2_grams, started_at, ended_at, source, methodology_version) SELECT session_id, project, model, input_tokens + 1, output_tokens, cache_read_tokens, cache_creation_tokens, cost_usd, co2_grams, started_at, ended_at, source, methodology_version FROM sessions WHERE session_id='$A';"
check "an older writer: the row is no longer dated by the hour" "0" "$(timed_of "$A")"
cc_export_sessions "$DB"
check "an older writer: its hours leave the export" "0" "$(grep -c "^${A}	" "$HF")"
stop "$A"
check "the next Stop hook dates it again" "1|0" "$(timed_of "$A")|$(q "$INVARIANT")"

# ---------------------------------------------------------------- 2. the rescan
# A new row the rescan records, a fork whose copied head is left out of its hours
setup rescan
{
  msg c1 2026-11-04T08:00:00Z claude-opus-5 1000 0 0 10
  msg c2 2026-11-04T09:00:00Z claude-opus-5 1000 0 0 20
} > "${PROJ}/${C}.jsonl"
stop "$C"
sleep 1
{
  msg c1 2026-11-04T08:00:00Z claude-opus-5 1000 0 0 10
  msg c2 2026-11-04T09:00:00Z claude-opus-5 1000 0 0 20
  msg d1 2026-11-05T14:00:00Z claude-opus-5 1000 0 0 40
} > "${PROJ}/${D}.jsonl"
rescan >/dev/null
check "rescan, new fork: only its own hour" "2026-11-05T14 claude-opus-5 40" "$(hours_of "$D")"
check "rescan: the hours add up" "0|0" "$(q "$INVARIANT")|$(q "$PER_MODEL")"
# A row refreshed (its transcript grew after it was recorded) keeps its hours whole
msg c3 2026-11-06T10:00:00Z claude-opus-5 1000 0 0 30 >> "${PROJ}/${C}.jsonl"
q "UPDATE sessions SET ended_at = '2026-11-04T09:00:00Z' WHERE session_id='$C';"
touch "${PROJ}/${C}.jsonl"
rescan >/dev/null
check "rescan, refreshed row: its new hour" "2026-11-04T08 claude-opus-5 10,2026-11-04T09 claude-opus-5 20,2026-11-06T10 claude-opus-5 30" "$(hours_of "$C")"
check "refreshed: still dated, still adding up" "1|0" "$(timed_of "$C")|$(q "$INVARIANT")"

# recompute re-prices the hours with the session: their sum follows
q "UPDATE session_models SET co2_grams = 0; UPDATE session_hours SET co2_grams = 0; UPDATE sessions SET co2_grams = 0;"
CLAUDE_CARBON_DB="$DB" bash "$RECOMPUTE" >/dev/null 2>&1
check "recompute: the hours re-priced with the session" "0" "$(q "$INVARIANT")"
check "recompute: something was priced" "1" "$(q "SELECT CASE WHEN SUM(co2_grams) > 0 THEN 1 ELSE 0 END FROM session_hours;")"

# ---------------------------------------------------------------- 3. rows recorded before
# Rows as an older version left them: no hours, priced at other factors. The rescan dates one
# that spans two local days, spread to its stored CO2; leaves alone one within a day; marks
# one whose transcript no longer gives its tokens.
setup history
{
  msg e1 2026-11-07T14:00:00Z claude-opus-5 1000 0 0 10
  msg e2 2026-11-07T16:00:00Z claude-opus-5 1000 0 0 30
} > "${PROJ}/${E}.jsonl"
{
  msg f1 2026-11-08T01:00:00Z claude-opus-5 1000 0 0 10
  msg f2 2026-11-08T02:00:00Z claude-opus-5 1000 0 0 20
} > "${PROJ}/${F}.jsonl"
for s in "$E" "$F"; do stop "$s"; done
q "UPDATE sessions SET timed = 0, co2_grams = co2_grams * 2; DELETE FROM session_hours;"
q "UPDATE sessions SET started_at = '2026-11-07T14:00:05Z', ended_at = '2026-11-07T16:00:05Z' WHERE session_id='$E';"
q "UPDATE sessions SET started_at = '2026-11-08T01:00:05Z', ended_at = '2026-11-08T02:00:05Z' WHERE session_id='$F';"
touch -t 202611071601 "${PROJ}/${E}.jsonl"
touch -t 202611080201 "${PROJ}/${F}.jsonl"
# In Tokyo (UTC+9) the first spans the 7th and the 8th; the second stays within the 8th
OUT="$(TZ=JST-9 rescan)"
check "history: a row spanning two local days is dated" "1" "$(timed_of "$E")"
check "history: spread to its stored CO2" "0" "$(q "$INVARIANT")"
check "history: a row within one local day stays at its start" "0" "$(timed_of "$F")"
check "history: said once" "1" "$(printf '%s\n' "$OUT" | grep -c 'Dated 1 session(s) spanning several days')"
# Its transcript no longer gives its tokens: marked, not looked at again
q "UPDATE sessions SET timed = 0, output_tokens = output_tokens + 5 WHERE session_id='$E'; DELETE FROM session_hours WHERE session_id='$E';"
TZ=JST-9 rescan >/dev/null
check "history: a row its transcript no longer gives is marked" "2|0" "$(timed_of "$E")|$(q "SELECT COUNT(*) FROM session_hours WHERE session_id='$E';")"

# The heal: hours that no longer add up to their row send it back to its start
setup heal
{
  msg a1 2026-11-09T08:00:00Z claude-opus-5 1000 0 0 10
  msg a2 2026-11-09T12:00:00Z claude-opus-5 1000 0 0 20
} > "${PROJ}/${A}.jsonl"
stop "$A"
q "UPDATE session_hours SET output_tokens = output_tokens + 7 WHERE session_id='$A';"
rescan >/dev/null
check "heal: hours that do not add up, the row back at its start" "0" "$(timed_of "$A")"

# The heal keeps the dating of a row re-priced without its hours (an older recompute), once
# its transcript is gone: same tokens, the hours scaled to its new CO2
setup heal-price
{
  msg a1 2026-11-09T08:00:00Z claude-opus-5 1000 0 0 10
  msg a2 2026-11-09T12:00:00Z claude-opus-5 1000 0 0 20
} > "${PROJ}/${A}.jsonl"
stop "$A"
rm -f "${PROJ}/${A}.jsonl"
q "UPDATE sessions SET co2_grams = co2_grams * 2, cost_usd = cost_usd * 3 WHERE session_id='$A';"
rescan >/dev/null
check "heal: a re-priced row stays dated, its hours scaled to it" "1|0" "$(timed_of "$A")|$(q "$INVARIANT")"

# An hour that is not a real one, or a model name with a tab, never costs the session its row
setup odd
{
  msg o1 2026-11-01T25:10:00Z claude-opus-5 1000 0 0 10
  msg o2 2026-11-01T10:00:00Z claude-opus-5 1000 0 0 20
} > "${PROJ}/${A}.jsonl"
stop "$A"
check "an hour 25: the row recorded, not dated" "30|0|0" "$(q "SELECT output_tokens FROM sessions WHERE session_id='$A';")|$(timed_of "$A")|$(q "SELECT COUNT(*) FROM session_hours;")"
{
  msg t1 2026-11-02T10:00:00Z 'claude\topus' 1000 0 0 10
  msg t2 2026-11-02T11:00:00Z claude-opus-5 1000 0 0 20
} > "${PROJ}/${B}.jsonl"
stop "$B"
check "a model with a tab: the row recorded and dated" "30|1|0" "$(q "SELECT output_tokens FROM sessions WHERE session_id='$B';")|$(timed_of "$B")|$(q "$INVARIANT")"

# ---------------------------------------------------------------- 4. frozen rows
setup frozen
{
  msg a1 2026-11-10T08:00:00Z claude-opus-5 1000 0 0 10
  msg a2 2026-11-11T08:00:00Z claude-opus-5 1000 0 0 20
} > "${PROJ}/${A}.jsonl"
stop "$A"
q "DELETE FROM session_hours; UPDATE sessions SET timed = 0, frozen = 1, started_at = '2026-11-10T08:00:05Z', ended_at = '2026-11-11T08:00:05Z';"
BEFORE="$(q "SELECT group_concat(session_id || co2_grams || output_tokens || COALESCE(timed, '')) FROM sessions;")"
msg a3 2026-11-12T08:00:00Z claude-opus-5 1000 0 0 30 >> "${PROJ}/${A}.jsonl"
stop "$A"
rescan >/dev/null
CLAUDE_CARBON_DB="$DB" bash "$RECOMPUTE" >/dev/null 2>&1
check "frozen: the row, its timed and its hours untouched by Stop hook, rescan and recompute" "${BEFORE}|0" "$(q "SELECT group_concat(session_id || co2_grams || output_tokens || COALESCE(timed, '')) FROM sessions;")|$(q "SELECT COUNT(*) FROM session_hours;")"

# ---------------------------------------------------------------- 5. the readers, local time
# One session, begun 31 October 20:00 UTC and resumed 1 November 10:00 UTC, recorded by the
# rescan (it starts at its first message). The card of November: in UTC only the second
# hour, and no session begun in it; at UTC+9 both hours fall on 1 November, and the session
# with them.
setup readers
{
  msg r1 2026-10-31T20:00:00Z claude-opus-5 100000 0 0 1000
  msg r2 2026-11-01T10:00:00Z claude-opus-5 300000 0 0 3000
} > "${PROJ}/${A}.jsonl"
rescan >/dev/null
card_totals() {
  TZ="$1" HOME="$TMPROOT" TMPDIR="$TMPROOT" CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" \
    CLAUDE_CARBON_EXPORT_DIR="${TMPROOT}/out" CLAUDE_CARBON_LOCALE=en_US CLAUDE_CARBON_NO_OPEN=1 CLAUDE_CARBON_BROWSER=none \
    bash "${REPO_DIR}/scripts/generate-report.sh" --since 2026-11-01 --until 2026-12-01 2>&1 | grep '^Totals since' | sed 's/ · \$.*· / · /'
}
# The card needs node (its monthly bars): without it, these checks are skipped
if command -v node >/dev/null 2>&1; then
  check "card in UTC: November holds the hour emitted in it, no session begun in it" "Totals since 2026-11-01, up to November 30, 2026: 28 g CO2e · 0 sessions" "$(card_totals UTC0)"
  check "card at UTC+9: both hours and the session fall in November" "Totals since 2026-11-01, up to November 30, 2026: 38 g CO2e · 1 sessions" "$(card_totals JST-9)"
  check "card: a date that is not YYYY-MM-DD is refused" "1" "$(CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" bash "${REPO_DIR}/scripts/generate-report.sh" --since "2026-11-01' OR 1=1 --" >/dev/null 2>&1; echo $?)"
  check "card: a date that does not exist is refused" "1|1" "$(CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" bash "${REPO_DIR}/scripts/generate-report.sh" --since 2026-13-01 >/dev/null 2>&1; echo $?)|$(CLAUDE_CONFIG_DIR="$CFG" CLAUDE_CARBON_DB="$DB" bash "${REPO_DIR}/scripts/generate-report.sh" --until 2026-02-30 >/dev/null 2>&1; echo $?)"
else
  echo "SKIP card checks: node not available"
fi
# The shared SQL: the slices add up to the sessions, and a database without the hours reads
# every session at its start
check "slices add up to the sessions" "$(q "SELECT ROUND(SUM(co2_grams), 3) FROM sessions;")" "$(q "$(cc_slices_with "$DB") SELECT ROUND(SUM(co2_grams), 3) FROM slices;")"
OLD="${TMPROOT}/old.db"
sqlite3 "$OLD" "$SCHEMA INSERT INTO sessions (session_id, co2_grams, started_at) VALUES ('x', 5, '2026-11-02T10:00:00Z');"
check "an older database: every session at its start" "5.0|$(sqlite3 "$OLD" "SELECT CAST(strftime('%s', '2026-11-02T10:00:00Z') AS INTEGER);")" "$(sqlite3 "$OLD" "$(cc_slices_with "$OLD") SELECT co2_grams || '|' || at FROM slices;")"
# A database that does not answer the probe: read at the start, and said so by the status
check "a probe left unanswered: the start-only reading, status 1" "${CC_SQL_SLICES_START}|1" "$(cc_slices_with "${TMPROOT}/no-such-dir/carbon.db" 100 | sed 's/^WITH //'; echo "|${PIPESTATUS[0]}")"
check "local midnight bounds" "$(TZ=JST-9 sqlite3 :memory: "SELECT CAST(strftime('%s', '2026-11-01T00:00:00+09:00') AS INTEGER);")" "$(TZ=JST-9 sqlite3 :memory: "SELECT $(cc_local_epoch 2026-11-01);")"

# ---------------------------------------------------------------- 6. the schema
check "timed and session_hours added to an older database" "1|1" "$(q "SELECT COUNT(*) FROM pragma_table_info('sessions') WHERE name = 'timed';")|$(q "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'session_hours';")"

echo ""
echo "${PASSED} passed, ${FAILED} failed"
[ "$FAILED" -eq 0 ]
