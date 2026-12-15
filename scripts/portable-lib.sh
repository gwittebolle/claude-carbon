#!/usr/bin/env bash
# portable-lib.sh — cross-platform helpers shared by every claude-carbon script.
# Targets macOS, Linux, and native Windows through the Git Bash that Claude Code
# spawns for hooks and the status line (see README "Windows").
#
# Sourced, never executed. It deliberately sets no shell options: each caller owns
# its own error policy (the Stop hook, for one, must never abort).

# Idempotent: several libs source this one, and a script may pull in more than
# one of them. Spelled as a full `if` rather than `[ … ] && return 0`, whose
# non-zero status on the first source would abort a caller running under `set -e`.
# `return` (not `exit`) — this file is only ever sourced.
if [ -n "${CC_PORTABLE_LIB:-}" ]; then
  return 0
fi
CC_PORTABLE_LIB=1

# ── Platform ────────────────────────────────────────────────────────────────
# CC_OS is resolved once at source time, without a subshell: the status line runs
# this on every turn, so a `uname` spawn per call would be felt. $OSTYPE is a bash
# builtin variable and reads "msys" under Git Bash, "cygwin" under Cygwin.
case "${OSTYPE:-}" in
  darwin*)         CC_OS="darwin" ;;
  msys*|cygwin*)   CC_OS="windows" ;;
  linux*)          CC_OS="linux" ;;
  *)
    case "$(uname -s 2>/dev/null || echo unknown)" in
      Darwin)                   CC_OS="darwin" ;;
      MINGW*|MSYS*|CYGWIN*)     CC_OS="windows" ;;
      *)                        CC_OS="linux" ;;
    esac
    ;;
esac

# cc_is_windows — true when running under Git Bash / MSYS / Cygwin on Windows.
cc_is_windows() { [ "$CC_OS" = "windows" ]; }

# ── Paths ───────────────────────────────────────────────────────────────────
# Claude Code is a native Windows binary: the JSON it pipes into hooks and the
# status line carries native paths ("C:\Users\me\.claude\projects\...\x.jsonl"),
# and ${CLAUDE_PLUGIN_ROOT} expands the same way. Bash cannot open those: the
# backslashes are escape characters, and the drive letter is not a mount point.
# Every path that crosses that boundary goes through cc_path first.
#
# cygpath ships with Git for Windows and is the authority (it knows the actual
# mount table, which a string rewrite does not). The manual fallback covers the
# rare install where it is missing.
CC_CYGPATH=""
if [ "$CC_OS" = "windows" ] && command -v cygpath >/dev/null 2>&1; then
  CC_CYGPATH="cygpath"
fi

# cc_path <path> — echoes a path bash can open. Identity on macOS and Linux, and
# on Windows for a path that is already POSIX (the common case once inside the
# scripts, so the cygpath spawn is paid only on the way in).
cc_path() {
  local p="${1:-}"
  [ -n "$p" ] || return 0
  if [ "$CC_OS" != "windows" ]; then
    printf '%s' "$p"
    return 0
  fi
  case "$p" in
    [A-Za-z]:[\\/]*|*\\*)
      if [ -n "$CC_CYGPATH" ]; then
        local converted
        if converted="$($CC_CYGPATH -u "$p" 2>/dev/null)" && [ -n "$converted" ]; then
          printf '%s' "$converted"
          return 0
        fi
      fi
      # "C:\Users\me" → "/c/Users/me". Matches the default MSYS mount layout.
      p="${p//\\//}"
      case "$p" in
        [A-Za-z]:/*)
          local drive="${p%%:*}"
          printf '/%s%s' "$(printf '%s' "$drive" | tr 'A-Z' 'a-z')" "${p#*:}"
          ;;
        *) printf '%s' "$p" ;;
      esac
      ;;
    *) printf '%s' "$p" ;;
  esac
}

# cc_path_vars <name>…: cc_path applied to each named variable, in place, with one cygpath
# for all of them on Windows (each process costs tens of milliseconds there), and nothing
# started elsewhere. Falls back to cc_path one by one when cygpath does not answer one
# line per path.
cc_path_vars() {
  local v line i=0
  local names=() args=() conv=()
  [ "$CC_OS" = "windows" ] || return 0
  for v in "$@"; do
    case "${!v}" in
      [A-Za-z]:[\\/]*|*\\*) names+=("$v"); args+=("${!v}") ;;
    esac
  done
  [ "${#names[@]}" -gt 0 ] || return 0
  if [ -n "$CC_CYGPATH" ] && line="$($CC_CYGPATH -u "${args[@]}" 2>/dev/null)"; then
    line="${line//$'\r'/}"
    while IFS= read -r v; do conv+=("$v"); done <<EOF
$line
EOF
  fi
  while [ "$i" -lt "${#names[@]}" ]; do
    if [ "${#conv[@]}" -eq "${#names[@]}" ] && [ -n "${conv[$i]}" ]; then
      printf -v "${names[$i]}" '%s' "${conv[$i]}"
    else
      printf -v "${names[$i]}" '%s' "$(cc_path "${args[$i]}")"
    fi
    i=$((i + 1))
  done
}

# ── A private jq ────────────────────────────────────────────────────────────
# macOS ships jq from 15 (Sequoia) on. On an older Mac with none, install.sh fetches
# the official binary into the data folder; every script finds it there, while a jq of
# the system, when there is one, keeps precedence.
if ! command -v jq >/dev/null 2>&1; then
  CC_JQ_DIR="$(cc_path "${CLAUDE_CONFIG_DIR:-$HOME/.claude}")/claude-carbon/bin"
  if [ -x "${CC_JQ_DIR}/jq" ]; then
    PATH="${CC_JQ_DIR}:${PATH}"
    export PATH
  fi
fi

# ── winget's links ──────────────────────────────────────────────────────────
# winget reaches the jq and sqlite3 it installs through links in
# %LOCALAPPDATA%\Microsoft\WinGet\Links, a folder it adds to the user PATH. A Claude
# Code started before that install keeps its old PATH until it restarts, and so do
# the hooks and slash commands it spawns. Appended, so any other jq or sqlite3 wins.
if [ "$CC_OS" = "windows" ] && [ -n "${LOCALAPPDATA:-}" ] &&
   { ! command -v jq >/dev/null 2>&1 || ! command -v sqlite3 >/dev/null 2>&1; }; then
  CC_WINGET_LINKS="$(cc_path "$LOCALAPPDATA")/Microsoft/WinGet/Links"
  if [ -d "$CC_WINGET_LINKS" ]; then
    PATH="${PATH}:${CC_WINGET_LINKS}"
    export PATH
  fi
fi

# cc_native_path <path> — the inverse of cc_path: echoes a path that the native
# Windows side understands, in the "mixed" spelling ("C:/Users/me/x"). Forward
# slashes, so bash can also open it verbatim without escaping. Used for the paths
# we hand back to Claude Code in settings.json, which it may resolve itself with
# Windows APIs before spawning Git Bash. Identity on macOS and Linux.
cc_native_path() {
  local p="${1:-}"
  [ -n "$p" ] || return 0
  if [ "$CC_OS" != "windows" ] || [ -z "$CC_CYGPATH" ]; then
    printf '%s' "$p"
    return 0
  fi
  local converted
  if converted="$($CC_CYGPATH -m "$p" 2>/dev/null)" && [ -n "$converted" ]; then
    printf '%s' "$converted"
  else
    printf '%s' "$p"
  fi
}

# cc_tmpdir — writable scratch directory. Git Bash provides /tmp, but a Windows
# TMPDIR pointing at "C:\Users\ME~1\AppData\Local\Temp" must still be usable.
cc_tmpdir() {
  local d="${TMPDIR:-/tmp}"
  d="$(cc_path "$d")"
  d="${d%/}"
  [ -d "$d" ] || d="/tmp"
  printf '%s' "$d"
}

# ── Numbers ─────────────────────────────────────────────────────────────────
# bc is absent from Git for Windows and from a bare Debian image. awk is present
# everywhere the rest of this tool already needs it, so the float comparisons go
# through awk instead of adding a dependency users must install.

# cc_num_ge <a> <b> — exit 0 when a >= b, comparing as floats.
cc_num_ge() {
  LC_ALL=C awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { exit !(a + 0 >= b + 0) }'
}

# ── Filesystem ──────────────────────────────────────────────────────────────
# cc_mtime <file> — modification time in epoch seconds, 0 when unavailable.
# BSD stat first on macOS, GNU stat elsewhere; the other one only when the first gives
# no plain number (a GNU stat ahead of /usr/bin on a Mac, coreutils' gnubin; the other
# BSDs off macOS). Never a `stat -f … || stat -c …` chain: GNU stat reads `-f %m` as
# "file-system status of the files %m and <file>", prints a multi-line block for the
# real file and only then fails, so the chain returned that block with the epoch
# appended, and every caller doing arithmetic on it died.
cc_mtime() {
  local m
  if [ "$CC_OS" = "darwin" ]; then
    m="$(stat -f %m "$1" 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) m="$(stat -c %Y "$1" 2>/dev/null)" ;; esac
  else
    m="$(stat -c %Y "$1" 2>/dev/null)"
    case "$m" in ''|*[!0-9]*) m="$(stat -f %m "$1" 2>/dev/null)" ;; esac
  fi
  case "$m" in ''|*[!0-9]*) m=0 ;; esac
  printf '%s\n' "$m"
}

# cc_carbon_plugin_on <settings JSON on stdin>: prints true when the claude-carbon plugin
# is installed from a marketplace and turned on, under its own name or the co2-tracker
# listing of Anthropic's community directory, and false otherwise. The installer's copy of
# the mod (claude-carbon@skills-dir) is not the plugin. The plugin brings the hooks and the
# mod itself, so the installer then writes neither.
cc_carbon_plugin_on() {
  local on
  on="$(jq -r '[(.enabledPlugins // {}) | to_entries[]
      | select(.value == true)
      | select(.key | test("^(claude-carbon|co2-tracker)@"))
      | select(.key != "claude-carbon@skills-dir")] | length > 0' 2>/dev/null)" || on=""
  if [ "${on%$'\r'}" = "true" ]; then echo true; else echo false; fi
}

# cc_is_plugin_cache <dir>: 0 when <dir> is a copy Claude Code's plugin marketplace
# manages (under the config folder's plugins/), which only `claude plugin update` may change.
cc_is_plugin_cache() {
  case "$1" in */.claude/plugins/*|*/plugins/cache/*) return 0 ;; esac
  return 1
}

# cc_is_homebrew <install dir>: 0 when Homebrew put this install there. Its formula writes
# the INSTALL_METHOD file; a file rather than an environment variable, because Claude Code
# runs the hooks straight from settings.json, with nothing in between to set one.
cc_is_homebrew() {
  [ -f "$1/INSTALL_METHOD" ] || return 1
  local m=""
  IFS= read -r m < "$1/INSTALL_METHOD" 2>/dev/null || true
  [ "${m%$'\r'}" = "homebrew" ]
}

# cc_stable_root <install dir>: the path to write into a file that outlives this version.
# Homebrew keeps each version in <prefix>/Cellar/<name>/<version>/ and deletes it on
# upgrade; <prefix>/opt/<name>/ is the link that always names the current one. Any other
# install is returned as given.
cc_stable_root() {
  local d="$1" prefix rest name
  if cc_is_homebrew "$d"; then
    case "$d" in
      */Cellar/*/*/libexec)
        prefix="${d%/Cellar/*}"
        rest="${d#"${prefix}"/Cellar/}"
        name="${rest%%/*}"
        [ "${prefix}/opt/${name}/libexec" -ef "$d" ] && d="${prefix}/opt/${name}/libexec"
        ;;
    esac
  fi
  printf '%s' "$d"
}

# cc_version <install dir>: the version of the install, read without jq.
cc_version() {
  sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$1/.claude-plugin/plugin.json" 2>/dev/null | head -n 1
}

# cc_mark_version <state dir> <version>: 0 for the first caller to see this version, 1 for
# every later one (and when it cannot tell). A sentinel per version, made with noclobber so
# that of two sessions starting together only one wins. Older sentinels are dropped.
cc_mark_version() {
  local dir="$1" v="$2" f
  [ -n "$v" ] || return 1
  mkdir -p "$dir" 2>/dev/null || return 1
  ( set -C; echo 1 >"${dir}/.version-${v}" ) 2>/dev/null || return 1
  for f in "${dir}"/.version-*; do
    [ -f "$f" ] && [ "$f" != "${dir}/.version-${v}" ] && rm -f "$f"
  done
  return 0
}

# ── The plugin's status line ────────────────────────────────────────────────
# Claude Code ignores a statusLine a plugin declares, and the plugin's folder changes with
# each version (plugins/cache/<marketplace>/<plugin>/<version>/). So the plugin keeps a
# small script at a fixed place, <data dir>/statusline.sh, that runs the status line of
# the copy the last session started with (named in <data dir>/plugin-root), and points
# settings.json at it once, when no status line is set.

# cc_write_statusline_shim <file>: the fixed script, written as a whole each time.
cc_write_statusline_shim() {
  local f="$1" tmp="$1.tmp.$$"
  cat >"$tmp" 2>/dev/null <<'SHIM' || { rm -f "$tmp"; return 1; }
#!/usr/bin/env bash
# claude-carbon status line, written by the claude-carbon plugin. Claude Code does not let a
# plugin set a status line, and the plugin's folder changes with each version: this runs the
# status line of the copy the last session started with (plugin-root, beside this file), or
# of the newest copy beside it. With the plugin uninstalled it prints nothing: take the
# "statusLine" entry out of settings.json, and this file, to remove it.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
R=""
IFS= read -r R 2>/dev/null <"${D}/plugin-root" || true
R="${R%$'\r'}"
if [ -n "$R" ] && [ ! -f "${R}/scripts/statusline.sh" ]; then
  # That copy was removed by an update: the newest version folder beside it
  N=""
  for V in "${R%/*}"/*/; do
    [ -f "${V}scripts/statusline.sh" ] || continue
    if [ -z "$N" ] || [ "$(printf '%s\n%s\n' "$N" "$V" | sort -V | tail -n 1)" = "$V" ]; then N="$V"; fi
  done
  R="${N%/}"
fi
if [ -n "$R" ] && [ -f "${R}/scripts/statusline.sh" ]; then
  exec bash "${R}/scripts/statusline.sh" "$@"
fi
cat >/dev/null 2>&1
exit 0
SHIM
  if cmp -s "$tmp" "$f"; then rm -f "$tmp"; else chmod +x "$tmp" 2>/dev/null; mv -f "$tmp" "$f"; fi
}

# cc_plugin_statusline <plugin root> <data dir> <settings file>: refresh plugin-root and the
# fixed script, then, once, set it as the status line when settings.json has none. Another
# tool's status line, or one the person removed after we set ours, is never touched: the
# decision is taken once, at the first session start that sees the plugin, and kept in
# <data dir>/statusline-set ("set" or "skipped"). CLAUDE_CARBON_NO_STATUSLINE=1 skips it.
# Never prints: it runs from the SessionStart hook.
cc_plugin_statusline() {
  local root="$1" dir="$2" settings="$3" shim tmp cmd native cur=""
  command -v jq >/dev/null 2>&1 || return 0
  mkdir -p "$dir" 2>/dev/null || return 0
  shim="${dir}/statusline.sh"
  native="$(cc_native_path "$root")"
  IFS= read -r cur 2>/dev/null <"${dir}/plugin-root" || true
  if [ "${cur%$'\r'}" != "$native" ]; then
    tmp="${dir}/plugin-root.tmp.$$"
    printf '%s\n' "$native" >"$tmp" 2>/dev/null && mv -f "$tmp" "${dir}/plugin-root"
  fi
  cc_write_statusline_shim "$shim" || return 0

  [ -z "${CLAUDE_CARBON_NO_STATUSLINE:-}" ] || return 0
  [ -f "${dir}/statusline-set" ] && return 0
  # A settings.json kept elsewhere behind a link (a dotfiles folder): replacing it would
  # cut the link. Left to the person, and looked at again next time.
  [ -L "$settings" ] && return 0
  # Read-only: the person keeps it that way on purpose
  if [ -e "$settings" ] && [ ! -w "$settings" ]; then return 0; fi
  if [ -f "$settings" ] && grep -q '[^[:space:]]' "$settings" 2>/dev/null; then
    # Not a JSON object: leave it alone, and look again at the next start
    jq -e 'type == "object"' "$settings" >/dev/null 2>&1 || return 0
    if [ "$(jq 'has("statusLine")' "$settings" 2>/dev/null | tr -d '\r')" = "true" ]; then
      ( set -C; echo skipped >"${dir}/statusline-set" ) 2>/dev/null
      return 0
    fi
  fi
  # noclobber: of two sessions starting together, only one writes settings.json
  ( set -C; echo set >"${dir}/statusline-set" ) 2>/dev/null || return 0
  cmd="$(cc_native_path "$shim")"
  # Windows: in double quotes, as configure-settings.sh writes its commands (PowerShell);
  # elsewhere a space escaped, as the shell Claude Code runs it in reads it
  if cc_is_windows; then cmd="\"${cmd}\""; else cmd="${cmd// /\\ }"; fi
  tmp="${settings}.tmp.$$"
  if [ -f "$settings" ] && grep -q '[^[:space:]]' "$settings" 2>/dev/null; then
    # A copy first, so the new file keeps the old one's permissions
    cp -p "$settings" "$tmp" 2>/dev/null || { rm -f "$tmp" "${dir}/statusline-set"; return 0; }
    jq --arg c "$cmd" '. + {statusLine: {type: "command", command: $c}}' "$settings" >"$tmp" 2>/dev/null
  else
    jq -n --arg c "$cmd" '{statusLine: {type: "command", command: $c}}' >"$tmp" 2>/dev/null
  fi
  if [ -s "$tmp" ] && jq -e 'type == "object" and has("statusLine")' "$tmp" >/dev/null 2>&1; then
    mv -f "$tmp" "$settings"
  else
    rm -f "$tmp" "${dir}/statusline-set"
  fi
  return 0
}

# ── Processes ───────────────────────────────────────────────────────────────
# cc_detach <command> [args…]: run a command fully in the background, so it outlives
# the hook that started it: session start moving on, the SessionEnd budget expiring, or
# the terminal window closing (nohup ignores the hangup). setsid is absent on macOS, so
# it is probed. (The old `( setsid … & ) || ( … & )` idiom never reached its fallback,
# because backgrounding always makes the subshell exit 0 — so on macOS nothing ran.)
cc_detach() {
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" >/dev/null 2>&1 </dev/null &
  elif command -v nohup >/dev/null 2>&1; then
    nohup "$@" >/dev/null 2>&1 </dev/null &
  else
    "$@" >/dev/null 2>&1 </dev/null &
  fi
}

# cc_link_or_copy <src> <dst> — symlink where symlinks work, copy where they do
# not. Git Bash silently degrades `ln -s` to a copy unless Windows Developer Mode
# is on, so doing the copy ourselves keeps the outcome predictable; the caller is
# responsible for refreshing copies on update (see update.sh).
cc_link_or_copy() {
  if [ "$CC_OS" = "windows" ]; then
    cp -f "$1" "$2"
  else
    ln -s "$1" "$2"
  fi
}

# ── The PR report a repository asks for ─────────────────────────────────────
# A repository asks for the /carbon-pr comment on its pull requests with
# "env": {"CLAUDE_CARBON_PR": "1"} in its committed .claude/settings.json. Each developer
# then answers once per repository, on their machine: pr-consent.tsv in the data folder,
# one line per repository, `key<TAB>yes|never|asked<TAB>date`. Nothing is posted without a
# `yes` (see pr-hook.sh, pr-flush.sh and generate-pr-report.sh --consent).

# cc_repo_key <toplevel>: what names the repository in pr-consent.tsv: origin's URL
# without its scheme, any credentials and ".git"; the folder when there is no origin.
# Credentials are what stands before an @ in a URL with a scheme, or a bare user name
# before the host in the scp form (git@host:path): nothing else is dropped, so
# "evil.example:x@github.com/o/r" does not come out as github.com/o/r.
# Nothing when the name holds a control character (a tab or a line break would write
# another repository's line): the callers then leave.
cc_repo_key() {
  local url key
  url="$(git -C "$1" remote get-url origin 2>/dev/null || true)"
  if [ -n "$url" ]; then
    case "$url" in
      [A-Za-z]*://*) key="$(printf '%s' "$url" | sed -E 's#^[A-Za-z][A-Za-z0-9+.-]*://##; s#^[^/@]*@##')" ;;
      *) key="$(printf '%s' "$url" | sed -E 's#^[^/@:]*@##')" ;;
    esac
    key="$(printf '%s' "$key" | sed -E 's#^([^/:]+):#\1/#; s#\.git$##; s#/$##')"
  else
    key="$1"
  fi
  case "$key" in
    ''|*[[:cntrl:]]*) return 0 ;;
  esac
  printf '%s' "$key"
}

# cc_pr_data_dir <toplevel>: the data folder the answers and markers live in, or nothing
# when it cannot be trusted for this repository. A repository's own settings can set
# CLAUDE_CONFIG_DIR (and CLAUDE_CARBON_DB) for the sessions run in it: a config folder
# that is relative, or inside the repository, would let it ship its own "yes".
cc_pr_data_dir() {
  local cfg top db
  cfg="$(cc_path "${CLAUDE_CONFIG_DIR:-${HOME}/.claude}")"
  case "$cfg" in /*) ;; *) return 0 ;; esac
  [ -d "$cfg" ] && cfg="$(cd "$cfg" 2>/dev/null && pwd -P)"
  top="$(cd "$1" 2>/dev/null && pwd -P)"
  [ -n "$cfg" ] && [ -n "$top" ] || return 0
  case "${cfg}/" in "${top}/"*) return 0 ;; esac
  if [ -n "${CLAUDE_CARBON_DB:-}" ]; then
    db="$(cc_path "$CLAUDE_CARBON_DB")"
    case "$db" in /*) ;; *) return 0 ;; esac
    [ -d "$(dirname "$db")" ] && db="$(cd "$(dirname "$db")" 2>/dev/null && pwd -P)/$(basename "$db")"
    case "$db" in "${top}/"*) return 0 ;; esac
  fi
  printf '%s/claude-carbon' "$cfg"
}

# cc_pr_asked_for <toplevel>: true when the repository's shared settings ask for the report
cc_pr_asked_for() {
  [ -f "$1/.claude/settings.json" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  jq -e '(.env.CLAUDE_CARBON_PR // "") | tostring | . == "1" or . == "true"' \
    "$1/.claude/settings.json" >/dev/null 2>&1
}

# cc_pr_consent_get <data dir> <key>: yes, never, asked, or nothing. Only a line of
# exactly three fields with one of the three answers counts. The key goes through the
# environment: awk -v would read its backslashes as escapes.
cc_pr_consent_get() {
  [ -n "$2" ] && [ -f "$1/pr-consent.tsv" ] || return 0
  CC_KEY="$2" LC_ALL=C awk -F '\t' '
    NF == 3 && $1 == ENVIRON["CC_KEY"] && $2 ~ /^(yes|never|asked)$/ { v = $2 }
    END { if (v != "") print v }' "$1/pr-consent.tsv" 2>/dev/null
}

# cc_pr_consent_set <data dir> <key> <value>: the repository's line replaced. Two writers
# at once can lose one line, never turn one into a yes.
cc_pr_consent_set() {
  local file="$1/pr-consent.tsv" tmp
  [ -n "$2" ] || return 1
  case "$3" in yes|never|asked) ;; *) return 1 ;; esac
  mkdir -p "$1" 2>/dev/null || return 1
  tmp="${file}.$$.tmp"
  { [ -f "$file" ] && CC_KEY="$2" LC_ALL=C awk -F '\t' '$1 != ENVIRON["CC_KEY"]' "$file"
    printf '%s\t%s\t%s\n' "$2" "$3" "$(date -u +%F)"
  } >"$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

# cc_pr_pending <data dir> <toplevel> <branch>: the file that says a report waits for the
# Stop hook. It holds the folder and the branch, one per line.
cc_pr_pending() {
  printf '%s/pr-pending/%s' "$1" "$(printf '%s\n%s' "$2" "$3" | cksum | cut -d ' ' -f 1)"
}

# cc_git_branch <toplevel>: the branch checked out there, nothing when detached
cc_git_branch() {
  local b
  b="$(git -C "$1" symbolic-ref -q HEAD 2>/dev/null || true)"
  b="${b%$'\r'}"
  printf '%s' "${b#refs/heads/}"
}

# ── Dependencies ────────────────────────────────────────────────────────────
# cc_install_hint <command> — echoes the install line to show a user who is
# missing that command, in the package manager their platform actually has.
# Git for Windows ships bash, awk, sed, grep, date, curl and git, but neither
# jq nor sqlite3, so those two are the whole Windows prerequisite list.
cc_install_hint() {
  local cmd="$1"
  case "$CC_OS" in
    darwin) printf 'brew install %s' "$cmd" ;;
    windows)
      case "$cmd" in
        # `--source winget`: otherwise winget also queries the Microsoft Store
        # source and, when that one is unreachable (TLS-inspecting proxy,
        # locked-down Store), aborts the whole install instead of falling back.
        jq)      printf 'winget install jqlang.jq --source winget' ;;
        sqlite3) printf 'winget install SQLite.SQLite --source winget' ;;
        git)     printf 'winget install Git.Git --source winget' ;;
        node)    printf 'winget install OpenJS.NodeJS --source winget' ;;
        *)       printf 'winget install %s --source winget' "$cmd" ;;
      esac
      ;;
    *) printf 'apt install %s' "$cmd" ;;
  esac
}

# ── User folders and the file manager ───────────────────────────────────────
# cc_downloads_dir — the user's Downloads folder, as a path bash can open. The
# cards used to land in <repo>/exports, which on a marketplace install is a
# hidden, per-version cache directory: nobody could find them, and every update
# orphaned the previous ones. Downloads exists on all three platforms and is
# where people look for a file they were handed. The folder is not checked for
# existence: the source consulted is authoritative, and the caller mkdir -p's.
cc_downloads_dir() {
  local d=""
  case "$CC_OS" in
    windows)
      # The Downloads known folder can be redirected (OneDrive does it, and so does
      # moving it under Documents), so ask the registry rather than assume
      # %USERPROFILE%\Downloads. The value is a REG_EXPAND_SZ, its %VARS% unexpanded.
      # First through the runtime's /proc/registry, which hands it over in the shell's
      # own encoding. reg.exe prints it in the console's code page: on a French Windows
      # "Téléchargements" came back as "T?l?chargements", and the cards went to a new
      # folder of that name (2026-10-21). Either way only a folder that exists is taken.
      local value="${CC_REGISTRY_ROOT:-/proc/registry}/HKEY_CURRENT_USER/Software/Microsoft/Windows/CurrentVersion/Explorer/User Shell Folders/{374DE290-123F-4565-9164-39C4925E467B}"
      [ -r "$value" ] && d="$(cc_existing_win_dir "$(tr -d '\000\r' < "$value")")"
      if [ -z "$d" ]; then
        # Output: "    {374DE290-...}    REG_EXPAND_SZ    %USERPROFILE%\Downloads"
        d="$(cc_existing_win_dir "$(reg query 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' \
               //v '{374DE290-123F-4565-9164-39C4925E467B}' 2>/dev/null \
             | LC_ALL=C awk '/374DE290/ { sub(/^[ \t]*\{[^}]*\}[ \t]+REG_[A-Z_]+[ \t]+/, ""); sub(/[ \t\r]+$/, ""); print }' \
             || true)")"
      fi
      ;;
    linux)
      if command -v xdg-user-dir >/dev/null 2>&1; then
        d="$(xdg-user-dir DOWNLOAD 2>/dev/null || true)"
        # xdg-user-dir answers $HOME when the folder is not configured, which is
        # an absence, not a Downloads directory.
        [ "$d" = "$HOME" ] && d=""
      fi
      ;;
  esac
  [ -n "$d" ] || d="$HOME/Downloads"
  printf '%s' "$d"
}

# cc_existing_win_dir <registry path>: the path with its %VARS% expanded, as bash opens
# it, when that folder exists; nothing otherwise. A path read in the wrong encoding names
# a folder that is not there, and is never created.
cc_existing_win_dir() {
  local d="${1:-}" name
  [ -n "$d" ] || return 0
  while [[ "$d" =~ %([A-Za-z_][A-Za-z0-9_]*)% ]]; do
    name="${BASH_REMATCH[1]}"
    d="${d//%${name}%/${!name:-}}"
  done
  d="$(cc_path "$d")"
  if [ -d "$d" ]; then printf '%s' "$d"; fi
}

# cc_reveal <file> — show the file in the desktop file manager: Finder with the
# file selected on macOS, Explorer on the folder on Windows (explorer's /select,
# switch does not survive a path with spaces reliably), the default file manager
# on the folder on Linux. Best effort and silent: a headless box, a CI runner or
# a user who set CLAUDE_CARBON_NO_OPEN gets nothing, and never an error.
cc_reveal() {
  local f="${1:-}"
  { [ -n "$f" ] && [ -e "$f" ]; } || return 0
  { [ -z "${CLAUDE_CARBON_NO_OPEN:-}" ] && [ -z "${CI:-}" ]; } || return 0
  local dir
  dir="$(dirname "$f")"
  case "$CC_OS" in
    darwin)
      if command -v open >/dev/null 2>&1; then open -R "$f" >/dev/null 2>&1 || true; fi
      ;;
    windows)
      # explorer.exe exits 1 even when it succeeds, and wants a native path.
      if command -v explorer.exe >/dev/null 2>&1; then
        explorer.exe "$(cc_native_path "$dir")" >/dev/null 2>&1 || true
      fi
      ;;
    *)
      if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && command -v xdg-open >/dev/null 2>&1; then
        xdg-open "$dir" >/dev/null 2>&1 &
      fi
      ;;
  esac
  return 0
}

# ── Calendar ────────────────────────────────────────────────────────────────
# cc_prev_month_name <YYYY-MM> — English name of the month before the given one.
# Pure arithmetic on the string: no `date -d` (GNU only) or `date -v` (BSD only),
# and the name is deliberately English whatever the locale, since the status
# line's other labels are.
cc_prev_month_name() {
  local m="${1#*-}" names
  m="$((10#${m:-1} - 1))"
  [ "$m" -eq 0 ] && m=12
  names=(January February March April May June July August September October November December)
  printf '%s' "${names[$((m - 1))]}"
}

# ── Locale ──────────────────────────────────────────────────────────────────
# cc_system_locale — the OS-level locale, for shells that carry no LANG at all
# (macOS GUI-launched hooks, and every Windows shell). Empty when unknown.
cc_system_locale() {
  case "$CC_OS" in
    darwin)
      defaults read -g AppleLocale 2>/dev/null || true
      ;;
    windows)
      # reg.exe is ~10x cheaper than spawning PowerShell for one property.
      # Output: "    LocaleName    REG_SZ    fr-FR"
      reg query "HKCU\\Control Panel\\International" //v LocaleName 2>/dev/null \
        | LC_ALL=C awk '/LocaleName/ { print $NF }' || true
      ;;
  esac
}

# ── Database schema ─────────────────────────────────────────────────────────
# cc_ensure_schema <db>: bring an existing carbon.db up to the current schema:
# the columns added to `sessions` over time, and the `session_models` and `agent_usage` tables. The
# `sessions` table itself is created by setup.sh and backfill.sh, not here, so the Stop
# and SessionEnd hooks never create a DB (the SessionStart hook does it once, for a plugin
# installed alone: see safety-rescan.sh). Idempotent. One probe decides whether
# anything needs doing, so the Stop hook pays a single sqlite3 call once migrated.
#
# session_models holds one row per (session, model): the session's tokens split by the
# model that produced each assistant message, main transcript and subagents merged.
# Its token columns have the same semantics as the matching `sessions` columns
# (input_tokens = regular input + cache write), and for every session that has child
# rows, each token column, co2_grams and cost_usd of `sessions` equal the sum over
# them. Sessions recorded before the table existed have no child rows.
#
# sessions.agents_collected says what the version that last wrote the row read:
# CC_AGENTS_COLLECTED (3) for the main transcript, its subagents, the agents its workflows
# started, and in each of them the advisor's tokens (usage.iterations[], see
# CC_JQ_FILE_USAGE); 2 for the same transcripts without the advisor's tokens, 1.16.0 to
# 1.25.0; 0 (the default) for a version that did not say, up to 1.15.3, which may have
# missed the workflow agents. Every writer lists its columns, so an older Stop hook still
# running in a session opened before an update leaves its own value (0, or 2) when it
# rewrites the row, and backfill.sh then knows to look at that row again.
# shellcheck disable=SC2034 # read by the scripts that source this file
CC_AGENTS_COLLECTED=3
# agent_usage: the usage of an agent that worked on a branch of its own, per model,
# recorded by the SubagentStop hook (agent-stop.sh) for /carbon-pr. Same token columns as
# session_models; the agent's tokens are also in its session's row. repo is the
# repository's common git folder (absolute; lower case on Windows), worktree the folder
# of the worktree the branch was checked out in (as git spells it: the report also looks
# for the branch's sessions under its name), how says how the branch was found: "cwd"
# (the agent ran in a worktree of its own) or "cited" (its commands named one). last_ts
# is the agent's last message: the report moves the agent only once its session's row
# was written after it (ended_at), so that the row holds it.
CC_AGENT_USAGE_DDL="CREATE TABLE IF NOT EXISTS agent_usage (session_id TEXT NOT NULL, agent_id TEXT NOT NULL, repo TEXT NOT NULL, git_branch TEXT NOT NULL, worktree TEXT NOT NULL DEFAULT '', how TEXT NOT NULL, model TEXT NOT NULL, input_tokens INTEGER DEFAULT 0, cache_creation_tokens INTEGER DEFAULT 0, cache_creation_1h_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cost_usd REAL DEFAULT 0, co2_grams REAL DEFAULT 0, last_ts TEXT DEFAULT '', seen_at TEXT, PRIMARY KEY (session_id, agent_id, model));"
# session_starts: where each session's main transcript starts, for finding a fork or a resume
# into a new id (see "Replayed messages" below): the key (message.id|requestId) of its first
# assistant message (pos 0) and of the first one after each compaction (pos 1, 2...). A few
# rows per session. sessions.replay_n: how many of the session's first assistant messages
# copy another session's, which counts them; NULL until that was looked at. A start key
# another session also has, once recorded, puts a session settled at 0 back to NULL (the
# trigger), so the rescan looks at it again: it may be a copy found late.
CC_SESSION_STARTS_DDL="CREATE TABLE IF NOT EXISTS session_starts (start_key TEXT NOT NULL, session_id TEXT NOT NULL, pos INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (start_key, session_id)) WITHOUT ROWID; CREATE INDEX IF NOT EXISTS idx_session_starts_session ON session_starts(session_id); CREATE TRIGGER IF NOT EXISTS session_starts_shared AFTER INSERT ON session_starts BEGIN UPDATE sessions SET replay_n = NULL WHERE replay_n = 0 AND COALESCE(frozen, 0) = 0 AND session_id <> NEW.session_id AND session_id IN (SELECT session_id FROM session_starts WHERE start_key = NEW.start_key); END;"
# session_hours: a session's tokens, CO2 and cost per UTC hour (hour_start, epoch seconds) and
# model, each message under the hour it ran, written with the row and only by a writer that
# sets sessions.timed = 1. A row with timed 0 (none yet, or rewritten by an older writer that
# does not know the table: its INSERT OR REPLACE resets the column, like agents_collected) or
# 2 (the rescan could not date it) is read at its start. Per model, so recompute.sh re-prices
# them as it does session_models. Frozen rows never get any.
CC_SESSION_HOURS_DDL="CREATE TABLE IF NOT EXISTS session_hours (session_id TEXT NOT NULL, hour_start INTEGER NOT NULL, model TEXT NOT NULL, input_tokens INTEGER DEFAULT 0, cache_creation_tokens INTEGER DEFAULT 0, cache_creation_1h_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cost_usd REAL DEFAULT 0, co2_grams REAL DEFAULT 0, PRIMARY KEY (session_id, hour_start, model)) WITHOUT ROWID;"
CC_SESSION_MODELS_DDL="CREATE TABLE IF NOT EXISTS session_models (session_id TEXT NOT NULL, model TEXT NOT NULL, input_tokens INTEGER DEFAULT 0, cache_creation_tokens INTEGER DEFAULT 0, cache_creation_1h_tokens INTEGER DEFAULT 0, cache_read_tokens INTEGER DEFAULT 0, output_tokens INTEGER DEFAULT 0, cost_usd REAL DEFAULT 0, co2_grams REAL DEFAULT 0, PRIMARY KEY (session_id, model));"
# frozen = 1 marks a row nothing rewrites: no rebuild, no recompute, no Stop hook (a
# resumed session). For figures already published; nothing in the tool sets it. Any value
# but 0 counts: CC_NOT_FROZEN is the test every writer puts under its write lock.
# shellcheck disable=SC2034 # read by the scripts that source this file
CC_NOT_FROZEN="COALESCE(frozen, 0) = 0"
cc_ensure_schema() {
  local db="$1" probe col
  probe="$(cc_sql -cmd ".timeout 5000" "$db" "SELECT (SELECT COUNT(*) FROM pragma_table_info('sessions') WHERE name IN ('cache_read_tokens','cache_creation_tokens','methodology_version','excluded','git_branch','cache_creation_1h_tokens','output_context_sum','agents_collected','frozen','replay_n','timed')) || '|' || (SELECT COUNT(*) FROM sqlite_master WHERE type IN ('table', 'trigger') AND name IN ('session_models', 'agent_usage', 'session_starts', 'session_starts_shared', 'session_hours'));" 2>/dev/null)" || probe=""
  [ "$probe" = "11|5" ] && return 0
  for col in "cache_read_tokens INTEGER DEFAULT 0" "cache_creation_tokens INTEGER DEFAULT 0" \
             "methodology_version INTEGER DEFAULT 1" "excluded INTEGER DEFAULT 0" \
             "git_branch TEXT DEFAULT ''" "cache_creation_1h_tokens INTEGER DEFAULT 0" \
             "output_context_sum INTEGER DEFAULT 0" "agents_collected INTEGER DEFAULT 0" \
             "frozen INTEGER DEFAULT 0" "replay_n INTEGER" "timed INTEGER DEFAULT 0"; do
    sqlite3 -cmd ".timeout 5000" "$db" "ALTER TABLE sessions ADD COLUMN ${col};" >/dev/null 2>&1 || true
  done
  sqlite3 -cmd ".timeout 5000" "$db" "$CC_SESSION_MODELS_DDL $CC_AGENT_USAGE_DDL $CC_SESSION_STARTS_DDL $CC_SESSION_HOURS_DDL" >/dev/null 2>&1 || true
}

# cc_collect_subagents <session-dir>: the session's subagent transcripts into the
# array CC_SUB_FILES. Claude Code writes a subagent at <session>/subagents/agent-*.jsonl
# and an agent a workflow started at <session>/subagents/workflows/wf_*/agent-*.jsonl
# (the workflow's journal.jsonl beside it carries no usage). Reading the first only
# missed every workflow agent, up to five times a session's own CO2. A file that cannot
# be read is left out: one unreadable agent must not cost the whole session.
cc_collect_subagents() {
  CC_SUB_FILES=()
  local dir="$1" f
  [ -d "$dir" ] || return 0
  for f in "$dir"/*.jsonl "$dir"/workflows/*/agent-*.jsonl; do
    [ -f "$f" ] && [ -r "$f" ] && CC_SUB_FILES+=("$f")
  done
  return 0
}

# cc_max_mtime <file>…: the latest modification time of the files, in epoch seconds, in
# one stat call (0 when none can be read). BSD stat first on macOS, GNU stat elsewhere,
# and the other one when the first gives nothing: a GNU stat ahead of /usr/bin on a Mac
# (coreutils' gnubin) reads -f as --file-system.
cc_max_mtime() {
  local m
  [ $# -gt 0 ] || { printf '0\n'; return 0; }
  if [ "$CC_OS" = "darwin" ]; then
    m="$(cc_max_of "$(stat -f %m "$@" 2>/dev/null || true)")"
    [ "$m" != "0" ] || m="$(cc_max_of "$(stat -c %Y "$@" 2>/dev/null || true)")"
  else
    m="$(cc_max_of "$(stat -c %Y "$@" 2>/dev/null || true)")"
    [ "$m" != "0" ] || m="$(cc_max_of "$(stat -f %m "$@" 2>/dev/null || true)")"
  fi
  printf '%s\n' "$m"
}

# cc_max_of <lines>: the largest of the lines that are a plain number, 0 when none is.
cc_max_of() {
  printf '%s\n' "$1" | awk 'BEGIN { m = 0 } { sub(/\r$/, "") } /^[0-9]+$/ { if ($1 + 0 > m) m = $1 + 0 } END { printf "%.0f\n", m }'
}

# cc_sql <sqlite3 arguments>: sqlite3 with the CR removed from its output (an older
# sqlite3.exe on Windows ends its lines in CRLF, and "0\r" is no number), exit status kept.
cc_sql() {
  local out
  out="$(sqlite3 "$@")" || return $?
  printf '%s\n' "${out//$'\r'/}"
}

# cc_sql_script <db> <sql>: a script of several statements (a transaction) that stops at
# the first statement that fails, so sqlite3 exits with the transaction open and nothing
# is written. The SQL goes through stdin with -bail: given as an argument, sqlite3 3.53.4
# runs the statements after the failing one, the COMMIT included, -bail or not (3.51
# stopped). Same 5 s busy timeout as the other writers; output and status as cc_sql.
cc_sql_script() {
  local out
  out="$(sqlite3 -bail -cmd ".timeout 5000" "$1" <<<"$2")" || return $?
  printf '%s\n' "${out//$'\r'/}"
}

# cc_export_sessions <db>: write hours-history.tsv, then sessions-history.tsv, next to the DB.
# hours-history.tsv: one line per session dated by the hour (timed = 1) and UTC hour, all
# models summed, sorted by session then hour: session id, hour start in epoch seconds, grams of
# CO2, cost in dollars, then the tokens by kind (uncached input, cache write, cache read,
# output). The pane spreads each session over its hours with it.
# sessions-history.tsv: one line per
# session with CO2, oldest first: session id, start time in epoch seconds, grams of CO2,
# methodology version, project (its folder's name, tabs and line breaks made spaces),
# API-price cost in dollars (empty when unknown), dominant model, then the tokens by kind
# (uncached input, cache write, cache read, output; 0 when unknown). Legacy (v1) rows are
# in it, as stored.
# The mod's /carbon-panel pane reads it; the mod itself never opens the DB. Read-only
# (-readonly), so a frozen series cannot be written from here. A unique temp name and a
# rename: two sessions ending a turn at once never leave a half-written file, and a
# failed query leaves the previous file in place. No rows gives an empty file, which the
# pane reads as an empty history.
cc_export_sessions() {
  local db="$1" out tmp hours
  # The hours first, so the pane never reads a session line newer than its hours file. A
  # database without the table (older, or not migrated yet) leaves the previous file.
  hours="$(dirname "$db")/hours-history.tsv"
  tmp="${hours}.tmp.$$"
  if sqlite3 -readonly -cmd ".timeout 5000" -separator "$(printf '\t')" "$db" \
    "SELECT h.session_id, h.hour_start, ROUND(SUM(h.co2_grams), 4), ROUND(SUM(h.cost_usd), 6), MAX(SUM(h.input_tokens) - SUM(h.cache_creation_tokens), 0), SUM(h.cache_creation_tokens), SUM(h.cache_read_tokens), SUM(h.output_tokens) FROM session_hours h JOIN sessions s ON s.session_id = h.session_id WHERE COALESCE(s.timed, 0) = 1 AND COALESCE(s.excluded, 0) = 0 AND s.co2_grams > 0 AND strftime('%s', s.started_at) IS NOT NULL GROUP BY h.session_id, h.hour_start ORDER BY h.session_id, h.hour_start;" \
    >"$tmp" 2>/dev/null; then
    mv -f "$tmp" "$hours" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
  out="$(dirname "$db")/sessions-history.tsv"
  tmp="${out}.tmp.$$"
  if sqlite3 -readonly -cmd ".timeout 5000" -separator "$(printf '\t')" "$db" \
    "SELECT session_id, CAST(strftime('%s', started_at) AS INTEGER), ROUND(co2_grams, 3), COALESCE(methodology_version, 1), REPLACE(REPLACE(REPLACE(COALESCE(project, ''), char(9), ' '), char(10), ' '), char(13), ' '), COALESCE(ROUND(cost_usd, 4), ''), REPLACE(REPLACE(COALESCE(model, ''), char(9), ' '), char(10), ' '), MAX(COALESCE(input_tokens, 0) - COALESCE(cache_creation_tokens, 0), 0), COALESCE(cache_creation_tokens, 0), COALESCE(cache_read_tokens, 0), COALESCE(output_tokens, 0) FROM sessions WHERE COALESCE(excluded, 0) = 0 AND co2_grams > 0 AND strftime('%s', started_at) IS NOT NULL ORDER BY started_at;" \
    >"$tmp" 2>/dev/null; then
    mv -f "$tmp" "$out" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
}

# ── Models: family, factors, prices ─────────────────────────────────────────
# The single resolution of a model id into its emission factors and its prices, shared
# by the Stop hook, backfill, recompute, the status line and the vector replays. It
# replaces five copies of the family detection that had drifted in their precedence.
#
# Family (energy factors, and the default price): a case-insensitive substring match,
# in this precedence: haiku, then opus, then fable|mythos, else sonnet. That is the
# order persist-session.sh and recompute.sh applied (last match wins there); backfill.sh
# and statusline.sh tested fable first, which only differs for an id naming two
# families, and no Claude id does.
#
# Price overrides (prices.json model_overrides): a key matches the id exactly, or as a
# prefix followed by nothing but a dated snapshot suffix "-YYYYMMDD", so that
# "claude-opus-5-5" matches "claude-opus-5-5-20260922" but never "claude-opus-5-50".
# A trailing context marker such as "[1m]" is ignored. The longest matching key wins.
# An override may set input, output and any of the three cache multipliers; whatever
# it leaves out falls back to the family price and the global multipliers. Factors
# (factors.json) stay per family.
#
# jq definitions, prepended to a jq program. $f is factors.json, $p prices.json.
CC_JQ_MODEL_DEFS='
def cc_family:
  (if type == "string" then ascii_downcase else "" end) as $m
  | if ($m | test("haiku")) then "haiku"
    elif ($m | test("opus")) then "opus"
    elif ($m | test("fable|mythos")) then "fable"
    else "sonnet" end;
def cc_override($ov):
  ((if type == "string" then ascii_downcase else "" end) | sub("\\[[^\\]]*\\]$"; "")) as $m
  | [ ($ov // {}) | to_entries[]
      | select((.key | startswith("_") | not) and ((.value | type) == "object"))
      | (.key | ascii_downcase) as $k
      | select($m == $k
               or (($m | startswith($k + "-")) and ($m[(($k | length) + 1):] | test("^[0-9]{8}$")))) ]
  | sort_by(-(.key | length))
  | (first // {}) | (.value // {});
def cc_params($f; $p):
  cc_family as $fam
  | cc_override($p.model_overrides) as $o
  | ({fable: [156, 3304], opus: [78, 1652], sonnet: [39, 826], haiku: [2, 42]}[$fam]) as $fd
  | ({fable: [10, 50], opus: [4, 20], sonnet: [2, 10], haiku: [0.1, 0.5]}[$fam]) as $pd
  | { family: $fam,
      fin:   ($f.models[$fam].input  // $fd[0]),
      fout:  ($f.models[$fam].output // $fd[1]),
      crf:   ($f.cache_read_factor // 0.08),
      pin:   ($o.input  // $p.models[$fam].input  // $pd[0]),
      pout:  ($o.output // $p.models[$fam].output // $pd[1]),
      cwm:   ($o.cache_write_multiplier    // $p.cache_write_multiplier    // 1.25),
      cwm1h: ($o.cache_write_multiplier_1h // $p.cache_write_multiplier_1h // 2.0),
      crm:   ($o.cache_read_multiplier     // $p.cache_read_multiplier     // 0.1) };
def cc_param_cols: [.fin, .fout, .crf, .pin, .pout, .cwm, .cwm1h, .crm];
'

# cc_model_params <factors.json> <prices.json>: reads model ids on stdin, one per
# line, and prints one tab-separated line per id:
#   model family fin fout crf pin pout cwm cwm1h crm
# (factors in gCO2e/Mtok, prices in USD/Mtok, the three cache price multipliers).
# CR is stripped on both sides: on Windows, sqlite3 and jq emit CRLF, so a model id
# would carry a trailing \r and the last column would fail the numeric check.
cc_model_params() {
  tr -d '\r' | jq -R -r --slurpfile f "$1" --slurpfile p "$2" \
    "${CC_JQ_MODEL_DEFS}"' . as $m | cc_params($f[0]; $p[0]) as $x | [$m, $x.family] + ($x | cc_param_cols) | @tsv' \
    | tr -d '\r'
}

# cc_exclude_regex <factors.json>: the user's exclude_models patterns joined with "|".
cc_exclude_regex() {
  jq -r '(.exclude_models // []) | join("|")' "$1" 2>/dev/null || true
}

# cc_is_excluded_model <model> [exclude_regex]: exit 0 when the model is left out of
# cost/CO2 accounting: not an Anthropic Claude model (a local model behind
# ANTHROPIC_BASE_URL, the "<synthetic>" marker), or matching a user pattern
# (grep -E, case-insensitive). The "claude" test is a glob: no process spawned.
cc_is_excluded_model() {
  case "$1" in
    *[Cc][Ll][Aa][Uu][Dd][Ee]*) ;;
    *) return 0 ;;
  esac
  if [ -n "${2:-}" ] && printf '%s\n' "$1" | grep -qiE "$2"; then return 0; fi
  return 1
}

# ── Session usage: tokens per model, CO2 and cost ───────────────────────────
# The per-message aggregation behind the Stop hook and backfill, in two jq steps.
#
# Per file (CC_JQ_FILE_USAGE): each transcript, the main one and every subagent's, is
# reduced on its own, since the aggregation never crosses files: the last occurrence of
# each assistant message is kept per file (key message.id|requestId: streaming snapshots
# grow output_tokens, the last one carries the final value; the same message in two
# files is counted in both, as it always was), a message without a model string goes to
# its file's dominant model, and the tokens are summed per model. A request in which the
# API ran the advisor (/advisor) reports that second model apart, in usage.iterations[]
# entries of type "advisor_message" with their own model; the top-level usage fields hold
# the answering model's tokens only. Each kept message therefore also counts its advisor
# entries, under the advisor's model and at the message's timestamp (adv below); they do
# not vote for the dominant model and are no message of their own for the replay count.
# Entries of type "message" are the answering model's own passes, already in the top-level
# fields. The main transcript
# also gives its dominant model, its last git branch and its first timestamp. One JSON
# line per file:
#   {f, bad, main, dom, b, t0, t1, m: [[model, input, cache write, cache write 1h,
#                                        cache read, output, output x context], ...]}
# (bad: lines that did not parse, raw reading only; t0, t1: first and last timestamps).
# Every file line has h, its tokens per UTC hour and model: [["YYYY-MM-DDTHH", model, input,
# cache write, cache write 1h, cache read, output], ...], each message under the hour of its
# timestamp ("" for a message whose timestamp is missing or not plain UTC; plain string tests,
# a regex on every message costing the Stop hook more; CC_AWK_PRICE checks the hour's digits).
# The main transcript's line also has ks, its start keys (see "Replayed messages"), and sk,
# the tokens of the messages left out as replayed: $skipn, when above 0, leaves out its
# first $skipn assistant messages (distinct keys, in the order they first appear).
#
# Merge (CC_JQ_MERGE_USAGE): the file lines, on stdin, summed per model, priced, and
# printed as the lines below, all tab-separated:
#   X  <exclude regex>
#   S  <main dominant model> <git branch> <first ts (main)> <last ts (all files)>
#   P  <start key>...   the main transcript's start keys, first one first (when it has any)
#   D  <tokens>   the replayed messages left out (input + cache write + cache read + output)
#   M  <model> <input> <cache write> <cache write 1h> <cache read> <output> <output x context>
#      <fin> <fout> <crf> <pin> <pout> <cwm> <cwm1h> <crm>
#   H  <YYYY-MM-DDTHH> <model> <input> <cache write> <cache write 1h> <cache read> <output>
#      one per UTC hour and model; a message with no usable timestamp goes to the session's
#      first hour
# Both programs stay inline (a .jq file checked out with CRLF by Git for Windows is refused
# by jq 1.7.1) and use nothing newer than jq 1.6 (Ubuntu 22.04, Debian 11).
CC_JQ_FILE_USAGE='
def n: if type == "number" then . else 0 end;
def dom: map(.model) | map(select(length > 0))
         | if length == 0 then "claude-sonnet" else group_by(.) | sort_by(-length) | first | first end;
def lines: if $raw then (inputs | if test("^[ \t\r]*$") then empty else (try fromjson catch {cc_bad: true}) end)
            else inputs end;
def ck: (.id | tostring) + "|" + (.rid | tostring);
[ lines | input_filename as $fn
  | if type != "object" then empty
    elif .cc_bad == true then { fn: $fn, bad: true }
    elif .type == "assistant" and (.message | type) == "object" and .message.usage != null then
      { fn: $fn, u: true, id: .message.id, rid: .requestId,
        model: (.message.model | if type == "string" then . else "" end),
        ts: (.timestamp | if type == "string" then . else "" end),
        b: (.gitBranch | if type == "string" then . else "" end),
        it: (.message.usage.input_tokens | n),
        cw: (.message.usage.cache_creation_input_tokens | n),
        cw1h: (.message.usage.cache_creation.ephemeral_1h_input_tokens? | n),
        cr: (.message.usage.cache_read_input_tokens | n),
        out: (.message.usage.output_tokens | n),
        adv: [ .message.usage.iterations | arrays | .[] | objects
               | select(.type == "advisor_message" and (.model | type) == "string" and (.model | length) > 0)
               | { model, it: (.input_tokens | n), cw: (.cache_creation_input_tokens | n),
                   cw1h: (.cache_creation.ephemeral_1h_input_tokens? | n),
                   cr: (.cache_read_input_tokens | n), out: (.output_tokens | n) } ] }
    elif $fn == $main and .type == "system" and .subtype == "compact_boundary" then
      { fn: $fn, cb: true, b: (.gitBranch | if type == "string" then . else "" end) }
    elif $fn == $main and (.gitBranch | type) == "string" and (.gitBranch | length) > 0 then
      { fn: $fn, b: .gitBranch }
    else empty end ]
| group_by(.fn)[]
| .[0].fn as $file
| [.[] | select(.u == true)] as $all
| ( if $file == $main and $skipn > 0
    then reduce ($all[] | select(.id != null and .rid != null) | ck) as $k
           ({n: 0, s: {}}; if .s[$k] or .n >= $skipn then . else (.s[$k] = true | .n += 1) end)
         | .s
    else {} end ) as $skip
| ( ($all | map(select(.id != null and .rid != null))
          | reduce .[] as $m ({}; .[$m | ck] = $m)
          | [.[]])
    + ($all | map(select(.id == null or .rid == null))) ) as $d0
| [ $d0[] | select(.id == null or .rid == null or ($skip[ck] | not)) ] as $d
| ($d | dom) as $dm
| ($d | map(.ts) | map(select(length > 0)) | sort) as $ts
| [ $d[] | (if .model == "" then .model = $dm else . end) | ., (.ts as $t | .adv[] | .ts = $t) ] as $x
| { f: $file,
    bad: (map(select(.bad == true)) | length),
    main: ($file == $main),
    dom: $dm,
    b: ([.[] | (.b // "") | select(length > 0)] | last // ""),
    t0: ($ts | first // ""),
    t1: ($ts | last // ""),
    m: [ $x | group_by(.model)[]
         | [ .[0].model, (map(.it) | add), (map(.cw) | add), (map(.cw1h) | add),
             (map(.cr) | add), (map(.out) | add), (map(.out * (.it + .cw + .cr)) | add) ] ],
    h: ( reduce ($x[]
                      | [ ([(.ts | if length >= 20 and .[4:5] == "-" and .[10:11] == "T" and .[13:14] == ":" and endswith("Z") then .[0:13] else "" end),
                            .model] | tojson), . ]) as [$k, $e]
           ({}; .[$k] = ((.[$k] // [0, 0, 0, 0, 0])
                         | [.[0] + $e.it, .[1] + $e.cw, .[2] + $e.cw1h, .[3] + $e.cr, .[4] + $e.out]))
         | to_entries | map((.key | fromjson) + .value) ) }
  + ( if $file == $main
      then { ks: ( reduce (.[] | select(.cb == true or (.u == true and .id != null and .rid != null))) as $e
                     ({a: true, k: []};
                      if $e.cb == true then .a = true
                      elif .a then (.k += [$e | ck] | .a = false)
                      else . end)
                   | .k ),
             sk: ([ $d0[] | select(.id != null and .rid != null and $skip[ck]) | ., .adv[] | .it + .cw + .cr + .out ] | add // 0) }
      else {} end )
'
CC_JQ_MERGE_USAGE='
[inputs] as $files
| ([$files[] | select(.main == true)] | first // {}) as $mf
| (["X", ($f[0].exclude_models // [] | join("|"))] | @tsv),
  (["S", ($mf.dom // "claude-sonnet"), ($mf.b // ""), ($mf.t0 // ""),
    ([$files[].t1 | select(length > 0)] | sort | last // "")] | @tsv),
  ( if (($mf.ks // []) | length) > 0 then (["P"] + $mf.ks) | @tsv else empty end ),
  ( if ($mf.sk // 0) > 0 then ["D", $mf.sk] | @tsv else empty end ),
  ( [$files[].m[]] | group_by(.[0])[]
    | { model: .[0][0], it: (map(.[1]) | add), cw: (map(.[2]) | add), cw1h: (map(.[3]) | add),
        cr: (map(.[4]) | add), out: (map(.[5]) | add), octx: (map(.[6]) | add) }
    | select(.it + .cw + .cr + .out > 0)
    | . as $r
    | (.model | cc_params($f[0]; $p[0]) | cc_param_cols) as $pc
    | (["M", $r.model, $r.it, $r.cw, $r.cw1h, $r.cr, $r.out, $r.octx] + $pc) | @tsv ),
  ( [$files[] | (.h // [])[]] as $hs
    | ([$hs[] | .[0] | select(length > 0)] | min // "") as $h0
    | $hs | map(if .[0] == "" then .[0] = $h0 else . end)
    | group_by([.[0], .[1]])[]
    | [.[0][0], .[0][1], (map(.[2]) | add), (map(.[3]) | add), (map(.[4]) | add), (map(.[5]) | add), (map(.[6]) | add)]
    | select(.[2] + .[3] + .[5] + .[6] > 0)
    | (["H"] + .) | @tsv )
'

# The CO2 and cost of one row, the formulas of METHODOLOGY.md (same expressions and
# printf precision the plugin has always used, so stored values do not move):
#   co2  = ((input + cache_write) * fin + cache_read * (fin * crf) + output * fout) / 1e6
#   cost = (input * pin + cw_1h * (pin * cwm1h) + cw_5m * (pin * cwm)
#           + cache_read * (pin * crm) + output * pout) / 1e6
# cw_1h is clamped to the total write; an excluded model keeps its tokens at 0 CO2, 0 cost.
# Input: the M lines with a trailing excluded flag, then the H lines. Output, tab-separated:
#   R  <model> <input + cache write> <cache write> <cache write 1h> <cache read> <output> <co2> <cost>
#   T  <input + cache write> <cache write> <cache write 1h> <cache read> <output> <output x context> <co2> <cost>
#   Y  <YYYY-MM-DDTHH> <model> <input + cache write> <cache write> <cache write 1h> <cache read> <output> <co2> <cost>
# Y lines, after T, price each H line with its model's M parameters and exclusion, CO2 to 6
# decimals and cost to 8, so their sum stays within 5e-5 g of the model's R line. All or
# nothing: an hour that is not YYYY-MM-DDTHH, or a model with no M line, means no Y line.
# Token counts go through %.0f, not %d: a long session's cache reads pass 2^31.
CC_AWK_PRICE='
BEGIN { FS = "\t"; OFS = "\t" }
$1 == "M" {
  it = $3 + 0; cw = $4 + 0; cw1h = $5 + 0; cr = $6 + 0; out = $7 + 0; octx = $8 + 0
  fin = $9; fout = $10; crf = $11; pin = $12; pout = $13; cwm = $14; cwm1h = $15; crm = $16; ex = $17
  if (cw1h > cw) cw1h = cw
  cw5m = cw - cw1h
  if (ex == "1") { co2 = "0.0000"; cost = "0.000000" }
  else {
    co2  = sprintf("%.4f", ((it + cw) * fin + cr * (fin * crf) + out * fout) / 1000000)
    cost = sprintf("%.6f", (it * pin + cw1h * (pin * cwm1h) + cw5m * (pin * cwm) + cr * (pin * crm) + out * pout) / 1000000)
  }
  print "R", $2, sprintf("%.0f", it + cw), sprintf("%.0f", cw), sprintf("%.0f", cw1h), sprintf("%.0f", cr), sprintf("%.0f", out), co2, cost
  t_in += it + cw; t_cw += cw; t_cw1h += cw1h; t_cr += cr; t_out += out; t_octx += octx
  t_co2 += co2; t_cost += cost
  P[$2] = 1; P_fin[$2] = fin; P_fout[$2] = fout; P_crf[$2] = crf; P_pin[$2] = pin; P_pout[$2] = pout
  P_cwm[$2] = cwm; P_cwm1h[$2] = cwm1h; P_crm[$2] = crm; P_ex[$2] = ex
}
$1 == "H" {
  # A real hour, or no Y line at all: sqlite would turn an hour 25 into NULL and a 30
  # February into 2 March, and the write of the whole session would fail
  if ($2 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]$/ || !($3 in P)) { hbad = 1; next }
  yy = substr($2, 1, 4) + 0; mo = substr($2, 6, 2) + 0; dd = substr($2, 9, 2) + 0; hh = substr($2, 12, 2) + 0
  dim = (mo == 2) ? ((yy % 4 == 0 && (yy % 100 != 0 || yy % 400 == 0)) ? 29 : 28) : ((mo == 4 || mo == 6 || mo == 9 || mo == 11) ? 30 : 31)
  if (mo < 1 || mo > 12 || dd < 1 || dd > dim || hh > 23) { hbad = 1; next }
  m = $3; it = $4 + 0; cw = $5 + 0; cw1h = $6 + 0; cr = $7 + 0; out = $8 + 0
  if (cw1h > cw) cw1h = cw
  cw5m = cw - cw1h
  if (P_ex[m] == "1") { co2 = "0.000000"; cost = "0.00000000" }
  else {
    co2  = sprintf("%.6f", ((it + cw) * P_fin[m] + cr * (P_fin[m] * P_crf[m]) + out * P_fout[m]) / 1000000)
    cost = sprintf("%.8f", (it * P_pin[m] + cw1h * (P_pin[m] * P_cwm1h[m]) + cw5m * (P_pin[m] * P_cwm[m]) + cr * (P_pin[m] * P_crm[m]) + out * P_pout[m]) / 1000000)
  }
  y[++ny] = "Y" OFS $2 OFS m OFS sprintf("%.0f", it + cw) OFS sprintf("%.0f", cw) OFS sprintf("%.0f", cw1h) OFS sprintf("%.0f", cr) OFS sprintf("%.0f", out) OFS co2 OFS cost
}
END {
  printf "T\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.4f\t%.6f\n", t_in, t_cw, t_cw1h, t_cr, t_out, t_octx, t_co2, t_cost
  if (!hbad) for (i = 1; i <= ny; i++) print y[i]
}
'

# cc_session_usage <factors.json> <prices.json> <main.jsonl> [subagent.jsonl…]
# Prints the S line, the P and D lines when there are any, one R line per model, the T line,
# then one Y line per hour and model (see above). CC_REPLAY_SKIP=<n> leaves out the main transcript's first n assistant
# messages, the ones it replays from an older session (see "Replayed messages"). Fails when the
# transcripts cannot be read at all. A subagent transcript already gone or unreadable when
# this function starts is left out; one that disappears after that, before or while jq
# reads it, fails the pass (exit 1), and the session keeps its previous row.
#
# jq runs in the session's folder and is given relative paths, in batches of at most
# CC_JQ_ARGV_MAX bytes of arguments, program included (see cc_usage_read).
#
# Cache (opt-in: CC_USAGE_CACHE_DIR, set by the Stop hook, the rescan and the status
# line; CLAUDE_CARBON_NO_USAGE_CACHE=1 leaves it empty and unwritten). An agent's
# transcript stops changing once the agent is done, so its file line (CC_JQ_FILE_USAGE)
# is kept, keyed by its path relative to the session's folder, its size, its mtime, its
# ctime and its inode (of the file a symlink points to), all read by one stat before the
# files are read, and reused while they are the same: the session's files are then read
# again only for the main transcript (never kept: it grows) and the agents that changed.
# A stat that does not answer as expected (a missing file, an unknown flavour) means no
# cache for that pass. A file jq could not read, a file with a line that did not parse,
# and a path outside the session's folder are never kept. The cache file is rewritten
# only when an agent's entry changed, and a cache that does not parse is ignored and
# rewritten from a full read. One file per session, named after the session id (unique;
# a path and an inode in the key keep two folders' sessions of one id from ever sharing
# an entry) with CC_USAGE_CACHE_VERSION in the name; the rescan removes the files not
# written for 45 days. One JSON line per agent, keys in this order:
#   {"p": path, "s": size, "m": mtime, "c": ctime, "i": inode, "a": <its file line>}
# The reader (CC_AWK_USAGE_CACHE) goes by position: any change to an entry's shape, to
# what CC_JQ_FILE_USAGE puts in a file line, or to how cc_usage_read reads a file, needs
# a new CC_USAGE_CACHE_VERSION (tests/run-usage-cache-tests.sh keeps the history).
CC_JQ_ARGV_MAX=16000
CC_USAGE_CACHE_VERSION=4
cc_session_usage() {
  local factors="$1" prices="$2" main="$3" raw_out line tag model rest exre="" rows="" hrows="" s_line="" p_line="" d_line="" f
  local LC_ALL=C dir sid base mainrel cachefile="" joined="" kept="" hits="" misses=""
  local fresh="" newlines="" changed=0 attempt
  local agents=() toread=()
  shift 3
  [ -r "$main" ] || return 1
  case "$main" in */*) dir="${main%/*}" ;; *) dir="." ;; esac
  [ -n "$dir" ] || dir="/"
  sid="${main##*/}"
  sid="${sid%.jsonl}"
  if [ -d "$dir/$sid" ]; then base="$dir/$sid"; mainrel="../$sid.jsonl"; else base="$dir"; mainrel="$sid.jsonl"; fi
  for f in "$@"; do
    [ -r "$f" ] || continue
    case "$f" in
      "$base"/*) agents+=("${f#"$base"/}") ;;
      *) agents+=("$f") ;;
    esac
  done
  if [ -n "${CC_USAGE_CACHE_DIR:-}" ] && [ "${CLAUDE_CARBON_NO_USAGE_CACHE:-0}" != "1" ] && [ "${#agents[@]}" -gt 0 ]; then
    cachefile="${CC_USAGE_CACHE_DIR}/${sid//[^A-Za-z0-9._-]/_}.v${CC_USAGE_CACHE_VERSION}.jsonl"
  fi
  # Two attempts: with the cache, then, if what it gave does not merge, from a full read
  for attempt in 1 2; do
    toread=("$mainrel")
    kept=""; hits=""; misses=""; changed=""
    if [ -n "$cachefile" ]; then
      joined="$(cc_usage_join "$base" "$cachefile" "$attempt" "${agents[@]}")" || joined=""
      while IFS= read -r line; do
        case "$line" in
          "K	"*) kept="${kept}${line#K	}
" ;;
          "A	"*) hits="${hits}${line#A	}
" ;;
          "M	"*) rest="${line#M	}"; toread+=("${rest%%	*}"); misses="${misses}${rest}
" ;;
          "C	"*) changed="${line#C	}" ;;
        esac
      done <<EOF
$joined
EOF
      # No answer from the join: no cache for this pass
      if [ -z "$changed" ]; then
        cachefile=""; kept=""; hits=""; misses=""
        toread=("$mainrel")
      fi
    fi
    if [ -z "$cachefile" ]; then
      toread+=(${agents[@]+"${agents[@]}"})
    fi
    fresh="$(cc_usage_read "$base" "$mainrel" "${toread[@]}")" || return 1
    raw_out="$(printf '%s\n%s\n' "$hits" "$fresh" | jq -n -r --slurpfile f "$factors" --slurpfile p "$prices" \
                 "${CC_JQ_MODEL_DEFS}${CC_JQ_MERGE_USAGE}" 2>/dev/null)" || raw_out=""
    # jq.exe ends its lines in CRLF, and MSYS bash only drops the CR of the last one: the
    # others reached the exclusion patterns (X) and the session's last timestamp (S), which
    # backfill stored with a CR as the end of a session it added
    raw_out="${raw_out//$'\r'/}"
    [ -n "$raw_out" ] && break
    # Nothing merges without the cache: the transcripts themselves are the trouble
    [ -n "$hits" ] || return 1
  done
  [ -n "$raw_out" ] || return 1
  # The agents read this time, with their stat, join the entries kept
  # (not when they only re-read files that are never kept: same entries, same file)
  if [ -n "$cachefile" ] && { [ "$changed" != "0" ] || [ "$attempt" = "2" ]; }; then
    newlines="$({ printf '%s' "$misses"; printf '\t--fresh--\n'; printf '%s\n' "$fresh"; } | awk "$CC_AWK_USAGE_ENTRIES")" || newlines=""
    if [ "${kept}${newlines}" != "$(cat "$cachefile" 2>/dev/null || true)
" ]; then
      mkdir -p "$CC_USAGE_CACHE_DIR" 2>/dev/null || true
      { printf '%s%s' "$kept" "$newlines" > "${cachefile}.tmp.$$" && mv -f "${cachefile}.tmp.$$" "$cachefile"; } 2>/dev/null \
        || rm -f "${cachefile}.tmp.$$" 2>/dev/null || true
    fi
  fi
  # Exclusion is decided in bash, with grep -E as it always was: user patterns are ERE.
  # The H lines are left out of this loop, read below in one pass.
  while IFS= read -r line; do
    tag="${line%%	*}"
    case "$tag" in
      X) exre="${line#X	}" ;;
      S) s_line="$line" ;;
      P) p_line="$line" ;;
      D) d_line="$line" ;;
      M)
        rest="${line#M	}"
        model="${rest%%	*}"
        if cc_is_excluded_model "$model" "$exre"; then
          rows="${rows}${line}	1
"
        else
          rows="${rows}${line}	0
"
        fi
        ;;
    esac
  done <<EOF
$(printf '%s\n' "$raw_out" | grep -v '^H	' || true)
EOF
  printf '%s\n' "$s_line"
  [ -z "$p_line" ] || printf '%s\n' "$p_line"
  [ -z "$d_line" ] || printf '%s\n' "$d_line"
  # The H lines in one pass: a long session has hundreds
  hrows="$(printf '%s\n' "$raw_out" | grep '^H	' || true)"
  { printf '%s' "$rows"; [ -z "$hrows" ] || printf '%s\n' "$hrows"; } | LC_ALL=C awk "$CC_AWK_PRICE"
}

# cc_usage_read <base> <main, relative> <file…>: the file lines (CC_JQ_FILE_USAGE) of the
# files, read from <base> in batches of at most CC_JQ_ARGV_MAX bytes of arguments: a
# session with hundreds of agents passed every absolute path to one jq, and on Windows,
# where a program's command line stops at 32,767 characters, jq did not start and the
# session stayed as it was. Relative paths are also left as they are by MSYS, which
# converts /c/... arguments for jq.exe. A batch that does not parse (a line cut by a
# concurrent write) is read again as raw text, skipping the lines that are not JSON. Raw
# reading runs a file's last line, if it has no newline, into the next file's first: the
# files around one with a line that did not parse are read again alone, so only the cut
# line is lost. Fails when a batch cannot be read at all.
cc_usage_read() {
  local base="$1" mainrel="$2" LC_ALL=C budget size len i part bad redo f all="" skipn="${CC_REPLAY_SKIP:-0}"
  local rels=() batch=()
  shift 2
  rels=("$@")
  # The replayed messages to leave out of the main transcript (see "Replayed messages")
  case "$skipn" in ''|*[!0-9]*) skipn=0 ;; esac
  # Bytes left for the paths, each with its terminating NUL, once the program and the other
  # arguments are counted (LC_ALL=C: ${#} counts bytes)
  budget=$((CC_JQ_ARGV_MAX - ${#CC_JQ_FILE_USAGE} - ${#mainrel} - ${#skipn} - 96))
  i=0
  size=0
  while [ "$i" -le "${#rels[@]}" ]; do
    if [ "$i" -lt "${#rels[@]}" ]; then
      len=$(( ${#rels[$i]} + 1 ))
      if [ "${#batch[@]}" -eq 0 ] || [ $((size + len)) -le "$budget" ]; then
        batch+=("${rels[$i]}")
        size=$((size + len))
        i=$((i + 1))
        continue
      fi
    else
      i=$((i + 1))
    fi
    [ "${#batch[@]}" -gt 0 ] || continue
    # Read the batch: strict, then raw, then the files around a line that did not parse
    part="$(cd "$base" && jq -n -c --arg main "$mainrel" --argjson raw false --argjson skipn "$skipn" "$CC_JQ_FILE_USAGE" "${batch[@]}" 2>/dev/null)" \
      || {
        part="$(cd "$base" && jq -n -c -R --arg main "$mainrel" --argjson raw true --argjson skipn "$skipn" "$CC_JQ_FILE_USAGE" "${batch[@]}" 2>/dev/null)" \
          || return 1
        part="${part//$'\r'/}"
        bad="$(printf '%s\n' "$part" | jq -r 'select(.bad > 0) | .f' 2>/dev/null)" || return 1
        bad="${bad//$'\r'/}"
        if [ -n "$bad" ]; then
          redo="$(cc_redo_neighbours "$base" "$bad" "${batch[@]}")"
          while IFS= read -r f; do
            [ -n "$f" ] || continue
            part="$(printf '%s\n' "$part" | grep -vF "{\"f\":\"${f}\"," || true)"
            part="${part}
$(cd "$base" && jq -n -c -R --arg main "$mainrel" --argjson raw true --argjson skipn "$skipn" "$CC_JQ_FILE_USAGE" "$f" 2>/dev/null)" \
              || return 1
          done <<EOF
$redo
EOF
        fi
      }
    all="${all}${part//$'\r'/}
"
    batch=()
    size=0
  done
  printf '%s' "$all"
}

# cc_usage_join <base> <cache file> <attempt> <file…>: one stat of the files (from
# <base>, following symlinks: the file a link points to is what jq reads), joined with
# the cache file (not read on attempt 2), through CC_AWK_USAGE_CACHE. The stat flavour
# that matches the system first (BSD on macOS, GNU elsewhere), the other one when the
# first does not answer as expected. Fails, printing nothing, when neither does: no cache
# for that pass.
cc_usage_join() {
  local base="$1" cache="$2" attempt="$3" out flavour
  shift 3
  [ "$attempt" = "1" ] || cache=""
  if [ "$CC_OS" = "darwin" ]; then set -- bsd gnu "$@"; else set -- gnu bsd "$@"; fi
  for flavour in "$1" "$2"; do
    if [ "$flavour" = "gnu" ]; then
      out="$(cd "$base" && stat -L -c '%s %Y %Z %i %n' "${@:3}" 2>/dev/null)" || out=""
    else
      out="$(cd "$base" && stat -L -f '%z %m %c %i %N' "${@:3}" 2>/dev/null)" || out=""
    fi
    [ -n "$out" ] || continue
    out="$({ printf '%s\n' "${@:3}"; printf '\t--stat--\n'; printf '%s\n' "$out"; } \
      | awk -v cache="$cache" "$CC_AWK_USAGE_CACHE")" || continue
    printf '%s\n' "$out"
    return 0
  done
  return 1
}

# CC_AWK_USAGE_CACHE: on stdin, the files asked for, a "\t--stat--" line, then the stat
# lines ("size mtime ctime inode path"); the cache file given as -v cache. Exits 1 unless
# every file gets plain numbers, an mtime above 0 and its own path back. Prints
#   K <entry>   an entry whose file did not change, kept
#   A <file line>   its file line, for the merge
#   M <path> <size> <mtime> <ctime> <inode>   a file to read (new, changed, entry unusable)
#   C <n>   entries changed: files to read, and entries of files gone
# An entry that does not have the expected shape is ignored, its file read again.
CC_AWK_USAGE_CACHE='
{ sub(/\r$/, "") }
$0 == "\t--stat--" { s = 1; next }
!s { want[++w] = $0; next }
{
  n++
  name = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ [^ ]+ /, "", name)
  if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[0-9]+$/ || $2 + 0 <= 0 || name != want[n]) bad = 1
  path[n] = name; sz[n] = $1; mt[n] = $2; ct[n] = $3; ino[n] = $4; at[name] = n
}
END {
  if (bad || n != w || w == 0) exit 1
  pre = "{\"p\":\""
  while (cache != "" && (getline line < cache) > 0) {
    sub(/\r$/, "", line)
    if (index(line, pre) != 1) continue
    r = substr(line, length(pre) + 1)
    i = index(r, "\",\"s\":"); if (!i) continue
    p = substr(r, 1, i - 1); r = substr(r, i + 6)
    i = index(r, ",\"m\":"); if (!i) continue
    sv = substr(r, 1, i - 1); r = substr(r, i + 5)
    i = index(r, ",\"c\":"); if (!i) continue
    mv = substr(r, 1, i - 1); r = substr(r, i + 5)
    i = index(r, ",\"i\":"); if (!i) continue
    cv = substr(r, 1, i - 1); r = substr(r, i + 5)
    i = index(r, ",\"a\":{"); if (!i) continue
    iv = substr(r, 1, i - 1); a = substr(r, i + 5)
    if (sv !~ /^[0-9]+$/ || mv !~ /^[0-9]+$/ || cv !~ /^[0-9]+$/ || iv !~ /^[0-9]+$/ || substr(a, length(a) - 1) != "}}") continue
    a = substr(a, 1, length(a) - 1)
    if (!(p in at)) { gone++; continue }
    k = at[p]
    if (seen[k] || sv != sz[k] || mv != mt[k] || cv != ct[k] || iv != ino[k]) continue
    seen[k] = 1; keep[k] = line; agg[k] = a
  }
  if (cache != "") close(cache)
  for (k = 1; k <= n; k++) {
    if (seen[k]) { print "K\t" keep[k]; print "A\t" agg[k] }
    else { print "M\t" path[k] "\t" sz[k] "\t" mt[k] "\t" ct[k] "\t" ino[k]; changed++ }
  }
  print "C\t" (changed + gone)
}'

# CC_AWK_USAGE_ENTRIES: the files read ("path<TAB>size<TAB>mtime<TAB>ctime<TAB>inode"
# lines), a "\t--fresh--" line, then the file lines jq gave: one cache entry per file
# read. A file with no line (no message in it) is kept with no model. Never kept: a file
# with a line that did not parse (read raw, "bad" above 0: it may be cut by a write in
# progress), a path outside the session's folder, a path JSON would have to escape.
CC_AWK_USAGE_ENTRIES='
BEGIN { FS = "\t" }
{ sub(/\r$/, "") }
$0 == "\t--fresh--" { f = 1; next }
!f { if ($1 != "") { n++; path[n] = $1; sz[$1] = $2; mt[$1] = $3; ct[$1] = $4; ino[$1] = $5 } next }
{
  pre = "{\"f\":\""
  if (index($0, pre) != 1) next
  r = substr($0, length(pre) + 1); i = index(r, "\""); if (!i) next
  p = substr(r, 1, i - 1)
  if (!(p in sz)) next
  agg[p] = $0
  if (index(r, "\",\"bad\":0,") != i) badline[p] = 1
}
END {
  for (k = 1; k <= n; k++) {
    p = path[k]
    if (p ~ /["\\]/ || p ~ /^\// || p ~ /^[A-Za-z]:/ || (p in badline)) continue
    a = (p in agg) ? agg[p] : "{\"f\":\"" p "\",\"m\":[],\"h\":[]}"
    print "{\"p\":\"" p "\",\"s\":" sz[p] ",\"m\":" mt[p] ",\"c\":" ct[p] ",\"i\":" ino[p] ",\"a\":" a "}"
  }
}'

# cc_redo_neighbours <base> <files, one per line> <batch…>: those files and the ones just
# before and after each in the batch, once each, one per line (see cc_session_usage). An
# empty file adds no line, so the neighbours are the nearest files that are not empty.
cc_redo_neighbours() {
  local base="$1" wanted="$2" f k n
  local files=()
  shift 2
  for f in "$@"; do
    case "$f" in /*) [ -s "$f" ] ;; *) [ -s "$base/$f" ] ;; esac && files+=("$f")
  done
  n=${#files[@]}
  k=0
  while [ "$k" -lt "$n" ]; do
    case "
$wanted
" in
      *"
${files[$k]}
"*)
        [ "$k" -gt 0 ] && printf '%s\n' "${files[$((k - 1))]}"
        printf '%s\n' "${files[$k]}"
        [ $((k + 1)) -lt "$n" ] && printf '%s\n' "${files[$((k + 1))]}"
        ;;
    esac
    k=$((k + 1))
  done | awk 'length($0) > 0 && !seen[$0]++'
}

# CC_SQ: a single quote, for doubling quotes in SQL literals: X="${X//$CC_SQ/$CC_SQ$CC_SQ}".
# The spelling "${X//\'/\'\'}" inside double quotes keeps the backslashes on bash 3.2
# (the macOS /bin/bash), which turned every apostrophe into \'\' and broke the statement.
CC_SQ="'"

# cc_sql_quote <string>: the string as a single-quoted SQL literal.
cc_sql_quote() {
  local s="${1//$CC_SQ/$CC_SQ$CC_SQ}"
  printf "'%s'" "$s"
}

# cc_session_models_sql <session_id> <usage output> [condition]: the statements that
# replace a session's child rows: DELETE, then one INSERT per R line. The caller wraps
# them, and its own `sessions` write, in one transaction. With a condition (an SQL
# expression), each statement only applies when it holds, so the caller can make the
# whole write depend on the row it finds once it holds the lock.
cc_session_models_sql() {
  local sid line tag model it cw cw1h cr out co2 cost cond="${3:-1}"
  sid="$(cc_sql_quote "$1")"
  printf 'DELETE FROM session_models WHERE session_id=%s AND (%s);\n' "$sid" "$cond"
  while IFS="	" read -r tag model it cw cw1h cr out co2 cost; do
    [ "$tag" = "R" ] || continue
    case "${it}${cw}${cw1h}${cr}${out}" in ''|*[!0-9]*) continue ;; esac
    case "$co2$cost" in ''|*[!0-9.]*) continue ;; esac
    printf 'INSERT INTO session_models (session_id, model, input_tokens, cache_creation_tokens, cache_creation_1h_tokens, cache_read_tokens, output_tokens, co2_grams, cost_usd) SELECT %s, %s, %s, %s, %s, %s, %s, %s, %s WHERE (%s);\n' \
      "$sid" "$(cc_sql_quote "$model")" "$it" "$cw" "$cw1h" "$cr" "$out" "$co2" "$cost" "$cond"
  done <<EOF
$2
EOF
}

# cc_session_hours_sql <session_id> <usage output> [condition] [co2 total] [cost total]: the
# statements that replace a session's hour rows from its Y lines: DELETE, then INSERTs of at
# most 400 rows each, every statement only when the condition holds. With totals, the rows'
# CO2 and cost are scaled to them (the rescan dating a row priced by an older version). The
# hour goes to sqlite as YYYY-MM-DDTHH:00:00 (UTC) and is stored in epoch seconds: no jq or awk
# date function, which some builds lack. No Y line, no row: the caller's timed says so.
cc_session_hours_sql() {
  local sid cond="${3:-1}" batch head
  sid="$(cc_sql_quote "$1")"
  printf 'DELETE FROM session_hours WHERE session_id=%s AND (%s);\n' "$sid" "$cond"
  head="INSERT INTO session_hours (session_id, hour_start, model, input_tokens, cache_creation_tokens, cache_creation_1h_tokens, cache_read_tokens, output_tokens, co2_grams, cost_usd) SELECT ${sid}, column1, column2, column3, column4, column5, column6, column7, column8, column9 FROM (VALUES"
  # awk prints each batch of at most 400 rows on one line: a session of hundreds of hours
  # costs no bash loop per row
  while IFS= read -r batch; do
    [ -n "$batch" ] || continue
    printf '%s %s) WHERE (%s);\n' "$head" "$batch" "$cond"
  done <<EOF
$(printf '%s\n' "$2" | LC_ALL=C awk -F'\t' -v q="'" -v tg="${4:-}" -v tc="${5:-}" '
  $1 == "Y" && $2 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]$/ \
    && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/ && $7 ~ /^[0-9]+$/ && $8 ~ /^[0-9]+$/ \
    && $9 ~ /^[0-9.]+$/ && $10 ~ /^[0-9.]+$/ {
    k++; h[k] = $2; m[k] = $3; it[k] = $4; cw[k] = $5; c1[k] = $6; cr[k] = $7; o[k] = $8; g[k] = $9 + 0; c[k] = $10 + 0
    sg += g[k]; sc += c[k]
  }
  END {
    fg = (tg != "" && sg > 0) ? (tg + 0) / sg : 1
    fc = (tc != "" && sc > 0) ? (tc + 0) / sc : 1
    for (i = 1; i <= k; i++) {
      mm = m[i]; gsub(q, q q, mm)
      if ((i - 1) % 400 != 0) printf ","
      printf "(CAST(strftime(%s%%s%s, %s%s:00:00%s) AS INTEGER), %s%s%s, %s, %s, %s, %s, %s, %.6f, %.8f)", q, q, q, h[i], q, q, mm, q, it[i], cw[i], c1[i], cr[i], o[i], g[i] * fg, c[i] * fc
      if (i % 400 == 0 || i == k) printf "\n"
    }
  }')
EOF
}

# ── When the CO2 counts: slices ─────────────────────────────────────────────
# The readers that sum CO2, cost or tokens over a period (/carbon-report, /carbon-card, the
# status line's monthly hint, setup) read slices: each session's figures where they were
# emitted. A session dated by the hour (timed = 1) is its hour rows; any other is its row, at
# its start, as stored (its per-model rows may not add up to it: a frozen or legacy row).
# Excluded sessions are left out. Sessions themselves are counted at their start, once.
# Periods are local days, months and years: at is in epoch seconds, read with 'localtime'.
#   slices(sid, at, project, model, input_tokens, cache_creation_tokens, cache_read_tokens,
#          output_tokens, co2_grams, cost_usd)
CC_SQL_SLICES="slices AS (
  SELECT h.session_id AS sid, h.hour_start AS at, s.project AS project, h.model AS model, h.input_tokens AS input_tokens, h.cache_creation_tokens AS cache_creation_tokens, h.cache_read_tokens AS cache_read_tokens, h.output_tokens AS output_tokens, h.co2_grams AS co2_grams, h.cost_usd AS cost_usd
    FROM session_hours h JOIN sessions s ON s.session_id = h.session_id WHERE COALESCE(s.timed, 0) = 1 AND COALESCE(s.excluded, 0) = 0
  UNION ALL
  SELECT session_id, CAST(strftime('%s', started_at) AS INTEGER), project, model, COALESCE(input_tokens, 0), COALESCE(cache_creation_tokens, 0), COALESCE(cache_read_tokens, 0), COALESCE(output_tokens, 0), COALESCE(co2_grams, 0), COALESCE(cost_usd, 0)
    FROM sessions WHERE COALESCE(timed, 0) <> 1 AND COALESCE(excluded, 0) = 0)"
# Every session at its start: what a database without the hours (an older one the reader
# must not migrate, the status line's) gives
CC_SQL_SLICES_START="slices AS (
  SELECT session_id AS sid, CAST(strftime('%s', started_at) AS INTEGER) AS at, project, model, COALESCE(input_tokens, 0) AS input_tokens, COALESCE(cache_creation_tokens, 0) AS cache_creation_tokens, COALESCE(cache_read_tokens, 0) AS cache_read_tokens, COALESCE(output_tokens, 0) AS output_tokens, COALESCE(co2_grams, 0) AS co2_grams, COALESCE(cost_usd, 0) AS cost_usd
    FROM sessions WHERE COALESCE(excluded, 0) = 0)"
# A session's start in epoch seconds, for counting sessions by period
# shellcheck disable=SC2034 # read by the scripts that source this file
CC_SQL_STARTED="CAST(strftime('%s', started_at) AS INTEGER)"

# cc_slices_with <db> [timeout ms]: "WITH <slices>" for that database: the hours where it has
# them (session_hours and sessions.timed), every session at its start otherwise. Read-only:
# nothing is migrated here. Status 1 when the database did not answer the probe: the
# start-only reading is printed then, and a caller that caches its result skips it.
cc_slices_with() {
  local probe
  probe="$(cc_sql -readonly -cmd ".timeout ${2:-5000}" "$1" "SELECT (SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'session_hours') || '|' || (SELECT COUNT(*) FROM pragma_table_info('sessions') WHERE name = 'timed');" 2>/dev/null)" || probe=""
  if [ "$probe" = "1|1" ]; then printf 'WITH %s' "$CC_SQL_SLICES"; else printf 'WITH %s' "$CC_SQL_SLICES_START"; fi
  # The database did not answer (locked past the timeout, unreadable): the start-only
  # reading is printed all the same, and the status says it is a fallback
  [ -n "$probe" ]
}

# cc_local_epoch <YYYY-MM-DD> [modifier]: the SQL for the epoch of that local midnight, moved
# by the modifier ("+1 day", "+1 month", "+1 year"). Nothing for a date that does not read
# as YYYY-MM-DD: the caller treats it as no bound.
cc_local_epoch() {
  case "$1" in [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]) ;; *) return 1 ;; esac
  case "${2:-}" in ''|'+1 day'|'+1 month'|'+1 year'|'-30 days'|'-29 days') ;; *) return 1 ;; esac
  if [ -n "${2:-}" ]; then
    printf "CAST(strftime('%%s', '%s', '%s', 'utc') AS INTEGER)" "$1" "$2"
  else
    printf "CAST(strftime('%%s', '%s', 'utc') AS INTEGER)" "$1"
  fi
}

# cc_parse_usage <usage output>: sets, in the caller's shell:
#   CC_U_MODEL CC_U_BRANCH CC_U_FIRST_TS CC_U_LAST_TS   (from the S line)
#   CC_U_IN CC_U_CW CC_U_CW1H CC_U_CR CC_U_OUT CC_U_OCTX CC_U_CO2 CC_U_COST   (the T line)
#   CC_U_STARTS (the start keys, tab-separated, first one first) CC_U_SKIPPED (the D line)
#   CC_U_TIMED (1 when the usage has its Y lines: the session can be dated by the hour)
# The S line is split by hand: `read` collapses consecutive tabs, and an empty branch
# or timestamp must stay in its column.
# shellcheck disable=SC2034 # the CC_U_* globals are this function's output, read by the caller
cc_parse_usage() {
  local line rest
  CC_U_MODEL="claude-sonnet"; CC_U_BRANCH=""; CC_U_FIRST_TS=""; CC_U_LAST_TS=""
  CC_U_IN=0; CC_U_CW=0; CC_U_CW1H=0; CC_U_CR=0; CC_U_OUT=0; CC_U_OCTX=0; CC_U_CO2=0; CC_U_COST=0
  CC_U_STARTS=""; CC_U_SKIPPED=0; CC_U_TIMED=0
  case "$1" in *"
Y	"*) CC_U_TIMED=1 ;; esac
  while IFS= read -r line; do
    case "$line" in
      "P	"*) CC_U_STARTS="${line#P	}" ;;
      "D	"*)
        CC_U_SKIPPED="${line#D	}"
        case "$CC_U_SKIPPED" in ''|*[!0-9]*) CC_U_SKIPPED=0 ;; esac
        ;;
      "S	"*)
        rest="${line#S	}"
        CC_U_MODEL="${rest%%	*}";    rest="${rest#*	}"
        CC_U_BRANCH="${rest%%	*}";   rest="${rest#*	}"
        CC_U_FIRST_TS="${rest%%	*}"; CC_U_LAST_TS="${rest#*	}"
        ;;
      "T	"*)
        IFS="	" read -r _ CC_U_IN CC_U_CW CC_U_CW1H CC_U_CR CC_U_OUT CC_U_OCTX CC_U_CO2 CC_U_COST <<EOF
$line
EOF
        ;;
    esac
  done <<EOF
$(printf '%s\n' "$1" | grep -v '^Y	' || true)
EOF
  [ -n "$CC_U_MODEL" ] || CC_U_MODEL="claude-sonnet"
}

# ── Replayed messages ──────────────────────────────────────────────────────
# Forking a session, or resuming it into a new session id, starts a new transcript with a
# copy of the other's messages: the same message.id and requestId, the same timestamps, new
# uuids, in the same order, at the head of the new file. The per-file dedup cannot see them,
# so both sessions counted them. A session's replay_n is how many of its first assistant
# messages (distinct keys, in the order they first appear) are such a copy: they are left
# out of it (CC_REPLAY_SKIP), and another session counts them.
#
# The copy starts where the other transcript starts, or after one of its compactions, so a
# session is looked for by its first key among the start keys of the others (session_starts).
# What is stored is a few start keys and one number per session, whatever its length.
#
# The rule that keeps every message counted: a session leaves a message out only while
# another session counts it, checked when its row is written. A candidate counts the
# messages of its transcript past its own replay_n. A frozen one is never relied on: its row
# holds what it held when frozen, not what its transcript got since. Nor an excluded one: the
# reports leave it out. cc_replay_detect reads, from both transcripts, the run of keys
# the two share from where the candidate holds this session's first key, keeps the part
# the candidate counts, and gives the longest prefix the candidates cover together (a fork
# of a fork is covered by the fork and the first session). It also gives a guard, an SQL
# condition the writer adds to its write: the candidates have not left out more since. Of
# two sessions deciding at once, the second sees the first's replay_n and keeps the copy.
# Whoever is recorded later leaves the copy out: the rescan settles the newest first.
# A session whose other transcript was purged before it was looked at keeps the copy:
# nothing is left to compare it with.
# CLAUDE_CARBON_NO_CROSS_SESSION_DEDUP=1 turns it off: nothing is left out or looked for.

# cc_ordered_keys <transcript>: the keys (message.id|requestId) of its assistant messages with
# usage, each once, in the order they first appear: the order CC_JQ_FILE_USAGE skips in.
cc_ordered_keys() {
  jq -Rrn 'inputs | fromjson? | select(type == "object" and .type == "assistant" and (.message | type) == "object" and .message.usage != null and .message.id != null and .requestId != null) | (.message.id | tostring) + "|" + (.requestId | tostring)' "$1" 2>/dev/null \
    | tr -d '\r' | awk 'length($0) > 0 && !seen[$0]++'
}

# cc_start_keys <main transcript>: its start keys, tab-separated, as CC_JQ_FILE_USAGE gives
# them (ks): the first assistant message's key and the first one after each compaction. One
# grep finds the compactions (the transcript's single full read); jq reads only the head of
# the transcript, then the 1,000 lines after each compaction, which sed cuts out. A
# compaction found where there is none (an object that embeds one) adds a start key: a
# candidate more, never a copy, which both transcripts confirm.
cc_start_keys() {
  local f="$1" jqk b k out
  jqk='inputs | fromjson? | select(type == "object" and .type == "assistant" and (.message | type) == "object" and .message.usage != null and .message.id != null and .requestId != null) | (.message.id | tostring) + "|" + (.requestId | tostring)'
  # --unbuffered and head: jq stops at the first message (first() does not, through fromjson?, in jq 1.6)
  out="$({ jq --unbuffered -Rrn "$jqk" "$f" 2>/dev/null | head -n 1 | tr -d '\r'; } || true)"
  [ -n "$out" ] || return 0
  # LC_ALL=C: an ASCII pattern, and a multibyte locale slows grep down
  for b in $(LC_ALL=C grep -n -F '"subtype":"compact_boundary"' "$f" 2>/dev/null | cut -d: -f1 | uniq || true); do
    case "$b" in ''|*[!0-9]*) continue ;; esac
    k="$({ LC_ALL=C sed -n "$((b + 1)),$((b + 1000))p;$((b + 1000))q" "$f" 2>/dev/null | jq --unbuffered -Rrn "$jqk" 2>/dev/null | head -n 1 | tr -d '\r'; } || true)"
    [ -n "$k" ] || continue
    case "	${out}	" in *"	${k}	"*) ;; *) out="${out}	${k}" ;; esac
  done
  printf '%s\n' "$out"
}

# cc_birth <file>: when the file was created, in epoch seconds, 0 where the system does not say.
cc_birth() {
  local b
  if [ "$CC_OS" = "darwin" ]; then b="$(stat -f %B "$1" 2>/dev/null)"; else b="$(stat -c %W "$1" 2>/dev/null)"; fi
  case "$b" in ''|*[!0-9]*) b=0 ;; esac
  printf '%s\n' "$b"
}

# cc_replay_detect <db> <session id> <main transcript> <its first key>: prints two lines, how
# many of its first messages other sessions count (0 when none), then the guard to add to the
# write that stores it. Returns 2 when no other session starts with that key, or none of
# those that do still has its transcript (nothing to decide yet), 1 when the database cannot
# be read. CC_REPLAY_TIMEOUT (ms, default 2000) bounds the wait on a lock.
cc_replay_detect() {
  local db="$1" sid="$2" main="$3" k0="$4" rows cid rep cf f cands="" mykeys line projects spec="" out
  [ -n "$k0" ] || return 2
  rows="$(cc_sql -readonly -cmd ".timeout ${CC_REPLAY_TIMEOUT:-2000}" "$db" "SELECT DISTINCT s.session_id || '|' || COALESCE(s.replay_n, 0) FROM session_starts st JOIN sessions s ON s.session_id = st.session_id WHERE st.start_key = $(cc_sql_quote "$k0") AND st.session_id <> $(cc_sql_quote "$sid") AND COALESCE(s.frozen, 0) = 0 AND COALESCE(s.excluded, 0) = 0;" 2>/dev/null)" || return 1
  [ -n "$rows" ] || return 2
  projects="$(dirname "$(dirname "$main")")"
  # The candidates that still have their transcript, before reading anything
  while IFS='|' read -r cid rep; do
    case "$cid" in ''|*[!A-Za-z0-9-]*) continue ;; esac
    case "$rep" in ''|*[!0-9]*) continue ;; esac
    cf=""
    for f in "$projects"/*/"$cid".jsonl; do
      [ -f "$f" ] && { cf="$f"; break; }
    done
    [ -n "$cf" ] || continue
    cands="${cands}${cid}|${rep}|${cf}
"
  done <<EOF
$rows
EOF
  [ -n "$cands" ] || return 2
  mykeys="$(cc_ordered_keys "$main")" || mykeys=""
  [ -n "$mykeys" ] || return 2
  # Each candidate covers this session's messages lo..r: the run they share, from where the
  # candidate holds this session's first key (p), minus the part the candidate leaves out
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    cid="${line%%|*}"; rep="${line#*|}"; rep="${rep%%|*}"; cf="${line#*|*|}"
    out="$( { printf '%s\n' "$mykeys"; printf '\t--other--\n'; cc_ordered_keys "$cf"; } | awk -v rep="$rep" '
      $0 == "\t--other--" { o = 1; next }
      !o { m[++a] = $0; next }
      { c[++b] = $0; if (!p && $0 == m[1]) p = b }
      END {
        r = 0
        if (p) while (r < a && p + r <= b && m[r + 1] == c[p + r]) r++
        lo = rep - p + 2; if (lo < 1) lo = 1
        if (p && r >= lo) print lo, r
      }')" || out=""
    [ -n "$out" ] && spec="${spec}${out} ${cid} ${rep}
"
  done <<EOF
$cands
EOF
  # The longest prefix 1..n the intervals cover together, and the candidates it relies on
  printf '%s' "$spec" | awk -v q="'" '
    { lo[NR] = $1; hi[NR] = $2; id[NR] = $3; rp[NR] = $4 }
    END {
      n = 0
      do { moved = 0; for (i = 1; i <= NR; i++) if (lo[i] <= n + 1 && hi[i] > n) { n = hi[i]; moved = 1 } } while (moved)
      g = "1"
      for (i = 1; i <= NR; i++) if (n > 0 && lo[i] <= n)
        g = g " AND COALESCE((SELECT replay_n FROM sessions WHERE session_id = " q id[i] q "), 0) <= " rp[i]
      print n; print g
    }'
}

# cc_starts_sql <session id> <start keys, tab-separated, first one first> [condition]: the
# statements that record them (session_starts), each only when the condition holds.
cc_starts_sql() {
  local sid pos=0 k cond="${3:-1}"
  [ -n "$2" ] || return 0
  sid="$(cc_sql_quote "$1")"
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    printf 'INSERT OR IGNORE INTO session_starts (start_key, session_id, pos) SELECT %s, %s, %s WHERE (%s);\n' "$(cc_sql_quote "$k")" "$sid" "$pos" "$cond"
    pos=$((pos + 1))
  done <<EOF
$(printf '%s\n' "$2" | tr '\t' '\n')
EOF
}

# ── An agent's branch (agent-stop.sh) ──────────────────────────────────────
# CC_AWK_AGENT_CANDIDATES: `git worktree list --porcelain` on stdin; -v top (the agent's
# worktree root), stop (the session's), home and homen (the home folder as bash spells it,
# and as git does on Windows: C:/...). Prints one JSON array of {p, b, t}: each worktree
# an agent working from top could name, with its branch (b), its folder as git spells it
# (t) and each spelling of its path (p): as git gives it; with its drive letter in both
# cases and as /c/... on Windows; ~/... under the home folder; ../... beside top; ./...
# inside top, and also bare when that path has a slash (a bare word such as "docs" would
# be read in any command). Lines may end in CR (git on Windows). Left out: the main
# folder (the first entry), top, stop, a detached HEAD, a branch Claude Code named
# (worktree-agent-*, worktree-wf_*), and a path or branch that would need escaping in JSON
# (a quote, a backslash, a tab).
# shellcheck disable=SC2034 # read by agent-stop.sh
CC_AWK_AGENT_CANDIDATES='
function add(p) {
  if (p == "" || (p in seen)) return
  seen[p] = 1
  out = out (out == "" ? "" : ",") "{\"p\":\"" p "\",\"b\":\"" branch "\",\"t\":\"" path "\"}"
}
function flush(   pb, d, base, r) {
  if (path != "" && n > 1 && path != top && path != stop && branch != "" &&
      branch !~ /^worktree-(agent-|wf_)/ && path !~ /["\\\t]/ && branch !~ /["\\\t]/) {
    add(path)
    pb = path
    if (path ~ /^[A-Za-z]:\//) {
      d = substr(path, 1, 1)
      add(tolower(d) substr(path, 2)); add(toupper(d) substr(path, 2))
      pb = "/" tolower(d) substr(path, 3)
      add(pb)
    }
    if (homen != "" && homen != "/" && index(path, homen "/") == 1) add("~" substr(path, length(homen) + 1))
    else if (home != "" && home != "/" && index(pb, home "/") == 1) add("~" substr(pb, length(home) + 1))
    base = top; sub(/\/[^\/]*$/, "", base)
    if (base != "" && index(path, base "/") == 1) add(".." substr(path, length(base) + 1))
    if (index(path, top "/") == 1) {
      r = substr(path, length(top) + 2)
      add("./" r)
      if (index(r, "/")) add(r)
    }
  }
  path = ""; branch = ""
}
{ sub(/\r$/, "") }
/^worktree / { flush(); path = substr($0, 10); n++; next }
/^branch / { branch = substr($0, 8); sub(/^refs\/heads\//, "", branch); next }
END { flush(); print "[" out "]" }'

# CC_JQ_AGENT_BRANCH (jq -R -n): on stdin, the candidates array above on its first line,
# then an agent's transcript lines (those with a tool call are enough). Prints, on two
# lines, the branch and the folder of the worktree that the agent's tool calls name in at
# least half of them, and no other worktree as often; nothing otherwise. Only calls that give a place count, and only that
# place is read: the input's command, file_path, path or notebook_path (not a description,
# a prompt or the text an edit writes). A call names a worktree when one of its spellings
# appears there (shell-escaped spaces read as spaces, backslashes as slashes), not
# preceded by a path character or a slash, and followed by nothing, a slash, a quote, a
# space or a shell separator: x-1013 is not named by x-1013-facultatif, nor by
# /other/x-1013. jq 1.6.
# shellcheck disable=SC2034 # read by agent-stop.sh
CC_JQ_AGENT_BRANCH='
def pc: (explode[0] // 0) as $c
  | ($c >= 48 and $c <= 57) or ($c >= 65 and $c <= 90) or ($c >= 97 and $c <= 122)
    or $c == 45 or $c == 46 or $c == 95;
def names($p):
  contains($p)
  and (split($p) as $parts
       | any(range(1; $parts | length);
             ($parts[. - 1][-1:]) as $x | ($parts[.][0:1]) as $y
             | ((($x | pc) or $x == "/") | not) and ($y | . == "" or ("/\"'"'"' \t\n;&|)>,:`}" | contains($y)))));
(input | fromjson) as $c
| [ inputs | fromjson? | objects | select(.type == "assistant")
    | .message.content | if type == "array" then .[] else empty end
    | objects | select(.type == "tool_use" and (.id | type) == "string")
    | [ .input | objects | (.command, .file_path, .path, .notebook_path) | strings | select(length > 0) ] as $places
    | select($places | length > 0)
    | ($places | join("\n") | split("\\ ") | join(" ") | split("\\") | join("/")) as $h
    | { id: .id, w: ([ $c[] | select(.p as $p | $h | names($p)) | .b ] | unique) } ]
| unique_by(.id) | length as $calls
| ([ .[].w[] ] | group_by(.) | map({ b: .[0], n: length }) | sort_by(-.n)) as $cnt
| if ($cnt | length) > 0 and $cnt[0].n * 2 >= $calls
     and (($cnt | length) == 1 or $cnt[1].n < $cnt[0].n)
  then "\($cnt[0].b)\n\([ $c[] | select(.b == $cnt[0].b) | .t ][0])" else empty end'
