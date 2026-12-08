#!/usr/bin/env bash
# persist-session.sh — Stop hook: persist session CO2 data to SQLite DB.
# Parses the session JSONL + subagent JSONLs directly (same logic as backfill):
# deduplicates assistant messages by (message.id, requestId) so replayed messages
# in resumed/compacted sessions are not double-counted, and stores the raw token
# breakdown (input, cache_write, cache_read, output) so cost/CO2 can be re-derived later
# via recompute.sh without the (30-day-purged) JSONL. Cache writes are split by TTL tier
# (cache_creation_1h_tokens is the 1-hour subset) because the two tiers are billed
# differently; see data/prices.json. output_context_sum is the per-session sum over
# assistant messages of output_tokens x (input + cache_write + cache_read): the size of
# the KV cache each generated token re-reads. No formula uses it yet; it is stored so a
# context-dependent decode term can be applied to history once one is calibrated
# (METHODOLOGY.md, "Cache read energy").
#
# Tokens are attributed to the model that produced each assistant message, main
# transcript and subagents merged, and stored per model in session_models; the
# sessions row carries the totals (its co2_grams and cost_usd are the sum over models)
# and the main transcript's dominant model. See cc_session_usage in portable-lib.sh.
# Intentionally no set -euo pipefail: this hook must exit 0 silently in all cases.

# stdin is a terminal, not Claude Code's JSON: the Git Bash window case in statusline.sh.
[ -t 0 ] && exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/portable-lib.sh
. "${SCRIPT_DIR}/portable-lib.sh"
FACTORS_FILE="${SCRIPT_DIR}/../data/factors.json"
PRICES_FILE="${SCRIPT_DIR}/../data/prices.json"
# CLAUDE_CONFIG_DIR and CLAUDE_CARBON_DB are set by the user, so on Windows they
# arrive in whatever spelling that user typed, native path included.
CONFIG_DIR="$(cc_path "${CLAUDE_CONFIG_DIR:-${HOME}/.claude}")"
DB_PATH="$(cc_path "${CLAUDE_CARBON_DB:-${CONFIG_DIR}/claude-carbon/carbon.db}")"
# The per-agent usage cache (see cc_session_usage), beside Claude Code's own data, never
# beside a database CLAUDE_CARBON_DB may have put in a synced folder
# shellcheck disable=SC2034 # read by cc_session_usage
CC_USAGE_CACHE_DIR="${CONFIG_DIR}/claude-carbon/usage-cache"

METHODOLOGY_VERSION=2

# Exit silently if DB doesn't exist (plugin not set up yet)
[ -f "$DB_PATH" ] || exit 0

# Migrate schema if needed (idempotent; a single probe once migrated)
cc_ensure_schema "$DB_PATH"

# Read stdin
INPUT="$(cat 2>/dev/null)" || exit 0
[ -n "$INPUT" ] || exit 0

# Extract fields from Stop hook JSON
# Stop hook provides: session_id, transcript_path, cwd
# It does NOT provide: model.id, context_window, cost
SESSION_ID="$(echo "$INPUT" | jq -r '.session_id // ""' 2>/dev/null)" || exit 0
[ -n "$SESSION_ID" ] || exit 0

# Claude Code is a native binary: on Windows both of these arrive as
# "C:\\Users\\me\\...", which bash cannot open. cc_path converts them.
TRANSCRIPT_PATH="$(echo "$INPUT" | jq -r '.transcript_path // ""' 2>/dev/null)" || exit 0
TRANSCRIPT_PATH="$(cc_path "$TRANSCRIPT_PATH")"
CURRENT_DIR="$(echo "$INPUT" | jq -r '.cwd // ""' 2>/dev/null)" || exit 0
CURRENT_DIR="$(cc_path "$CURRENT_DIR")"

# Find the JSONL file: use transcript_path from hook, fallback to search by session_id
JSONL_FILE=""
if [ -n "$TRANSCRIPT_PATH" ] && [ -f "$TRANSCRIPT_PATH" ]; then
  JSONL_FILE="$TRANSCRIPT_PATH"
else
  for DIR in "${CONFIG_DIR}/projects"/*; do
    [ -d "$DIR" ] || continue
    CANDIDATE="${DIR}/${SESSION_ID}.jsonl"
    if [ -f "$CANDIDATE" ]; then
      JSONL_FILE="$CANDIDATE"
      break
    fi
  done
fi

# Exit if no JSONL found
[ -n "$JSONL_FILE" ] && [ -f "$JSONL_FILE" ] || exit 0

# Subagent and workflow-agent transcripts (each message priced at its own model)
cc_collect_subagents "$(dirname "$JSONL_FILE")/${SESSION_ID}/subagents"
SUB_FILES=(${CC_SUB_FILES[@]+"${CC_SUB_FILES[@]}"})

# Current timestamp
NOW="$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null)" || NOW=""

# How many of the session's first messages copy another session's (see "Replayed messages"
# in portable-lib.sh): -1 until it was looked at. A database that cannot be read skips this
# turn: the next one counts it, instead of a write that would count the copy.
SQL_SESSION_ID="${SESSION_ID//$CC_SQ/$CC_SQ$CC_SQ}"
REPLAY="$(cc_sql -cmd ".timeout 5000" "$DB_PATH" "SELECT COALESCE(replay_n, -1) FROM sessions WHERE session_id='${SQL_SESSION_ID}';" 2>/dev/null)" || exit 0
case "$REPLAY" in -1) ;; ''|*[!0-9]*) REPLAY=-1 ;; esac
DEDUP=1
[ "${CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP:-0}" != "1" ] || DEDUP=0
SKIP=0
[ "$DEDUP" = "1" ] && [ "$REPLAY" -gt 0 ] && SKIP="$REPLAY"

# The main transcript and the subagents, read file by file then summed (cc_session_usage):
# tokens per model, the main transcript's dominant model and its last git branch (feeds
# /carbon-pr); then one awk for CO2 and cost.
USAGE="$(CC_REPLAY_SKIP="$SKIP" cc_session_usage "$FACTORS_FILE" "$PRICES_FILE" "$JSONL_FILE" ${SUB_FILES[@]+"${SUB_FILES[@]}"})" || exit 0
cc_parse_usage "$USAGE"
MODEL_RAW="$CC_U_MODEL"
GIT_BRANCH="$CC_U_BRANCH"
# Not looked at yet: a fork or a resume into this new id is found by its first message among
# the starts of the other sessions. The copy is left out only while they count it, which the
# write checks (GUARD). None starting there leaves it to the daily rescan, which settles every
# session once all the starts are known.
GUARD="1"
if [ "$DEDUP" = "1" ] && [ "$REPLAY" = "-1" ]; then
  if FOUND="$(cc_replay_detect "$DB_PATH" "$SESSION_ID" "$JSONL_FILE" "${CC_U_STARTS%%	*}")"; then
    REPLAY="${FOUND%%$'\n'*}"
    GUARD="${FOUND#*$'\n'}"
    case "$REPLAY" in ''|*[!0-9]*) exit 0 ;; esac
    if [ "$REPLAY" -gt 0 ]; then
      USAGE="$(CC_REPLAY_SKIP="$REPLAY" cc_session_usage "$FACTORS_FILE" "$PRICES_FILE" "$JSONL_FILE" ${SUB_FILES[@]+"${SUB_FILES[@]}"})" || exit 0
      cc_parse_usage "$USAGE"
      MODEL_RAW="$CC_U_MODEL"
      GIT_BRANCH="$CC_U_BRANCH"
    fi
  else
    # 1: the database could not be read; 2: nothing to decide yet
    [ "$?" = "2" ] || exit 0
  fi
fi
# Unknown stays NULL; off, the copy is counted and the row says it was not looked at
REPLAY_SQL="NULL"
[ "$DEDUP" = "1" ] && [ "$REPLAY" -ge 0 ] && REPLAY_SQL="$REPLAY"

# Project name = last path segment of cwd
PROJECT="$(basename "$CURRENT_DIR" 2>/dev/null)" || PROJECT="unknown"

# Excluded flag (based on the session's dominant model)
EXCLUDED=0
if cc_is_excluded_model "$MODEL_RAW" "$(cc_exclude_regex "$FACTORS_FILE")"; then EXCLUDED=1; fi

# Sanitize strings for SQL
PROJECT="${PROJECT//$CC_SQ/$CC_SQ$CC_SQ}"
MODEL_RAW="${MODEL_RAW//$CC_SQ/$CC_SQ$CC_SQ}"
NOW="${NOW//$CC_SQ/$CC_SQ$CC_SQ}"
GIT_BRANCH="${GIT_BRANCH//$CC_SQ/$CC_SQ$CC_SQ}"

# Child rows and the session row in one transaction: the SessionEnd hook's detached run
# can overlap a Stop hook on the same session, and a reader must never see one without
# the other. The busy timeout makes the second writer wait instead of failing.
# (cost = theoretical API list price, source='live'). agents_collected records that every
# agent transcript was read (see cc_ensure_schema). The hour rows go with them (timed). A
# frozen row is left as it is: an old session resumed would otherwise rewrite a published
# figure.
NOT_FROZEN="NOT EXISTS (SELECT 1 FROM sessions WHERE session_id='${SQL_SESSION_ID}' AND NOT (${CC_NOT_FROZEN})) AND (${GUARD})"
cc_sql_script "$DB_PATH" "BEGIN IMMEDIATE;
$(cc_session_models_sql "$SESSION_ID" "$USAGE" "$NOT_FROZEN")
$(cc_session_hours_sql "$SESSION_ID" "$USAGE" "$NOT_FROZEN")
$(cc_starts_sql "$SESSION_ID" "$CC_U_STARTS" "$NOT_FROZEN")
INSERT OR REPLACE INTO sessions (session_id, project, model, input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens, cache_creation_1h_tokens, output_context_sum, cost_usd, co2_grams, started_at, ended_at, source, methodology_version, excluded, git_branch, agents_collected, replay_n, timed) SELECT '${SQL_SESSION_ID}', '${PROJECT}', '${MODEL_RAW}', ${CC_U_IN}, ${CC_U_OUT}, ${CC_U_CR}, ${CC_U_CW}, ${CC_U_CW1H}, ${CC_U_OCTX}, ${CC_U_COST}, ${CC_U_CO2}, COALESCE((SELECT started_at FROM sessions WHERE session_id='${SQL_SESSION_ID}'), '${NOW}'), '${NOW}', 'live', ${METHODOLOGY_VERSION}, ${EXCLUDED}, '${GIT_BRANCH}', ${CC_AGENTS_COLLECTED}, ${REPLAY_SQL}, ${CC_U_TIMED} WHERE ${NOT_FROZEN};
COMMIT;" >/dev/null 2>&1 || true

# The history the mod's /carbon-panel pane draws, refreshed with this session's new total.
cc_export_sessions "$DB_PATH"

# A PR report waiting for this answer's tokens (see pr-hook.sh): only when a marker is there
if [ -n "$(ls -A "${CONFIG_DIR}/claude-carbon/pr-pending" 2>/dev/null)" ]; then
  cc_detach bash "${SCRIPT_DIR}/pr-flush.sh"
fi

exit 0
