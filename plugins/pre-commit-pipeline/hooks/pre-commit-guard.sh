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
# A backslash-newline is removed, the way the shell removes it (`git \<newline>
# commit` is one command) — here, in the jq this hook runs anyway. The same
# substitution in bash 3.2 takes seconds on a long command full of continuations.
COMMAND=$(echo "$PAYLOAD" | jq -r '(.tool_input.command // "") | tostring | split("\\\n") | join("")')

# `git <global options> <subcommand>` as it appears in a command string:
#   git --no-pager commit     git -c user.name="A B" -C <dir> commit     git --git-dir <d> commit
# One definition for every place this hook looks for a git subcommand.
#   - Blanks only between the words: a newline that is still here ends a command.
#   - _WORD is one shell word: quoted runs, $(...), ${...}, `...`, \x and plain
#     characters in any mix (user.name="A B", ~/"my repo", /a/my\ repo). Narrower
#     than that and an ordinary commit stops being recognised at an option's
#     value; the same goes for the value in `--opt="a b"`.
#   - An option that takes a SEPARATE argument has to be listed in _OPT_NOT_C (or
#     be -C). Unlisted, its argument reads as the subcommand and the command is
#     not recognised — that fails open. `--opt=<value>` is one word, no listing.
#   - The unlisted-option branch leaves out -c/-C on purpose: read as flags, the
#     value of `-c commit.gpgsign=false` would be taken for the subcommand.
#   - -C is kept apart because the repo lookup further down captures its path.
_SP='[[:blank:]]+'
_WORD='("[^"]*"|'\''[^'\'']*'\''|\$\([^)]*\)|\$\{[^}]*\}|`[^`]*`|\\.|[^[:space:];&|\"'\''`])+'
_WORD_END='([^-[:alnum:]_]|$)'   # commit-tree and commit-graph are other subcommands
_OPT_NOT_C="(${_SP}(-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)${_SP}${_WORD}|${_SP}--[[:alnum:]-]+(=${_WORD}|=)?|${_SP}-[^-Cc[:space:];&|][^[:space:];&|]*)"
GIT_GLOBAL="(${_OPT_NOT_C}|${_SP}-C${_SP}${_WORD})*"
GIT_COMMIT_PREFIX="git${GIT_GLOBAL}${_SP}commit"   # no end-of-word check: for patterns that read on past it
GIT_COMMIT_RE="${GIT_COMMIT_PREFIX}${_WORD_END}"
# Safety net for values _WORD cannot split (`\"` inside "...", $'..\'..', nested
# $( )): `git -<options>` carrying a quote, backslash, $ or backtick before a
# `commit` on the same line counts as a commit, the loose way this hook read
# -c/-C before _WORD existed. It over-matches (`git -c core.pager="less -R" log
# --grep commit`); the point is that recognition never gets narrower than it was.
_NL='
'
GIT_COMMIT_LOOSE_RE="git${_SP}-[^;&|${_NL}]*[\"'\\\\\$\`][^;&|${_NL}]*[[:blank:]]commit([[:space:]]|\$)"

# Fast exit: not a git commit. This hook runs for every Bash command, so the
# common path adds no fork: bash's own regex match, linear in the command length.
# (A pattern that fails to compile also lands here and lets everything through;
# tests/gate-scenarios.sh Y16 is what catches that before it ships.)
[[ "$COMMAND" =~ $GIT_COMMIT_RE ]] || [[ "$COMMAND" =~ $GIT_COMMIT_LOOSE_RE ]] || exit 0

# "Does the command string contain X" — grep's own verdict, not the pipeline's.
# Under pipefail, `printf … | grep -q` reads as "no match" once the command is
# longer than the pipe buffer (64 KB) and grep -q leaves early: printf dies of
# SIGPIPE (141) and that status wins over grep's 0. A 70 KB message on
# `git commit -am` used to keep the docs-only exemption that way.
cmd_has() { printf '%s\n' "$COMMAND" | grep -qE -- "$1" || [ "${PIPESTATUS[1]}" = 0 ]; }

# Explicit bypass token (consistent with the git-native layer): the user/agent
# ran `PIPELINE_SKIP=1 git commit ...`. The env var lives in the command string
# (not this hook's environment), so match it textually.
if cmd_has '(^|[[:space:];&])PIPELINE_SKIP=1([[:space:]]|$)'; then
  echo "[pre-commit-pipeline] pipeline skipped (PIPELINE_SKIP=1)" >&2
  exit 0
fi

# WIP escape hatch — `-m "WIP: ..."` or a heredoc body line starting with WIP:
PATTERN_M='-m[[:space:]]+["'\'']?(WIP|wip|backup):'
PATTERN_LINE='^(WIP|wip|backup):'
if cmd_has "$PATTERN_M" || cmd_has "$PATTERN_LINE"; then
  echo "[pre-commit-pipeline] pipeline skipped (WIP commit)" >&2
  exit 0
fi

# Resolve the repo the command actually targets, not just the session cwd.
# Agents overwhelmingly write `cd <repo> && git commit ...`; evaluating the
# session cwd's repo instead gated the WRONG repo (observed: a commit into a
# plugin repo blocked by the home directory repo's stale pipeline state).
# Two forms are parsed: a leading `cd <path>` followed by `&&`, `;`, `||` or the
# end of its line (also `pushd`, also inside an opening parenthesis, also with a
# redirection after the path; which lines are read: see below), and
# `git -C <path> commit`. Anything fancier — a `cd` on any other line or
# mid-line, a variable for the path, a second -C, a --git-dir/--work-tree
# pointing elsewhere — falls back to the tool's cwd.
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
enter_dir() {   # cd into $1 when it names a directory. $1 is a shell word as written:
  local d="$1"  # enclosing quotes, backslash escapes and `~` are undone by hand (no eval)
  # tr, not ${d//\\/}: cubic in bash 3.2 (6 KB of `\a` = 10 s, over the 5 s hook
  # timeout, and a hook that times out lets the command through).
  case "$d" in \"*\"|\'*\') d=${d:1:${#d}-2} ;; *\\*) d=$(printf '%s' "$d" | tr -d '\\') ;; esac
  case "$d" in "~") d="$HOME" ;; "~/"*) d="$HOME/${d#"~/"}" ;; esac
  if [ -d "$d" ]; then cd -- "$d" || true; fi
}
# A leading cd is read on two lines only, in order: line 1 and the line holding
# the first commit. Every line would follow a `cd /tmp && …` in a message body
# into a non-repo, which allows; line 1 alone misses `cd <repo> && git commit`
# under a comment or `set -e`.
_CD_SUB="s/^[[:space:]]*\(?[[:space:]]*(cd|pushd)${_SP}(${_WORD})([[:blank:]]+[0-9&]*[<>]+[[:blank:]]*[^[:space:];|]+)*[[:blank:]]*(&&|;|\|\||\$).*/\2/p"
# One sed pass: on the first line holding a commit, extract and then read the
# rest without looking at it (`n` loop, not `q`: quitting early makes printf
# report a broken pipe on a very long command); line 1 is extracted on its own
# when it is not that line.
while IFS= read -r _cd_word; do
  enter_dir "$_cd_word"
done < <(printf '%s\n' "$COMMAND" | sed -nE \
  -e "/${GIT_COMMIT_RE}/{" -e "$_CD_SUB" -e ':rest' -e n -e 'b rest' -e '}' -e "1$_CD_SUB")
# After the cd, so a relative -C path resolves the way git itself would resolve it.
# Three guards against being led astray by text that merely LOOKS like a command
# (a commit message that mentions `git -C /tmp commit`):
#   - the match must sit in command position: start of a line, or right after
#     `;` `&` `|` `(`;
#   - `commit` must be followed by white space, `;` `&` `|` `<` `>` or the end of
#     the line, which is stricter than _WORD_END: prose puts `)` `"` `.` after it;
#   - the path is only followed when it really is inside a git repository.
#     Following it into a non-repo would end in the "not a git repo → allow"
#     exit just below, i.e. a message could switch the gate off.
# Other global options may sit around -C (`git --no-pager -c k=v -C <dir> -c k2=v2
# commit`). Only non-C options are allowed ahead of it, so the FIRST -C is the
# one captured — group 7: one for the line start, five in _OPT_NOT_C, then this.
# (sed can refer back to groups 1-9 only; count again after touching _OPT_NOT_C.)
GIT_C_DIR=""
_HAS_C="${_SP}-C${_SP}"   # the pattern below cannot match without this; most commits have no -C
if [[ "$COMMAND" =~ $_HAS_C ]]; then
  GIT_C_DIR=$(printf '%s' "$COMMAND" | sed -nE \
    "s/(^|.*[;&|(])[[:space:]]*git${_OPT_NOT_C}*${_SP}-C${_SP}(${_WORD})${GIT_GLOBAL}${_SP}commit([[:space:];&|<>]|\$).*/\7/p" | head -1)
fi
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
if cmd_has '-m[[:space:]]+["'\'']?fix([(:! ]|$)' || cmd_has '^fix([(:! ]|$)'; then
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
if cmd_has '(^|[[:space:]])(-a|--all|-i|--include|-o|--only|-p|--patch|--interactive|--amend)([[:space:]]|$)' \
   || cmd_has '(^|[[:space:]])-[a-zA-Z]*a[a-zA-Z]*([[:space:]]|$)' \
   || cmd_has "${GIT_COMMIT_PREFIX}[^|;&]*[[:space:]]--[[:space:]]" \
   || cmd_has "(^|[^[:alnum:]_-])git${GIT_GLOBAL}${_SP}(add|stage|rm|mv|restore|reset|apply|stash|checkout|switch|merge|cherry-pick|revert|update-index|read-tree)([[:space:]]|\$)"; then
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
