#!/usr/bin/env bash
# session-pipeline-status.sh — SessionStart hook
# 靜默版：只在 dirty diff + stale/missing marker 時印一行提示
# 乾淨 repo 或 marker 新 → 完全靜默
set -euo pipefail
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"   # 在 cd 到 repo 之前解析，相對路徑呼叫也找得到 lib

# --- plugin cache drift 檢查 -------------------------------------------------
# Claude 載入的是 cache 副本（CLAUDE_PLUGIN_ROOT），真本在 peter-claude-plugins。
# 改了真本卻沒重裝 plugin 時，新規則對 agent 等於不存在——2026-08-14 就踩過：
# cache 的 verify-tests SKILL.md 缺整段「Evidence 規則」，agent 不知道要寫
# evidence_required，但 guard 照擋，變成「被擋了卻不知道該補什麼」。
# 比內容不比版本號：那次兩邊 plugin.json 都是 0.1.0，版本比對抓不到。
# 這段刻意放在 git repo 檢查之前——drift 跟 repo 乾不乾淨無關。
SRC_ROOT="$HOME/peter-claude-plugins/plugins/pre-commit-pipeline"
CACHE_ROOT="${CLAUDE_PLUGIN_ROOT:-}"
if [ -n "$CACHE_ROOT" ] && [ -d "$SRC_ROOT" ] && [ "$CACHE_ROOT" != "$SRC_ROOT" ]; then
  DRIFT=$(diff -rq "$SRC_ROOT" "$CACHE_ROOT" --exclude='.in_use' 2>/dev/null || true)
  if [ -n "$DRIFT" ]; then
    {
      echo "[pre-commit-pipeline] ⚠ plugin cache drift — Claude 讀的是舊副本，真本的新規則不會生效"
      echo "$DRIFT" | sed 's/^/    /' | head -10
      echo "  修復：rsync -a --exclude='.git' --exclude='.in_use' \"$SRC_ROOT/\" \"$CACHE_ROOT/\""
      echo "  （或用 /plugin 重裝 pre-commit-pipeline）"
    }  # stdout：SessionStart 只把 stdout 加進 context，stderr 在 exit 0 時 agent 看不到
  fi
fi
# ----------------------------------------------------------------------------

# 不在 git repo → 靜默
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || true)
if [ -z "$REPO_ROOT" ]; then
  exit 0
fi

cd "$REPO_ROOT"

# Working tree 完全乾淨（沒 staged、沒 modified、沒 untracked）→ 靜默
if [ -z "$(git status --porcelain 2>/dev/null)" ]; then
  exit 0
fi

NOW_EPOCH=$(date +%s)

# 步驟清單與指令名都從 pipeline-steps.json 讀（gates.commit + help 的第一個字），不在這裡寫死
# shellcheck source=/dev/null
. "$PLUGIN_DIR/scripts/pipeline-lib.sh"
COMMIT_KEYS=$(pipeline_gate_steps commit 2>/dev/null | tr '\n' ' ' || true)
COMMIT_CMDS=""
for step in $COMMIT_KEYS; do
  cmd=$(pipeline_step_help "$step" "" 2>/dev/null | awk '{sub(/,$/, "", $1); print $1}')
  COMMIT_CMDS="${COMMIT_CMDS:+$COMMIT_CMDS, }${cmd:-/${step//_/-}}"
done
[ -n "$COMMIT_CMDS" ] || COMMIT_CMDS="(pipeline-steps.json 讀不到，見 README)"

# 沒 marker 檔、或是舊工作留下的過期檔（pipeline_read_state 回 {}）→ 提示需要跑哪些
STATE=$(pipeline_read_state "$REPO_ROOT" 2>/dev/null)
if [ "$STATE" = "{}" ]; then
  cat <<EOF
[pre-commit-pipeline] uncommitted changes detected, no pipeline markers yet.
  next commit will require: ${COMMIT_CMDS}
EOF
  exit 0
fi

# 有 marker 檔 → 算最新 marker 時間
LATEST_EPOCH=0
for step in $COMMIT_KEYS; do
  TS=$(jq -r --arg s "$step" '.[$s].done_at // .[$s].verified_at // empty' <<< "$STATE" 2>/dev/null || true)
  if [ -n "$TS" ]; then
    EPOCH=$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$TS" +%s 2>/dev/null || echo 0)
    if [ "$EPOCH" -gt "$LATEST_EPOCH" ]; then
      LATEST_EPOCH=$EPOCH
    fi
  fi
done

# 全沒 marker
if [ "$LATEST_EPOCH" -eq 0 ]; then
  echo "[pre-commit-pipeline] uncommitted changes, no markers yet — next commit will require: ${COMMIT_CMDS}"
  exit 0
fi

AGE=$((NOW_EPOCH - LATEST_EPOCH))
if [ "$AGE" -gt 86400 ]; then
  AGE_DAYS=$((AGE / 86400))
  echo "[pre-commit-pipeline] uncommitted changes, last pipeline run ${AGE_DAYS}d ago (stale)."
  echo "  next commit will re-run: ${COMMIT_CMDS}"
fi
# marker 新 → 靜默（即使 dirty diff 也不亂講話）
