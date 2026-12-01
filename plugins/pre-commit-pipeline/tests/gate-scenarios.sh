#!/usr/bin/env bash
# gate-scenarios.sh — 閘門判定的情境測試（可重跑，不碰任何真實 repo）
#
# 每個情境開一個全新的暫存 git repo，製造特定的 marker / staged 內容形狀，
# 直接呼叫 pipeline_eval_gate 斷言放行或擋下；情境 A、B 另外裝上 git hook
# 走真正的 `git commit` 端到端驗證（確認 lib 的改動確實傳導到 git 層）。
#
# 跑法：bash <這個外掛>/tests/gate-scenarios.sh
# 外掛位置由腳本自身推導，所以在 worktree 裡也能跑（不會誤用主 checkout 的版本）。
set -uo pipefail

# 帶著 PIPELINE_SKIP=1 進來（README 教的繞過方式，很容易殘留在同一個 shell 裡）會讓
# 端到端斷言變成假綠／假紅：A 是靠繞過而不是閘門放行，B 的「應該被擋」則永遠失敗。
# promote-plugin.sh 會跑這支，所以剛用過繞過的 shell 直接上線就會踩到。
unset PIPELINE_SKIP

PLUGIN="${PIPELINE_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MARK="$PLUGIN/scripts/pipeline-mark-done.sh"
HASH_SH="$PLUGIN/scripts/compute-staged-hash.sh"
WORK="${TMPDIR:-/tmp}/pipeline-gate-scenarios-$$"
mkdir -p "$WORK"

FAILED=0
pass() { echo "  ✓ $1"; }
fail() { echo "  ✗ $1"; FAILED=$((FAILED + 1)); }

# 每個情境一個乾淨 repo。lint-staged 不存在 → mark-done 不會有預先格式化的延遲。
new_repo() {
  local d="$WORK/$1"
  rm -rf "$d"; mkdir -p "$d/.claude"
  cd "$d" || exit 1
  git init -q .
  git config user.email t@t; git config user.name t
  git config commit.gpgsign false
  # 受管與否看這個設定，不看 .claude/（上面那個 mkdir 只是讓手寫 state 的情境有地方放）。
  # 情境 Y 會把它拿掉／改掉，證明沒設就不管。
  git config pre-commit-pipeline.mode full
  printf 'line1\nline2\nline3\n' > app.py
  git add app.py
  PIPELINE_SKIP=1 git commit -qm "init" --no-verify
}

# gate 的輸出與回傳碼，一次呼叫同時取得（跟 test-post-restart.sh 的 gate_run 同形狀）。
# 用子 shell 隔離，避免 lib 的變數殘留到下一個情境。
gate_run() {
  local g="${1:-commit}"
  GATE_OUT=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; pipeline_eval_gate "$g" "test" ) 2>&1 ) \
    && GATE_RC=0 || GATE_RC=$?
}

# 兩條執法路徑各自的結果。純文件豁免住在 guard 裡（在 pipeline_eval_gate 之前），
# 所以只用 gate_run 測不到它——兩條都要各自驗，否則會出現「lib 對了但某條路徑沒接上」。
guard_run() {   # $1 = pretooluse|gitnative, $2 = PreToolUse 看到的 commit 訊息（預設 docs: x）, $3 = 指令（預設 git commit -m）
  local layer="$1" msg="${2:-docs: x}" cmd="${3:-git commit -m}"
  case "$layer" in
    pretooluse)
      G_OUT=$(printf '{"tool_input":{"command":"%s \\"%s\\""}}' "$cmd" "$msg" \
        | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1) && G_RC=0 || G_RC=$? ;;
    gitnative)
      G_OUT=$(bash "$PLUGIN/hooks/git-commit-msg-guard.sh" 2>&1) && G_RC=0 || G_RC=$? ;;
  esac
}

# 建一份純文件的 staged diff（不蓋任何章）
stage_files() {
  local f
  for f in "$@"; do mkdir -p "$(dirname "$f")"; echo "內容 $f" >> "$f"; git add "$f"; done
}

# 產生 n 行內容附加到檔案並 stage
add_lines() {
  local file="$1" n="$2" tag="$3" i
  for ((i = 1; i <= n; i++)); do echo "$tag-$i" >> "$file"; done
  git add "$file"
}

echo "=== A) simplify@舊內容、review+tests@目前內容 → 放行（2026-09-20 的死結情境）==="
new_repo incident
add_lines app.py 10 A                      # 版本 A
bash "$MARK" simplify >/dev/null            # simplify 蓋在 A
add_lines app.py 8 B                        # review 指出問題後的修正 → 版本 B
bash "$MARK" review >/dev/null              # review + tests 蓋在 B
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
SIM_H=$(jq -r '.simplify.staged_hash' .claude/pipeline-state.json)
REV_H=$(jq -r '.review.staged_hash' .claude/pipeline-state.json)
[ "$SIM_H" != "$REV_H" ] && pass "前置條件成立：simplify 與 review 的 hash 確實不同" \
  || fail "前置條件不成立，這個情境沒測到東西"
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "gate 放行" || fail "gate 擋下了：$(printf "%s" "$GATE_OUT" | head -6)"
# 端到端：裝 git hook，走真正的 git commit
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
if git commit -qm "feat: x" 2>/dev/null; then pass "真實 git commit 通過"; else fail "真實 git commit 仍被擋"; fi

echo ""
echo "=== B) review 之後又加了超過上限的內容 → 擋下 ==="
new_repo stale-review
add_lines app.py 10 A
bash "$MARK" review >/dev/null              # review 蓋在 A
add_lines app.py 400 B                      # 遠超過 round_drift 的絕對上限
bash "$MARK" simplify >/dev/null            # simplify + tests 蓋在 B
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "gate 擋下" || fail "gate 放行了（review 沒看過 400 行新內容）"
printf '%s' "$GATE_OUT" | grep -q "re-run /review" && pass "訊息指出是 review 要重跑" || fail "訊息沒指出 review：$GATE_OUT"
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
if git commit -qm "feat: x" 2>/dev/null; then fail "真實 git commit 沒被擋"; else pass "真實 git commit 被擋"; fi

echo ""
echo "=== B2) review 之後的小修（8 行），security + tests 蓋在最終內容 → 放行 ==="
new_repo review-small-fix
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
bash "$MARK" review >/dev/null              # review 蓋在 A
add_lines app.py 8 B                        # security review 指出問題後的修正
bash "$MARK" security >/dev/null            # security + tests 蓋在 B
bash "$MARK" verify-tests >/dev/null
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "B2 gate 放行（小修不用重跑 review）" || fail "B2 gate 擋下了：$(printf "%s" "$GATE_OUT" | head -8)"

echo ""
echo "=== B3) 四個章都蓋好後又改 10 行 → 擋下，但只叫你重跑 security 與 tests ==="
new_repo all-marked-then-edit
add_lines app.py 10 A
for s in simplify review security verify-tests; do bash "$MARK" "$s" >/dev/null; done
add_lines app.py 10 B
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "B3 gate 擋下（security 與 tests 沒看過最終內容）" || fail "B3 gate 放行了"
printf '%s' "$GATE_OUT" | grep -q "re-run /security-review" && pass "B3 訊息要求重跑 security" || fail "B3 訊息沒要求 security：$GATE_OUT"
printf '%s' "$GATE_OUT" | grep -q "re-run /verify-tests" && pass "B3 訊息要求重跑 tests" || fail "B3 訊息沒要求 tests：$GATE_OUT"
printf '%s' "$GATE_OUT" | grep -qE "re-run /(review|simplify)" \
  && fail "B3 訊息仍叫人重跑 review 或 simplify：$GATE_OUT" || pass "B3 訊息沒有叫人重跑 review 或 simplify"
printf '%s' "$GATE_OUT" | grep -A3 "不用重跑" | grep -q "review" && pass "B3 訊息寫明 review 不用重跑" || fail "B3 訊息沒說 review 不用重跑：$GATE_OUT"

echo ""
echo "=== B4) 接 B3：只重蓋 security 與 tests → 放行 ==="
bash "$MARK" security >/dev/null
bash "$MARK" verify-tests >/dev/null
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "B4 gate 放行" || fail "B4 gate 擋下了：$(printf "%s" "$GATE_OUT" | head -8)"

echo ""
echo "=== B5) security 沒有跟著放寬：security 之後的小修 → 擋下 ==="
new_repo security-stays-strict
add_lines app.py 10 A
bash "$MARK" security >/dev/null            # security 蓋在 A
add_lines app.py 8 B
bash "$MARK" simplify >/dev/null
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "B5 gate 擋下" || fail "B5 gate 放行了（security 沒看過最終內容）"
printf '%s' "$GATE_OUT" | grep -q "re-run /security-review" && pass "B5 訊息要求重跑 security" || fail "B5 訊息沒要求 security：$GATE_OUT"

echo ""
echo "=== B6) 章蓋在空的 staged 內容上，之後才 stage 30 行 → 擋下（沒看過的不能背書）==="
# round 的上限以前只看「之後加了幾行」，不看這個步驟蓋章時看過多少。先跑 /review 再 git add、
# 或同一個 HEAD 上換做另一件事，章就蓋在跟最終內容無關的東西上，30 行整段沒人審卻在 40 行的
# 下限內。現在新增行數不得超過它蓋章時看過的行數。
new_repo marked-on-empty
bash "$MARK" simplify >/dev/null            # 兩個章都蓋在空的 staged diff 上
bash "$MARK" review >/dev/null
add_lines app.py 30 A
bash "$MARK" security >/dev/null
bash "$MARK" verify-tests >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "B6 gate 擋下" || fail "B6 gate 放行了（review 一行都沒看過）"
printf '%s' "$GATE_OUT" | grep -q "re-run /review" && pass "B6 訊息要求重跑 review" || fail "B6 訊息沒要求 review：$GATE_OUT"

echo ""
echo "=== B7) staged_tree 不是 hash（state 檔被改過）→ 不拿去當 git 參數，照擋 ==="
# staged_tree 直接接在 git diff 後面。寫成 --output=<檔名> 時 git 會把 numstat 寫進那個檔、
# stdout 變空，變動量算成 0，本來超過上限的 300 行就放行了。
new_repo tree-not-a-hash
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
bash "$MARK" review >/dev/null
add_lines app.py 300 B
bash "$MARK" security >/dev/null
bash "$MARK" verify-tests >/dev/null
jq '.simplify.staged_tree = "--output=leak.txt" | .review.staged_tree = "--output=leak.txt"' \
  .claude/pipeline-state.json > state.tmp && mv state.tmp .claude/pipeline-state.json
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "B7 gate 擋下" || fail "B7 gate 放行了（staged_tree 被當成 git 選項）"
[ ! -e leak.txt ] && pass "B7 沒有檔案被寫出來" || fail "B7 git 把輸出寫進了 leak.txt"

echo ""
echo "=== B8) 章蓋在後來整份拿掉的內容上 → 擋下（看過的行已經不在最終內容裡）==="
# B6 的另一半：同一個 HEAD 上換做另一件事。章看過 100 行，但那 100 行後來全部拿掉，
# 最終內容是另外 30 行。只比「看過幾行」會放行（100 ≥ 30），要比的是看過而且還在的行數。
new_repo marked-on-other-work
add_lines other.py 100 X
bash "$MARK" simplify >/dev/null
bash "$MARK" review >/dev/null
git rm -q --cached other.py
add_lines feature.py 30 A
bash "$MARK" security >/dev/null
bash "$MARK" verify-tests >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "B8 gate 擋下" || fail "B8 gate 放行了（review 看過的內容一行都不在最終內容裡）"
printf '%s' "$GATE_OUT" | grep -q "re-run /review" && pass "B8 訊息要求重跑 review" || fail "B8 訊息沒要求 review：$GATE_OUT"

echo ""
echo "=== C) 完全沒蓋 simplify → 擋下 ==="
new_repo no-simplify
add_lines app.py 10 A
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "gate 擋下" || fail "gate 放行了"
printf '%s' "$GATE_OUT" | grep -q "simplify" && pass "訊息列出缺少的 simplify" || fail "訊息沒提 simplify：$GATE_OUT"

echo ""
echo "=== C2) 沒蓋 security → 擋下且指名 /security-review；用別名 security-review 蓋章後放行 ==="
new_repo no-security
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "C2 缺 security 章 → 擋下" || fail "C2 缺 security 卻放行"
printf '%s' "$GATE_OUT" | grep -q "security-review" && pass "C2 訊息指名 /security-review" || fail "C2 訊息沒指名 security-review：$GATE_OUT"
bash "$MARK" security-review >/dev/null
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "C2 用別名 security-review 蓋章後放行" || fail "C2 蓋章後仍被擋：$GATE_OUT"

echo ""
echo "=== D) HEAD 已換（章屬於上一輪）→ 擋下 ==="
new_repo head-moved
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null             # simplify 蓋在 HEAD0 / 版本 A
PIPELINE_SKIP=1 git commit -qm "WIP: 上一輪" --no-verify   # HEAD 前進
add_lines app.py 8 B
bash "$MARK" review >/dev/null               # review + tests 蓋在 HEAD1 / 版本 B
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "gate 擋下（跨輪的 simplify 章不算數）" || fail "gate 放行了：跨輪的章被採信"
printf '%s' "$GATE_OUT" | grep -q "simplify" && pass "訊息要求重跑 simplify" || fail "訊息沒提 simplify：$GATE_OUT"

echo ""
echo "=== E) 舊格式 state（沒有 first_marked_head / staged_tree）→ 不報錯 ==="
new_repo legacy
add_lines app.py 10 A
H=$(bash "$HASH_SH")
NOW=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
cat > .claude/pipeline-state.json <<JSON
{
  "simplify": {"done_at": "$NOW", "staged_hash": "$H"},
  "review":   {"done_at": "$NOW", "staged_hash": "$H"},
  "security": {"done_at": "$NOW", "staged_hash": "$H"},
  "tests":    {"verified_at": "$NOW", "staged_hash": "$H"}
}
JSON
gate_run commit
printf '%s' "$GATE_OUT" | grep -qiE 'jq: error|parse error|unbound variable|syntax error' \
  && fail "舊格式 state 造成錯誤輸出：$GATE_OUT" || pass "舊格式 state 不報錯"
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "舊格式 + hash 全相符 → 放行（行為與改動前相同）" || fail "舊格式被擋：$GATE_OUT"
# 舊格式 + simplify hash 過期 → 沒有 staged_tree 可算變動量，必須退回嚴格比對
add_lines app.py 3 B
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "舊格式且 simplify hash 過期 → 退回嚴格比對並擋下" || fail "舊格式被放寬了：$GATE_OUT"

echo ""
echo "=== F) simplify 之後的變動量超過上限 → 擋下並印出數字 ==="
new_repo drift
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
add_lines app.py 400 B                       # 遠超過絕對上限
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "gate 擋下" || fail "gate 放行了 400 行未經 simplify 的內容"
printf '%s' "$GATE_OUT" | grep -qE '[0-9]+ 行' && pass "訊息印出實際行數與上限" || fail "訊息沒有數字：$GATE_OUT"

echo ""
echo "=== G) simplify 章超過 24 小時 → 擋下 ==="
new_repo aged
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
add_lines app.py 5 B
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
OLD=$(date -u -r $(( $(date +%s) - 90000 )) +"%Y-%m-%dT%H:%M:%SZ")
jq --arg o "$OLD" '.simplify.done_at = $o | .simplify.first_marked_at = $o' \
  .claude/pipeline-state.json > .claude/s.tmp && mv .claude/s.tmp .claude/pipeline-state.json
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "超過 24 小時的 simplify 章不算數" || fail "過期的章被採信"

echo ""
echo "=== H) round 步驟後面沒有 content 步驟 → 退回嚴格比對 ==="
new_repo lonely
cat > steps.json <<'JSON'
{
  "gates": { "commit": ["simplify"] },
  "aliases": { "simplify": "simplify" },
  "help": { "simplify": "/simplify, then: {MARK} simplify" },
  "binding": { "simplify": "round" },
  "round_drift": { "floor_lines": 40, "ratio_percent": 30, "max_lines": 200 }
}
JSON
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
add_lines app.py 3 B
rc=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps.json" pipeline_eval_gate commit test >/dev/null 2>&1 ); echo $? )
[ "$rc" != "0" ] && pass "沒有後續 content 步驟時不放寬" || fail "沒人看過最終內容卻放行"


echo ""
echo "=== J) round_drift 的排除路徑不計入變動量 ==="
new_repo docsonly
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
mkdir -p docs
add_lines docs/notes.md 300 D                # 遠超過上限，但在 exclude_paths 裡
add_lines TODOS.md 50 T                      # 帳本同樣不計（house rule 要求同 commit 更新）
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "exclude_paths 內的變動不計入" || fail "排除路徑被計入了：$(printf "%s" "$GATE_OUT" | head -6)"

# 反面：沒有列在 exclude_paths 裡的 .md 是產品內容，必須計入。第一版把 `*.md` 整批
# 排除，於是「簡化完再重寫 300 行 SKILL.md」drift 算出來是 0 —— 閘門對這個 repo
# 自己的主要檔案型態完全是盲的。
new_repo product-md
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
add_lines SKILL.md 300 S
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
gate_run commit
{ { gate_run commit; [ "$GATE_RC" != "0" ]; } && printf '%s' "$GATE_OUT" | grep -q "simplify"; } \
  && pass "沒被排除的 .md（產品內容）計入變動量並擋下" || fail "產品型 .md 沒被計入：$GATE_OUT"

echo ""
echo "=== K) 四個章同秒連打 → 放行（5 秒批次規則已移除）==="
new_repo batch
add_lines app.py 10 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
SPREAD=$(jq -r '[.simplify.first_marked_at, .review.first_marked_at, .security.first_marked_at, .tests.first_marked_at] | unique | length' .claude/pipeline-state.json)
[ "$SPREAD" = "1" ] && pass "前置條件成立：四個章落在同一秒" || echo "  · 四個章不在同一秒（機器較慢），情境仍有效"
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "gate 放行" || fail "同秒連打仍被擋：$(printf "%s" "$GATE_OUT" | head -6)"

echo ""
echo "=== M) 以刪除為主的修正 → 只算新增側，放行 ==="
# 變動量刻意只算新增側：被刪掉的行是 simplify 看過、而且現在已經不存在的內容。
# 沒有這個情境的話，把度量改成「新增+刪除」整套測試仍然全綠 —— 而那會讓「review 之後
# 刪掉一大段」這種最該鼓勵的修正被擋下。
new_repo deletion
add_lines app.py 300 A
bash "$MARK" simplify >/dev/null
# 刪掉 250 行、只加 5 行：新增側 5（遠低於上限），加總側 255（會超過）
head -55 app.py > app.tmp && mv app.tmp app.py
add_lines app.py 5 B
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
# 先確認這個情境真的長成「新增側小、刪除側大」，否則它測不到要測的東西
SIM_TREE=$(jq -r '.simplify.staged_tree' .claude/pipeline-state.json)
DRIFT=$(git diff --cached --numstat "$SIM_TREE" -- app.py)
D_ADD=$(echo "$DRIFT" | awk '{print $1+0}'); D_DEL=$(echo "$DRIFT" | awk '{print $2+0}')
{ [ "$D_ADD" -lt 40 ] && [ "$D_DEL" -gt 200 ]; } \
  && pass "前置條件成立：simplify 之後新增 $D_ADD 行、刪除 $D_DEL 行" \
  || fail "前置條件不成立（新增 ${D_ADD}／刪除 ${D_DEL}），這個情境沒測到東西"
gate_run commit
[ "$GATE_RC" = "0" ] && pass "刪除為主的修正放行（加總側 $((D_ADD + D_DEL)) 行會超過上限）" \
  || fail "刪除被計入變動量：$(printf '%s' "$GATE_OUT" | head -6)"

echo ""
echo "=== L) staged_tree 指向不存在的物件（被 gc 清掉）→ 退回嚴格比對 ==="
new_repo gone-tree
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
add_lines app.py 5 B
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
{ gate_run commit; [ "$GATE_RC" = "0" ]; } && pass "前置條件成立：tree 還在時放行" || fail "前置條件不成立"
jq '.simplify.staged_tree = "0000000000000000000000000000000000000000"' \
  .claude/pipeline-state.json > .claude/s.tmp && mv .claude/s.tmp .claude/pipeline-state.json
{ gate_run commit; [ "$GATE_RC" != "0" ]; } && pass "算不出變動量 → 擋下（不 fail open）" || fail "tree 失蹤卻放行：$GATE_OUT"
printf '%s' "$GATE_OUT" | grep -qiE 'fatal|jq: error' && fail "有裸露的 git/jq 錯誤訊息：$GATE_OUT" || pass "沒有裸露的錯誤訊息"

echo ""
echo "=== N) 設定的邊界值不能讓閘門自己炸掉 ==="
# 這台機器的 /bin/bash 是 3.2，空陣列在 set -u 下展開就是 unbound variable；
# 而「把 exclude_paths 收成 []」是 README 教人調整清單時最自然的一步。
new_repo cfg-edge
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
add_lines app.py 5 B
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
for bad in '[]' '"docs/**"' '{}'; do
  jq --argjson v "$bad" '.round_drift.exclude_paths = $v' "$PLUGIN/pipeline-steps.json" > steps-edge.json
  out=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-edge.json" \
    pipeline_eval_gate commit test ) 2>&1 || true )
  printf '%s' "$out" | grep -q "unbound variable" \
    && { fail "exclude_paths=$bad 讓 lib 噴 unbound variable"; break; }
done
printf '%s' "$out" | grep -q "unbound variable" || pass "exclude_paths 是 []／字串／物件都不會炸"

for bad in '"30.5"' '"abc"' 'null'; do
  jq --argjson v "$bad" '.round_drift.ratio_percent = $v' "$PLUGIN/pipeline-steps.json" > steps-edge.json
  out=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-edge.json" \
    pipeline_eval_gate commit test ) 2>&1 || true )
  printf '%s' "$out" | grep -qE "syntax error|unbound variable|invalid arithmetic" \
    && { fail "ratio_percent=$bad 讓 lib 噴 bash 錯誤：$out"; break; }
done
printf '%s' "$out" | grep -qE "syntax error|unbound variable|invalid arithmetic" \
  || pass "round_drift 的值不是整數時退回預設，不噴 bash 錯誤"

echo ""
echo "=== O) index 有衝突時 staged_tree 必須被刪掉，不是沿用上一次的 ==="
# README 說「衝突時省略這個欄位，gate 退回嚴格比對」。實作若只是「不寫」，舊的 tree
# 會留在 marker 裡，於是 hash 是新的、tree 是舊的，drift 量到錯的基準。
new_repo conflict-tree
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
OLD_TREE=$(jq -r '.simplify.staged_tree' .claude/pipeline-state.json)
add_lines app.py 300 B
# 造一個真正未合併的 index（同一路徑三個 stage）
BLOB=$(git hash-object -w app.py)
git rm -q --cached app.py
printf '100644 %s 1\tapp.py\n100644 %s 2\tapp.py\n100644 %s 3\tapp.py\n' "$BLOB" "$BLOB" "$BLOB" \
  | git update-index --index-info
bash "$MARK" simplify >/dev/null 2>&1 || true
HAS_TREE=$(jq -r 'if (.simplify | has("staged_tree")) then "yes" else "no" end' .claude/pipeline-state.json)
NEW_TREE=$(jq -r '.simplify.staged_tree // ""' .claude/pipeline-state.json)
{ [ "$HAS_TREE" = "no" ] || [ "$NEW_TREE" != "$OLD_TREE" ]; } \
  && pass "write-tree 失敗時不會留下上一輪的 staged_tree" \
  || fail "staged_tree 還停在舊值 ${OLD_TREE}，但 staged_hash 已經換了"

echo ""
echo "=== Q) 純文件的 commit 免三個章 ==="

# Q1 — 全是 docs/*.md、零個章 → 放行並印說明
new_repo docsonly-pass
stage_files docs/guide.md docs/adr/0001-x.md
guard_run pretooluse
{ [ "$G_RC" = "0" ] && printf '%s' "$G_OUT" | grep -q "docs-only"; } \
  && pass "Q1 全 docs/*.md 無章 → 放行並印說明" || fail "Q1 被擋或沒印說明（rc=${G_RC}）：$G_OUT"

# Q2 — 純文件混一個 .ts → 照常擋
new_repo docsonly-mixed
stage_files docs/guide.md src/app.ts
guard_run pretooluse
[ "$G_RC" != "0" ] && pass "Q2 混一個 .ts → 照常擋" || fail "Q2 有程式碼卻豁免了"

# Q3/Q4/Q9 — 文件形狀、但內容就是 agent 指令 → 擋，而且訊息要指名是哪個檔。
# 巢狀 .claude/ 那筆是 :(glob) 換掉雙寫樣式後才涵蓋到的：舊的 '.claude/**' 只命中
# 頂層，apps/x/.claude/skills/** 會整個漏掉。
for f in CLAUDE.md plugins/p/skills/x/SKILL.md skills/verify-feature/reference.md \
         apps/x/.claude/skills/d/SKILL.md docs/AGENTS.md; do
  new_repo "docsonly-instr-$(echo "$f" | tr '/.' '--')"
  stage_files "$f"
  guard_run pretooluse
  { [ "$G_RC" != "0" ] && printf '%s' "$G_OUT" | grep -qF "$f"; } \
    && pass "Q3/4/9 指令類 $f → 擋且訊息指名" || fail "Q3/4/9 $f 沒擋或沒指名（rc=${G_RC}）：$G_OUT"
done

# Q5 — 舊 JSON 沒有 docs_only 鍵 → 不豁免、不報錯
new_repo docsonly-legacyjson
stage_files docs/guide.md
jq 'del(.docs_only)' "$PLUGIN/pipeline-steps.json" > steps-nodocs.json
out=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-nodocs.json" \
  pipeline_docs_only_exempt commit test ) 2>&1 ) && rc=0 || rc=$?
{ [ "$rc" != "0" ] && ! printf '%s' "$out" | grep -qiE 'jq: error|unbound|syntax error'; } \
  && pass "Q5 舊 JSON 無 docs_only → 不豁免且不報錯" || fail "Q5 rc=$rc out=$out"

# Q6 — 端到端：真實 git commit 一正一反
new_repo docsonly-e2e-pass
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
stage_files docs/guide.md
if git commit -qm "docs: 只改文件" 2>/dev/null; then pass "Q6a 純文件的真實 commit 通過" ; else fail "Q6a 純文件的真實 commit 被擋"; fi
new_repo docsonly-e2e-block
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
stage_files docs/guide.md src/app.ts
if git commit -qm "feat: 混程式碼" 2>/dev/null; then fail "Q6b 含程式碼卻 commit 成功"; else pass "Q6b 含程式碼的真實 commit 被擋"; fi

# Q7 — 兩條路徑行為一致（同一份純文件 staged diff）
new_repo docsonly-layers
stage_files docs/guide.md
guard_run pretooluse; RC_PRE=$G_RC
guard_run gitnative;  RC_GIT=$G_RC
{ [ "$RC_PRE" = "0" ] && [ "$RC_GIT" = "0" ]; } \
  && pass "Q7 PreToolUse 與 git-native 兩條路徑都放行" || fail "Q7 兩條路徑不一致（pretooluse=$RC_PRE gitnative=${RC_GIT}）"

# Q8/Q15 — 根本不是文件形狀 → 擋。舊的 ^docs/ regex 會把 docs/ 底下的所有東西當文件，
# 而 platform 的 docs/ 底下有 16 個 .ts、59 個 json（含驅動 evidence 規則的 config.yaml）；
# requirements.txt 則是「*.txt 進過初稿又拿掉」的理由。
for f in docs/tools/gen.ts docs/verification/config.yaml requirements.txt; do
  new_repo "docsonly-notdoc-$(echo "$f" | tr '/.' '--')"
  stage_files "$f"
  guard_run pretooluse
  [ "$G_RC" != "0" ] && pass "Q8/15 非文件 $f → 擋" || fail "Q8/15 $f 被當成文件豁免"
done

# Q10 — .md 配一張 .png → 放行（ADR 配圖是常態）
new_repo docsonly-asset
stage_files docs/adr/0002-y.md docs/adr/img.png
guard_run pretooluse
[ "$G_RC" = "0" ] && pass "Q10 md 配惰性素材 → 放行" || fail "Q10 配圖破壞了豁免：$G_OUT"

# Q11 — docs_only.gates 是活的資料：同一份 docs-only diff，把 commit 從 gates 拿掉就不再豁免。
#       沒有這一筆，lib 裡的 gate 比對刪掉測試也不會紅（「改資料就能改行為」變成空話）。
new_repo docsonly-gates
stage_files docs/guide.md
jq '.docs_only.gates = []' "$PLUGIN/pipeline-steps.json" > steps-nogates.json
rc=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-nogates.json" \
  pipeline_docs_only_exempt commit test >/dev/null 2>&1 ); echo $? )
[ "$rc" != "0" ] && pass "Q11 docs_only.gates 不含 commit → 不豁免（接線是活的）" \
  || fail "Q11 改了 gates 卻沒生效（rc=${rc}）"

# Q12 — 今天的真實案例 (a)：~/.agents 只改 AGENTS.md / AGENTS-reference.md / CHANGELOG.md
#       AGENTS*.md 是 agent 規則本身，該審 → 擋
new_repo docsonly-agentsmd
stage_files AGENTS.md AGENTS-reference.md CHANGELOG.md
guard_run pretooluse
{ [ "$G_RC" != "0" ] && printf '%s' "$G_OUT" | grep -q "AGENTS"; } \
  && pass "Q12 只改 AGENTS*.md + CHANGELOG → 擋且指名 AGENTS" || fail "Q12 改 agent 規則卻免審：$G_OUT"

# Q13 — 今天的真實案例 (b)：platform 的純文件形狀 → 放行
new_repo docsonly-platform
stage_files TODOS.md docs/INDEX.md docs/design/plan.md \
  docs/design-system/tokens/README.md docs/design-system/tokens/assets/logo.svg
guard_run pretooluse
[ "$G_RC" = "0" ] && pass "Q13 platform 的純文件形狀（含 svg）→ 放行" || fail "Q13 被擋：$G_OUT"

# Q14 — 變動量的 exclude_paths 也不能把 docs/ 底下的程式碼當文件
new_repo docsonly-driftts
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
mkdir -p docs/tools
add_lines docs/tools/gen.ts 300 D
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
gate_run commit
[ "$GATE_RC" != "0" ] && pass "Q14 simplify 後改 300 行 docs/*.ts → 計入變動量並擋下" \
  || fail "Q14 docs/ 底下的程式碼沒計入變動量"

echo ""
echo "=== S) evidence 硬檢查真的有跑（之前整份測試從沒讓它做事）==="
# 整份 gate-scenarios 以前沒有任何情境寫過 .tests 的 evidence 欄位，於是
# pipeline_check_evidence 一律在 `[ -f state ] || return 0` 早退。結果是「豁免要短路
# evidence」這條最要緊的性質零覆蓋：把 evidence 搬到豁免之前、或把 evidence_gates
# 改成空陣列，破壞了測試都照樣全綠。
break_evidence() {   # 讓 .tests 指向一個不存在的證據檔
  jq '.tests.evidence_required = ["render"] | .tests.evidence = {"render": "docs/nope.png"}' \
    .claude/pipeline-state.json > .claude/s.tmp && mv .claude/s.tmp .claude/pipeline-state.json
}

# S1 — 純文件 + 壞掉的證據 + fix(docs) 訊息 → 仍然放行（豁免有短路 evidence）
new_repo evidence-exempt
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
break_evidence
git reset -q HEAD app.py && git checkout -q -- app.py 2>/dev/null || true
stage_files docs/guide.md
out=$(echo '{"tool_input":{"command":"git commit -m \"fix(docs): 錯字\""}}' \
  | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1) && rc=0 || rc=$?
[ "$rc" = "0" ] && pass "S1 純文件豁免時 evidence 不會擋（fix(docs) 也不用補 regression）" \
  || fail "S1 豁免沒有短路 evidence（rc=${rc}）：$out"

# S2 — 非純文件 + 章齊全 + 壞掉的證據 → commit 擋下（evidence 確實在跑）
new_repo evidence-commit
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
break_evidence
guard_run pretooluse
{ [ "$G_RC" != "0" ] && printf '%s' "$G_OUT" | grep -q "evidence"; } \
  && pass "S2 commit gate 會跑 evidence 並擋下壞證據" || fail "S2 evidence 沒跑（rc=${G_RC}）：$G_OUT"

# S3 — 同一份壞證據，evidence_gates 不列 commit → 放行。證明 evidence_gates 是活的資料：
#      原本靠 ship gate 走到「不跑 evidence」這條分支，/ship gate 移除後改用改資料的方式驗。
jq '.evidence_gates = []' "$PLUGIN/pipeline-steps.json" > steps-noevidence.json
rc=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-noevidence.json" \
  pipeline_enforce commit test >/dev/null 2>&1 ); echo $? )
[ "$rc" = "0" ] && pass "S3 evidence_gates 不含 commit → 不跑 evidence（接線是活的）" \
  || fail "S3 改了 evidence_gates 卻沒生效（rc=${rc}）"

# S4 — 刪掉 exclude_paths 這個鍵 → 不得有硬編 fallback 頂替（上一輪那份 fallback
#      在 JSON 收窄後沒跟上，是「兩份清單各自漂移」的實例）
new_repo exclude-nokey
add_lines app.py 10 A
bash "$MARK" simplify >/dev/null
mkdir -p docs
add_lines docs/notes.md 300 D
bash "$MARK" review >/dev/null
bash "$MARK" verify-tests >/dev/null
bash "$MARK" security >/dev/null
jq 'del(.round_drift.exclude_paths)' "$PLUGIN/pipeline-steps.json" > steps-nokey.json
rc=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-nokey.json" \
  pipeline_eval_gate commit test >/dev/null 2>&1 ); echo $? )
[ "$rc" != "0" ] && pass "S4 沒有 exclude_paths 鍵 → 什麼都不排除（無硬編 fallback）" \
  || fail "S4 有東西頂替了缺少的設定"

# S5 — 空的 staged diff 不豁免（README 明講、但原本零覆蓋）
new_repo empty-staged
guard_run pretooluse
[ "$G_RC" != "0" ] && pass "S5 空的 staged diff 不豁免" || fail "S5 空 diff 被當成純文件放行"

# S6 — evidence_gates 壞掉時要往「多檢查」倒，不能靜默關閉 evidence
new_repo evidence-badcfg
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
break_evidence
for bad in '{}' '"commit"' 'null'; do
  jq --argjson v "$bad" '.evidence_gates = $v' "$PLUGIN/pipeline-steps.json" > steps-badev.json
  rc=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-badev.json" \
    pipeline_enforce commit test >/dev/null 2>&1 ); echo $? )
  [ "$rc" = "0" ] && { fail "S6 evidence_gates=$bad 讓 evidence 靜默不跑"; break; }
done
[ "$rc" != "0" ] && pass "S6 evidence_gates 型別壞掉時仍會跑 evidence（fail-closed）"

echo ""
echo "=== T) 豁免的 fail-open 面（對抗式審查抓到的四個 P0）==="

# T1 — git commit -a：PreToolUse 在 git 之前評估，只看得到 index；-a 會把 worktree
#      的改動在 commit 當下併進去。docs-only 的 index + `git commit -am` 曾經讓帶著
#      程式碼的 commit 整個免審（改動前是擋的，所以這是新開的洞）。
new_repo exempt-commit-a
stage_files docs/guide.md
echo "function BACKDOOR() {}" >> app.py     # 改了但沒 stage
out=$(echo '{"tool_input":{"command":"git commit -am \"docs: tweak\""}}' \
  | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1) && rc=0 || rc=$?
[ "$rc" != "0" ] && pass "T1 git commit -a 不吃豁免" || fail "T1 -a 讓未 stage 的程式碼免審"
for form in 'git commit --amend' 'git commit -i docs/guide.md' 'git commit -- docs/guide.md' \
            'git --no-pager commit -- docs/guide.md'; do
  out=$(echo "{\"tool_input\":{\"command\":\"$form\"}}" \
    | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1) && rc=0 || rc=$?
  [ "$rc" != "0" ] && pass "T1 $form 不吃豁免" || fail "T1 $form 讓 index 以外的內容免審"
done
#      同一條 -am，訊息超過 pipe buffer（64 KB）。pipefail 之下 `printf … | grep -q` 在 grep 提早
#      命中時會被讀成沒命中（printf 吃 SIGPIPE，那個狀態蓋過 grep 的 0），-a 就偵測不到，
#      帶著程式碼的 commit 又拿到豁免。小訊息測不出來，所以單獨一條。訊息要多行：-am 在第一行，
#      grep 讀到第一行就命中離開，後面還有 80 KB 沒寫完；整條只有一行的話 grep 會把它讀完，重現不了。
BIG=$(yes 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' | head -2000)
out=$(jq -n --arg c "git commit -am \"docs: tweak\" -m \"$BIG\"" '{tool_input:{command:$c}}' \
  | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1) && rc=0 || rc=$?
[ "$rc" = "2" ] && pass "T1 git commit -am 帶 80 KB 多行訊息 → 一樣不吃豁免" || fail "T1 大訊息讓 -a 偵測失效而免審（rc=${rc}）"
unset BIG

# T2 — 舊版 git（不支援 :(exclude)/:(glob)）：所有 pathspec 都會被拒絕，而「沒有輸出」
#      若被讀成「沒有非文件檔」，純程式碼的 commit 會被判定成純文件並整個放行。
new_repo exempt-old-git
stage_files src/app.ts
mkdir -p fakebin
cat > fakebin/git <<'SHIM'
#!/bin/bash
for a in "$@"; do case "$a" in ':(exclude)'*|':(glob'*) echo "fatal: unsupported magic" >&2; exit 128 ;; esac; done
exec /usr/bin/git "$@"
SHIM
chmod +x fakebin/git
rc=$( ( export PATH="$PWD/fakebin:$PATH"; . "$PLUGIN/scripts/pipeline-lib.sh"; \
  pipeline_docs_only_exempt commit test >/dev/null 2>&1 ); echo $? )
[ "$rc" != "0" ] && pass "T2 git 不支援 pathspec magic → 不豁免（fail-closed）" \
  || fail "T2 舊版 git 讓純程式碼的 commit 被當成純文件"

# T3 — instruction_paths 裡有一個非字串：jq 的 @tsv 會中途 abort，若只看輸出不看
#      退出碼，指令清單會變成空的 → 只改 CLAUDE.md 也會被豁免。
new_repo exempt-badjson
stage_files CLAUDE.md
jq '.docs_only.instruction_paths = [{"oops":1}, ":(glob,icase)**/CLAUDE.md"]' \
  "$PLUGIN/pipeline-steps.json" > steps-badinstr.json
rc=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"; PIPELINE_STEPS_JSON="$PWD/steps-badinstr.json" \
  pipeline_docs_only_exempt commit test >/dev/null 2>&1 ); echo $? )
[ "$rc" != "0" ] && pass "T3 設定裡有壞元素 → 不豁免（不採信半份清單）" \
  || fail "T3 jq 中途失敗讓指令清單變空"

# T4 — 大小寫：macOS 的 Claude.md 與 CLAUDE.md 是同一個檔，但 git pathspec 預設分大小寫
new_repo exempt-case
stage_files Claude.md
guard_run pretooluse
[ "$G_RC" != "0" ] && pass "T4 Claude.md（大小寫變體）仍算指令類" || fail "T4 改個大小寫就免審"

# T5 — 其他 agent 生態的指令目錄
for f in .cursor/rules/x.md prompts/system.md .github/instructions/y.md .github/prompts/z.prompt.md; do
  new_repo "exempt-eco-$(echo "$f" | tr '/.' '--')"
  stage_files "$f"
  guard_run pretooluse
  [ "$G_RC" != "0" ] && pass "T5 $f 算指令類" || fail "T5 $f 被當成文件免審"
done

echo ""
echo "=== R) 結構不變式：guard 不得自己組合判定順序 ==="
# 「豁免要同時短路 evidence」以前靠三支 guard 各自記得順序＋註解。改成單一入口之後，
# 這條測試讓「忘記」會變紅：hooks/ 底下不該再直接出現那兩個函式。
BAD=$(grep -l -E 'pipeline_eval_gate|pipeline_check_evidence' "$PLUGIN"/hooks/*.sh 2>/dev/null || true)
[ -z "$BAD" ] && pass "hooks/ 只透過 pipeline_enforce 執法" \
  || fail "這些 guard 繞過了單一入口：$(echo "$BAD" | tr '\n' ' ')"
# macOS /bin/bash 3.2 在 UTF-8 locale 下把緊接的中文 byte 讀進變數名：$BRANCH 後面直接接全形括號，會變成
# 找 BRANCH\xef，set -u 直接中止（2026-10-26 promote-plugin.sh 第一行就死）。測試平常跑在
# C locale 下看不到，所以靜態檢查：$VAR 後面接非 ASCII 一律要寫成 ${VAR}。
BAD=$(cd "$PLUGIN" && LC_ALL=C grep -rnE '(^|[^\\])\$[A-Za-z_][A-Za-z0-9_]*[^ -~[:space:]]' --include='*.sh' . || true)
[ -z "$BAD" ] && pass "沒有 \$VAR 直接接中文的寫法（UTF-8 locale 下的 bash 3.2 會讀錯變數名）" \
  || fail "這些行要改成 \${VAR}：$BAD"

echo ""
echo "=== U) 不存在的 gate／讀不到的設定 → 擋下（fail-closed）==="
# 章齊全、內容相符，只有 gate 名稱或設定檔是壞的。修正前：guard 的 set -u 之下 bash 3.2 會在空的
# required 陣列上以 exit 1 結束（PreToolUse 只認 exit 2，等於放行），沒開 set -u 則直接 return 0。
new_repo unknown-gate
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
jq '.gates.commit = []' "$PLUGIN/pipeline-steps.json" > steps-emptygate.json
printf '{"gates": {"commit": ["simplify"' > steps-truncated.json
enforce_run() {   # $1 = shell 選項, $2 = gate, $3 = steps json（空＝外掛本身那份）
  U_OUT=$(PIPELINE_STEPS_JSON="${3:-$PLUGIN/pipeline-steps.json}" \
    bash -c "$1 . '$PLUGIN/scripts/pipeline-lib.sh'; pipeline_enforce '$2' test" 2>&1) && U_RC=0 || U_RC=$?
}
for opts in "" "set -euo pipefail;"; do
  tag="${opts:-無 set -u}"
  enforce_run "$opts" commit
  [ "$U_RC" = "0" ] && pass "U 前置條件：同一個入口走 commit 放行（${tag}）" || fail "U 前置條件不成立（${tag}）：$U_OUT"
  enforce_run "$opts" ship
  { [ "$U_RC" = "1" ] && printf '%s' "$U_OUT" | grep -q "unknown gate 'ship'"; } \
    && pass "U 未知 gate 擋下並指名（${tag}）" || fail "U 未知 gate 沒被擋（${tag}，rc=${U_RC}）：$U_OUT"
  enforce_run "$opts" commit "$PWD/steps-emptygate.json"
  { [ "$U_RC" = "1" ] && printf '%s' "$U_OUT" | grep -q "unknown gate 'commit'"; } \
    && pass "U gates.commit 是空陣列 → 擋下（${tag}）" || fail "U 空陣列沒被擋（${tag}，rc=${U_RC}）：$U_OUT"
  enforce_run "$opts" commit "$PWD/steps-truncated.json"
  { [ "$U_RC" = "1" ] && printf '%s' "$U_OUT" | grep -q "cannot read gate steps"; } \
    && pass "U 設定檔壞掉 → 擋下且說是讀不到設定、不是 gate 打錯（${tag}）" \
    || fail "U 壞設定的處理不對（${tag}，rc=${U_RC}）：$U_OUT"
done
# 使用者看得到的症狀在 hook 層：PreToolUse 只有 exit 2 才擋。壞設定修正前是 exit 1（放行）。
out=$(echo '{"tool_input":{"command":"git commit -m \"feat: x\""}}' \
  | PIPELINE_STEPS_JSON="$PWD/steps-truncated.json" bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1) && rc=0 || rc=$?
[ "$rc" = "2" ] && pass "U PreToolUse 拿到壞設定 → exit 2 擋下" || fail "U PreToolUse 沒擋（rc=${rc}）：$out"

echo ""
echo "=== V) hook 行程的 cwd 不是工具實際的 cwd（worktree session，2026-09-30 兩個 PR 被誤擋）==="
# 主 checkout：index 是空的。worktree：程式碼已 stage、三個章都蓋好。
# hook 行程停在主 checkout，payload 的 cwd 才是 Bash 工具實際所在的 worktree。
new_repo cwd-primary
PRIMARY="$PWD"
new_repo cwd-worktree
WT="$PWD"
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
guard_from_primary() {   # $1 = payload JSON
  ( cd "$PRIMARY" && printf '%s' "$1" | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1 )
}
out=$(guard_from_primary "{\"cwd\":\"$WT\",\"tool_input\":{\"command\":\"git commit -m \\\"feat: x\\\"\"}}") && rc=0 || rc=$?
[ "$rc" = "0" ] && pass "V1 依 payload 的 cwd 判定 worktree → 放行" || fail "V1 仍評估了 hook 行程所在的 repo（rc=${rc}）：$out"
out=$( ( export HOME="$WORK"; guard_from_primary '{"tool_input":{"command":"cd ~/cwd-worktree && git commit -m \"feat: x\""}}' ) ) && rc=0 || rc=$?
[ "$rc" = "0" ] && pass "V2 cd ~/<repo> 會展開 ~ → 放行" || fail "V2 ~ 沒展開（rc=${rc}）：$out"
# 反向：payload cwd 指向沒蓋章的 repo，一樣要擋（不能因為換了判定位置就放行）
cd "$WT" && git reset -q && echo "x" >> app.py && git add app.py
rm -f .claude/pipeline-state.json
out=$(guard_from_primary "{\"cwd\":\"$WT\",\"tool_input\":{\"command\":\"git commit -m \\\"feat: x\\\"\"}}") && rc=0 || rc=$?
[ "$rc" = "2" ] && pass "V3 payload cwd 的 repo 沒蓋章 → 擋下" || fail "V3 沒蓋章卻放行（rc=${rc}）：$out"

echo ""
echo "=== W) 狀態檔是別條工作線留下的 → 整份視為過期（桌面 app 重用 worktree 資料夾，2026-10-24／10-26）==="
enforce_run() {   # $1 = commit message first line, $2 = gate（預設 commit）, $3 = steps json（預設外掛那份）
  E_OUT=$( ( . "$PLUGIN/scripts/pipeline-lib.sh"
             PIPELINE_STEPS_JSON="${3:-$PLUGIN/pipeline-steps.json}" pipeline_enforce "${2:-commit}" test "$1" ) 2>&1 ) \
    && E_RC=0 || E_RC=$?
}
FAKE_HEAD=0123456789abcdef0123456789abcdef01234567

# W1 — 舊分支（只有一個 commit）蓋滿章、tests 帶著指向不存在截圖的 evidence 與 regression，
#      切到從 base 開的新分支。章是在 commit 之前蓋的，所以 first_marked_head 是 base——
#      新分支的祖先。這正是事故的形狀，只看祖先關係抓不到，要靠 branch 欄位。
new_repo stale-branch
BASE_BRANCH=$(git symbolic-ref --short HEAD)
git checkout -qb old-work
add_lines app.py 5 OLD
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
break_evidence
jq '.tests.regression = {"test": "tests/old.spec.ts"}' .claude/pipeline-state.json > .claude/s.tmp \
  && mv .claude/s.tmp .claude/pipeline-state.json
PIPELINE_SKIP=1 git commit -qm "feat: old" --no-verify
git checkout -q "$BASE_BRANCH" && git checkout -qb new-work
{ jq -e '.tests.evidence.render' .claude/pipeline-state.json >/dev/null \
  && git merge-base --is-ancestor "$(jq -r '.tests.first_marked_head' .claude/pipeline-state.json)" HEAD \
  && [ "$(jq -r '.tests.branch' .claude/pipeline-state.json)" = "old-work" ]; } \
  && pass "W1 前置條件：舊狀態檔還在、蓋章 HEAD 是新分支的祖先、branch=old-work" \
  || fail "W1 前置條件不成立，這個情境沒測到東西"
add_lines app.py 3 NEW
gate_run commit
{ [ "$GATE_RC" != "0" ] && printf '%s' "$GATE_OUT" | grep -q "Missing markers" \
  && printf '%s' "$GATE_OUT" | grep -q "忽略過期"; } \
  && pass "W1 舊章不算數，照「沒有 marker」擋下並說明原因" || fail "W1 gate 輸出不對（rc=${GATE_RC}）：$GATE_OUT"
[ "$(bash "$PLUGIN/scripts/read-marker.sh" tests 2>/dev/null)" = "null" ] \
  && pass "W1 read-marker 也看不到舊 tests" || fail "W1 read-marker 仍回傳舊 tests"
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null 2>&1; done
jq -e '(.tests.evidence // null) == null and (.tests.regression // null) == null' .claude/pipeline-state.json >/dev/null \
  && pass "W1 下一次寫入重建狀態檔，舊 evidence／regression 消失" || fail "W1 寫入後舊欄位還在：$(cat .claude/pipeline-state.json)"
enforce_run "feat: new"
[ "$E_RC" = "0" ] && pass "W1 重跑三步後放行（不被舊截圖擋）" || fail "W1 仍被擋：$E_OUT"
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
git add .gitignore
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null 2>&1; done
if git commit -qm "feat: new" 2>/dev/null; then pass "W1 真實 git commit 通過"; else fail "W1 真實 git commit 被擋"; fi

# W1b — 舊格式（沒有 branch 欄位）且蓋章 HEAD 在另一條分支上 → 靠祖先關係判定過期
new_repo stale-foreign-head
BASE_BRANCH=$(git symbolic-ref --short HEAD)
git checkout -qb old-work
add_lines app.py 5 OLD
PIPELINE_SKIP=1 git commit -qm "feat: old 1" --no-verify
add_lines app.py 3 OLD2
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
break_evidence
jq 'with_entries(.value |= del(.branch))' .claude/pipeline-state.json > .claude/s.tmp \
  && mv .claude/s.tmp .claude/pipeline-state.json
PIPELINE_SKIP=1 git commit -qm "feat: old 2" --no-verify
git checkout -q "$BASE_BRANCH" && git checkout -qb new-work
add_lines app.py 3 NEW
gate_run commit
{ [ "$GATE_RC" != "0" ] && printf '%s' "$GATE_OUT" | grep -q "Missing markers" \
  && printf '%s' "$GATE_OUT" | grep -q "不在目前分支的歷史上"; } \
  && pass "W1b 沒有 branch 欄位時，蓋章 HEAD 不是祖先 → 過期" || fail "W1b gate 輸出不對（rc=${GATE_RC}）：$GATE_OUT"

# W2 — 同一條線前進：蓋章後另外 commit 了別的檔案，蓋章的 HEAD 仍是祖先 → 章照舊有效
new_repo stale-ancestor
echo base > other.txt && git add other.txt && PIPELINE_SKIP=1 git commit -qm "other" --no-verify
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
MARKED_HEAD=$(git rev-parse HEAD)
echo more >> other.txt
PIPELINE_SKIP=1 git commit -q --no-verify -o other.txt -m "WIP: 另一個檔"
{ [ "$(git rev-parse HEAD)" != "$MARKED_HEAD" ] && git diff --cached --name-only | grep -qx app.py; } \
  && pass "W2 前置條件：HEAD 已前進、app.py 仍在 staged" || fail "W2 前置條件不成立"
gate_run commit
{ [ "$GATE_RC" = "0" ] && ! printf '%s' "$GATE_OUT" | grep -q "忽略過期"; } \
  && pass "W2 蓋章的 HEAD 是祖先 → 章照舊有效、放行" || fail "W2 被當成過期（rc=${GATE_RC}）：$GATE_OUT"

# W3 — first_marked_head 指向不存在的 commit → 過期
new_repo stale-missing-commit
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
jq --arg h "$FAKE_HEAD" 'with_entries(.value.first_marked_head = $h)' .claude/pipeline-state.json > .claude/s.tmp \
  && mv .claude/s.tmp .claude/pipeline-state.json
gate_run commit
{ [ "$GATE_RC" != "0" ] && printf '%s' "$GATE_OUT" | grep -q "Missing markers" \
  && printf '%s' "$GATE_OUT" | grep -q "忽略過期"; } \
  && pass "W3 不存在的 commit → 視為過期、照沒有 marker 擋下" || fail "W3 gate 輸出不對（rc=${GATE_RC}）：$GATE_OUT"
bash "$MARK" simplify >/dev/null 2>&1
[ "$(jq -c 'keys' .claude/pipeline-state.json)" = '["simplify"]' ] \
  && pass "W3 寫入時覆蓋：只剩新蓋的 simplify" || fail "W3 舊鍵沒被丟掉：$(jq -c 'keys' .claude/pipeline-state.json)"

# W4 — 檔案本身是壞 JSON：不能被當成「沒有 marker」悄悄吞掉（寫入要失敗、留著檔）
new_repo stale-bad-json
add_lines app.py 5 A
printf '{not json' > .claude/pipeline-state.json
if bash "$MARK" simplify >/dev/null 2>&1; then fail "W4 壞 JSON 被默默覆寫"; else pass "W4 壞 JSON 寫入失敗、不覆寫"; fi
[ "$(cat .claude/pipeline-state.json)" = '{not json' ] && pass "W4 原檔保留" || fail "W4 原檔被改了"

echo ""
echo "=== X) 問題回報的 repro 證據：e2e spec（原路徑）與 integration（e2e 觸發不到的路徑）==="
# 2026-11-11 platform 回報 267d6c76：bug 在背景 worker 對 TIPO 的重試，畫面觸發不到、
# e2e 又把外部來源全 stub，只能用真 Postgres 的整合測試重現。之前這條規則只認 e2e／probe，
# 結果只能 PIPELINE_SKIP。這組情境以前是零覆蓋（repro 檢查拿掉測試也不會紅）。
# gate 呼叫沿用 W 組的 enforce_run（pipeline_enforce commit test "<訊息>"，結果在 E_RC／E_OUT）。
INTEG_T="apps/worker/tests/retry.int.test.ts"
REC=(--integration "$INTEG_T" --why-not-e2e "背景 worker，畫面與 API 觸發不到；e2e 把外部來源全 stub" \
     --verified-fails-without-fix "拿掉修正：expected 2 capture sessions, got 1")
repro_repo() {   # $1 = repo 名；修正 + 一支測試檔（$2）一起 stage，四個章蓋好
  new_repo "$1"
  echo "fixed" >> app.py
  mkdir -p "$(dirname "$2")" && echo "test('repro', () => {})" > "$2"
  # 先放 .gitignore：mark-done 第一次寫入會改它，事先 stage 好，章只要蓋一次、真實 commit 也對得上
  echo ".claude/pipeline-state.json" > .gitignore
  git add app.py "$2" .gitignore
  for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
}
set_repro() {   # 手改 marker（模擬繞過 CLI 驗證、直接寫 JSON 的情況）；參數照傳給 jq
  jq "$@" .claude/pipeline-state.json > .claude/s.tmp && mv .claude/s.tmp .claude/pipeline-state.json
}
expect_blocked() {   # $1 = 標籤, $2 = 擋下訊息裡必須出現的字串
  enforce_run "fix: x"
  { [ "$E_RC" != "0" ] && printf '%s' "$E_OUT" | grep -qF -- "$2"; } \
    && pass "$1" || fail "$1（rc=${E_RC}）：$E_OUT"
}
# 兩個真實 commit 入口：PreToolUse（Claude 的 Bash 工具）與 git commit-msg。
# 這裡刻意不用 install-git-hook.sh：它裝的是 pre-commit stage，拿不到訊息，repro 規則在那裡
# 不會跑；platform 是靠 husky 的 .husky/commit-msg 把訊息檔傳進 guard，這裡照那個形狀接。
real_commit() {   # $1 = 訊息；回傳 0 = 兩條都放行、1 = 兩條都擋、2 = 兩條不一致
  local git_rc pre_rc
  guard_run pretooluse "$1"; [ "$G_RC" = "0" ] && pre_rc=0 || pre_rc=1
  printf '#!/bin/sh\nexec bash "%s" "$1"\n' "$PLUGIN/hooks/git-commit-msg-guard.sh" > .git/hooks/commit-msg
  chmod +x .git/hooks/commit-msg
  git commit -qm "$1" >/dev/null 2>&1 && git_rc=0 || git_rc=1
  [ "$pre_rc" = "$git_rc" ] || return 2
  return "$pre_rc"
}

# X1 — e2e 舊路徑：spec 在 staged diff 裡 → 放行（行為不變）
repro_repo repro-e2e tests/e2e/report.spec.ts
bash "$MARK" repro --report r1 --path "上傳 → 清單 → 第 3 筆" --spec tests/e2e/report.spec.ts >/dev/null
enforce_run "fix: x"
[ "$E_RC" = "0" ] && pass "X1 e2e spec 在這次 diff 裡 → 放行" || fail "X1 e2e 舊路徑被擋：$E_OUT"
[ "$(jq -r '.tests.regression.test' .claude/pipeline-state.json)" = "tests/e2e/report.spec.ts" ] \
  && pass "X1 regression.test 仍指向 spec" || fail "X1 regression.test 不對"

# X2 — e2e 舊路徑：spec 不在 diff 裡 → 擋下（行為不變）
repro_repo repro-e2e-missing apps/x.ts
bash "$MARK" repro --report r2 --path "p" --spec tests/e2e/other.spec.ts >/dev/null
expect_blocked "X2 e2e spec 沒動 → 擋下" "repro.spec tests/e2e/other.spec.ts is not new or modified"
enforce_run "feat: x"
[ "$E_RC" = "0" ] && pass "X2 非 fix 訊息不跑 repro（行為不變）" || fail "X2 feat 也被 repro 擋：$E_OUT"

# X3 — integration：測試在 diff 裡、理由與驗證欄位齊全 → 放行，真實 commit 兩條路徑都放行
repro_repo repro-integ "$INTEG_T"
bash "$MARK" repro --report 267d6c76 --path "背景 worker 抓 TIPO 失敗後重試" "${REC[@]}" >/dev/null 2>&1 \
  && pass "X3 CLI 接受 --integration" || fail "X3 CLI 拒絕了完整的 --integration"
jq -e --arg t "$INTEG_T" '.tests.repro.integration == $t and (.tests.repro.why_not_e2e | length > 0)
  and (.tests.repro.verified_fails_without_fix | length > 0) and .tests.regression.test == $t
  and (.tests.repro | has("spec") or has("probe") | not)' .claude/pipeline-state.json >/dev/null \
  && pass "X3 marker 只記 integration／理由／驗證，regression.test 指向那支測試" || fail "X3 marker 內容不對：$(jq -c .tests.repro .claude/pipeline-state.json)"
enforce_run "fix: x"
[ "$E_RC" = "0" ] && pass "X3 gate 放行" || fail "X3 gate 擋下：$E_OUT"
real_commit "fix(firm-stats): x"; rc=$?
[ "$rc" = "0" ] && pass "X3 真實 commit（PreToolUse + git commit-msg）放行" || fail "X3 真實 commit 結果 rc=${rc}"

# X4 — 缺理由：CLI 拒絕；手改成空白 → gate 擋下並指名 why_not_e2e
repro_repo repro-integ-nowhy "$INTEG_T"
bash "$MARK" repro --report r4 --path "p" --integration "$INTEG_T" \
  --verified-fails-without-fix "failed" >/dev/null 2>&1 \
  && fail "X4 CLI 接受了沒有 --why-not-e2e 的 integration" || pass "X4 CLI 拒絕缺理由"
bash "$MARK" repro --report r4 --path "p" "${REC[@]}" >/dev/null
set_repro '.tests.repro.why_not_e2e = "   "'
expect_blocked "X4 gate 擋下空白理由" "why_not_e2e is empty"
real_commit "fix: x"; rc=$?
[ "$rc" = "1" ] && pass "X4 真實 commit 兩條路徑都擋" || fail "X4 真實 commit 結果 rc=${rc}"

# X5 — 缺「已驗證拿掉修正會失敗」：CLI 拒絕；手刪欄位 → gate 擋下並說明怎麼驗
repro_repo repro-integ-noverify "$INTEG_T"
bash "$MARK" repro --report r5 --path "p" --integration "$INTEG_T" --why-not-e2e "w" >/dev/null 2>&1 \
  && fail "X5 CLI 接受了沒有 --verified-fails-without-fix 的 integration" || pass "X5 CLI 拒絕缺驗證欄位"
bash "$MARK" repro --report r5 --path "p" "${REC[@]}" >/dev/null
set_repro 'del(.tests.repro.verified_fails_without_fix)'
expect_blocked "X5 gate 擋下並說明怎麼驗（拿掉修正→失敗→還原→通過）" "verified_fails_without_fix is empty — revert only the fix"
real_commit "fix: x"; rc=$?
[ "$rc" = "1" ] && pass "X5 真實 commit 兩條路徑都擋" || fail "X5 真實 commit 結果 rc=${rc}"

# X6 — integration 指向 e2e 目錄：CLI 拒絕；手改 → gate 擋下要求改用 --spec
repro_repo repro-integ-e2epath apps/web/tests/e2e/a.spec.ts
bash "$MARK" repro --report r6 --path "p" --integration apps/web/tests/e2e/a.spec.ts --why-not-e2e "w" \
  --verified-fails-without-fix "f" >/dev/null 2>&1 \
  && fail "X6 CLI 接受了 e2e 路徑當 integration" || pass "X6 CLI 拒絕 e2e 路徑"
bash "$MARK" repro --report r6 --path "p" "${REC[@]}" >/dev/null
set_repro '.tests.repro.integration = "apps/web/tests/e2e/a.spec.ts"'
expect_blocked "X6 gate 擋下 e2e 路徑冒充 integration" "is under tests/e2e/"

# X7 — integration 測試不在這次改動裡 → 擋下
repro_repo repro-integ-untouched apps/x.ts
bash "$MARK" repro --report r7 --path "p" "${REC[@]}" >/dev/null
expect_blocked "X7 integration 測試沒動 → 擋下" "repro.integration $INTEG_T is not new or modified"

# X8 — --integration 不能跟 --spec 混用；理由／驗證欄位不能單獨出現
bash "$MARK" repro --report r8 --path "p" --spec tests/e2e/a.spec.ts "${REC[@]}" >/dev/null 2>&1 \
  && fail "X8 CLI 接受了 --spec + --integration" || pass "X8 CLI 拒絕 --spec 與 --integration 混用"
bash "$MARK" repro --report r8 --path "p" --spec tests/e2e/a.spec.ts --why-not-e2e "w" >/dev/null 2>&1 \
  && fail "X8 CLI 接受了沒有 --integration 的 --why-not-e2e" || pass "X8 CLI 拒絕單獨的 --why-not-e2e"

# X9 — 手改的 marker 不能讓檢查讀成空的（fail-open）或被當成程式碼執行。第一版用
#      eval "$(jq @sh)" 一次讀完：物件值讓 jq 失敗→檢查整段被跳過；陣列值會被 eval 執行。
repro_repo repro-malformed apps/x.ts
bash "$MARK" repro --report r9 --path "p" --spec tests/e2e/none.spec.ts >/dev/null
set_repro '.tests.repro.why_not_e2e = {"x": 1}'
expect_blocked "X9 欄位是物件 → 仍擋下（不 fail-open）" "repro.spec tests/e2e/none.spec.ts is not new or modified"
set_repro --arg f "$PWD/PWNED" 'del(.tests.repro.why_not_e2e) | .tests.repro.report_id = ["x", "touch", $f]'
expect_blocked "X9 欄位是陣列 → 仍擋下" "is not new or modified"
[ ! -e PWNED ] && pass "X9 marker 的值不會被當成指令執行" || fail "X9 marker 內容被執行了"
set_repro '.tests.repro = "garbage"'
expect_blocked "X9 .repro 不是物件 → 擋下並說明" ".tests.repro in the pipeline state could not be read as an object (string)"
enforce_run "feat: x"
[ "$E_RC" = "0" ] && pass "X9 壞掉的 .repro 只擋 fix commit，feat 照常放行" || fail "X9 feat 也被壞 marker 擋：$E_OUT"
bash "$MARK" repro --report r9 --path "p" --spec tests/e2e/none.spec.ts >/dev/null
set_repro '.tests.repro.head = {"x": 1}'
expect_blocked "X9 head 不是 commit id（物件）→ 擋下，不是靜默跳過" ".tests.repro.head is not a commit id"

# X10 — --probe 舊路徑（行為不變）：pass 且比 staged 檔新 → 放行；pass=false、比 staged 檔舊 → 擋
repro_repo repro-probe apps/x.ts
mkdir -p .context/scratch/probe
echo '{"pass": true, "id": "US123", "source": "uspto"}' > .context/scratch/probe/p.json
bash "$MARK" repro --report r10 --path "p" --probe .context/scratch/probe/p.json >/dev/null
enforce_run "fix: x"
[ "$E_RC" = "0" ] && pass "X10 probe pass=true 且較新 → 放行" || fail "X10 probe 被擋：$E_OUT"
touch -t 200001010000 .context/scratch/probe/p.json
expect_blocked "X10 probe 比 staged 檔舊 → 擋下" "is older than staged file"
echo '{"pass": false, "id": "US123", "source": "uspto"}' > .context/scratch/probe/p.json
expect_blocked "X10 probe pass=false → 擋下" "missing or not pass=true"

# X11 — marker 只有 report／path，三種證據都沒有 → 擋下
repro_repo repro-neither apps/x.ts
bash "$MARK" repro --report r11 --path "p" --spec tests/e2e/a.spec.ts >/dev/null
set_repro 'del(.tests.repro.spec)'
expect_blocked "X11 三種證據都沒有 → 擋下" "neither spec, probe nor integration"

# X12 — 測試在 marker 之後先以 WIP commit 進來，最後的 fix commit 只帶修正 → 放行
new_repo repro-integ-earlier
bash "$MARK" repro --report r12 --path "p" "${REC[@]}" >/dev/null
mkdir -p "$(dirname "$INTEG_T")" && echo "test" > "$INTEG_T" && git add "$INTEG_T"
PIPELINE_SKIP=1 git commit -qm "WIP: test first" --no-verify
echo "fixed" >> app.py && echo ".claude/pipeline-state.json" > .gitignore && git add app.py .gitignore
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
enforce_run "fix: x"
[ "$E_RC" = "0" ] && pass "X12 測試在 marker 之後的 commit 裡 → 算這次改動、放行" || fail "X12 被擋：$E_OUT"

# X13 — integration 不能指向被修的原始碼檔（它一定在改動裡，否則就是通用 skip）
repro_repo repro-integ-source apps/worker/src/retry.ts
bash "$MARK" repro --report r13 --path "p" --integration apps/worker/src/retry.ts --why-not-e2e "w" \
  --verified-fails-without-fix "f" >/dev/null 2>&1 \
  && fail "X13 CLI 接受了原始碼檔當 integration" || pass "X13 CLI 拒絕非測試檔"
bash "$MARK" repro --report r13 --path "p" "${REC[@]}" >/dev/null
set_repro '.tests.repro.integration = "apps/worker/src/retry.ts"'
expect_blocked "X13 gate 擋下非測試檔" "does not look like a test file"
for bad in api/openapi.spec.yaml apps/worker/tests/fixtures/data.json apps/worker/tests/helpers.ts; do
  [ -n "$(. "$PLUGIN/scripts/pipeline-lib.sh"; pipeline_repro_integration_problem "$bad" w f)" ] \
    && pass "X13 $bad 不算測試檔" || fail "X13 $bad 被當成測試檔"
done
bash "$MARK" repro --report r13 --path "p" --integration "./$INTEG_T" --why-not-e2e "w" \
  --verified-fails-without-fix "f" >/dev/null
[ "$(jq -r '.tests.repro.integration' .claude/pipeline-state.json)" = "$INTEG_T" ] \
  && pass "X13 CLI 去掉開頭的 ./（gate 用 git 的路徑比對）" || fail "X13 ./ 沒被正規化"

# X14 — 刪掉既有測試不算「這次改動有動到」
new_repo repro-integ-deleted
mkdir -p "$(dirname "$INTEG_T")" && echo "test" > "$INTEG_T" && git add "$INTEG_T"
PIPELINE_SKIP=1 git commit -qm "existing test" --no-verify
git rm -q "$INTEG_T"; echo "fixed" >> app.py; echo ".claude/pipeline-state.json" > .gitignore; git add app.py .gitignore
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
bash "$MARK" repro --report r14 --path "p" "${REC[@]}" >/dev/null
expect_blocked "X14 刪掉的測試 → 不算、擋下" "is not new or modified"

# X15 — marker 之後先有一個 WIP commit（修正），最後的 fix commit 才 stage 測試。
#      第一版把「有動到」寫成 git diff … | grep -q：grep 找到就關掉 pipe，第二個 git diff
#      收到 SIGPIPE，guard 的 pipefail 把它讀成「沒找到」→ 明明有測試卻被擋（X1／X3 在 marker
#      之後沒有 commit，所以測不到）。這裡走兩條真實 commit 路徑。
new_repo repro-integ-wip-first
bash "$MARK" repro --report r15 --path "p" "${REC[@]}" >/dev/null
for i in 1 2 3 4 5 6 7 8; do echo "w$i" > "wip$i.txt"; done
echo "fixed" >> app.py; git add app.py wip*.txt
PIPELINE_SKIP=1 git commit -qm "WIP: fix first" --no-verify
mkdir -p "$(dirname "$INTEG_T")" && echo "test" > "$INTEG_T"
echo ".claude/pipeline-state.json" > .gitignore; git add "$INTEG_T" .gitignore
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
real_commit "fix: x"; rc=$?
[ "$rc" = "0" ] && pass "X15 marker 之後有 commit、測試在最後才 stage → 兩條真實 commit 都放行" || fail "X15 結果 rc=${rc}"

echo ""
echo "=== Y) repo 受不受管看 git config pre-commit-pipeline.mode，不看 .claude/（2026-11 盤點）==="
# 舊規則是「有 .claude/ 目錄就管」。那個目錄 Claude Code 自己會建，蓋章腳本也會建，
# 所以資料與簡報的 repo 被管、三個照常在 commit 的 repo 沒管、同一個 repo 主目錄擋而 worktree 不擋。
# 開關住在 pipeline_enforce，但「兩支 guard 都真的走那裡」只有各跑一次才知道，所以每題兩層都驗。
both_layers() {   # $1 = allow|block, $2 = 說明。BOTH_OUT 留兩層的輸出給後續斷言。
  local want="$1" what="$2" ok=1 p_rc p_out
  guard_run pretooluse "feat: x"; p_rc="$G_RC"; p_out="$G_OUT"
  guard_run gitnative
  BOTH_OUT="${p_out}"$'\n'"${G_OUT}"
  if [ "$want" = "allow" ]; then
    { [ "$p_rc" = "0" ] && [ "$G_RC" = "0" ]; } || ok=0
  else
    { [ "$p_rc" = "2" ] && [ "$G_RC" = "1" ]; } || ok=0
  fi
  [ "$ok" = "1" ] && pass "$what" || fail "${what}（pretooluse rc=${p_rc}、gitnative rc=${G_RC}）：${BOTH_OUT}"
}

# Y1 — 有 .claude/、沒設 mode、程式碼零個章 → 不管
new_repo mode-unset
git config --unset pre-commit-pipeline.mode
add_lines app.py 5 A
[ -d .claude ] && pass "Y1 前置條件：.claude/ 存在（舊規則下這個 repo 會被擋）" || fail "Y1 前置條件不成立"
both_layers allow "Y1 沒設 mode → 兩層都放行，.claude/ 存在也一樣"
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
if git commit -qm "feat: x" 2>/dev/null; then pass "Y1 真實 git commit 通過"; else fail "Y1 真實 git commit 被擋"; fi

# Y2 — 明確設成 off → 不管
new_repo mode-off
git config pre-commit-pipeline.mode off
add_lines app.py 5 A
both_layers allow "Y2 mode=off → 兩層都放行"
# 兩支 guard 為了省事會在讀到 off 時自己先離開，所以上一條就算入口沒在判斷也會綠。這條直接叫入口。
enforce_run "feat: x"
[ "$E_RC" = "0" ] && pass "Y2 直接叫 pipeline_enforce 也放行（開關在入口本身）" || fail "Y2 入口沒看開關（rc=${E_RC}）：$E_OUT"

# Y3 — 設成 full、完全沒有 .claude/ → 照擋（舊規則下這裡會放行）
new_repo mode-full-nodir
rm -rf .claude
add_lines app.py 5 A
both_layers block "Y3 mode=full、沒有 .claude/ → 兩層都擋"
printf '%s' "$BOTH_OUT" | grep -q "Missing markers" && pass "Y3 擋下的理由是缺章" || fail "Y3 訊息不對：$BOTH_OUT"
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
if git commit -qm "feat: x" 2>/dev/null; then fail "Y3 真實 git commit 沒被擋"; else pass "Y3 真實 git commit 被擋"; fi

# Y4 — 值打錯或是空的 → 擋，而且說是開關讀不懂（不能被讀成 off）
for bad in fulll ""; do
  new_repo "mode-bad-${bad:-empty}"
  git config pre-commit-pipeline.mode "$bad"
  add_lines app.py 5 A
  both_layers block "Y4 mode=「${bad}」→ 兩層都擋"
  printf '%s' "$BOTH_OUT" | grep -q "讀不懂" && pass "Y4 訊息說是開關讀不懂（mode=「${bad}」）" || fail "Y4 訊息不對：$BOTH_OUT"
done

# Y5 — worktree 沿用主 repo 的設定。worktree 裡沒有 .claude/，舊規則下不擋。
new_repo mode-wt-main
MAIN_REPO="$PWD"
rm -rf "$WORK/mode-wt-linked"
git worktree add -q "$WORK/mode-wt-linked" -b linked
cd "$WORK/mode-wt-linked" || exit 1
add_lines app.py 5 A
[ ! -d .claude ] && pass "Y5 前置條件：worktree 裡沒有 .claude/" || fail "Y5 前置條件不成立"
both_layers block "Y5 主 repo 設 full → worktree 兩層都擋"
# 真實 commit：git 跑 hook 時會把 GIT_DIR 指到 worktree 自己的 gitdir，設定仍要讀到主 repo 那份。
# 這是最常見的實際路徑（husky repo 的 worktree），直接叫 guard 的斷言測不到它。
bash "$PLUGIN/scripts/install-git-hook.sh" >/dev/null 2>&1
if git commit -qm "feat: x" 2>/dev/null; then fail "Y5 worktree 裡真實 git commit 沒被擋"; else pass "Y5 worktree 裡真實 git commit 被擋"; fi
git -C "$MAIN_REPO" config pre-commit-pipeline.mode off
both_layers allow "Y5 主 repo 改 off → worktree 跟著放行"
if git commit -qm "feat: x" 2>/dev/null; then pass "Y5 改 off 後 worktree 裡真實 git commit 通過"; else fail "Y5 改 off 後真實 git commit 仍被擋"; fi

# Y6 — 沒開 gate 的 repo，蓋章腳本什麼都不寫（以前會建 .claude/、改 .gitignore，然後這個 repo 就被管了）
new_repo mark-off
git config pre-commit-pipeline.mode off
rm -rf .claude
add_lines app.py 5 A
out=$(bash "$MARK" review 2>&1) && rc=0 || rc=$?
{ [ "$rc" = "0" ] && [ ! -e .claude ] && [ ! -e .gitignore ] && printf '%s' "$out" | grep -q "沒有開"; } \
  && pass "Y6 off 的 repo 蓋章 → exit 0、說明原因、不建 .claude/ 也不動 .gitignore" \
  || fail "Y6 rc=${rc} .claude=$([ -e .claude ] && echo 有 || echo 無) .gitignore=$([ -e .gitignore ] && echo 有 || echo 無)：$out"
git config pre-commit-pipeline.mode full
bash "$MARK" review >/dev/null 2>&1
[ -s .claude/pipeline-state.json ] && pass "Y6 對照：改成 full 後同一個指令會寫章" || fail "Y6 對照組沒寫章，上一條沒測到東西"

# Y7 — SessionStart 提示只對受管的 repo 說話
new_repo status-hint
add_lines app.py 5 A
status_out() { env -u CLAUDE_PLUGIN_ROOT bash "$PLUGIN/hooks/session-pipeline-status.sh" 2>/dev/null; }
# 輸出一律先收進變數再比對：`cmd | grep -q` 在 pipefail 下，grep 一找到就關閉管線，cmd 後面幾行
# 寫不進去而收到 SIGPIPE，整條管線就算失敗（情境 X15 記過同一個坑）。
SO=$(status_out)
printf '%s' "$SO" | grep -q "will require" && pass "Y7 full：提示下次 commit 需要哪些步驟" || fail "Y7 full 沒提示：$SO"
git config pre-commit-pipeline.mode off
[ -z "$(status_out)" ] && pass "Y7 off：完全靜默" || fail "Y7 off 仍然說話：$(status_out)"
git config pre-commit-pipeline.mode fulll
SO=$(status_out)
{ printf '%s' "$SO" | grep -q "讀不懂" && printf '%s' "$SO" | grep -q "會被擋"; } \
  && pass "Y7 值打錯：先講 commit 會被擋" || fail "Y7 值打錯沒講：$SO"

# Y8 — 只認 repo 自己的設定。全域設 full 不算：否則 ~/.gitconfig 一行就讓整台機器的 repo 受管，
#      正是這個開關要結束的「意外受管」。反過來，repo 的 .git/config 用 include 帶進來的值要算。
new_repo mode-global
git config --unset pre-commit-pipeline.mode
add_lines app.py 5 A
printf '[pre-commit-pipeline]\n\tmode = full\n' > "$WORK/mode-full.cfg"
[ "$(GIT_CONFIG_GLOBAL="$WORK/mode-full.cfg" git config --get pre-commit-pipeline.mode)" = "full" ] \
  && pass "Y8 前置條件：合併後的設定讀得到全域的 full" || fail "Y8 前置條件不成立"
GIT_CONFIG_GLOBAL="$WORK/mode-full.cfg" both_layers allow "Y8 全域設 full、repo 自己沒設 → 兩層都放行"
git config include.path "$WORK/mode-full.cfg"
both_layers block "Y8 mode 寫在 .git/config 的 include 裡 → 照樣受管"

# Y9 — 值讀不懂時蓋章要失敗並說明。靜默成功的話 agent 以為章蓋好了，到 commit 才被擋。
new_repo mark-bad
git config pre-commit-pipeline.mode fulll
rm -rf .claude
add_lines app.py 5 A
out=$(bash "$MARK" review 2>&1) && rc=0 || rc=$?
{ [ "$rc" = "1" ] && [ ! -e .claude ] && printf '%s' "$out" | grep -q "讀不懂"; } \
  && pass "Y9 值打錯 → 蓋章 exit 1、說明原因、不寫檔" || fail "Y9 rc=${rc}：$out"

# Y10 — 安裝器：hook 接好了不等於有人守。沒開 gate 要提醒，值讀不懂要轉述，husky repo 也一樣
#       （husky 那條路以前在看 mode 之前就說「已涵蓋」然後結束）。
INS="$PLUGIN/scripts/install-git-hook.sh"
new_repo ins-mode
git config --unset pre-commit-pipeline.mode
out=$(bash "$INS" 2>&1) && rc=0 || rc=$?
{ [ "$rc" = "0" ] && [ -x .git/hooks/pre-commit ] && printf '%s' "$out" | grep -q "沒有開"; } \
  && pass "Y10 沒設 mode：照裝並提醒沒開 gate" || fail "Y10 沒設 mode rc=${rc}：$out"
bash "$INS" --uninstall >/dev/null 2>&1
git config pre-commit-pipeline.mode fulll
out=$(bash "$INS" 2>&1) && rc=0 || rc=$?
{ [ "$rc" = "0" ] && [ -x .git/hooks/pre-commit ] && printf '%s' "$out" | grep -q "讀不懂"; } \
  && pass "Y10 值打錯：照裝並轉述 lib 的說明" || fail "Y10 值打錯 rc=${rc}：$out"
new_repo ins-husky
git config --unset pre-commit-pipeline.mode
mkdir -p .husky && touch .husky/pre-commit
out=$(bash "$INS" 2>&1) && rc=0 || rc=$?
{ [ "$rc" = "0" ] && printf '%s' "$out" | grep -q "沒有開" && ! printf '%s' "$out" | grep -q "涵蓋"; } \
  && pass "Y10 husky repo 沒設 mode：不說已涵蓋，提醒沒開 gate" || fail "Y10 husky 沒設 rc=${rc}：$out"
git config pre-commit-pipeline.mode full
out=$(bash "$INS" 2>&1) || true
printf '%s' "$out" | grep -q "涵蓋" && pass "Y10 husky repo 設了 full：說已涵蓋" || fail "Y10 husky full 的訊息不對：$out"

# Y11 — 環境裡繼承來的 memo 變數不能代替判斷（以前任何非空值都等於 off，連亂值也是）
new_repo mode-env
add_lines app.py 5 A
for v in off garbage; do
  out=$(_PIPELINE_REPO_MODE="$v" bash "$PLUGIN/hooks/git-commit-msg-guard.sh" 2>&1) && rc=0 || rc=$?
  [ "$rc" = "1" ] && pass "Y11 環境帶著 _PIPELINE_REPO_MODE=${v} → 不採信，照擋" || fail "Y11 ${v} 被採信了（rc=${rc}）：$out"
done

# Y12 — lib 本身載不進來時，沒要求受管的 repo 不能跟著被擋。git 層的 guard 對這台機器上每個
#       husky repo 都會跑，而受不受管現在只有 lib 答得出來。
BROKEN="$WORK/broken-plugin"
rm -rf "$BROKEN" && cp -R "$PLUGIN" "$BROKEN"
printf '\nif then (\n' >> "$BROKEN/scripts/pipeline-lib.sh"
new_repo lib-broken
git config --unset pre-commit-pipeline.mode
add_lines app.py 5 A
out=$(bash "$BROKEN/hooks/git-commit-msg-guard.sh" 2>&1) && rc=0 || rc=$?
[ "$rc" = "0" ] && pass "Y12 lib 壞掉、repo 沒設 mode → 放行" || fail "Y12 不相干的 repo 被拖下水（rc=${rc}）：$out"
git config pre-commit-pipeline.mode full
out=$(bash "$BROKEN/hooks/git-commit-msg-guard.sh" 2>&1) && rc=0 || rc=$?
{ [ "$rc" = "1" ] && printf '%s' "$out" | grep -q "讀不到"; } \
  && pass "Y12 lib 壞掉、repo 設 full → 擋下並說是 lib 讀不到" || fail "Y12 rc=${rc}：$out"

# Y13 — 留著舊蓋章紀錄卻沒設 mode 的 repo：規則改成明講才管的那一刻它就沒人管了，要有東西出聲
new_repo status-legacy
git config --unset pre-commit-pipeline.mode
echo '{}' > .claude/pipeline-state.json
SO=$(status_out)
printf '%s' "$SO" | grep -q "不管它" && pass "Y13 有舊蓋章紀錄、沒設 mode → 開場提示它現在沒人管" || fail "Y13 沒提示：$SO"
git config pre-commit-pipeline.mode off
[ -z "$(status_out)" ] && pass "Y13 明確設成 off → 不再提示" || fail "Y13 off 仍提示：$(status_out)"

# Y14 — 環境裡有舊式的 GIT_CONFIG 時 git config --local 會拒絕執行；不能因此把沒設 mode 的 repo 擋下
new_repo mode-gitconfig-env
git config --unset pre-commit-pipeline.mode
add_lines app.py 5 A
GIT_CONFIG=/dev/null both_layers allow "Y14 環境有 GIT_CONFIG、repo 沒設 mode → 兩層都放行"

# Y15 — PreToolUse 層要認得「在別的資料夾對受管 repo commit」的寫法。以前看錯 repo 頂多擋錯，
#       現在不受管是預設，看錯就是放行。hook 從不受管的 repo 裡跑，目標是受管的那個。
new_repo cwd-ungated
git config --unset pre-commit-pipeline.mode
UNGATED="$PWD"
new_repo cwd-gated
GATED="$PWD"
add_lines app.py 5 A
from_ungated() {   # $1 = 完整的指令字串
  ( cd "$UNGATED" && jq -n --arg c "$1" '{tool_input:{command:$c}}' | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1 )
}
out=$(from_ungated "git -C $UNGATED commit -m \"feat: x\"") && rc=0 || rc=$?
[ "$rc" = "0" ] && pass "Y15 前置條件：對不受管的 repo 下 git -C 照常放行" || fail "Y15 前置條件不成立（rc=${rc}）：$out"
for c in "git -C $GATED commit -m \"feat: x\"" "(cd $GATED && git commit -m \"feat: x\")" \
         "pushd $GATED && git commit -m \"feat: x\"" \
         "git -c user.name=x -C $GATED -c commit.gpgsign=false commit -m \"feat: x\""; do
  out=$(from_ungated "$c") && rc=0 || rc=$?
  [ "$rc" = "2" ] && pass "Y15 ${c%% $GATED*} <受管 repo> … → 擋下" || fail "Y15 看錯 repo 而放行（rc=${rc}）：$c"
done
# 反方向：commit 訊息的「文字」長得像 git -C <路徑> commit 時不能被它帶走。hook 在受管的 repo 裡跑，
# 訊息提到一個不是 repo 的資料夾與一個不受管的 repo；跟著走的話兩種都會變成放行。
from_gated() { ( cd "$GATED" && jq -n --arg c "$1" '{tool_input:{command:$c}}' | bash "$PLUGIN/hooks/pre-commit-guard.sh" 2>&1 ); }
NOT_REPO="$WORK/not-a-repo"; mkdir -p "$NOT_REPO"
TAB=$'\t'; NL=$'\n'
#   第一、二句：字樣在訊息中間，不在指令位置 → 不算。第三句：訊息裡有分號，字樣落在「指令位置」，
#   但那個資料夾不是 git repo → 不跟過去（跟過去會走到「不是 repo 就放行」）。
#   第四、五句：字樣落在指令位置、路徑也真的是 repo，但 commit 後面接的是 ) 或 "，是文章不是指令。
#   最後三句：訊息內文有一行以 cd 開頭（寫重現步驟很常見），內文在 commit 之後、或先寫進檔案
#   （在 commit 之前）。cd 只認第一行與第一個 commit 所在的那一行，以前每一行都認，內文的 cd
#   會把 hook 帶到別的資料夾然後放行。
for c in "git commit -m \"feat: 說明 git -C $NOT_REPO commit 的行為\"" \
         "git commit -m \"feat: 說明 git -C $UNGATED commit 的行為\"" \
         "git commit -m \"feat: 先整理; git -C $NOT_REPO commit 之後再說\"" \
         "git commit -m \"docs: 說明 (git -C $UNGATED commit)\"" \
         "git commit -m \"x; git -C $UNGATED commit\"" \
         "git commit -m \"feat: x${NL}${NL}cd $UNGATED && ./run.sh\"" \
         "git commit -m \"feat: x${NL}${NL}cd $NOT_REPO && make test\"" \
         "cat > msg.txt <<'EOF'${NL}feat: x${NL}${NL}cd $UNGATED && ./run.sh${NL}EOF${NL}git commit -F msg.txt"; do
  out=$(from_gated "$c") && rc=0 || rc=$?
  [ "$rc" = "2" ] && pass "Y15 訊息文字 $(printf '%s' "${c#*-m }" | tr '\n' ' ') → 不被帶走，照擋" || fail "Y15 被訊息文字帶去別的資料夾而放行（rc=${rc}）：$c"
done

# Y16 — 「這條指令是不是 commit」PreToolUse 層只能從指令字串認。以前只認字面上的 git、一個空格、
#       commit（外加 -C／-c），所以多一個空格、用反斜線換行、或前面多一個 git 全域選項就整條放行，
#       連 gate 都沒進去。只有 PreToolUse 層的受管 repo 在這些寫法下等於沒有 gate。
#       GATED 這時有 staged 的 app.py、零個章，認得出來就一定是擋（rc=2）。
y16_label() { printf '%s' "${1%% -m *}" | tr '\t\n' '  '; }
for c in "git  commit -m \"feat: x\"" \
         "git${TAB}commit -m \"feat: x\"" \
         "git \\${NL}  commit -m \"feat: x\"" \
         "git --no-pager commit -m \"feat: x\"" \
         "git -P commit -m \"feat: x\"" \
         "git --git-dir=.git --work-tree=. commit -m \"feat: x\"" \
         "git --git-dir .git --work-tree . commit -m \"feat: x\"" \
         "git --no-pager -c commit.gpgsign=false --no-optional-locks commit -m \"feat: x\"" \
         "git commit-graph write && git commit -m \"feat: x\"" \
         "git add app.py;git commit" \
         "git -c user.name=\"A B\" -c user.email=a@b.c commit -m \"feat: x\"" \
         "git -c \"user.name=A B\" commit -m \"feat: x\"" \
         "git -c 'user.name=A B' commit -m \"feat: x\"" \
         "git -c user.name=\$'A B' commit -m \"feat: x\"" \
         "git --git-dir=\".git\" --work-tree=\"\$PWD\" commit -m \"feat: x\"" \
         "git -c core.pager=\"less | cat\" commit -m \"feat: x\"" \
         "git -c user.name=\"A \\\"B\\\" C\" commit -m \"feat: x\"" \
         "git -c a=\$(x \$(y z) w) commit -m \"feat: x\"" \
         "git --no-pager -c user.name=\"A \\\"B\\\" C\" commit -m \"feat: x\"" \
         "git --namespace= commit -m \"feat: x\"" \
         "git comm\\${NL}it -m \"feat: x\""; do
  out=$(from_gated "$c") && rc=0 || rc=$?
  [ "$rc" = "2" ] && pass "Y16 $(y16_label "$c") → 認得是 commit，擋下" \
    || fail "Y16 沒認出是 commit 而放行（rc=${rc}）：$(y16_label "$c")"
done
#   同一件事疊上 Y15：全域選項夾在 -C 前後、-C 兩側多了空格、路徑帶引號或空白、cd 後面接的
#   不是 && 時，還要看對 repo。SPACED 是一條路徑裡有空白、指向受管 repo 的 symlink。
SPACED="$WORK/sp ace"; ln -sfn "$GATED" "$SPACED"
for c in "git --no-pager -C $GATED commit -m \"feat: x\"" \
         "git --no-pager -c a=b -C $GATED --no-optional-locks commit -m \"feat: x\"" \
         "git  -C  $GATED  commit -m \"feat: x\"" \
         "git -C \"$GATED\" -c user.name=\"A B\" commit -m \"feat: x\"" \
         "git --no-pager -C '$GATED' --no-optional-locks commit -m \"feat: x\"" \
         "git -C \"$SPACED\" commit -m \"feat: x\"" \
         "git -C ${SPACED/ /\\ } commit -m \"feat: x\"" \
         "git -C $GATED -C . commit -m \"feat: x\"" \
         "git -C $GATED${TAB}commit -m \"feat: x\"" \
         "cd \"$GATED\" && git --no-pager commit -m \"feat: x\"" \
         "cd $GATED${TAB}&& git commit -m \"feat: x\"" \
         "cd $GATED${NL}git commit -m \"feat: x\"" \
         "cd $GATED || exit 1; git commit -m \"feat: x\"" \
         "pushd $GATED >/dev/null && git commit -m \"feat: x\"" \
         "cd $GATED > /dev/null 2>&1 && git commit -m \"feat: x\"" \
         "# 先說明${NL}cd $GATED && git commit -m \"feat: x\"" \
         "set -e${NL}MSG=x${NL}cd $GATED && git commit -m \"feat: x\"" \
         "git -C $GATED commit|cat" "git -C $GATED commit;"; do
  out=$(from_ungated "$c") && rc=0 || rc=$?
  [ "$rc" = "2" ] && pass "Y16 $(y16_label "${c//$GATED/<受管 repo>}") → 看對 repo，擋下" \
    || fail "Y16 沒認出來或看錯 repo 而放行（rc=${rc}）：$c"
done
#   反方向：不是 commit 的指令不能被新的比對掃進來。受管 repo、零個章，掃進來就會被擋。
#   -c 的值以 commit 開頭、選項後面接分號或管線，都不能讀成 commit 子命令。
#   最後兩條：沒有反斜線的換行是指令結束，上一行結尾的 git 和下一行開頭的 commit 不相干。
for c in "git commit-tree HEAD^{tree} -m x" "git commit-graph write" "git log --grep commit" \
         "git --no-pager show commit" "git -C $GATED log --oneline -- commit" \
         "git --no-pager stash push -m commit" \
         "git -c commit.gpgsign=false log --oneline -1" \
         "git -c commit.gpgsign=false rebase --continue" \
         "git -C $GATED -c commit.gpgsign=false cherry-pick abc123" \
         "git --version;echo commit done" "git --help|grep -i commit" \
         "echo git${NL}commit=1" "git --version${NL}commit=1"; do
  out=$(from_gated "$c") && rc=0 || rc=$?
  [ "$rc" = "0" ] && pass "Y16 $(y16_label "${c/$GATED/<受管 repo>}") → 不是 commit，不管" \
    || fail "Y16 把不是 commit 的指令擋下了（rc=${rc}）：$c"
done

echo ""
echo "=== Z) 只有資料檔與文件 → 輕量級 gate（只要 review）==="
# 完整 gate 的四步是為程式碼設計的。一份 csv、一個 docx 跑 simplify 與 security 沒有東西可看，
# 結果只會是補勾。判定與純文件免審同一套：每個 staged 路徑都要落在允許的集合裡，且沒有指令類。
needs() { printf '%s' "$1" | grep -q -- "- run $2"; }   # BLOCKED 報告有沒有要求某一步
full_gate() {   # $1 = 預期 rc（PreToolUse 擋下是 2、直接叫 lib 是 1）, $2 = 實際 rc, $3 = 輸出, $4 = 說明
  { [ "$2" = "$1" ] && needs "$3" /simplify && needs "$3" /verify-tests; } \
    && pass "$4" || fail "${4}（rc=${2}）：$3"
}

# Z1 — 只有 csv、零個章 → 擋，但只要 review；蓋了 review 就過，兩層一致
new_repo light-data
stage_files data/prices.csv
guard_run pretooluse "chore: 更新報價"
{ [ "$G_RC" = "2" ] && needs "$G_OUT" /review && ! needs "$G_OUT" /simplify \
    && ! needs "$G_OUT" /security-review && ! needs "$G_OUT" /verify-tests; } \
  && pass "Z1 只有 csv、無章 → 擋，而且只要求 review" || fail "Z1 要求的步驟不對（rc=${G_RC}）：$G_OUT"
bash "$MARK" review >/dev/null
both_layers allow "Z1 蓋了 review → 兩層都放行"
printf '%s' "$BOTH_OUT" | grep -q "輕量級" && pass "Z1 放行時說明走的是輕量級" || fail "Z1 沒印說明：$BOTH_OUT"
#      review 在完整 gate 是 round，但輕量級裡它後面沒有別的步驟，所以章蓋好之後資料再變就要重蓋。
echo "x,y" >> data/prices.csv; git add data/prices.csv
guard_run pretooluse "chore: 更新報價"
{ [ "$G_RC" = "2" ] && printf '%s' "$G_OUT" | grep -q "re-run /review"; } \
  && pass "Z1 輕量級的 review 章過期 → 擋下並要求重跑 review" || fail "Z1 過期的 review 章被採信（rc=${G_RC}）：$G_OUT"

# Z2 — csv 混一個 .py → 完整 gate（只蓋 review 不夠）
new_repo light-mixed
stage_files data/prices.csv
add_lines app.py 3 A
bash "$MARK" review >/dev/null
guard_run pretooluse "chore: x"
full_gate 2 "$G_RC" "$G_OUT" "Z2 csv 混程式碼 → 走完整 gate"

# Z3 — csv 配一份 .md → 仍是輕量級
new_repo light-with-docs
stage_files data/prices.csv docs/notes.md
bash "$MARK" review >/dev/null
both_layers allow "Z3 csv 配文件、只有 review 章 → 放行"

# Z4 — csv 配指令類 markdown → 完整 gate
new_repo light-with-instr
stage_files data/prices.csv skills/x/SKILL.md
bash "$MARK" review >/dev/null
guard_run pretooluse "chore: x"
full_gate 2 "$G_RC" "$G_OUT" "Z4 csv 配 SKILL.md → 走完整 gate"

# Z5 — index 只有 csv，但指令是 git commit -am：實際 commit 的內容不只 index → 完整 gate（同 T1）
new_repo light-commit-all
stage_files data/prices.csv
bash "$MARK" review >/dev/null
guard_run pretooluse "chore: x"
[ "$G_RC" = "0" ] && pass "Z5 前置條件：一般的 git commit -m 走輕量級放行" || fail "Z5 前置條件不成立：$G_OUT"
guard_run pretooluse "chore: x" "git commit -am"
full_gate 2 "$G_RC" "$G_OUT" "Z5 git commit -am → 不走輕量級"

# Z6 — json 不是資料檔。翻譯文案這類路徑只有 repo 自己知道是不是惰性的，全域清單不猜
#      （repo 自己的清單是延後項，見 README「還沒有 repo 自己的清單」）。
#      txt／yaml／html／toml 同理：requirements.txt 是依賴、config.yaml 是設定。純文件的情境是零個章，
#      照樣會擋，所以有人把這些副檔名加進 light.paths 時，只有這裡會紅。
for f in locales/zh-TW.json requirements.txt config/app.yaml site/index.html pyproject.toml; do
  new_repo "light-not-data-$(echo "$f" | tr '/.' '--')"
  stage_files "$f"
  bash "$MARK" review >/dev/null
  guard_run pretooluse "chore: x"
  full_gate 2 "$G_RC" "$G_OUT" "Z6 只有 ${f}、只蓋 review → 走完整 gate"
done

# Z7 — 輕量級不跑 evidence：分支上先前的 commit 留下壞掉的 .tests，資料 commit 不該被它擋
new_repo light-evidence
add_lines app.py 5 A
for s in simplify review verify-tests security; do bash "$MARK" "$s" >/dev/null; done
break_evidence
guard_run pretooluse "fix: x"
[ "$G_RC" = "2" ] && pass "Z7 前置條件：同一份壞證據在完整 gate 會擋" || fail "Z7 前置條件不成立（rc=${G_RC}）：$G_OUT"
git reset -q HEAD app.py && git checkout -q -- app.py 2>/dev/null || true
stage_files data/prices.csv
bash "$MARK" review >/dev/null
guard_run pretooluse "fix: 資料修正"
[ "$G_RC" = "0" ] && pass "Z7 只有 csv、fix 開頭的訊息 → 放行（不要求 regression、不查舊證據）" \
  || fail "Z7 輕量級仍跑了 evidence（rc=${G_RC}）：$G_OUT"

# Z8–Z10 — 設定不完整或讀不懂時往嚴格倒（enforce_run 是 W 組那個：訊息、gate、steps json）
new_repo light-config
stage_files data/prices.csv
bash "$MARK" review >/dev/null
enforce_run "chore: x"
[ "$E_RC" = "0" ] && pass "Z8–Z10 前置條件：原設定下這份 diff 放行" || fail "Z8–Z10 前置條件不成立：$E_OUT"
jq 'del(.gates.commit_light)' "$PLUGIN/pipeline-steps.json" > steps-nolightgate.json
enforce_run "chore: x" commit "$PWD/steps-nolightgate.json"
full_gate 1 "$E_RC" "$E_OUT" "Z8 gates 裡沒有 commit_light → 走完整 gate"
jq 'del(.light)' "$PLUGIN/pipeline-steps.json" > steps-nolight.json
enforce_run "chore: x" commit "$PWD/steps-nolight.json"
full_gate 1 "$E_RC" "$E_OUT" "Z9 舊 JSON 沒有 light 鍵 → 走完整 gate"
jq '.light.paths = [{"oops":1}, "*.csv"]' "$PLUGIN/pipeline-steps.json" > steps-lightnonstr.json
enforce_run "chore: x" commit "$PWD/steps-lightnonstr.json"
full_gate 1 "$E_RC" "$E_OUT" "Z10 light.paths 有非字串 → 不採信半份清單，走完整 gate"
# Z11 — 只有在 gates 裡有輕量版的 gate 會被降級。別的 gate 名稱不能因為 diff 是資料檔就被換掉：
#       訊息要指名原本那個名稱（'ship'），不是被接上 _light 之後的名稱。
enforce_run "chore: x" ship
{ [ "$E_RC" = "1" ] && printf '%s' "$E_OUT" | grep -q "unknown gate 'ship'"; } \
  && pass "Z11 沒有輕量版的 gate → 不降級，未知 gate 照擋並指名" || fail "Z11 rc=${E_RC}：$E_OUT"

# Z12 — PreToolUse 層在 git 動 index 之前就判斷，所以「這條指令會 commit index 以外的東西」要從
#       指令字串認出來：--only 指名路徑、同一條指令裡先 git add 再 commit。index 只有 csv 加一個
#       review 章，工作樹裡 app.py 有改動；這兩種寫法以前都被當成資料 commit 放行。
new_repo light-index-moves
stage_files data/prices.csv
bash "$MARK" review >/dev/null
echo "changed" >> app.py
guard_run pretooluse "chore: x" "git commit --only app.py -m"
full_gate 2 "$G_RC" "$G_OUT" "Z12 git commit --only <程式碼> → 不走輕量級"
guard_run pretooluse "chore: x" "git add app.py && git commit -m"
full_gate 2 "$G_RC" "$G_OUT" "Z12 git add <程式碼> && git commit → 不走輕量級"
guard_run pretooluse "chore: x" "git --no-pager add app.py && git commit -m"
full_gate 2 "$G_RC" "$G_OUT" "Z12 git --no-pager add <程式碼> && git commit → 不走輕量級"

# Z13 — 把純文件免審關掉（docs_only.gates = []）是要文件走完整 gate。輕量級的允許集合含文件，
#       但整個 commit 都是文件時不該由它接走：至少要有一個檔案真的是資料檔。
new_repo light-docs-gate-off
stage_files docs/notes.md
bash "$MARK" review >/dev/null
jq '.docs_only.gates = []' "$PLUGIN/pipeline-steps.json" > steps-nodocgate.json
enforce_run "docs: x" commit "$PWD/steps-nodocgate.json"
full_gate 1 "$E_RC" "$E_OUT" "Z13 關掉純文件免審後，純文件走完整 gate（不被輕量級接走）"

# Z14 — repo 設成忽略 submodule 時，git diff 不會列出 staged 的 gitlink 變動。submodule 指標更新
#       配一份 .md 不能因此被看成純文件。
new_repo docs-gitlink
git update-index --add --cacheinfo 160000,"$(git rev-parse HEAD)",vendor/lib
PIPELINE_SKIP=1 git commit -qm "add gitlink" --no-verify
git update-index --cacheinfo 160000,0123456789abcdef0123456789abcdef01234567,vendor/lib
stage_files docs/guide.md
git config diff.ignoreSubmodules all
if [ -z "$(git diff --cached --name-only -- vendor)" ] \
   && [ -n "$(git diff --cached --name-only --ignore-submodules=none -- vendor)" ]; then
  pass "Z14 前置條件：這個設定下 git diff 看不到 staged 的 gitlink 變動"
  guard_run pretooluse
  { [ "$G_RC" = "2" ] && ! printf '%s' "$G_OUT" | grep -q "docs-only"; } \
    && pass "Z14 gitlink 變動配 .md → 不算純文件，照擋" || fail "Z14 被當成純文件放行（rc=${G_RC}）：$G_OUT"
else
  echo "  · Z14 這個 git 版本在 diff.ignoreSubmodules=all 下仍列出 gitlink，情境不成立，略過"
fi

# Z15 — 樣式裡有反斜線時整份清單不採信（@tsv 會把它跳脫、read -r 不會還原，送進 git 的就不是原本
#       的樣式；對指令類清單來說「比對不到」等於放寬），而且要說是設定檔的問題。
new_repo rules-backslash
stage_files docs/guide.md
enforce_run "docs: x"
[ "$E_RC" = "0" ] && pass "Z15 前置條件：原設定下純文件放行" || fail "Z15 前置條件不成立：$E_OUT"
jq '.docs_only.instruction_paths += ["weird\\\\path"]' "$PLUGIN/pipeline-steps.json" > steps-backslash.json
enforce_run "docs: x" commit "$PWD/steps-backslash.json"
{ [ "$E_RC" = "1" ] && printf '%s' "$E_OUT" | grep -q "路徑清單讀不懂"; } \
  && pass "Z15 樣式含反斜線 → 不豁免，並說明是 pipeline-steps.json 的清單讀不懂" || fail "Z15 rc=${E_RC}：$E_OUT"

cd "$WORK" || exit 1
echo ""
if [ "$FAILED" -eq 0 ]; then
  echo "=== 全部情境通過 ✓ ==="
  rm -rf "$WORK"
  exit 0
else
  echo "=== 有 $FAILED 項失敗 ✗（工作目錄保留：${WORK}）==="
  exit 1
fi
