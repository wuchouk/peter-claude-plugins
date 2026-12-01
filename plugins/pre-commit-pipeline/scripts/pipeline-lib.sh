#!/usr/bin/env bash
# pipeline-lib.sh — shared reader for pipeline-steps.json
# Source this from guards / mark-done so the step list lives in ONE place.
#
# Provides:
#   pipeline_gate_steps <gate>        → space-separated canonical step keys for a gate (commit)
#   pipeline_resolve_alias <input>    → canonical step key for an alias, or "" if unknown
#   pipeline_step_help <step> <mark>  → human help line ({MARK} replaced by <mark>), or "" if none
#   pipeline_step_binding <step>      → "round" or "content" (default)
#   pipeline_round_drift              → "<floor_lines> <ratio_percent> <max_lines>"
#   pipeline_repo_mode                → sets _PIPELINE_REPO_MODE to "full" or "off" (git config pre-commit-pipeline.mode)
#   pipeline_enforce <gate> <label> [msg] → the one entry point the guards call
#
# Resolution of the JSON path: <plugin_root>/pipeline-steps.json, where plugin_root
# is two levels up from this script (scripts/ -> plugin root).

_PIPELINE_LIB_SRC="${BASH_SOURCE[0]:-${0}}"
_PIPELINE_LIB_DIR="$(cd "$(dirname "$_PIPELINE_LIB_SRC")" && pwd)"
PIPELINE_STEPS_JSON="${PIPELINE_STEPS_JSON:-$(dirname "$_PIPELINE_LIB_DIR")/pipeline-steps.json}"

# Per-process memos. Cleared on load so a value inherited from the environment
# can never stand in for a decision: `_PIPELINE_REPO_MODE=anything git commit`
# used to read as "off", and an inherited _PL_RULES_LOADED=1 skipped the rule
# load with empty lists. A caller that already knows the repo root sets
# _PIPELINE_REPO_ROOT AFTER sourcing (the guards do).
unset _PIPELINE_REPO_ROOT _PIPELINE_REPO_MODE _PIPELINE_REPO_MODE_UNSET \
      _PIPELINE_MAGIC_OK _PL_RULES_LOADED _PL_RULES_WARNED

_pipeline_require_json() {
  if [ ! -f "$PIPELINE_STEPS_JSON" ]; then
    echo "pipeline-lib: missing $PIPELINE_STEPS_JSON" >&2
    return 1
  fi
}

pipeline_gate_steps() {
  local gate="$1"
  _pipeline_require_json || return 1
  jq -r --arg g "$gate" '.gates[$g][]? // empty' "$PIPELINE_STEPS_JSON"
}

pipeline_resolve_alias() {
  local input="$1"
  _pipeline_require_json || return 1
  jq -r --arg a "$input" '.aliases[$a] // ""' "$PIPELINE_STEPS_JSON"
}

pipeline_step_help() {
  local step="$1" mark="$2"
  _pipeline_require_json || return 1
  jq -r --arg s "$step" --arg m "$mark" '(.help[$s] // "") | gsub("\\{MARK\\}"; $m)' "$PIPELINE_STEPS_JSON"
}

# "round" or "content". Anything the JSON does not list is content-bound, so a
# gate step added later is strict until someone deliberately loosens it.
pipeline_step_binding() {
  local step="$1"
  _pipeline_require_json || return 1
  jq -r --arg s "$step" '(.binding[$s] // "content")' "$PIPELINE_STEPS_JSON"
}

# Always three integers. A hand-edited "30.5" or "abc" would otherwise reach
# bash arithmetic and take the whole gate down with a syntax error, so anything
# that is not a whole number falls back to the default.
pipeline_round_drift() {
  _pipeline_require_json || return 1
  jq -r '(.round_drift // {}) as $d
         | def int(v; fallback): (v | tostring | test("^[0-9]+$")) as $ok
             | if $ok then (v | tonumber | floor) else fallback end;
           "\(int($d.floor_lines; 40)) \(int($d.ratio_percent; 30)) \(int($d.max_lines; 200))"' \
    "$PIPELINE_STEPS_JSON"
}

# Sets _PIPELINE_REPO_ROOT, computed once per process. Callers read the variable
# rather than `$(_pipeline_repo_root)` — a command substitution runs in a
# subshell, so the memo would never survive and every call would pay for git
# again (the first version of this did exactly that).
_pipeline_repo_root() {
  if [ -z "${_PIPELINE_REPO_ROOT+set}" ]; then
    _PIPELINE_REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || true)
  fi
}

# pipeline_read_state <repo_root>
#   Prints .claude/pipeline-state.json, or "{}" when it is absent, empty, or left
#   behind by another line of work. Every reader AND every writer goes through
#   this, so a stale file is never interpreted and the next write replaces it.
#
#   The file is gitignored, so it survives a branch switch. The desktop app
#   reuses old worktree folders for new sessions, and the previous task's tests
#   evidence (screenshots that no longer exist) and regression demands then
#   blocked an unrelated commit (FloenAi/platform, 2026-10-24 and 10-26).
#   "Belongs to this line of work" = for every entry,
#     1. first_marked_head is HEAD or an ancestor of it, and
#     2. the branch it was marked on (`branch`) is the current branch.
#   Rule 1 alone misses the common case: a step is marked BEFORE the commit that
#   consumes it, so a one-commit branch leaves first_marked_head on the base
#   commit, which every later branch off main still contains. Rule 2 catches
#   that; rule 1 covers markers written before `branch` existed. Either side
#   detached (rebase in progress, marked on a detached HEAD) skips rule 2.
#   One foreign entry expires the WHOLE file: the tests payload is what does the
#   damage and it cannot be judged on its own.
#
#   A rebase or reset that drops the marked commit, or a branch rename, also
#   expires the file. That costs a re-run of the steps, never a pass the gate
#   would not otherwise give. Entries without first_marked_head (the bare
#   regression/repro annotations) carry no evidence either way and are skipped.
#   JSON that does not parse is returned as-is, so callers keep failing loudly
#   on it instead of it silently becoming "no markers".
#   Prints a one-line note to stderr when it discards a stale file.
pipeline_read_state() {
  local repo="$1" file state marks cur_head cur_branch h b why
  file="$repo/.claude/pipeline-state.json"
  if [ ! -s "$file" ]; then echo '{}'; return 0; fi
  state=$(cat "$file")
  marks=$(jq -r '.[]? | objects | select(.first_marked_head | type == "string")
                 | [.first_marked_head, (.branch // "" | tostring)] | @tsv' <<< "$state" 2>/dev/null | sort -u) \
    || { printf '%s\n' "$state"; return 0; }
  cur_head=$(cd "$repo" && git rev-parse --verify --quiet HEAD 2>/dev/null || echo "no-head")
  cur_branch=$(cd "$repo" && git symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  while IFS=$'\t' read -r h b; do
    [ -n "$h" ] || continue
    why=""
    if [ -n "$b" ] && [ -n "$cur_branch" ] && [ "$b" != "$cur_branch" ]; then
      why="蓋章時在分支 ${b}，現在是 $cur_branch"
    elif [ "$h" = "no-head" ] && [ "$cur_head" = "no-head" ]; then
      continue
    # The hex check keeps a hand-edited value from being read as a git option.
    elif [ "$cur_head" = "no-head" ] || ! [[ "$h" =~ ^[0-9a-f]{7,64}$ ]] \
      || ! (cd "$repo" && git merge-base --is-ancestor "$h" HEAD 2>/dev/null); then
      why="蓋章時的 HEAD ${h:0:12} 不在目前分支的歷史上"
    fi
    [ -z "$why" ] && continue
    echo "[pre-commit-pipeline] 忽略過期的 .claude/pipeline-state.json（${why}，是舊工作留下的），視為沒有任何 marker" >&2
    echo '{}'
    return 0
  done <<< "$marks"
  printf '%s\n' "$state"
}

# Does this git understand the pathspec magic the docs-only rule is written in?
# `:(exclude)` and `:(glob)` need git >= 1.9. On an older git every pathspec
# below errors out, and code that reads "no output" as "no non-docs files" would
# hand out the exemption to a pure-code commit. Checked once per process.
_pipeline_pathspec_magic_ok() {
  if [ -z "${_PIPELINE_MAGIC_OK+set}" ]; then
    if git diff --cached --name-only -- ':(glob)**/*' ':(exclude)nothing' >/dev/null 2>&1; then
      _PIPELINE_MAGIC_OK=1
    else
      _PIPELINE_MAGIC_OK=0
    fi
  fi
  [ "$_PIPELINE_MAGIC_OK" = "1" ]
}

# pipeline_repo_mode
#   Is this repo under the gate? Sets _PIPELINE_REPO_MODE to "full" or "off",
#   once per process. Callers read the variable rather than `$(pipeline_repo_mode)`
#   for the reason given at _pipeline_repo_root: a command substitution is a
#   subshell, and the memo (this one and the repo root's) would not survive it.
#
#   The answer is the repo's own `git config --local pre-commit-pipeline.mode`.
#   Not set → off: a repo is gated because someone said so, never by accident.
#   The earlier rule was "has a .claude/ directory", and Claude Code creates that
#   directory on its own (worktrees, local settings), as does pipeline-mark-done —
#   so a data-only repo and two slide repos were gated while three active repos
#   were not, and a repo whose .claude/ is untracked was gated in its main checkout
#   but not in any worktree (2026-11 audit, README §哪些 repo 受管).
#
#   git config rather than a file in the work tree: it is shared by every
#   worktree of the repo with no path arithmetic, never shows up in `git status`,
#   and cannot be committed into a team repo by a stray `git add -A`.
#
#   A value that is neither full nor off returns 1 with the reason on stderr, and
#   the callers block. A typo must not read as "off". That outcome is not
#   memoised, so every caller in the process gets the failure, not a stale value.
#
#   Scope is the repo's own config only (`--local`, with its includes): a
#   `--global` value does not count, or one line in ~/.gitconfig would gate every
#   repo on the machine — the accident this switch exists to end. `git -c` and
#   GIT_CONFIG_COUNT cannot override it either. _PIPELINE_REPO_MODE_UNSET=1 marks
#   "off because nothing was set", which the SessionStart hint uses to tell a
#   forgotten repo from a decided one.
pipeline_repo_mode() {
  case "${_PIPELINE_REPO_MODE:-}" in full|off) return 0 ;; esac
  local value="" rc=0 shown=""
  _PIPELINE_REPO_MODE=""; _PIPELINE_REPO_MODE_UNSET=""
  _pipeline_repo_root
  if [ -z "$_PIPELINE_REPO_ROOT" ]; then _PIPELINE_REPO_MODE=off; return 0; fi
  # A legacy GIT_CONFIG in the environment makes `git config --local` refuse to
  # run ("only one config file at a time"), which would block every repo here,
  # including ones that never set the mode.
  value=$(unset GIT_CONFIG; git -C "$_PIPELINE_REPO_ROOT" config --local --includes --get pre-commit-pipeline.mode 2>/dev/null) || rc=$?
  if [ "$rc" -eq 1 ]; then   # 1 = key not set
    _PIPELINE_REPO_MODE=off; _PIPELINE_REPO_MODE_UNSET=1
    return 0
  fi
  if [ "$rc" -eq 0 ] && { [ "$value" = "full" ] || [ "$value" = "off" ]; }; then
    _PIPELINE_REPO_MODE="$value"
    return 0
  fi
  # The value goes to stderr and, through the SessionStart hint, into an agent's
  # context. Echo it only when it is a short plain token.
  case "$value" in
    "")                   shown="是空的" ;;
    *[!A-Za-z0-9._-]*)    shown="含有不認得的字元，內容略" ;;
    *) if [ "${#value}" -le 40 ]; then shown="是「${value}」"; else shown="太長，內容略"; fi ;;
  esac
  {
    echo "[pre-commit-pipeline] git config pre-commit-pipeline.mode 讀不懂（值${shown}，git 回傳 ${rc}）；只認 full 或 off。"
    echo "  修好之前這個 repo 的 commit 都會被擋。要不要管這個 repo 由使用者決定；修正指令請單獨執行，"
    echo "  不要跟 git commit 寫在同一條（整條會先被擋下）：git config --local pre-commit-pipeline.mode full"
  } >&2
  return 1
}

# _pipeline_load_path_rules
#   Reads every path list that can make a commit lighter than a code commit into
#   _PL_* — docs_only (gates / paths / instruction_paths) and light.paths. One
#   read per process, so the docs-only exemption and the light gate can never
#   disagree about what an instruction file is.
#
#   Returns 1 on ANY read failure, and the callers then grant nothing. A partial
#   read is the dangerous one: @tsv aborts mid-stream on a bad element, and if it
#   died before the instruction patterns the list would look empty. A failed
#   read is not memoised, so the second caller fails the same way.
#   A key that is absent (an older pipeline-steps.json) just leaves its list empty.
_pipeline_load_path_rules() {
  [ "${_PL_RULES_LOADED:-}" = "1" ] && return 0
  _pipeline_require_json || return 1
  local jq_out jq_rc=0 kind value
  jq_out=$(jq -r '(.docs_only // {}) as $d | (.light // {}) as $l
                  | ((($d.gates? // [])[] | ["docgate", .]),
                     (($d.paths? // [])[] | ["doc", .]),
                     (($d.instruction_paths? // [])[] | ["instr", .]),
                     (($l.paths? // [])[] | ["light", .]))
                  | map(if type == "string" and (test("[\\\\\t\r\n]") | not) then .
                        else error("unusable pattern") end)
                  | @tsv' "$PIPELINE_STEPS_JSON" 2>/dev/null) || jq_rc=$?
  # A backslash, tab or newline in a pattern is refused with the non-strings:
  # @tsv would escape it and `read -r` below would not undo that, so the pattern
  # reaching git would be a different one. For instruction_paths a pattern that
  # stops matching is a relaxation.
  if [ "$jq_rc" -ne 0 ]; then
    # Say so once. Without this a docs-only commit suddenly needs four markers
    # and nothing on screen mentions the config file.
    [ "${_PL_RULES_WARNED:-}" = "1" ] || echo "[pre-commit-pipeline] pipeline-steps.json 的 docs_only／light 路徑清單讀不懂（有非字串，或樣式含反斜線／控制字元）；這次不套用純文件免審與輕量級，照完整 gate 走。" >&2
    _PL_RULES_WARNED=1
    return 1
  fi

  _PL_DOC_GATES=(); _PL_DOCS=(); _PL_INSTR=(); _PL_LIGHT=()
  while IFS=$'\t' read -r kind value; do
    [ -n "$value" ] || continue
    case "$kind" in
      docgate) _PL_DOC_GATES+=("$value") ;;
      doc)     _PL_DOCS+=("$value") ;;
      instr)   _PL_INSTR+=("$value") ;;
      light)   _PL_LIGHT+=("$value") ;;
    esac
  done <<< "$jq_out"
  _PL_RULES_LOADED=1
  return 0
}

# _pipeline_staged_fits <allowed pathspec>...
#   0 = the staged diff is non-empty, every staged path matches one of the allowed
#   patterns, and none is an instruction file (_PL_INSTR — markdown that IS the
#   agent's instructions is code here). When the instruction files were the only
#   thing in the way, they are left in _PL_INSTR_HITS so the caller can name them.
#
#   This is the ONE place that turns "what the index holds" into "the gate may
#   relax", so every guard on that step lives here and no caller can forget one.
#   EVERY failure returns 1: "the command errored" must never read as "found
#   nothing objectionable" — that is how a pure-code commit gets waved through.
#
#   The allowed patterns must be plain pathspecs: they are turned into
#   `:(exclude)<pattern>`, and a pattern that already carries magic would make
#   git exclude nothing without complaining.
_pipeline_staged_fits() {
  _PL_INSTR_HITS=""
  [ "$#" -gt 0 ] || return 1
  # The caller can say "this command commits more than the index holds" (git
  # commit -a / --amend / pathspec — see pre-commit-guard.sh). Then nothing the
  # index shows is grounds for relaxing anything. The variable is named after
  # the docs-only exemption, its first user; it covers the light gate as well.
  [ "${PIPELINE_NO_DOCS_EXEMPT:-}" = "1" ] && return 1
  _pipeline_repo_root
  local repo_root="$_PIPELINE_REPO_ROOT"
  [ -n "$repo_root" ] || return 1
  # An old git rejects every :(exclude)/:(glob) pathspec below; without this the
  # rejections all look like "nothing matched" and the gate turns itself off.
  _pipeline_pathspec_magic_ok || return 1

  # Ask the cheap question first: is there ANY staged path outside the allowed
  # set? One git call, and it answers the common case (a normal code commit)
  # without counting anything. `:(exclude)` is the same idiom the drift excludes use.
  #
  # --ignore-submodules=none on every probe: `diff.ignoreSubmodules=all`, or
  # `submodule.<name>.ignore=all` in a committed .gitmodules, hides a staged
  # gitlink from `git diff`. A submodule bump next to one .md would then read as
  # a docs-only commit. The flag overrides both settings.
  local -a probe=(); local p
  for p in "$@"; do probe+=(":(exclude)$p"); done
  local out git_rc=0
  out=$(cd "$repo_root" && git -c core.quotePath=false diff --cached --name-only --ignore-submodules=none -- . "${probe[@]}" 2>/dev/null) || git_rc=$?
  [ "$git_rc" -eq 0 ] || return 1
  [ -z "$out" ] || return 1
  # An empty staged diff fits nothing; let the normal path handle it.
  out=$(cd "$repo_root" && git diff --cached --name-only --ignore-submodules=none 2>/dev/null) || return 1
  [ -n "$out" ] || return 1

  if [ "${#_PL_INSTR[@]}" -gt 0 ]; then
    git_rc=0
    out=$(cd "$repo_root" && git -c core.quotePath=false diff --cached --name-only --ignore-submodules=none -- "${_PL_INSTR[@]}" 2>/dev/null) || git_rc=$?
    [ "$git_rc" -eq 0 ] || return 1
    _PL_INSTR_HITS="$out"
    [ -z "$out" ] || return 1
  fi
  return 0
}

# pipeline_docs_only_exempt <gate> <label>
#   Returns 0 when this staged diff needs no markers at all: every path matches
#   docs_only.paths and none matches docs_only.instruction_paths, for a gate
#   listed in docs_only.gates. Prints the reason to stderr either way — a silent
#   skip is indistinguishable from a broken gate.
#
#   The exemption must also skip the evidence check, or it does not hold: a
#   `fix(docs): typo` message still demands a regression test and a stale .tests
#   marker still demands its evidence files. pipeline_enforce() owns that order
#   so no caller has to remember it.
#
#   No docs_only key (an older pipeline-steps.json) → never exempt.
pipeline_docs_only_exempt() {
  local gate="$1" label="${2:-pre-commit-pipeline}"
  _pipeline_load_path_rules || return 1
  case " ${_PL_DOC_GATES[*]-} " in *" $gate "*) ;; *) return 1 ;; esac
  [ "${#_PL_DOCS[@]}" -gt 0 ] || return 1

  if _pipeline_staged_fits "${_PL_DOCS[@]}"; then
    echo "[$label] docs-only staged diff — gate skipped（沒有任何檔案落在 docs_only.paths 之外）" >&2
    return 0
  fi
  # Every path is docs-shaped, but some of it is the agent's own instructions,
  # which are code as far as this gate is concerned. Say which.
  if [ -n "$_PL_INSTR_HITS" ]; then
    {
      echo "[$label] 注意：這次不算純文件（所以不免審），因為這些檔屬於指令類"
      echo "（docs_only.instruction_paths）："
      printf '%s\n' "$_PL_INSTR_HITS" | head -5 | sed 's/^/  - /'
    } >&2
  fi
  return 1
}

# pipeline_light_applies <gate> <label>
#   Returns 0 when this staged diff carries no code at all — only data files and
#   docs — so the caller can evaluate "<gate>_light" instead of <gate>.
#   pipeline_enforce() calls it after the docs-only exemption, so "all docs"
#   never reaches here.
#
#   The light form of a gate is found by name: `gates.commit_light` is the light
#   form of `commit`. A gate with no such entry has no light form, which is also
#   why an unknown gate name is still reported as unknown rather than downgraded.
#
#   Allowed paths = docs_only.paths + light.paths. Instruction files disqualify
#   the commit exactly as they do for docs-only, and so does everything else
#   _pipeline_staged_fits refuses. Anything unreadable means "full gate".
pipeline_light_applies() {
  local gate="$1" label="${2:-pre-commit-pipeline}" steps=""
  _pipeline_load_path_rules || return 1
  [ "${#_PL_LIGHT[@]}" -gt 0 ] || return 1
  steps=$(pipeline_gate_steps "${gate}_light" 2>/dev/null | tr '\n' ' ') || return 1
  [ -n "$steps" ] || return 1

  _pipeline_staged_fits ${_PL_DOCS[@]+"${_PL_DOCS[@]}"} "${_PL_LIGHT[@]}" || return 1
  # At least one staged path has to BE a data file. Docs are in the allowed set
  # only so that a csv may travel with its notes; a commit of docs alone is the
  # docs-only exemption's call. Without this, switching that exemption off
  # (docs_only.gates = []) to send docs through the full gate would quietly land
  # them here with one marker instead.
  local data_hit=""
  data_hit=$(cd "$_PIPELINE_REPO_ROOT" && git diff --cached --name-only --ignore-submodules=none -- "${_PL_LIGHT[@]}" 2>/dev/null) || return 1
  [ -n "$data_hit" ] || return 1
  echo "[$label] 這次只有資料檔與文件 — 走輕量級 gate ${gate}_light（步驟：${steps% }），不要求其他章與 evidence" >&2
  return 0
}

# pipeline_enforce <gate> <label> [commit_msg]
#   The one entry point the guards call. Owns the ORDER — is this repo gated at
#   all, docs-only exemption, full or light gate, the marker gate, then the
#   evidence check — so that "the exemption must skip evidence too" is a property
#   of this function instead of something three separate guards have to
#   remember. Returns 0 to allow, 1 to block; each guard keeps its own exit code
#   and its own follow-up advice.
#
#   The repo switch lives here rather than in the guards for the same reason:
#   when each guard carried its own `[ -d .claude ] || exit 0`, nothing made the
#   two layers agree, and mark-done and the SessionStart hint did not ask at all.
#
#   evidence_gates (pipeline-steps.json) says where the evidence hard-check
#   applies — commit only, matching what the guards did before they shared an
#   entry point. Anything unreadable or not an array RUNS the check: the failure
#   direction has to be "check too much", or a typo in the config silently turns
#   the evidence rules off everywhere.
pipeline_enforce() {
  local gate="$1" label="${2:-pre-commit-pipeline}" msg="${3:-}" want=""
  if ! pipeline_repo_mode; then
    echo "[$label] BLOCKED — 這個 repo 的 gate 開關讀不懂（見上面兩行），修好之前不放行。" >&2
    return 1
  fi
  [ "$_PIPELINE_REPO_MODE" = "full" ] || return 0
  pipeline_docs_only_exempt "$gate" "$label" && return 0
  # From here on `gate` may be the light one; the evidence_gates lookup below
  # reads the same variable, which is what keeps evidence off a data-only commit.
  pipeline_light_applies "$gate" "$label" && gate="${gate}_light"
  pipeline_eval_gate "$gate" "$label" || return 1
  want=$(jq -r --arg g "$gate" \
    'if (.evidence_gates | type) == "array" then (if (.evidence_gates | index($g)) then "yes" else "no" end) else "yes" end' \
    "$PIPELINE_STEPS_JSON" 2>/dev/null || echo yes)
  [ "$want" = "no" ] || pipeline_check_evidence "$label" "$msg" || return 1
  return 0
}

# ISO-8601 (UTC, "...Z") → epoch seconds; echoes 0 on parse failure.
_pipeline_iso_to_epoch() {
  date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null || echo 0
}

# Paths left out of every drift number, as git pathspecs. Defined in
# pipeline-steps.json so the knob lives with every other gate knob — the first
# version hardcoded `*.md` here, which blinded the gate to any repo whose
# product IS markdown (this one: SKILL.md, the plugin READMEs).
#
# No key → exclude nothing. A hardcoded fallback list was the second version and
# it immediately drifted: the JSON list was narrowed and this copy was not, so a
# steps.json without the key silently restored the hole the narrowing closed.
# One list, in the JSON; missing config is strict, like everything else here.
_pipeline_drift_excludes() {
  _pipeline_require_json || return 1
  jq -r '(.round_drift.exclude_paths? // [])[] | ":(exclude)" + .' "$PIPELINE_STEPS_JSON"
}

# Sum of numstat columns over the staged diff, excluding the paths above.
#   <repo> <cols: "1" for added only, "1 2" for added+removed> [base tree] [to tree]
# With a base tree it answers "how much content appeared since that tree";
# without one, "how big is the staged diff"; with both trees, "how big was the
# diff between them" (nothing staged is read). Echoes "" when git fails (a
# tree that no longer exists), which the caller reads as "cannot vouch".
# Callers pass object ids only: both trees land on a git command line.
_pipeline_numstat_sum() {
  local repo="$1" cols="$2" base="${3:-}" to="${4:-}" out
  local -a excludes=()
  while IFS= read -r p; do [ -n "$p" ] && excludes+=("$p"); done < <(_pipeline_drift_excludes)
  # ${arr[@]+"${arr[@]}"} — /bin/bash here is 3.2, where expanding an EMPTY
  # array under `set -u` is an unbound-variable error, and every guard runs with
  # `set -euo pipefail`. An empty exclude_paths (the most natural way to say
  # "count everything") would otherwise crash the gate mid-evaluation.
  # One command for all three shapes, so the numbers that get compared with each
  # other cannot drift apart when a diff option changes.
  local -a range=(--cached)
  [ -n "$base" ] && range+=("$base")
  [ -n "$to" ] && range=("$base" "$to")
  out=$(cd "$repo" && git diff --numstat "${range[@]}" -- . ${excludes[@]+"${excludes[@]}"} 2>/dev/null) || return 0
  printf '%s\n' "$out" | awk -v cols="$cols" '
    { n = split(cols, c, " "); for (i = 1; i <= n; i++) if ($c[i] ~ /^[0-9]+$/) s += $c[i] }
    END { print s + 0 }'
}

# pipeline_eval_gate <gate> <label>
#   Evaluates the required steps for <gate> against the current staged diff and
#   .claude/pipeline-state.json in the current repo. Prints a BLOCKED report to
#   stderr and returns 1 when a marker is missing or no longer matches the
#   staged content. A marker older than 24h is only a soft WARN, not a block.
#   A gate pipeline-steps.json lists no steps for (a typo, or a config jq cannot
#   read) also returns 1 — checked first, before the not-a-git-repo early exit.
#
#   Two ways a marker satisfies the gate, chosen per step by `binding` in
#   pipeline-steps.json (content unless listed otherwise):
#
#   content — its staged_hash equals the current staged hash. This was the only
#     rule the gate had, and it deadlocked: the steps run in order, so acting on
#     a review finding changes the content AFTER simplify was ticked, expiring
#     it; re-running simplify can change it again and expire review. Whatever
#     runs last and touches anything wins, forever.
#
#   round — the same content match, OR: written in this round (first_marked_head
#     is the current HEAD, marker under 24h), with a LATER content-bound step in
#     the same gate, and with the content this step never saw under the
#     round_drift limit and no more than the lines it looked at that are still
#     there. The later step is what makes this safe: it is held to
#     the content rule, so the gate only passes once something has looked at the
#     final diff. What stays unvouched-for is whether the lines added after this
#     step would have passed THIS step, and the drift cap bounds how many those
#     can be.
#
#   <label> is the prefix shown in messages, e.g. "pre-commit-pipeline".
pipeline_eval_gate() {
  local gate="$1" label="${2:-pre-commit-pipeline}"
  _pipeline_require_json || return 1

  # Both failures below block, never "nothing required". Before this check an
  # empty step list fell through: bash 3.2 under `set -u` died on the empty
  # "${required[@]}" further down with exit 1, which a PreToolUse hook treats as
  # allow (only exit 2 blocks), and without `set -u` the gate returned 0.
  # The steps are read into a variable first so a jq failure (truncated or
  # unreadable JSON) is reported as that, not as a misspelled gate name.
  local steps_out
  if ! steps_out=$(pipeline_gate_steps "$gate"); then
    echo "[$label] BLOCKED — cannot read gate steps from $PIPELINE_STEPS_JSON (see the jq error above)." >&2
    return 1
  fi
  local -a required missing stale_hash stale_time drift_over round_expired round_kept
  required=()
  while IFS= read -r s; do [ -n "$s" ] && required+=("$s"); done <<< "$steps_out"
  # ${#required[@]} itself is safe under `set -u` on bash 3.2.
  if [ "${#required[@]}" -eq 0 ]; then
    echo "[$label] BLOCKED — unknown gate '$gate': pipeline-steps.json lists no steps for it." >&2
    return 1
  fi

  local repo_root
  _pipeline_repo_root; repo_root="$_PIPELINE_REPO_ROOT"
  [ -z "$repo_root" ] && return 0  # not a git repo: let git itself decide

  local staged_hash now_epoch mark_cmd cur_head
  staged_hash=$(cd "$repo_root" && bash "$_PIPELINE_LIB_DIR/compute-staged-hash.sh")
  now_epoch=$(date +%s)
  # --verify matters on an unborn branch: plain `git rev-parse HEAD` prints
  # "HEAD" to stdout AND exits 128, so both sides of the || run and the value
  # becomes the two-line string "HEAD\nno-head". Harmless while nothing read
  # this field; it is load-bearing now that round condition 1 compares it.
  cur_head=$(cd "$repo_root" && git rev-parse --verify --quiet HEAD 2>/dev/null || echo "no-head")
  mark_cmd="bash ~/peter-claude-plugins/plugins/pre-commit-pipeline/scripts/pipeline-mark-done.sh"

  local state
  state=$(pipeline_read_state "$repo_root")

  # Pass 1 — read every step's marker. Kept in index-aligned arrays because the
  # round rule asks about steps positioned AFTER the one being judged.
  local -a k_name k_state k_hash k_head k_tree k_bind k_epoch
  local step entry
  for step in "${required[@]}"; do
    local mhash="" mtime="" mfhead="" mtree="" mstate="ok" mepoch=0
    entry=$(echo "$state" | jq -c --arg s "$step" '.[$s] // null')
    if [ "$entry" = "null" ]; then
      mstate="missing"
    else
      mhash=$(echo "$entry" | jq -r '.staged_hash // ""')
      mtime=$(echo "$entry" | jq -r '.done_at // .verified_at // ""')
      mfhead=$(echo "$entry" | jq -r '.first_marked_head // ""')
      mtree=$(echo "$entry" | jq -r '.staged_tree // ""')
      # An entry carrying only a matching staged_hash — no done_at, no
      # verified_at — used to satisfy the gate: not missing and not stale. That
      # made a hand-written state file enough to clear the whole pipeline.
      # Treat a timestampless entry as absent.
      if [ -z "$mtime" ]; then
        mstate="missing"
      else
        mepoch=$(_pipeline_iso_to_epoch "$mtime")
      fi
    fi
    k_name+=("$step"); k_state+=("$mstate"); k_hash+=("$mhash")
    k_head+=("$mfhead"); k_tree+=("$mtree"); k_epoch+=("$mepoch")
    k_bind+=("$(pipeline_step_binding "$step")")
  done

  # Pass 2 — judge each step.
  local n=${#k_name[@]} i age added total="" limit floor ratio cap seen gone kept step_limit head_tree
  # A round step with no content-bound step after it has nobody downstream to
  # look at the final content, so it is content-bound like any other step
  # (commit_light: review is its only step). Walks back from the end and stops
  # at the first content step: demoting only the very last one would leave
  # [round, round] with the first vouched for by the second.
  for ((i = n - 1; i >= 0; i--)); do
    [ "${k_bind[$i]}" = "round" ] || break
    k_bind[$i]="content"
  done
  for ((i = 0; i < n; i++)); do
    if [ "${k_state[$i]}" = "missing" ]; then missing+=("${k_name[$i]}"); continue; fi
    age=$((now_epoch - ${k_epoch[$i]}))
    if [ "${k_hash[$i]}" = "$staged_hash" ]; then
      # epoch 0 = the timestamp did not parse. It still only warns (blocking
      # here would make the gate stricter than before), but it is reported as
      # what it is instead of being folded into the ">24h" message.
      if [ "${k_epoch[$i]}" -eq 0 ]; then
        stale_time+=("${k_name[$i]}(時間戳解析失敗)")
      elif [ "$age" -gt 86400 ]; then
        stale_time+=("${k_name[$i]}")
      fi
      continue
    fi
    if [ "${k_bind[$i]}" != "round" ]; then stale_hash+=("${k_name[$i]}"); continue; fi

    # Round-bound, with a content-bound step somewhere after it, and the content
    # moved on. Whether that later step matches the final content is its own
    # rule to enforce: when it does not, it is in `missing` or `stale_hash` and
    # the gate blocks there. Every condition below must hold, and
    # each failure falls back to the strict hash rule (never looser than before).
    # The reason is carried into its own bucket: the "stale hash" advice (re-run
    # it, the formatter probably rewrote your files) is wrong for all of these.
    # An unparseable timestamp lands in the >24h branch on its own — epoch 0
    # makes age ~1.7e9 — so it needs no separate test here.
    if [ "${k_head[$i]}" != "$cur_head" ]; then
      round_expired+=("${k_name[$i]}|這個章屬於上一輪（蓋章時的 HEAD 已經不是現在的 HEAD）")
      continue
    fi
    if [ "$age" -gt 86400 ]; then
      round_expired+=("${k_name[$i]}|這個章超過 24 小時（或時間戳壞掉）")
      continue
    fi
    if [ -z "${k_tree[$i]}" ]; then
      round_expired+=("${k_name[$i]}|這個章沒有 staged_tree，算不出它之後改了多少（舊版 marker）")
      continue
    fi
    # staged_tree goes straight onto a git command line. A value that is not an
    # object id (a hand-edited state file) would be read as an option there:
    # `--output=<file>` makes git write that file and print nothing, so the
    # drift came out as 0.
    if ! [[ "${k_tree[$i]}" =~ ^[0-9a-f]{40,64}$ ]]; then
      round_expired+=("${k_name[$i]}|staged_tree 不是 git 物件 id（state 檔被改過？）")
      continue
    fi
    added=$(_pipeline_numstat_sum "$repo_root" "1" "${k_tree[$i]}")
    if [ -z "$added" ]; then
      # Distinguish the two ways this fails. "gc'd" was the message for both,
      # which sent people off to re-run /simplify when the real problem was a
      # broken exclude_paths or a git too old for :(exclude).
      if (cd "$repo_root" && git rev-parse --verify --quiet "${k_tree[$i]}^{tree}" >/dev/null 2>&1); then
        round_expired+=("${k_name[$i]}|算不出變動量（tree 還在，但 git diff 失敗——檢查 round_drift.exclude_paths 與 git 版本）")
      else
        round_expired+=("${k_name[$i]}|staged_tree 已經不存在（被 git gc 清掉或值壞掉），算不出變動量")
      fi
      continue
    fi
    # Loop-invariant: the staged diff's size and the limit do not depend on the
    # step. Computed on the first round step that gets this far, then reused.
    if [ -z "$total" ]; then
      read -r floor ratio cap <<< "$(pipeline_round_drift)"
      total=$(_pipeline_numstat_sum "$repo_root" "1 2")
      limit=$((total * ratio / 100))
      [ "$limit" -lt "$floor" ] && limit=$floor
      [ "$limit" -gt "$cap" ] && limit=$cap
      # What "HEAD" means for the next diff. An unborn branch has no HEAD; the
      # empty tree stands in, so everything staged then counts as seen.
      head_tree="$cur_head"
      [ "$head_tree" = "no-head" ] && head_tree=$(cd "$repo_root" && git hash-object -t tree /dev/null)
    fi
    # A step cannot vouch for more new lines than the lines it looked at that
    # are still there. `seen` is the size of the diff it was ticked on (HEAD is
    # the same one: condition 1), `gone` the lines removed since. Without this
    # a marker ticked on an empty staged diff (the review ran before `git add`)
    # or on work that was later swapped out under the same HEAD covered up to
    # floor_lines of content that nothing but security and tests ever saw.
    # A number git cannot compute counts as 0 seen, the strict side.
    seen=$(_pipeline_numstat_sum "$repo_root" "1 2" "$head_tree" "${k_tree[$i]}")
    gone=$(_pipeline_numstat_sum "$repo_root" "2" "${k_tree[$i]}")
    kept=$(( ${seen:-0} - ${gone:-0} ))
    step_limit=$limit
    [ "$kept" -lt "$step_limit" ] && step_limit=$kept
    [ "$step_limit" -lt 0 ] && step_limit=0
    if [ "$added" -gt "$step_limit" ]; then
      drift_over+=("${k_name[$i]}|$added|$step_limit")
    else
      # Satisfied by the round rule. Never a reason to block; listed in the
      # BLOCKED report so nobody re-runs it along with the steps that are stale.
      round_kept+=("${k_name[$i]}|$added|$step_limit")
    fi
  done

  local dname dreason dadded dlimit
  if [ "${#missing[@]}" -eq 0 ] && [ "${#stale_hash[@]}" -eq 0 ] \
    && [ "${#drift_over[@]}" -eq 0 ] && [ "${#round_expired[@]}" -eq 0 ]; then
    [ "${#stale_time[@]}" -gt 0 ] && echo "[$label] WARN: markers older than 24h or with a bad timestamp: ${stale_time[*]}" >&2
    # The only trace a commit keeps of lines a round step never saw.
    if [ "${#round_kept[@]}" -gt 0 ]; then
      for step in "${round_kept[@]}"; do
        IFS='|' read -r dname dadded dlimit <<< "$step"
        if [ "$dadded" -gt 0 ]; then
          echo "[$label] NOTE: $dname 的章靠 round 通過，蓋章之後新增的 $dadded 行沒有重跑這一步（上限 $dlimit 行）" >&2
        fi
      done
    fi
    return 0
  fi

  {
    echo ""
    echo "[$label] BLOCKED — pipeline incomplete for staged diff:"
    echo "  staged_hash: ${staged_hash:0:12}..."
    echo ""
    if [ "${#missing[@]}" -gt 0 ]; then
      echo "Missing markers:"
      for step in "${missing[@]}"; do echo "  - run $(pipeline_step_help "$step" "$mark_cmd")"; done
      echo ""
    fi
    # The >24h warning is printed on the clean path too; repeating it here keeps
    # it from being swallowed whenever the gate blocks for another reason.
    if [ "${#stale_time[@]}" -gt 0 ]; then
      echo "Also: markers older than 24h or with a bad timestamp: ${stale_time[*]}"
      echo ""
    fi
    if [ "${#stale_hash[@]}" -gt 0 ]; then
      echo "Stale markers (staged diff changed since these ran):"
      for step in "${stale_hash[@]}"; do echo "  - re-run $(pipeline_step_help "$step" "$mark_cmd")"; done
      echo "(A stale hash DURING a commit usually means the pre-commit formatter rewrote"
      echo "staged files. pipeline-mark-done.sh now runs the formatter before hashing, so"
      echo "re-running the mark commands above stabilizes the hash — then commit again.)"
      echo ""
    fi
    if [ "${#round_expired[@]}" -gt 0 ]; then
      echo "這些步驟的章無法對應到這一輪的最終內容，必須重跑："
      for step in "${round_expired[@]}"; do
        IFS='|' read -r dname dreason <<< "$step"
        echo "  - $dname: $dreason"
        echo "    → re-run $(pipeline_step_help "$dname" "$mark_cmd")"
      done
      echo ""
    fi
    if [ "${#drift_over[@]}" -gt 0 ]; then
      echo "這些步驟跑完後又改了太多，必須重跑："
      for step in "${drift_over[@]}"; do
        IFS='|' read -r dname dadded dlimit <<< "$step"
        echo "  - $dname: 之後新增 $dadded 行，上限 $dlimit 行（round_drift 的上限與它看過而且還在的行數取小者；排除路徑不計）"
        echo "    → re-run $(pipeline_step_help "$dname" "$mark_cmd")"
      done
      echo ""
    fi
    if [ "${#round_kept[@]}" -gt 0 ]; then
      echo "這些步驟不用重跑（章仍有效）："
      for step in "${round_kept[@]}"; do
        IFS='|' read -r dname dadded dlimit <<< "$step"
        echo "  - $dname: 之後新增 $dadded 行，在上限 $dlimit 行內"
      done
      echo ""
    fi
  } >&2
  return 1
}

# pipeline_repro_integration_problem <test> <why_not_e2e> <verified_fails_without_fix>
#   Prints why an integration-test reproduction is not acceptable, or nothing.
#   Shared by `pipeline-mark-done.sh repro --integration` (refuse early) and
#   pipeline_check_evidence (the gate), so the two cannot disagree. Whether the
#   test is part of THIS change is checked by the gate only. Blank-only text
#   counts as empty.
pipeline_repro_integration_problem() {
  local t="$1" why="$2" fails="$3"
  case "$t" in
    /*|./*|../*|*/../*) echo "repro.integration $t must be a plain repo-relative path (as git prints it)"; return ;;
    tests/e2e/*|*/tests/e2e/*) echo "repro.integration $t is under tests/e2e/ — an e2e spec is not an integration test; e2e coverage goes through --spec tests/e2e/<x>.spec.ts"; return ;;
  esac
  # It has to be a test file: without this, naming the fixed source file itself
  # (always part of the change) turned the rule into a general-purpose skip.
  # Test-runner naming plus a code extension; a directory alone (tests/fixtures,
  # helpers) or a data file (openapi.spec.yaml) does not count.
  case "${t##*/}" in
    *.test.*|*.spec.*|*_test.*|*_spec.*|test_*) ;;
    *) echo "repro.integration $t does not look like a test file (*.test.*, *.spec.*, *_test.*, *_spec.*, test_*)"; return ;;
  esac
  case "${t##*.}" in
    ts|tsx|mts|cts|js|jsx|mjs|cjs|py|go|rb|rs|java|kt|swift|php|cs|sh|bash|ex|exs) ;;
    *) echo "repro.integration $t is not a code file — a test runner has to be able to run it"; return ;;
  esac
  if [ -z "${why//[[:space:]]/}" ]; then
    echo "repro.why_not_e2e is empty — say why no UI or API action can reach this path (otherwise it needs an e2e spec)"
  elif [ -z "${fails//[[:space:]]/}" ]; then
    echo "repro.verified_fails_without_fix is empty — revert only the fix (keep the new test), run $t, confirm it FAILS, restore the fix, confirm it passes; then record the failing assertion/output with --verified-fails-without-fix \"...\""
  fi
}

# pipeline_check_evidence <label> [commit_msg]
#   Hard-checks the tests marker payload written by /verify-tests:
#   1. every key in .tests.evidence_required must have a non-empty .tests.evidence[key]
#   2. if commit_msg starts with "fix", .tests.regression.test or .regression.skip_reason must be non-empty
#   Returns 1 + BLOCKED report on stderr when violated. Missing marker/file is NOT
#   handled here (the gate itself already blocks that case).
pipeline_check_evidence() {
  local label="${1:-pre-commit-pipeline}" msg="${2:-}"
  local repo_root entry
  _pipeline_repo_root; repo_root="$_PIPELINE_REPO_ROOT"
  [ -z "$repo_root" ] && return 0
  # 2>/dev/null: the gate already printed the stale-file note on this run.
  entry=$(pipeline_read_state "$repo_root" 2>/dev/null | jq -c '.tests // null' 2>/dev/null || echo null)
  [ "$entry" = "null" ] && return 0

  # Evidence rules (2026-09-14 rewrite — the previous check only verified that
  # the field was non-empty, and a mock-only run pasted a plausible path):
  #   * every required kind must point at an existing non-empty file or
  #     directory (relative to the repo root, or absolute);
  #   * `live` (external-source probe JSON) is REQUIRED whenever a staged file
  #     matches docs/verification/config.yaml layers.external_sources.paths —
  #     derived here from the staged diff, never trusted from the marker — and
  #     the JSON must record pass=true with source/id and be newer than every
  #     matching staged file. A decisions[] entry {type:"live",status:"skipped",
  #     reason} waives it (printed as a NOTE so the reviewer sees it).
  local required
  required=$(jq -r 'if (.evidence_required|type) == "array" then .evidence_required[] else empty end' <<< "$entry")

  local config="$repo_root/docs/verification/config.yaml" live_hits=""
  if [ -f "$config" ] && grep -q 'external_sources' "$config"; then
    local py
    py=$(command -v /usr/bin/python3 || command -v python3 || true)
    [ -n "$py" ] && live_hits=$( (cd "$repo_root" && git diff --cached --name-only 2>/dev/null) | "$py" -c '
import re, sys
try:
    import yaml
except ImportError:
    sys.exit(0)
layer = (((yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}).get("layers") or {}).get("external_sources") or {})
if not layer.get("enabled") or not layer.get("paths"):
    sys.exit(0)
def rx(g):
    g = re.escape(g)
    for pat, rep in (("\\*\\*/", "(?:.*/)?"), ("\\*\\*", ".*"), ("\\*", "[^/]*"), ("\\?", "[^/]")):
        g = g.replace(pat, rep)
    return re.compile("^" + g + "$")
pats = [rx(g) for g in layer["paths"]]
for line in sys.stdin.read().splitlines():
    if line and any(p.match(line) for p in pats):
        print(line)
' "$config" 2>/dev/null || true)
  fi
  if [ -n "$live_hits" ]; then
    local live_skip
    live_skip=$(jq -r '[(.decisions // [])[] | select(.type == "live" and .status == "skipped") | .reason // "no reason given"] | first // ""' <<< "$entry")
    if [ -n "$live_skip" ] && [ "$(jq -r '(.evidence // {}).live // ""' <<< "$entry")" = "" ]; then
      echo "[$label] NOTE — staged files reach external sources but the live probe was skipped: $live_skip" >&2
    else
      printf '%s\n' "$required" | grep -qx live || required="$required"$'\n'"live"
    fi
  fi

  local bad=() kind evidence_path resolved verdict f
  while IFS=$'\t' read -r kind evidence_path; do
    [ -n "$kind" ] || continue
    if [ -z "$evidence_path" ]; then
      if [ "$kind" = "live" ]; then
        bad+=("  - live: missing — staged files reach external sources:")
        while IFS= read -r f; do [ -n "$f" ] && bad+=("        $f"); done <<< "$live_hits"
        bad+=("    run the repo probe with the bug's own identifier (docs/verification/config.yaml layers.external_sources.runner) and record its JSON path in .tests.evidence.live, or add a decisions[] entry {type:\"live\",status:\"skipped\",reason}")
      else
        bad+=("  - $kind: missing")
      fi
      continue
    fi
    case "$evidence_path" in /*) resolved="$evidence_path" ;; *) resolved="$repo_root/$evidence_path" ;; esac
    if [ -d "$resolved" ]; then
      [ -n "$(ls -A "$resolved" 2>/dev/null)" ] || bad+=("  - $kind: $resolved (directory is empty)")
      continue
    fi
    if [ ! -f "$resolved" ] || [ ! -s "$resolved" ]; then
      bad+=("  - $kind: $resolved (file missing or empty; relative paths resolve from the repo root)")
      continue
    fi
    [ "$kind" = "live" ] || continue
    verdict=$(jq -r 'if type != "object" then "not a JSON object" elif .pass != true then "pass is not true — the probe did not get the expected result" elif ((.id // "") == "" or (.source // "") == "") then "missing source/id" else "ok" end' "$resolved" 2>/dev/null || echo "not JSON")
    if [ "$verdict" != "ok" ]; then
      bad+=("  - live: $resolved ($verdict)")
      continue
    fi
    local stale=""
    while IFS= read -r f; do
      [ -n "$f" ] && [ -e "$repo_root/$f" ] && [ "$repo_root/$f" -nt "$resolved" ] && stale="$stale $f"
    done <<< "$live_hits"
    [ -z "$stale" ] || bad+=("  - live: $resolved is older than staged file(s):$stale — rerun the probe after the last edit")
  done < <(jq -r --arg req "$required" '($req | split("\n") | map(select(. != ""))) as $kinds | .evidence // {} | . as $ev | $kinds[] | [., ($ev[.] // "")] | @tsv' <<< "$entry")

  if [ "${#bad[@]}" -gt 0 ]; then
    {
      echo ""
      echo "[$label] BLOCKED — evidence does not check out:"
      printf '%s\n' "${bad[@]}"
      echo "Evidence must be a real artifact produced by this change's verification (render 截圖 / runner 報告 / probe JSON), not a pasted path."
    } >&2
    return 1
  fi

  # A fix that answers a problem report (.tests.repro, written by
  # `pipeline-mark-done.sh repro` from the triage-report skill) must carry the
  # reported path as a test in THIS diff: the named e2e spec staged (new or
  # modified), a live probe JSON that passed after the last staged edit, or —
  # for paths no UI/API action reaches — an integration test touched in this
  # change with a recorded why-not-e2e and fails-without-fix.
  # There is deliberately no skip here — if the path cannot be automated the
  # agent has to come back and say so instead of committing.
  # The marker is hand-editable JSON, and only fix commits are held to it. For
  # those, a .repro that is present but not an object, or a head that is not a
  # commit id, blocks (fail closed); every field is read with tostring so an
  # object or array value is compared as its JSON text instead of erroring the
  # read into an empty — that is, skipped — check. Never eval this data.
  _repro_field() { jq -r --arg k "$1" '(.repro[$k] // "") | tostring' <<< "$entry"; }
  local repro_report="" repro_head="" repro_type
  if [ -n "$msg" ] && printf '%s' "$msg" | grep -qEi '^fix([(:!]|$)'; then
    repro_type=$(jq -r 'if type == "object" then (.repro | type) else "unreadable" end' <<< "$entry" 2>/dev/null || echo unreadable)
    case "$repro_type" in
      null) ;;
      object)
        repro_report=$(_repro_field report_id)
        repro_head=$(_repro_field head)
        if [ -n "$repro_report" ] && [ -n "$repro_head" ] && ! grep -qE '^[0-9a-f]{7,64}$' <<< "$repro_head"; then
          echo "" >&2
          echo "[$label] BLOCKED — .tests.repro.head is not a commit id: $repro_head; rewrite the marker with pipeline-mark-done.sh repro" >&2
          return 1
        fi ;;
      *)
        echo "" >&2
        echo "[$label] BLOCKED — .tests.repro in the pipeline state could not be read as an object ($repro_type); rewrite it with pipeline-mark-done.sh repro" >&2
        return 1 ;;
    esac
  fi
  # Only a live marker counts: its head must be an ancestor of HEAD (same
  # line of work). Commits after that head count as "this change" too, so a
  # fix that was already committed — or a WIP commit before it — is not asked
  # for the spec twice.
  if [ -n "$repro_report" ] && [ -n "$repro_head" ] && ! (cd "$repo_root" && git merge-base --is-ancestor "$repro_head" HEAD 2>/dev/null); then
    repro_report=""
  fi
  if [ -n "$repro_report" ]; then
    local repro_bad="" repro_kind="" repro_test="" repro_spec repro_probe repro_integ
    repro_spec=$(_repro_field spec)
    repro_probe=$(_repro_field probe)
    repro_integ=$(_repro_field integration)
    if [ -n "$repro_spec" ]; then
      repro_kind=spec repro_test="$repro_spec"
      case "$repro_spec" in
        tests/e2e/*.spec.ts) ;;
        *) repro_bad="repro.spec must be a tests/e2e/*.spec.ts file, got: $repro_spec" ;;
      esac
    elif [ -n "$repro_probe" ]; then
      case "$repro_probe" in /*) resolved="$repro_probe" ;; *) resolved="$repo_root/$repro_probe" ;; esac
      if [ ! -s "$resolved" ] || ! jq -e '.pass == true and (.id // "") != ""' "$resolved" >/dev/null 2>&1; then
        repro_bad="repro.probe $repro_probe missing or not pass=true"
      else
        while IFS= read -r f; do
          [ -n "$f" ] && [ -e "$repo_root/$f" ] && [ "$repo_root/$f" -nt "$resolved" ] && repro_bad="repro.probe $repro_probe is older than staged file $f — rerun the probe after the last edit"
        done < <(cd "$repo_root" && git diff --cached --name-only 2>/dev/null)
      fi
    elif [ -n "$repro_integ" ]; then
      # Integration test as the reproduction: only for paths no UI/API action
      # reaches (see pipeline-mark-done.sh). Same "touched by THIS change" rule
      # as the spec, plus the two recorded answers the exception rests on.
      repro_kind=integration repro_test="$repro_integ"
      repro_bad=$(pipeline_repro_integration_problem "$repro_integ" "$(_repro_field why_not_e2e)" "$(_repro_field verified_fails_without_fix)")
    else
      repro_bad="repro has neither spec, probe nor integration"
    fi
    # "Touched by THIS change": added/modified/renamed in the staged diff or in
    # commits after the marker's head, and still in the index — a deletion does
    # not cover anything. The name list is collected first and matched from a
    # here-string: piping git straight into `grep -q` let grep's early exit
    # SIGPIPE the second git diff, and under the guards' pipefail that read as
    # "not found".
    if [ -z "$repro_bad" ] && [ -n "$repro_test" ]; then
      local repro_changed
      repro_changed=$(cd "$repo_root" && {
        git -c core.quotePath=false diff --cached --name-only --diff-filter=d
        if [ -n "$repro_head" ]; then git -c core.quotePath=false diff --name-only --diff-filter=d "${repro_head}...HEAD"; fi
      } 2>/dev/null || true)
      if ! (cd "$repo_root" && git cat-file -e ":$repro_test" 2>/dev/null) \
        || ! grep -qxF -- "$repro_test" <<< "$repro_changed"; then
        repro_bad="repro.$repro_kind $repro_test is not new or modified since the report was taken up (staged diff or commits after ${repro_head:0:9}) — the reported path has to be covered by THIS change"
      fi
    fi
    if [ -n "$repro_bad" ]; then
      {
        echo ""
        echo "[$label] BLOCKED — fix for problem report ${repro_report} without its reproduction path as a test:"
        echo "  $repro_bad"
        echo "  path: $(_repro_field path)"
        echo "  Add/extend the e2e spec for that path (or rerun the live probe) and record it with: pipeline-mark-done.sh repro --report ${repro_report} --path \"...\" --spec <file>"
        echo "  Only when no UI or API action can reach the path (background worker, schedule, retry behind an external source):"
        echo "    pipeline-mark-done.sh repro --report ${repro_report} --path \"...\" --integration <test> --why-not-e2e \"...\" --verified-fails-without-fix \"...\""
      } >&2
      return 1
    fi
  fi

  if [ -n "$msg" ] && printf '%s' "$msg" | grep -qEi '^fix([(:!]|$)'; then
    local reg_ok
    reg_ok=$(jq -r 'if ((.regression.test // "") != "") or ((.regression.skip_reason // "") != "") then "ok" else "no" end' <<< "$entry")
    if [ "$reg_ok" != "ok" ]; then
      {
        echo ""
        echo "[$label] BLOCKED — fix commit without regression backfill:"
        echo "  add a regression test for the bug, then record it:"
        echo "    bash $_PIPELINE_LIB_DIR/pipeline-mark-done.sh regression --test \"<test path>\""
        echo "  or record why it cannot be automated:"
        echo "    bash $_PIPELINE_LIB_DIR/pipeline-mark-done.sh regression --skip \"<reason>\""
      } >&2
      return 1
    fi
  fi
  return 0
}
