// The session history the /carbon-panel pane draws: read from sessions-history.tsv, which
// the Stop hook writes next to carbon.db (cc_export_sessions in scripts/portable-lib.sh).
// The mod never opens the database. Pure: no Claude Code API, so Node runs it directly
// (tests/run-mod-tests.mjs).

import { median } from "./format.ts";

export type SessionRow = {
  id: string;
  // Start of the session, ms since the epoch
  at: number;
  grams: number;
  // Methodology version: 1 for legacy rows whose transcript is gone, kept as stored
  version: number;
  // The project's folder name, as the hooks record it; "" when unknown
  project: string;
  // The API-price cost, null when the file does not carry it
  usd: number | null;
  // The session's dominant model as the hooks record it, "" when unknown
  model: string;
  // Its tokens by kind, null when the file does not carry them (a hook older than
  // the pane's detail)
  tokens: TokenSplit | null;
};

// A session's tokens by kind: uncached input, cache writes, cache reads, output
export type TokenSplit = {
  input: number;
  cacheWrite: number;
  cacheRead: number;
  output: number;
};

// The current methodology: what the running session is measured with
export const CURRENT_VERSION = 2;

export type Range = "7d" | "30d" | "1y" | "all" | "custom";
// One stripe per day, week or month: picked from the period's length, so the stripes
// always cover the whole period.
export type Step = "day" | "week" | "month";
// A custom range runs from the start of day `from` to the end of day `to`
// ("2026-05-01"), local time.
export type View = { range: Range; from?: string; to?: string };

export const RANGES: readonly Range[] = ["7d", "30d", "1y", "all", "custom"];
export const DEFAULT_VIEW: View = { range: "30d" };
export const HISTORY_FILE = "sessions-history.tsv";
// Beside it: the sessions dated by the hour, one line per session and UTC hour
export const HOURS_FILE = "hours-history.tsv";
// Below this many past sessions there is no median of one's own: the molecule is coloured
// against a starting reference instead, 0.5 kgCO₂ a session.
export const MIN_SESSIONS = 10;
export const START_MEDIAN_GRAMS = 500;
// Below this many periods with sessions in them the stripes stay uncoloured.
export const MIN_STRIPES = 3;

const DAY_MS = 86_400_000;
const RANGE_DAYS: Record<"7d" | "30d" | "1y", number> = {
  "7d": 7,
  "30d": 30,
  "1y": 365,
};
const DAY_KEY = /^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$/;

export function isView(value: unknown): value is View {
  const v = value as Partial<View> | null | undefined;
  if (typeof v !== "object" || v === null || !RANGES.includes(v.range as Range))
    return false;
  if (v.range !== "custom") return true;
  return (
    typeof v.from === "string" &&
    DAY_KEY.test(v.from) &&
    typeof v.to === "string" &&
    DAY_KEY.test(v.to) &&
    v.from <= v.to
  );
}

// The file's directory, resolved as the bash hooks resolve carbon.db: CLAUDE_CARBON_DB's
// directory, else CLAUDE_CONFIG_DIR/claude-carbon, else the home directory's
// .claude/claude-carbon (HOME, or USERPROFILE on Windows, where the native process has
// no HOME). Null when nothing names a directory.
export function historyPath(env: {
  db?: string;
  configDir?: string;
  home?: string;
  userProfile?: string;
}): string | null {
  const nonEmpty = (v: string | undefined) =>
    v !== undefined && v !== "" ? v : undefined;
  const db = nonEmpty(env.db);
  if (db !== undefined) {
    const cut = Math.max(db.lastIndexOf("/"), db.lastIndexOf("\\"));
    let dir = cut > 0 ? db.slice(0, cut) : cut === 0 ? "" : ".";
    // A Git Bash spelling (/c/Users/...) as the bash side accepts it, on Windows
    const msys = /^\/([a-zA-Z])(\/.*)?$/.exec(dir);
    if (msys !== null && env.userProfile !== undefined)
      dir = `${(msys[1] ?? "").toUpperCase()}:${msys[2] ?? "/"}`;
    return `${dir}/${HISTORY_FILE}`;
  }
  const config = nonEmpty(env.configDir);
  if (config !== undefined) return `${config}/claude-carbon/${HISTORY_FILE}`;
  const home = nonEmpty(env.home) ?? nonEmpty(env.userProfile);
  if (home !== undefined)
    return `${home}/.claude/claude-carbon/${HISTORY_FILE}`;
  return null;
}

// The flag a marketplace install's SessionStart hook writes once a day (check-update.sh):
// the newest released version. In the config's claude-carbon folder, where the hooks keep
// their state, whatever CLAUDE_CARBON_DB says.
export const UPDATE_FILE = "plugin-update-check.json";
// The one a git clone gets. The mod runs from a copy of either install, so it reads both.
export const CLONE_UPDATE_FILE = "update-check.json";
// When the last card was made, "YYYY-MM", written by the card's script
export const CARD_STAMP_FILE = "last-card-month";

// Written by the SessionStart hook (safety-rescan.sh) when there is no database: the tools
// it found missing, and the mark that it created the database by itself, once
export const SETUP_NEEDED_FILE = "setup-needed";
export const AUTO_SETUP_FILE = "auto-setup";

// The sentinel's text while the first read of the history is still running: "2" on its
// first line (the hook's mark since the read reports its end) and no "done" line yet.
// "1" is an earlier version's mark, whose read ended long ago.
export function autoSetupRunning(text: string): boolean {
  const lines = text.split(/\r?\n/).map((line) => line.trim());
  return lines[0] === "2" && !lines.includes("done");
}

// When that first read ended, in ms since the epoch: the line after "done" (epoch
// seconds), which the hook writes from the version that offers a first card. Null for an
// earlier sentinel, or one that does not read.
export function autoSetupDoneAt(text: string): number | null {
  const lines = text.split(/\r?\n/).map((line) => line.trim());
  const at = lines.indexOf("done");
  const seconds = at < 0 ? NaN : Number(lines[at + 1] ?? "");
  return /^\d+$/.test(lines[at + 1] ?? "") && seconds > 0 ? seconds * 1000 : null;
}

// The missing tools the hook named, null for anything else than its own two words
export function parseSetupNeeded(text: string): string[] | null {
  const line = text.trim();
  return /^(jq|sqlite3|jq sqlite3)$/.test(line) ? line.split(" ") : null;
}

type StateEnv = { configDir?: string; home?: string; userProfile?: string };

// A file in that folder, null when nothing names it
export function statePath(env: StateEnv, name: string): string | null {
  const nonEmpty = (v: string | undefined) =>
    v !== undefined && v !== "" ? v : undefined;
  const config = nonEmpty(env.configDir);
  if (config !== undefined) return `${config}/claude-carbon/${name}`;
  const home = nonEmpty(env.home) ?? nonEmpty(env.userProfile);
  if (home !== undefined) return `${home}/.claude/claude-carbon/${name}`;
  return null;
}

export function updateFlagPath(env: StateEnv): string | null {
  return statePath(env, UPDATE_FILE);
}

export function updateFlagPaths(env: StateEnv): string[] {
  return [UPDATE_FILE, CLONE_UPDATE_FILE]
    .map((name) => statePath(env, name))
    .filter((p): p is string => p !== null);
}

const SEMVER = /^(\d+)\.(\d+)\.(\d+)$/;
function isNewer(a: string, b: string): boolean {
  const x = SEMVER.exec(a);
  const y = SEMVER.exec(b);
  if (x === null || y === null) return false;
  for (let i = 1; i <= 3; i++) {
    const d = Number(x[i]) - Number(y[i]);
    if (d !== 0) return d > 0;
  }
  return false;
}

// The released version this install lacks, or null. Compared with the running plugin's
// own version, not the flag's, so an update applied since the last check says nothing;
// a flag older than a week is ignored, as the status line ignores its own.
export function newerRelease(
  flagText: string,
  ownVersion: string | null,
  nowMs: number,
): string | null {
  if (ownVersion === null) return null;
  let flag: unknown;
  try {
    flag = JSON.parse(flagText);
  } catch {
    return null;
  }
  if (typeof flag !== "object" || flag === null) return null;
  const { remote, checked_at } = flag as { remote?: unknown; checked_at?: unknown };
  if (typeof remote !== "string" || typeof checked_at !== "number") return null;
  if (nowMs - checked_at * 1000 > 7 * 86400 * 1000) return null;
  return isNewer(remote, ownVersion) ? remote : null;
}

// The newest release any of the flags names above this copy's version
export function newestRelease(
  flagTexts: readonly string[],
  ownVersion: string | null,
  nowMs: number,
): string | null {
  let newest: string | null = null;
  for (const text of flagTexts) {
    const found = newerRelease(text, ownVersion, nowMs);
    if (found !== null && (newest === null || isNewer(found, newest))) newest = found;
  }
  return newest;
}

export const CARD_NUDGE_UNTIL_DAY = 10;
const CARD_NUDGE_MIN_DAYS = 7;
// After an install that read its history by itself: the first card is offered for this
// many days, over the last 30 days, where the calendar's own nudge is not showing.
export const FIRST_CARD_DAYS = 10;
const FIRST_CARD_SPAN_DAYS = 30;

// The status line's monthly nudge: from the 1st to the `untilDay`th, unless a card was made
// this month (the stamp), the month just closed and its total, as the card's bar for it
// (in December, the year so far: see cardNudgeOpen).
// Like the card, it reads slices (slicesOf: each session's CO2 where it was emitted) by local
// day and month; a month with CO2 on fewer than 7 days shows nothing, which keeps a
// near-empty card unadvertised.
// In December it is the year so far instead, and it stays the whole month: the card
// covers the calendar year, and that is the month to look back on it. In January, over
// the usual first days, it is the year just ended, which the card then covers by
// default (see cardYear). A last day of 0 (the opt-out) still shows nothing.
export function cardNudgeOpen(nowMs: number, untilDay: number = CARD_NUDGE_UNTIL_DAY): boolean {
  const now = new Date(nowMs);
  if (!(untilDay > 0)) return false;
  return now.getMonth() === 11 || now.getDate() <= untilDay;
}

// The year the card made now covers: the calendar year, and over the first days of
// January the one just ended, as generate-report.sh picks it (a last day of 0 or less
// counts as the 10th there too).
export function cardYear(nowMs: number, untilDay: number = CARD_NUDGE_UNTIL_DAY): number {
  const now = new Date(nowMs);
  const last = untilDay > 0 ? untilDay : CARD_NUDGE_UNTIL_DAY;
  return now.getMonth() === 0 && now.getDate() <= last
    ? now.getFullYear() - 1
    : now.getFullYear();
}

export function cardNudge(
  rows: readonly SessionRow[],
  nowMs: number,
  stamp: string | null,
  untilDay: number = CARD_NUDGE_UNTIL_DAY,
  firstReadMs: number | null = null,
): { month: number; grams: number } | { year: number; grams: number } | { days: number; grams: number } | null {
  const now = new Date(nowMs);
  const pad = (n: number) => String(n).padStart(2, "0");
  if (stamp?.trim() === `${now.getFullYear()}-${pad(now.getMonth() + 1)}`) return null;
  if (!cardNudgeOpen(nowMs, untilDay)) {
    // Outside the calendar's days: the first card of a new install, over the last 30 days
    // as the pane's 30-day view counts them, under the same seven days of CO2
    if (
      !(untilDay > 0) ||
      firstReadMs === null ||
      nowMs < firstReadMs ||
      nowMs - firstReadMs > FIRST_CARD_DAYS * DAY_MS
    )
      return null;
    const from = new Date(
      now.getFullYear(),
      now.getMonth(),
      now.getDate() - (FIRST_CARD_SPAN_DAYS - 1),
    ).getTime();
    const recentDays = new Set<string>();
    let recentGrams = 0;
    for (const row of rows) {
      if (row.at < from || row.at > nowMs) continue;
      if (row.grams > 0) recentDays.add(dayKey(row.at));
      recentGrams += row.grams;
    }
    if (recentDays.size < CARD_NUDGE_MIN_DAYS || !(recentGrams > 0)) return null;
    return { days: FIRST_CARD_SPAN_DAYS, grams: recentGrams };
  }
  if (now.getMonth() === 11 || now.getMonth() === 0) {
    const yearNumber = now.getMonth() === 0 ? now.getFullYear() - 1 : now.getFullYear();
    const year = String(yearNumber);
    const yearDays = new Set<string>();
    let yearGrams = 0;
    for (const row of rows) {
      const day = dayKey(row.at);
      if (day.slice(0, 4) !== year) continue;
      if (row.grams > 0) yearDays.add(day);
      yearGrams += row.grams;
    }
    if (yearDays.size < CARD_NUDGE_MIN_DAYS || !(yearGrams > 0)) return null;
    return { year: yearNumber, grams: yearGrams };
  }
  const closed = new Date(now.getFullYear(), now.getMonth() - 1, 1);
  const key = `${closed.getFullYear()}-${pad(closed.getMonth() + 1)}`;
  const days = new Set<string>();
  let grams = 0;
  for (const row of rows) {
    const day = dayKey(row.at);
    if (day.slice(0, 7) !== key) continue;
    if (row.grams > 0) days.add(day);
    grams += row.grams;
  }
  if (days.size < CARD_NUDGE_MIN_DAYS || !(grams > 0)) return null;
  return { month: closed.getMonth(), grams };
}

// One line per session: id, start in epoch seconds, grams, methodology version, project,
// API-price cost, model, then the tokens by kind (uncached input, cache write, cache
// read, output), tab-separated. Fields an older hook did not write read as the current
// version and as unknown.
// A line that does not read as that is skipped, never guessed.
export function parseHistory(text: string): SessionRow[] {
  const rows: SessionRow[] = [];
  for (const line of text.split(/\r?\n/)) {
    const [id, start, grams, version, project, cost, model, ...counts] =
      line.split("\t");
    if (
      id === undefined ||
      id === "" ||
      start === undefined ||
      grams === undefined
    )
      continue;
    const seconds = Number(start);
    const g = Number(grams);
    if (!Number.isFinite(seconds) || !Number.isFinite(g) || !(g > 0)) continue;
    const v = version === undefined || version === "" ? CURRENT_VERSION : Number(version);
    rows.push({
      id,
      at: seconds * 1000,
      grams: g,
      version: Number.isFinite(v) ? v : CURRENT_VERSION,
      project: project ?? "",
      usd: numberOrNull(cost),
      model: model ?? "",
      tokens: tokenSplitOf(counts),
    });
  }
  return rows.sort((a, b) => a.at - b.at);
}

function tokenSplitOf(fields: string[]): TokenSplit | null {
  if (fields.length < 4) return null;
  const n = fields.slice(0, 4).map((f) => (f === "" ? NaN : Number(f)));
  if (!n.every((v) => Number.isFinite(v) && v >= 0)) return null;
  return { input: n[0] ?? 0, cacheWrite: n[1] ?? 0, cacheRead: n[2] ?? 0, output: n[3] ?? 0 };
}

function numberOrNull(field: string | undefined): number | null {
  return field === undefined || field === "" || !Number.isFinite(Number(field))
    ? null
    : Number(field);
}

// A session's share of one UTC hour, from hours-history.tsv
export type HourRow = {
  // Start of the hour, ms since the epoch
  at: number;
  grams: number;
  usd: number | null;
  tokens: TokenSplit | null;
};

// hours-history.tsv beside the history file
export function hoursPathOf(historyFile: string): string {
  return historyFile.endsWith(HISTORY_FILE)
    ? historyFile.slice(0, -HISTORY_FILE.length) + HOURS_FILE
    : historyFile;
}

// One line per session and hour: id, hour start in epoch seconds, grams, cost, then the
// tokens by kind. A line that does not read as that is skipped, never guessed.
export function parseHours(text: string): Map<string, HourRow[]> {
  const out = new Map<string, HourRow[]>();
  for (const line of text.split(/\r?\n/)) {
    const [id, start, grams, cost, ...counts] = line.split("\t");
    if (id === undefined || id === "" || start === undefined || grams === undefined) continue;
    const seconds = Number(start);
    const g = Number(grams);
    if (!Number.isFinite(seconds) || !Number.isFinite(g) || g < 0) continue;
    const list = out.get(id) ?? [];
    list.push({ at: seconds * 1000, grams: g, usd: numberOrNull(cost), tokens: tokenSplitOf(counts) });
    out.set(id, list);
  }
  return out;
}

// The sessions as slices: a session dated by the hour is spread over its hours, which give
// only the shape, scaled to its own line (grams by grams, cost by cost, each kind of token
// by itself), so the slices always add up to the session as the reports count it, even when
// the two files were written a turn apart. A session without hours is one slice at its
// start. Sorted by time; each slice keeps its session's id, project and model.
export function slicesOf(
  rows: readonly SessionRow[],
  hours: ReadonlyMap<string, readonly HourRow[]> | null | undefined,
): SessionRow[] {
  const out: SessionRow[] = [];
  for (const r of rows) {
    const hs = hours?.get(r.id);
    const g = hs?.reduce((s, h) => s + h.grams, 0) ?? 0;
    if (hs === undefined || hs.length === 0 || !(g > 0)) {
      out.push(r);
      continue;
    }
    const u = hs.reduce((s, h) => s + (h.usd ?? 0), 0);
    const tk = KIND_KEYS.map((k) => hs.reduce((s, h) => s + (h.tokens?.[k] ?? 0), 0));
    const whole = hs.every((h) => h.tokens !== null);
    for (const h of hs) {
      const share = h.grams / g;
      out.push({
        ...r,
        at: h.at,
        grams: r.grams * share,
        usd: r.usd === null ? null : r.usd * (u > 0 ? (h.usd ?? 0) / u : share),
        tokens:
          r.tokens === null || !whole
            ? r.tokens === null
              ? null
              : scaleTokens(r.tokens, share)
            : {
                input: r.tokens.input * ratio(h.tokens!.input, tk[0] ?? 0, share),
                cacheWrite: r.tokens.cacheWrite * ratio(h.tokens!.cacheWrite, tk[1] ?? 0, share),
                cacheRead: r.tokens.cacheRead * ratio(h.tokens!.cacheRead, tk[2] ?? 0, share),
                output: r.tokens.output * ratio(h.tokens!.output, tk[3] ?? 0, share),
              },
      });
    }
  }
  return out.sort((a, b) => a.at - b.at);
}

const KIND_KEYS = ["input", "cacheWrite", "cacheRead", "output"] as const;

function ratio(part: number, whole: number, fallback: number): number {
  return whole > 0 ? part / whole : fallback;
}

function scaleTokens(t: TokenSplit, share: number): TokenSplit {
  return {
    input: t.input * share,
    cacheWrite: t.cacheWrite * share,
    cacheRead: t.cacheRead * share,
    output: t.output * share,
  };
}

// The running session's hours: those the file has (written at its last Stop hook), and what
// it counted since, at now. The file's hours are scaled to the session's line in the file. A
// live total below it (a counter that started over, after a /resume) adds nothing: the
// file's hours stay as they are, and the caller keeps the file's total for the session.
// undefined when the file has no hours for it: it stays one slice at its start.
export function liveHours(
  fileRow: SessionRow | undefined,
  fileHours: readonly HourRow[] | undefined,
  live: { grams: number; usd: number | null; tokens: TokenSplit | null },
  now: number,
): HourRow[] | undefined {
  if (fileRow === undefined || fileHours === undefined || fileHours.length === 0) return undefined;
  const shaped = slicesOf([fileRow], new Map([[fileRow.id, fileHours]]));
  const base = fileRow.grams;
  if (!(base > 0)) return undefined;
  if (live.grams <= base)
    return shaped.map((s) => ({ at: s.at, grams: s.grams, usd: s.usd, tokens: s.tokens }));
  const rest: HourRow = {
    at: now,
    grams: live.grams - base,
    usd: live.usd === null ? null : Math.max(live.usd - (fileRow.usd ?? 0), 0),
    tokens:
      live.tokens === null
        ? null
        : {
            input: Math.max(live.tokens.input - (fileRow.tokens?.input ?? 0), 0),
            cacheWrite: Math.max(live.tokens.cacheWrite - (fileRow.tokens?.cacheWrite ?? 0), 0),
            cacheRead: Math.max(live.tokens.cacheRead - (fileRow.tokens?.cacheRead ?? 0), 0),
            output: Math.max(live.tokens.output - (fileRow.tokens?.output ?? 0), 0),
          },
  };
  return [
    ...shaped.map((s) => ({ at: s.at, grams: s.grams, usd: s.usd, tokens: s.tokens })),
    rest,
  ];
}

// The past sessions: the one running now is in the file with a partial total, and the
// pane shows it from its live total instead.
export function pastSessions(
  rows: readonly SessionRow[],
  currentId: string | null,
) {
  return currentId === null
    ? [...rows]
    : rows.filter((r) => r.id !== currentId);
}

// The median the molecule's colour is measured against: all past sessions, as the
// reports and the published figures count them, or null with too few of them.
export function sessionMedian(past: readonly SessionRow[]): number | null {
  if (past.length < MIN_SESSIONS) return null;
  const m = median(past.map((r) => r.grams));
  return m > 0 ? m : null;
}

// What the colours are measured against: the person's own median once there is one, the
// starting reference before, so the molecule has a colour from the first answer.
export function colourMedian(past: readonly SessionRow[]): number {
  return sessionMedian(past) ?? START_MEDIAN_GRAMS;
}

// Where /carbon-panel shows: the band above a terminal's prompt when it was typed there,
// the side pane otherwise. A session run in a terminal and driven from the desktop app
// or a phone (Remote Control, origin "bridge") opens the pane where it was asked for.
export function panelSite(
  surfaces: readonly string[],
  originKind: string,
): "band" | "pane" {
  return surfaces.includes("terminal") && originKind !== "bridge" ? "band" : "pane";
}

// A folder's name from a path, as the hooks' basename gives it
export function folderName(path: string): string {
  const parts = path.split(/[\\/]/).filter((p) => p !== "");
  return parts.at(-1) ?? "";
}

export type ProjectTotal = { project: string; grams: number; share: number };
export type PeriodTotal = {
  grams: number;
  sessions: number;
  // The API-price cost of the sessions that carry one, null when none does
  usd: number | null;
  // Heaviest first
  projects: ProjectTotal[];
};

export type Bar = {
  // Start of the period, ms since the epoch, local time
  start: number;
  grams: number;
  sessions: number;
};

// Days, weeks and months are built from the date's parts, never by moving an hour:
// where midnight is skipped for summer time, the period still starts at its first
// instant.
function dayStart(ms: number): number {
  const d = new Date(ms);
  return new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
}

// Monday 00:00, local time
function weekStart(ms: number): number {
  const d = new Date(ms);
  const offset = (d.getDay() + 6) % 7;
  return new Date(d.getFullYear(), d.getMonth(), d.getDate() - offset).getTime();
}

function monthStart(ms: number): number {
  const d = new Date(ms);
  return new Date(d.getFullYear(), d.getMonth(), 1).getTime();
}

function startOf(step: Step, ms: number): number {
  return step === "day" ? dayStart(ms) : step === "week" ? weekStart(ms) : monthStart(ms);
}

function nextPeriod(start: number, step: Step): number {
  const d = new Date(start);
  return step === "day"
    ? new Date(d.getFullYear(), d.getMonth(), d.getDate() + 1).getTime()
    : step === "week"
      ? new Date(d.getFullYear(), d.getMonth(), d.getDate() + 7).getTime()
      : new Date(d.getFullYear(), d.getMonth() + 1, 1).getTime();
}

// "2026-05-01" for a time, local
export function dayKey(ms: number): string {
  const d = new Date(ms);
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

function dayOf(key: string): number {
  const [y, m, d] = key.split("-").map(Number);
  return new Date(y ?? 1970, (m ?? 1) - 1, d ?? 1).getTime();
}

// A date the person typed, "01/05/2026" (day first) or "2026-05-01", as a day key; null
// when it does not read as a real date.
export function parseDay(text: string): string | null {
  const s = text.trim();
  const dmy = /^(\d{1,2})[/.-](\d{1,2})[/.-](\d{4})$/.exec(s);
  const ymd = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(s);
  const [y, m, d] = dmy
    ? [Number(dmy[3]), Number(dmy[2]), Number(dmy[1])]
    : ymd
      ? [Number(ymd[1]), Number(ymd[2]), Number(ymd[3])]
      : [NaN, NaN, NaN];
  if (!Number.isFinite(y) || !Number.isFinite(m) || !Number.isFinite(d)) return null;
  const date = new Date(y, m - 1, d);
  if (date.getFullYear() !== y || date.getMonth() !== m - 1 || date.getDate() !== d)
    return null;
  return dayKey(date.getTime());
}

export type Window = { start: number; end: number; step: Step };

// The period a view covers and its stripe: a day for up to 45 days, a week for up to
// 400, a month beyond. The presets end now; the whole history starts at the first
// session's period; a custom range covers its days whole, up to now, from its first day
// exactly (its first stripe, a week or a month, is then partial).
export function windowOf(
  view: View,
  rows: readonly SessionRow[],
  now: number,
): Window {
  const stepFor = (span: number): Step =>
    span <= 45 * DAY_MS ? "day" : span <= 400 * DAY_MS ? "week" : "month";
  if (view.range === "custom" && view.from !== undefined && view.to !== undefined) {
    const from = dayOf(view.from);
    const end = Math.min(now, nextPeriod(dayOf(view.to), "day") - 1);
    return { start: from, end, step: stepFor(end - from) };
  }
  if (view.range === "all" || view.range === "custom") {
    const first = rows[0]?.at ?? now;
    const step = stepFor(now - first);
    return { start: startOf(step, first), end: now, step };
  }
  const days = RANGE_DAYS[view.range];
  const step: Step = days <= 45 ? "day" : "week";
  // The current day or week is the last of `days` days, as a calendar reads it. A
  // history younger than the range starts the stripes at its first session: before it
  // there is no data, not a pause.
  const first = rows[0]?.at;
  // Back by calendar days, not by 24-hour spans: a change of clock in between moves
  // neither the first day nor the count of stripes.
  const today = new Date(now);
  const from = startOf(
    step,
    new Date(today.getFullYear(), today.getMonth(), today.getDate() - (days - 1)).getTime(),
  );
  return {
    start: first === undefined ? from : Math.max(from, startOf(step, first)),
    end: now,
    step,
  };
}

// CO2, cost and projects from the slices (each session's CO2 where it was emitted), the
// session count from the sessions themselves (each counted once, where it began).
function sumOf(slices: readonly SessionRow[], sessions: number): PeriodTotal {
  const grams = slices.reduce((s, r) => s + r.grams, 0);
  const priced = slices.filter((r) => r.usd !== null);
  const usd = priced.length > 0 ? priced.reduce((s, r) => s + (r.usd ?? 0), 0) : null;
  const byProject = new Map<string, number>();
  for (const r of slices)
    byProject.set(r.project, (byProject.get(r.project) ?? 0) + r.grams);
  const projects = [...byProject.entries()]
    .map(([project, g]) => ({ project, grams: g, share: grams > 0 ? g / grams : 0 }))
    .sort((a, b) => b.grams - a.grams);
  return { grams, sessions, usd, projects };
}

// What the stripes cover, summed, as the reports sum it. With slices (slicesOf), the CO2
// goes by when it was emitted; without, each session counts at its start.
export function periodTotal(
  rows: readonly SessionRow[],
  w: Window,
  slices: readonly SessionRow[] = rows,
): PeriodTotal {
  const inW = (r: SessionRow) => r.at >= w.start && r.at <= w.end;
  return sumOf(slices.filter(inW), rows.filter(inW).length);
}

// The same length of time just before, for the comparison; null for the whole history.
export function previousTotal(
  rows: readonly SessionRow[],
  w: Window,
  view: View,
  slices: readonly SessionRow[] = rows,
): PeriodTotal | null {
  if (view.range === "all") return null;
  const before = w.start - (w.end - w.start);
  const inB = (r: SessionRow) => r.at >= before && r.at < w.start;
  return sumOf(slices.filter(inB), rows.filter(inB).length);
}

// One stripe per period of the window, empty ones included (0 g): a quiet day or week
// shows as a gap, and the stripes always run from the window's start to its end. Grams
// from the slices, sessions where they began.
export function bars(
  rows: readonly SessionRow[],
  w: Window,
  slices: readonly SessionRow[] = rows,
): Bar[] {
  const totals = new Map<number, Bar>();
  const barAt = (at: number) => {
    const start = startOf(w.step, at);
    const bar = totals.get(start) ?? { start, grams: 0, sessions: 0 };
    totals.set(start, bar);
    return bar;
  };
  for (const r of slices) {
    if (r.at < w.start || r.at > w.end) continue;
    barAt(r.at).grams += r.grams;
  }
  for (const r of rows) {
    if (r.at < w.start || r.at > w.end) continue;
    barAt(r.at).sessions += 1;
  }
  const out: Bar[] = [];
  const last = startOf(w.step, w.end);
  for (let s = startOf(w.step, w.start); s <= last; s = nextPeriod(s, w.step))
    out.push(totals.get(s) ?? { start: s, grams: 0, sessions: 0 });
  return out;
}

// The median the stripes' colours are measured against: over the periods that have
// sessions, or null with too few of them.
export function barMedian(list: readonly Bar[]): number | null {
  const full = list.filter((b) => b.grams > 0).map((b) => b.grams);
  if (full.length < MIN_STRIPES) return null;
  const m = median(full);
  return m > 0 ? m : null;
}
