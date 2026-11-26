#!/usr/bin/env bash
# pre-commit-guard.sh — PreToolUse (Bash) hook for Claude Code.
# Blocks `git commit` until the commit-gate markers (see pipeline-steps.json)
# are present and bound to the current staged diff. The git-native commit-msg guard
# (hooks/git-commit-msg-guard.sh, wired via ~/.config/husky/init.sh) is the
# cross-agent backstop; this hook adds earlier/inline blocking inside Claude.
#
# WIP: / wip: / backup: commit messages bypass the gate.
#
# Exit codes:
#   0 → allow
#   2 → block tool call (stderr shown to Claude)
set -euo pipefail

PAYLOAD=$(cat)
COMMAND=$(echo "$PAYLOAD" | jq -r '.tool_input.command // ""')

# Fast exit: not a git commit. A `case` on purpose — this hook runs for every
# Bash command, so the common path must not fork.
#
# `git -C <dir> commit` and `git -c k=v commit` are commits too. They do not
# contain the literal "git commit", so they used to leave right here and skip
# the gate altogether. A command shaped like one gets a real (forking) look.
GIT_COMMIT_RE='git([[:space:]]+-[Cc][[:space:]][^;&|]*)?[[:space:]]commit'
case "$COMMAND" in
  *"git commit"*) ;;
  *"git -"[Cc]" "*" commit"*)
    printf '%s' "$COMMAND" | grep -qE "${GIT_COMMIT_RE}([[:space:]]|\$)" || exit 0 ;;
  *) exit 0 ;;
esac

# Explicit bypass token (consistent with the git-native layer): the user/agent
# ran `PIPELINE_SKIP=1 git commit ...`. The env var lives in the command string
# (not this hook's environment), so match it textually.
if printf '%s' "$COMMAND" | grep -qE '(^|[[:space:];&])PIPELINE_SKIP=1([[:space:]]|$)'; then
  echo "[pre-commit-pipeline] pipeline skipped (PIPELINE_SKIP=1)" >&2
  exit 0
fi

# Exclude git commit-tree / commit-graph
if printf '%s' "$COMMAND" | grep -qE 'git commit-(tree|graph)'; then
  exit 0
fi

# WIP escape hatch — `-m "WIP: ..."` or a heredoc body line starting with WIP:
PATTERN_M='-m[[:space:]]+["'\'']?(WIP|wip|backup):'
PATTERN_LINE='^(WIP|wip|backup):'
if printf '%s' "$COMMAND" | grep -qE -- "$PATTERN_M" \
   || printf '%s\n' "$COMMAND" | grep -qE -- "$PATTERN_LINE"; then
  echo "[pre-commit-pipeline] pipeline skipped (WIP commit)" >&2
  exit 0
fi

# Resolve the repo the command actually targets, not just the session cwd.
# Agents overwhelmingly write `cd <repo> && git commit ...`; evaluating the
# session cwd's repo instead gated the WRONG repo (observed: a commit into a
# plugin repo blocked by the home directory repo's stale pipeline state).
# Two forms are parsed: a leading `cd <path> &&`/`;` (also `pushd`, also inside
# an opening parenthesis), and `git -C <path> commit`. Anything fancier — a `cd`
# in the middle of the command, a variable for the path — falls back to the
# tool's cwd.
#
# Getting this wrong used to mean "blocked against the wrong repo's index".
# Since the repo switch (pipeline_repo_mode) made "not gated" the default, it
# means "allowed": a session sitting in an ungated directory that commits into a
# gated repo with `git -C` was simply waved through until -C was parsed here.
# The git-native layer is unaffected (git runs it inside the right repo).
#
# That fallback is the payload's `cwd` (where the Bash tool actually runs), not
# this hook process's own cwd. They differ in worktree sessions: the hook can
# start in the primary checkout while the agent works in
# `.claude/worktrees/<name>/`, so the primary checkout's empty index was gated
# and every commit was blocked with the empty-diff hash e3b0c442….
HOOK_CWD=$(echo "$PAYLOAD" | jq -r '.cwd // ""')
if [ -n "$HOOK_CWD" ] && [ -d "$HOOK_CWD" ]; then
  cd "$HOOK_CWD" || true
fi
enter_dir() {   # cd into $1 when it names a directory; `~` expanded by hand (no eval)
  local d="$1"
  case "$d" in "~") d="$HOME" ;; "~/"*) d="$HOME/${d#"~/"}" ;; esac
  if [ -n "$d" ] && [ -d "$d" ]; then cd "$d" || true; fi
}
PATH_RE='("([^"]*)"|'\''([^'\'']*)'\''|([^ ;&|]+))'
enter_dir "$(printf '%s' "$COMMAND" | sed -nE \
  "s/^[[:space:]]*\(?[[:space:]]*(cd|pushd)[[:space:]]+${PATH_RE}[[:space:]]*(&&|;).*/\3\4\5/p" | head -1)"
# After the cd, so a relative -C path resolves the way git itself would resolve it.
# Two guards against being led astray by text that merely LOOKS like a command
# (a commit message that mentions `git -C /tmp commit`):
#   - the match must sit in command position: start of the string, or right
#     after `;` `&` `|` `(`;
#   - the path is only followed when it really is inside a git repository.
#     Following it into a non-repo would end in the "not a git repo → allow"
#     exit just below, i.e. a message could switch the gate off.
# Other git options may sit around -C (`git -c k=v -C <dir> -c k2=v2 commit`).
GIT_C_DIR=$(printf '%s' "$COMMAND" | sed -nE \
  "s/(^|.*[;&|(])[[:space:]]*git([[:space:]]+-c[[:space:]]+[^[:space:]]+)*[[:space:]]+-C[[:space:]]+${PATH_RE}[^;&|]*[[:space:]]commit([[:space:]]|\$).*/\4\5\6/p" | head -1)
if [ -n "$GIT_C_DIR" ] && ( enter_dir "$GIT_C_DIR"; git rev-parse --show-toplevel >/dev/null 2>&1 ); then
  enter_dir "$GIT_C_DIR"
fi

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || true)
[ -z "$REPO_ROOT" ] && exit 0   # not a git repo — let git fail naturally

LIB="$(cd "$(dirname "$0")" && pwd)/../scripts/pipeline-lib.sh"
# shellcheck source=/dev/null
. "$LIB"
_PIPELINE_REPO_ROOT="$REPO_ROOT"   # resolved above; spares the lib a second rev-parse

# Whether this repo is gated is ONE judgement, pipeline_repo_mode (git config
# pre-commit-pipeline.mode), and pipeline_enforce applies it — so this layer and
# the git-native one cannot disagree. The line below is only a shortcut to that
# same judgement: not gated is the default and by far the common case, and this
# hook runs for every Bash command that mentions `git commit`, so leave right
# here instead of parsing the command first. Only a clean "off" leaves: a value
# that cannot be read falls through, and pipeline_enforce blocks on it.
pipeline_repo_mode 2>/dev/null && [ "$_PIPELINE_REPO_MODE" = "off" ] && exit 0

# The git-native commit-msg stage only fires in repos with a .husky/commit-msg
# anchor, so this PreToolUse layer detects fix commits from the command string
# instead (-m flag or heredoc body first line).
MSG_GUESS=""
if printf '%s' "$COMMAND" | grep -qE -- '-m[[:space:]]+["'\'']?fix([(:! ]|$)' \
   || printf '%s\n' "$COMMAND" | grep -qE '^fix([(:! ]|$)'; then
  MSG_GUESS="fix"
fi

# The docs-only exemption and the light gate both read the INDEX, but this hook
# runs BEFORE git does, and some commands commit content the index does not have
# yet:
#   -a/--all          stages every tracked change at commit time
#   -i/--include      adds the named paths on top of the index
#   -o/--only         commits the named paths instead of the index
#   -p/--patch        stages interactively during the commit
#   --amend           the result also carries HEAD's tree
#   -- <pathspec>     commits those paths regardless of the index
#   git add/rm/mv/… earlier in the SAME command string: the index this hook sees
#                     is not the one that will be committed
# A docs-only index plus `git commit -am "docs: tweak"` would otherwise hand the
# exemption to a commit that carries source changes. The git-native guard sees
# the real index (git updates it before pre-commit runs) and is not affected,
# but it only exists in repos wired for it — covering that gap is this layer's
# whole reason to exist. Anything we cannot read confidently: no exemption.
#
# NOT caught: a trailing pathspec written without `--` (`git commit -m x app.py`).
# Telling a path from a flag's argument needs a real parse of the command, and a
# wrong guess there would take the exemption away from every heredoc message.
# Recorded in README §刻意接受的缺口.
if printf '%s' "$COMMAND" | grep -qE -- '(^|[[:space:]])(-a|--all|-i|--include|-o|--only|-p|--patch|--interactive|--amend)([[:space:]]|$)' \
   || printf '%s' "$COMMAND" | grep -qE -- '(^|[[:space:]])-[a-zA-Z]*a[a-zA-Z]*([[:space:]]|$)' \
   || printf '%s' "$COMMAND" | grep -qE "${GIT_COMMIT_RE}[^|;&]*[[:space:]]--[[:space:]]" \
   || printf '%s' "$COMMAND" | grep -qE '(^|[^[:alnum:]_-])git([[:space:]]+-C[[:space:]]+[^[:space:]]+)?[[:space:]]+(add|rm|mv|restore|reset|apply|stash|checkout|switch|merge|cherry-pick|revert|update-index|read-tree)([[:space:]]|$)'; then
  PIPELINE_NO_DOCS_EXEMPT=1
  export PIPELINE_NO_DOCS_EXEMPT
fi

# Same entry point as the git-native guard, so both layers agree on the order
# (the order itself is documented at pipeline_enforce). If they disagreed,
# whichever is stricter silently becomes the real rule.
if ! pipeline_enforce "commit" "pre-commit-pipeline" "$MSG_GUESS"; then
  echo "NOTE: this hook blocks the ENTIRE command string before ANY of it runs — if this" >&2
  echo "command bundled staging/marker steps ahead of 'git commit', those did NOT run." >&2
  echo "Run them as their own command first, then run 'git commit' by itself." >&2
  echo "If this is a WIP commit, prefix message with 'WIP:' to bypass." >&2
  exit 2
fi

exit 0
