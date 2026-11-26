#!/usr/bin/env bash
# git-commit-msg-guard.sh — git-native pipeline gate guard.
#
# Unlike pre-commit-guard.sh (a Claude Code PreToolUse hook), this runs from
# git itself, so it enforces the pipeline for EVERY committer — Claude, Codex,
# Fugu, Conductor, or a human at the terminal — regardless of which agent (if
# any) drove the commit. Wired in globally via ~/.config/husky/init.sh, which
# invokes it at the pre-commit stage (the husky hook that always fires).
#
# Arg: $1 = commit message file, IF available (only the commit-msg stage passes
# it). At pre-commit there is no message, so the WIP:/backup: prefix bypass is
# skipped there — use PIPELINE_SKIP=1 instead.
#
# Exit codes: 0 = allow, 1 = block.
set -euo pipefail

MSG_FILE="${1:-}"

# Manual escape hatch for scripted/edge cases.
[ "${PIPELINE_SKIP:-}" = "1" ] && exit 0

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || true)
[ -z "$REPO_ROOT" ] && exit 0   # not a git repo — nothing to guard

LIB="$(cd "$(dirname "$0")" && pwd)/../scripts/pipeline-lib.sh"
# This guard runs for EVERY husky repo on the machine, and whether a repo is
# gated is now a question only the lib can answer. If the lib itself cannot be
# loaded (a half-written file, conflict markers after a pull), that must not
# take down repos that never asked to be gated: ask git directly, and let
# "nothing set" (exit 1) through. This is a fallback for a missing lib only —
# the judgement itself stays in pipeline_repo_mode.
# `bash -n` first: sourcing a file with a syntax error does not return, it ends
# this shell on the spot (exit 2), so the check has to happen before the source.
# shellcheck source=/dev/null
if ! bash -n "$LIB" 2>/dev/null || ! . "$LIB" || ! command -v pipeline_enforce >/dev/null 2>&1; then
  _mode_rc=0
  git -C "$REPO_ROOT" config --local --includes --get pre-commit-pipeline.mode >/dev/null 2>&1 || _mode_rc=$?
  [ "$_mode_rc" -eq 1 ] && exit 0
  echo "[pre-commit-pipeline(git)] BLOCKED — 讀不到 ${LIB}（檔案壞了或不存在），無法判斷這次 commit。" >&2
  echo "  plugin 修好之前要存檔：PIPELINE_SKIP=1 git commit -m \"...\"" >&2
  exit 1
fi
_PIPELINE_REPO_ROOT="$REPO_ROOT"   # resolved above; spares the lib a second rev-parse

# Whether this repo is gated is ONE judgement, pipeline_repo_mode (git config
# pre-commit-pipeline.mode), and pipeline_enforce applies it. Random/cloned repos
# never set it and are never blocked; the line below is a shortcut to that same
# judgement so they leave before the WIP notice can print into a repo that has
# nothing to do with the pipeline. Only a clean "off" leaves — a value that
# cannot be read falls through and pipeline_enforce blocks on it.
pipeline_repo_mode 2>/dev/null && [ "$_PIPELINE_REPO_MODE" = "off" ] && exit 0

# WIP escape hatch — first non-comment line starts with WIP:/wip:/backup:
if [ -n "$MSG_FILE" ] && [ -f "$MSG_FILE" ]; then
  FIRST_LINE=$(grep -vE '^[[:space:]]*#' "$MSG_FILE" | grep -vE '^[[:space:]]*$' | head -1 || true)
  if printf '%s' "$FIRST_LINE" | grep -qE '^(WIP|wip|backup):'; then
    echo "[pre-commit-pipeline] pipeline skipped (WIP commit)" >&2
    exit 0
  fi
fi

# pipeline_enforce owns the order (documented there). At pre-commit stage
# MSG_FILE is empty, so the fix-commit regression check is a no-op there; the
# evidence_required check still applies.
COMMIT_MSG_FIRSTLINE=$(head -1 "$MSG_FILE" 2>/dev/null || true)
if ! pipeline_enforce "commit" "pre-commit-pipeline(git)" "$COMMIT_MSG_FIRSTLINE"; then
  echo "To save incomplete work without the pipeline, bypass with:" >&2
  echo "  PIPELINE_SKIP=1 git commit -m \"...\"" >&2
  exit 1
fi

exit 0
