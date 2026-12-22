---
name: carbon-report
description: Display CO2 emissions report for Claude Code sessions
---

Run the following bash script exactly as written and present the output to the user. Do not paraphrase or reformat the results.

```bash
#!/usr/bin/env bash

# Locate the install (equivalence factors + shared locale lib live in the repo),
# mirroring /carbon-card: status line wiring first, then plugin root, then default.
# Windows (Git Bash): CLAUDE_* variables and the paths stored in settings.json can
# arrive in the native "C:\Users\..." spelling, which bash cannot open. cygpath
# ships with Git for Windows; everywhere else this is the identity function.
ccp() {
  case "${OSTYPE:-}" in msys*|cygwin*) ;; *) printf '%s' "$1"; return 0 ;; esac
  case "$1" in
    [A-Za-z]:[\\/]*|*\\*) cygpath -u "$1" 2>/dev/null || printf '%s' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}
CFG="$(ccp "${CLAUDE_CONFIG_DIR:-$HOME/.claude}")"
# A jq the installer fetched into the data folder (a Mac older than macOS 15 has none)
if ! command -v jq >/dev/null 2>&1 && [ -x "$CFG/claude-carbon/bin/jq" ]; then PATH="$CFG/claude-carbon/bin:$PATH"; fi
REPO_DIR=""
if command -v jq >/dev/null 2>&1 && [ -f "$CFG/settings.json" ]; then
  SL_CMD="$(jq -r '.statusLine.command // empty' "$CFG/settings.json" 2>/dev/null)"
  # statusLine.command stores a path, shell-escaped, or in double quotes on Windows:
  # unquote, expand ~ and unescape spaces
  SL_CMD="${SL_CMD#\"}"; SL_CMD="${SL_CMD%\"}"
  SL_CMD="${SL_CMD//\\ / }"; SL_CMD="${SL_CMD/#\~/$HOME}"; SL_CMD="$(ccp "$SL_CMD")"
  if [ -n "$SL_CMD" ] && [ -f "$SL_CMD" ]; then
    SL_DIR="$(dirname "$SL_CMD")"
    if [ -f "$SL_DIR/plugin-root" ]; then
      # The plugin's own status line: a small script next to a file naming the plugin's folder
      R=""; IFS= read -r R <"$SL_DIR/plugin-root" 2>/dev/null; R="$(ccp "${R%$'\r'}")"
      [ -n "$R" ] && [ -d "$R/scripts" ] && REPO_DIR="$R"
    else
      REPO_DIR="$(cd "$SL_DIR/.." 2>/dev/null && pwd)"
    fi
  fi
fi
[ -z "$REPO_DIR" ] && [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && REPO_DIR="$(ccp "$CLAUDE_PLUGIN_ROOT")"
[ -z "$REPO_DIR" ] && [ -n "${CLAUDE_CARBON_DIR:-}" ] && REPO_DIR="$(ccp "$CLAUDE_CARBON_DIR")"
if [ -z "$REPO_DIR" ]; then
  # Pure marketplace installs reach here: settings.json carries no statusLine.command
  # (the status line is wired through plugin.json) and CLAUDE_PLUGIN_ROOT is not in the
  # env of a skill's bash. Pick the newest cached plugin copy, the same scan as
  # statusline.sh CACHE_LATEST, keeping only candidates that ship the equivalence lib.
  CACHE_LATEST=""
  for D in "$CFG/plugins/cache"/*/claude-carbon/*/; do
    [ -f "${D}scripts/equiv-lib.sh" ] || continue
    if [ -z "$CACHE_LATEST" ] || [ "$(printf '%s\n%s\n' "$CACHE_LATEST" "$D" | sort -V | tail -1)" = "$D" ]; then
      CACHE_LATEST="$D"
    fi
  done
  [ -n "$CACHE_LATEST" ] && REPO_DIR="${CACHE_LATEST%/}"
fi
# The /carbon-* commands are links into the install: they name it when the status line
# belongs to another tool (a clone outside the default folder, a Homebrew install).
if [ -z "$REPO_DIR" ]; then
  CMD_LNK="$(readlink "$CFG/commands/carbon-report.md" 2>/dev/null || true)"
  case "$CMD_LNK" in
    */skills/carbon-report/SKILL.md) [ -d "${CMD_LNK%/skills/*}/scripts" ] && REPO_DIR="${CMD_LNK%/skills/*}" ;;
  esac
fi
[ -z "$REPO_DIR" ] && REPO_DIR="$HOME/code/claude-carbon"
FACTORS_FILE="$REPO_DIR/data/factors.json"

if ! command -v jq >/dev/null 2>&1 || [ ! -f "$FACTORS_FILE" ] || [ ! -f "$REPO_DIR/scripts/equiv-lib.sh" ] || [ ! -f "$REPO_DIR/scripts/portable-lib.sh" ]; then
  echo "Error: jq and $REPO_DIR/data/factors.json are required (equivalence factors)." >&2
  exit 1
fi

# Pick the equivalence set from the user locale BEFORE LC_ALL=C below masks it:
# the factors are country-specific (a French car and a US car differ by ~1.7x).
. "$REPO_DIR/scripts/equiv-lib.sh"
EQUIV_SET="$(detect_equiv_set)"

# Force C locale: comma-decimal locales (de_DE, fr_FR) make awk mis-parse
# "431.7045" as 431 and print "431,0" instead of "431.7"
export LC_ALL=C

DB_PATH="$(ccp "${CLAUDE_CARBON_DB:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/claude-carbon/carbon.db}")"

if [ ! -f "$DB_PATH" ]; then
  echo "Database not found. Run setup.sh first:"
  echo "  bash \"${REPO_DIR}/scripts/setup.sh\""
  exit 1
fi

CURRENT_YEAR="$(date +%Y)"
TODAY="$(date +%Y-%m-%d)"

# The schema this version reads (idempotent): the excluded column, the hour rows.
# Excluded sessions (non-Anthropic models, e.g. local models) are left out of all aggregates.
. "$REPO_DIR/scripts/portable-lib.sh"
# REPO_DIR can name an older install than this command (a clone the status line still
# points to, next to an updated plugin): its library then lacks what is read below.
if ! command -v cc_slices_with >/dev/null 2>&1 || ! command -v cc_local_epoch >/dev/null 2>&1; then
  echo "Error: the claude-carbon install at $REPO_DIR is older than this command. Update it (git -C \"$REPO_DIR\" pull for a clone, brew upgrade claude-carbon for Homebrew), then run /carbon-report again." >&2
  exit 1
fi
cc_ensure_schema "$DB_PATH"
NOT_EXCLUDED="COALESCE(excluded, 0) = 0"
# CO2 where it was emitted (a session dated by the hour by its hours, any other at its
# start), sessions where they began, by local day and year (see "When the CO2 counts" in
# portable-lib.sh)
SLICES="$(cc_slices_with "$DB_PATH")" || true
DAY_LO="$(cc_local_epoch "$TODAY")"; DAY_HI="$(cc_local_epoch "$TODAY" '+1 day')"
YEAR_LO="$(cc_local_epoch "${CURRENT_YEAR}-01-01")"; YEAR_HI="$(cc_local_epoch "${CURRENT_YEAR}-01-01" '+1 year')"

# Every CO2 figure, one per input line: grams under a kilo, then kg, one decimal under
# 10 kg and whole kg above, thousands grouped. The thresholds sit where the rounding crosses
# over, so 9.98 kg prints "10 kgCO₂". An estimate read to the gram past a kilo says more
# than the factors know.
FMT_AWK='
  function group(n,   ip, dec, out) {
    ip = n; dec = ""; out = ""
    if (index(n, ".")) { ip = substr(n, 1, index(n, ".") - 1); dec = substr(n, index(n, ".")) }
    while (length(ip) > 3) { out = "," substr(ip, length(ip) - 2) out; ip = substr(ip, 1, length(ip) - 3) }
    return ip out dec
  }
  function co2(g) {
    if (g < 999.5) return sprintf("%.0f gCO₂", g)
    if (g < 9950) return sprintf("%.1f kgCO₂", g / 1000)
    return group(sprintf("%.0f", g / 1000)) " kgCO₂"
  }
  function usd(c) { return "$" group(sprintf("%.2f", c)) }
  # co2() padded to 12 columns: the subscript is several bytes that some awks count as one
  function co2_cell(g,   s, pad, n) {
    s = co2(g); sub(/₂/, "", s)
    for (n = length(s) + 1; n < 12; n++) pad = pad " "
    return s "₂" pad
  }'
fmt_co2() { awk "$FMT_AWK"' { print co2($1) }'; }
fmt_int() { awk "$FMT_AWK"' { print group(sprintf("%d", $1)) }'; }

# --- Aggregates ---
TODAY_CO2="$(sqlite3 "$DB_PATH" "${SLICES} SELECT COALESCE(SUM(co2_grams), 0) FROM slices WHERE at >= ${DAY_LO} AND at < ${DAY_HI};" | fmt_co2)"
TODAY_SESSIONS="$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM sessions WHERE ${NOT_EXCLUDED} AND ${CC_SQL_STARTED} >= ${DAY_LO} AND ${CC_SQL_STARTED} < ${DAY_HI};")"

YEAR_GRAMS="$(sqlite3 "$DB_PATH" "${SLICES} SELECT COALESCE(SUM(co2_grams), 0) FROM slices WHERE at >= ${YEAR_LO} AND at < ${YEAR_HI};")"
YEAR_CO2="$(echo "$YEAR_GRAMS" | fmt_co2)"
YEAR_SESSIONS="$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM sessions WHERE ${NOT_EXCLUDED} AND ${CC_SQL_STARTED} >= ${YEAR_LO} AND ${CC_SQL_STARTED} < ${YEAR_HI};" | fmt_int)"

ALL_GRAMS="$(sqlite3 "$DB_PATH" "SELECT COALESCE(SUM(co2_grams), 0) FROM sessions WHERE ${NOT_EXCLUDED};")"
ALL_CO2="$(echo "$ALL_GRAMS" | fmt_co2)"
ALL_SESSIONS="$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM sessions WHERE ${NOT_EXCLUDED};" | fmt_int)"
ALL_COST="$(sqlite3 "$DB_PATH" "SELECT COALESCE(SUM(cost_usd), 0) FROM sessions WHERE ${NOT_EXCLUDED};" | awk "$FMT_AWK"' { print usd($1) }')"

# --- Car equivalent (all-time total) ---
# Factor: data/factors.json "equivalences", the car row of the detected set, the
# same factor, label and source the cards use; derivations in METHODOLOGY.md
# "Equivalences used in reports". France gets ADEME, a US
# locale EPA in miles, everyone else (undetected locales included) the world average. The other rows of each
# set (Gemini prompt, TGV, steak, phone charge) stay in factors.json, unused here. The label
# is built from the unit: the report is in English on every locale, factors.json names the
# French row in French for the pane.
IFS='|' read -r CAR_DIVISOR CAR_UNIT CAR_SOURCE <<< \
  "$(jq -r --arg set "$EQUIV_SET" \
    '.equivalences[$set][] | select(.id == "car") | "\(.divisor)|\(.unit)|\(.source)"' "$FACTORS_FILE" 2>/dev/null)"
# A malformed or hand-edited factors.json must fail loudly, not print an empty section
if [ -z "${CAR_DIVISOR:-}" ] || [ -z "${CAR_UNIT:-}" ]; then
  echo "Error: could not read the car row of the '$EQUIV_SET' equivalence set from $FACTORS_FILE" >&2
  exit 1
fi
CAR_COUNT="$(echo "$ALL_GRAMS" | awk -v d="$CAR_DIVISOR" "$FMT_AWK"' { print group(sprintf("%.0f", $1 / d)) }')"

# --- Share of a 2 t per-person annual budget (current calendar year) ---
# 2 tCO2e per person per year is the 2050 target for a person's whole footprint
# (Carbone 4 "Faire sa part ?", 2019; ADEME Nos Gestes Climat), used as a scale,
# not as an allowance for AI. It is compared with this calendar year's total only:
# an all-time total against an annual budget would mix two time spans.
# Sources: METHODOLOGY.md "Equivalences used in reports". Kept here rather than in
# data/factors.json: it is not an emission factor and no other script reads it.
BUDGET_GRAMS=2000000
BUDGET_PCT="$(echo "$YEAR_GRAMS" | awk -v b="$BUDGET_GRAMS" "$FMT_AWK"' {
  pct = $1 / b * 100
  if (pct == 0) print "0"
  else if (pct < 0.1) print "< 0.1"
  else if (pct < 9.95) printf "%.1f\n", pct
  else print group(sprintf("%.0f", pct))
}')"

# --- Top 5 sessions by CO2 ---
# Tabs between the columns: a folder's name can hold a "|", which would shift the figures.
TAB="$(printf '\t')"
TOP5="$(sqlite3 -separator "$TAB" "$DB_PATH" \
  "SELECT DATE(started_at, 'localtime'), project, co2_grams, model, cost_usd
   FROM sessions
   WHERE ${NOT_EXCLUDED}
   ORDER BY co2_grams DESC
   LIMIT 5;")"

# --- By project ---
# The first ten, then the rest in one line: a folder per worktree makes a list of hundreds,
# which whoever runs the command has to read and Claude has to print.
MAX_PROJECTS=10
BY_PROJECT="$(sqlite3 -separator "$TAB" "$DB_PATH" \
  "SELECT project, SUM(co2_grams), COUNT(*), SUM(cost_usd)
   FROM sessions
   WHERE ${NOT_EXCLUDED}
   GROUP BY project
   ORDER BY SUM(co2_grams) DESC;")"

echo "==============================="
echo "  claude-carbon report"
echo "==============================="
echo ""
echo "Today (${TODAY})"
echo "  CO2       : ${TODAY_CO2}"
echo "  Sessions  : ${TODAY_SESSIONS} begun today"
echo ""
echo "${CURRENT_YEAR}"
echo "  CO2       : ${YEAR_CO2}"
echo "  Sessions  : ${YEAR_SESSIONS}"
echo ""
echo "All time"
echo "  CO2       : ${ALL_CO2}"
echo "  Sessions  : ${ALL_SESSIONS}"
echo "  Cost      : ${ALL_COST}"
echo ""
echo "--- Car equivalent (all-time) ---"
echo "  ${CAR_COUNT} ${CAR_UNIT} driven by car (${CAR_SOURCE})"
echo ""
echo "--- Annual budget (${CURRENT_YEAR}) ---"
echo "  Since January 1: ${YEAR_CO2}, ${BUDGET_PCT}% of a 2 t per-person annual budget"
echo "  (2050 target for a person's whole footprint, Carbone 4 2019)"
echo ""
echo "--- Top 5 sessions by CO2 ---"
echo "Date       | Project                   | CO2          | Model                      | Cost"
echo "-----------|---------------------------|--------------|----------------------------|-----------"
echo "$TOP5" | awk -F "$TAB" "$FMT_AWK"' NF {
  printf "%-10s | %-25s | %s | %-26s | %s\n", $1, $2, co2_cell($3), $4, usd($5)
}'
echo ""
echo "--- By project ---"
echo "Project                   | CO2          | Sessions | Cost"
echo "--------------------------|--------------|----------|-----------"
echo "$BY_PROJECT" | awk -F "$TAB" -v max="$MAX_PROJECTS" "$FMT_AWK"'
  function row(p, g, n, c) { printf "%-25s | %s | %-8s | %s\n", p, co2_cell(g), group(n), usd(c) }
  NF && NR <= max { row($1, $2, $3, $4) }
  NF && NR > max { k++; g += $2; n += $3; c += $4 }
  END { if (k) row(k " other" (k > 1 ? "s" : ""), g, n, c) }'
echo ""
echo "Team view (same methodology): tokenclimate.com"
echo ""
```
