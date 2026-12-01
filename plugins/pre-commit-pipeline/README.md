# pre-commit-pipeline

Commit 守門員 plugin。用 hook 機制強制驗證以下 skill 在 commit 前都跑過：

| Hook 觸發點 | 檢查的 marker |
|------------|---------------|
| `git commit`（PreToolUse Bash，Claude only） | `simplify`、`review`、`security`、`verify-tests` |
| `git commit`（**git-native, 所有 agent**） | 同上（見下方 git-native 層） |

Hook 失敗會 block 並透過 stderr 告訴你該跑哪個 skill。補跑 + 用 `pipeline-mark-done` helper 寫 marker 後即可放行。

**只管明講要管的 repo**：`git config --local pre-commit-pipeline.mode full`，沒設就不管（見下方「哪些 repo 受管」）。

**純文件的 commit 完全免章**（見下方「純文件免審」）；**只有資料檔與文件的 commit 只要 `review` 一章**（見下方「輕量級」）。

原本還有一道 `/ship` gate，2026-09-23 移除，理由見下方「為什麼拿掉 /ship gate」。

## 強制是 git-native 的（跨 agent）

PreToolUse hook 只在 Claude Code 內生效；Codex/Fugu/Conductor 不會跑它。為了讓 commit gate 對**所有 committer**（Claude、Codex、Fugu、Conductor、人手）都生效，真正的地板放在 **git 層**：

- `~/.config/husky/init.sh` — husky v9.1 loader 在每個 husky repo 每次 hook 前都會 source 它。掛在 `pre-commit`（一定存在的 hook），呼叫 git-native guard。
- `hooks/git-commit-msg-guard.sh` — git-native guard 本體。**只納管 `pre-commit-pipeline.mode` 設成 `full` 的 repo**（別人的 repo、沒設的 repo 都不受影響；見「哪些 repo 受管」）。
- **單一清單**：`pipeline-steps.json` 是所有 gate step 的唯一 source of truth；`scripts/pipeline-lib.sh` 是共用 reader/evaluator。要加/減一道關卡只改 `pipeline-steps.json`。
- **步驟有順序，綁定方式跟著順序走**：`gates` 陣列的順序就是步驟順序，`binding` 決定每個步驟的章怎麼算數。見下方「步驟順序與綁定規則」。
- **防批次打勾（anti-gaming）**：2026-09-20 移除，理由見下方專節。
- **沒有 husky 的 repo** → 跑一次 `bash scripts/install-git-hook.sh`，它放一支呼叫 guard 的 stub，讓該 repo 也在 git 層受管（`--uninstall` 移除）。四個要點：
  - **hook 目錄問 git，不寫死 `.git/hooks`**：repo 若設了 `core.hooksPath`，git 只從那裡讀 hook，裝錯地方等於沒裝卻以為有裝。
  - **絕不動不是本工具寫的 hook**。所有權以「內容與本工具會生成的**完全相同**」判定，不靠標記字串或行數——他人的 hook 只要湊巧含有相同字樣，靠標記判斷就會誤報已安裝（實際沒有 guard），uninstall 更會直接刪掉別人的檔案。
  - **guard 路徑在安裝當下解析成絕對路徑寫死**，不留 `$HOME` 讓執行期展開（換使用者、GUI 帶不同 HOME、plugin 搬家都會讓它找不到 guard）；而且找不到時 **fail closed**——一個靜默消失的 gate 比一個會抱怨的危險得多。
  - **husky repo 看的是 user hook 檔案，不是 `.husky/` 目錄**：husky loader 在該 hook 沒有對應 user 檔時會提前結束、根本不 source 全域 init，所以「有 `.husky/` 但沒有 `pre-commit`」的 repo 其實沒被涵蓋，仍需安裝。
  - 沒裝的話那個 repo 只剩 Claude PreToolUse hook 守著，而那層有兩個結構性限制：只在 Claude Code 內生效（Codex / Fugu / 人手 commit 沒守），且它必須從**命令字串**猜這是不是 commit —— 任何提到 `git commit` 的命令都會被誤攔，即使它根本不碰 git（實例：把一段解釋 commit gate 的說明餵給 `codex exec` 時被擋下）。從 git 自己觸發沒有這兩個問題。
- 繞過：`PIPELINE_SKIP=1 git commit …`（通用）；`WIP:`/`backup:` 訊息前綴在拿得到訊息的層（Claude PreToolUse、或有 `.husky/commit-msg` 的 repo）也可繞過。

## 哪些 repo 受管（`pre-commit-pipeline.mode`）

```
git config --local pre-commit-pipeline.mode full    # 這個 repo 的 commit 要過 gate
git config --local pre-commit-pipeline.mode off     # 明講不管（跟沒設的效果一樣，差別只在看得出是決定過的）
git config --local --unset pre-commit-pipeline.mode # 回到沒設
```

沒設就不管。
值不是 `full` 也不是 `off`（打錯字、空字串）時兩層都**擋下**並說開關讀不懂，打錯字不能被讀成 `off`。
這時 `WIP:`／`backup:` 前綴與 `PIPELINE_SKIP=1` 照常是出口（它們本來就排在 gate 之前）；另外 Claude 那一層是整條指令一起擋，所以修正指令要單獨執行，不能跟 `git commit` 寫在同一條。

判定只有一份：`pipeline_repo_mode()`。
`pipeline_enforce()` 套用它，兩支 guard 都只走 `pipeline_enforce()`，所以不會一層管一層不管。
兩支 guard 在讀到乾淨的 `off` 時會自己先離開，那只是同一個判定的捷徑（不受管是最常見的情況，不必先解析指令）；讀不懂的值不走捷徑，照樣由 `pipeline_enforce()` 擋下。
`pipeline-mark-done.sh`、SessionStart 提示、`install-git-hook.sh` 也都問同一個函式。

**只認 repo 自己的設定**（`--local`，含它 include 進來的檔）。
`git config --global pre-commit-pipeline.mode full` 不算數：否則 `~/.gitconfig` 一行就讓整台機器的 repo 受管，正是這個開關要結束的事。
`git -c pre-commit-pipeline.mode=off commit` 也關不掉。
所以確認時要用 `git config --local --get pre-commit-pipeline.mode`，不帶 `--local` 看到的是合併後的值。

沒開 gate 的 repo 裡，`pipeline-mark-done.sh` 不寫任何東西（exit 0 並說明原因），SessionStart 的提示也不出現。
一個例外：repo 留著以前的蓋章紀錄（`.claude/pipeline-state.json`）卻**完全沒設** mode 時，每次開 session 會提醒一行「這個 repo 現在沒人管」，直到有人把它設成 `full` 或 `off`。
規則改成「明講才管」的那一刻，漏設的 repo 會無聲失去 gate，這則提示是唯一會出聲的地方。

### 為什麼不再看 `.claude/` 目錄

2026-11 以前的規則是「repo 根目錄有 `.claude/` 就管」。
那個目錄不是誰選的：Claude Code 開 worktree、存本機設定時會自己建，`pipeline-mark-done.sh` 蓋章時也會建。
2026-10-28 到 11-25 四週的盤點結果：

- 一個以資料檔為主的 repo（82 個 commit，改到的檔案 8,308 個是 csv）和兩個簡報 repo 被管。
- 三個四週內共 54 個 commit 的 repo 因為剛好沒有 `.claude/` 而完全沒管。
- `.claude/` 沒進版控的 repo（五個），主 checkout 會擋、worktree 不擋。其中一個四週 16 個 commit 全在 worktree，一次流程都沒走。
- 那個資料 repo 靠專案記憶裡一句「commit 用 `PIPELINE_SKIP=1`」在繞：64 次 commit 裡 38 次略過，沒讀到那條記憶的 session 另外走了 25 次完整流程。

一個靠巧合決定範圍的 gate，擋到不該擋的地方時大家學到的是怎麼繞它。

### 為什麼放 git config，不放工作樹裡的檔案

- 同一個 repo 的所有 worktree 共用同一份 `.git/config`，不用推算主 checkout 在哪（bare repo、submodule、`--separate-git-dir` 都沒有例外要處理）。
- 不出現在 `git status`，不會被 `git add -A` 帶進團隊的 repo。
- 這是「這台機器上這個 repo 要不要管」的決定，本來就不該跟著 repo 走。

代價是**另外 clone 一份的 repo 不會繼承設定**（worktree 會）。
在暫存目錄 clone 一份來做事的 session 不受管，要管就在那份 clone 裡再設一次。

## 步驟順序與綁定規則

`pipeline-steps.json` 的 `gates` 陣列順序**就是**步驟順序（simplify → review → security → tests；`security` 是 Claude Code 內建 `/security-review` 對 diff 的獨立一道，Codex 用 gstack `cso --diff`，2026-10-28 加入），`binding` 決定每個步驟的章要用哪種方式對上目前的 staged 內容：

| binding | 意思 | 誰是這種 |
|---------|------|---------|
| `content`（預設，沒列到的一律是這種） | 章的 `staged_hash` 必須**等於**目前 staged hash | security、tests |
| `round` | 上面那條成立就算數；否則只要是**同一輪**做的、**後面**有綁內容的步驟替最終內容背書、且它沒看過的變動量在上限內，也算數 | simplify、review（2026-11-30 起） |

### 為什麼需要 round

這個閘門原本只有 `content` 一種判定，而它有個設計上的死結：步驟是有先後的，**照 review
意見修東西必然發生在 simplify 蓋章之後**，內容一改，simplify 的章就過期。要老實過關就得對新
內容重跑 simplify；simplify 再改一點，換 review 的章過期，如此循環。**只要最後一個動作改了任何
東西，前面步驟的章必然失效**，於是 agent 只剩兩條路：請使用者授權 `PIPELINE_SKIP=1`（閘門形同
虛設），或為了過關重跑一次沒有實質意義的步驟。2026-09-20 的 platform PR #1190 就是這樣被擋下、
最後靠繞過才 commit 進去的。

`round` 解開的就是這個結。核心觀察是：**真正看過最終內容的是排在後面的步驟**。排在後面、綁
`content` 的步驟必須對得上最終 hash 閘門才會放行，所以最終內容至少被它看過；唯一沒人保證的是
「前面步驟蓋章之後加的那幾行，過不過得了前面那個步驟」，而變動量上限負責把這件事的範圍框住。

這裡的「背書」只保證最終內容有人看過，不保證是同一種檢查：security 與 tests 不看程式碼品質，
也不做 code review。

### review 也是 round（2026-11-30）

同一個結在 review 身上重演過一次：security 或 tests 階段修了幾行，review 的章就過期，重跑的
review 是多輪、每輪全量重審，又會再報出新的東西來修。platform 每個 session 的收尾時間中位數因此
從 5 到 17 分變成 31 分。現在 review 之後的小修由排在後面的 security 與 tests 背書，只要重跑這
兩步；新增行數超過同一組 `round_drift` 上限才要求重跑 review。

代價要講清楚：review 蓋章之後最多可以再加 40 到 200 行它沒看過的內容（依 staged diff 大小），
而且不能超過它看過而且還在的行數。這些行仍會被 security、tests 與 CI 看到，但不會被 code review
看到。security 刻意維持 `content`，沒有數據支持放寬它（情境 B5 守這一點）。

simplify 的背書人也跟著變成 security 與 tests，因為 review 自己是 `round`，不能替別人背書。

四個章都蓋好之後又改了幾行，閘門會把 security 與 tests 列為要重跑，並另外列出「不用重跑」的
simplify 與 review（情境 B3）。靠 `round` 放行時 stderr 會印一行 NOTE，寫明哪個步驟的章之後
新增了幾行沒重跑，這是 commit 之後唯一查得到的痕跡。

輕量級 gate（`commit_light`）只有 review 一步，它後面沒有別的步驟，所以在那裡 review 仍照
`content` 比對：章蓋好之後資料再變就要重蓋（情境 Z1）。

`risk_tiers.high` 的路徑在閘門這一層沒有例外，閘門不讀 `risk_tiers`。high 的 PR 在 review 之後
又改了程式要不要重跑 review，由 `shipit` 的流程規定，不是由閘門擋。

### round 要同時滿足的五個條件

1. `first_marked_head` 等於目前 HEAD。**HEAD 一變就是新的一輪**（commit、WIP commit、rebase、
   merge main 都算），上一輪的章不能替這一輪背書。不用 merge-base／ancestor 判定，那會讓前一個
   commit 的章替下一個 commit 掛保證。
2. 章在 24 小時內，且時間戳解析得出來。
3. 同一個 gate 裡，它**後面**有綁 `content` 的步驟。那個步驟對不對得上目前 hash 由它自己的
   `content` 規則負責：對不上時被擋下、被要求重跑的是它，不是前面的 `round` 步驟。
   排在 gate 最後的步驟後面沒有人，就算設成 `round` 也會退回 `content`——尾端步驟沒有下游
   能替它背書（情境 H）。
4. 章裡有 `staged_tree`（見下方 Marker 檔）。沒有就沒辦法算變動量。
5. 變動量在上限內，而且不超過這個步驟「看過而且還在」的行數：它蓋章時那份 diff 的大小（HEAD 到
   它的 `staged_tree` 之間新增加刪除的行數），減掉蓋章之後被刪掉的行數。先跑 `/review` 才
   `git add`，章蓋在空的內容上，看過 0 行（情境 B6）；同一個 HEAD 上換做另一件事，章看過的內容
   後來整份拿掉，還在的是 0 行（情境 B8）。兩種都不能替新內容背書。

**任何一條不成立都退回嚴格的 hash 比對**，也就是只有 `content` 那個年代的行為。換句話說，`round`
只會比純 `content` **寬**。條件 5 的後半是 2026-11-30 加的，它比之前的 `round` 嚴：之前 simplify
的章蓋在很小的 diff 上、之後加了比它看過的還多但在 40 行內的內容，或是把它看過的內容改寫掉
大半，現在會被要求重跑。

### 變動量怎麼算

> 「這個 round 步驟沒看過多少內容」＝ 從它的 `staged_tree` 到目前 staged 內容之間的**新增側行數**。

- 只算新增側：被刪掉的行是這個步驟**看過**、而且現在已經不存在的內容，不需要再看一次。
  （蓋章之後才刪掉 HEAD 原有的行，那些行它沒看過，一樣不計；見「刻意接受的缺口」第 12 點。）
- `round_drift.exclude_paths` 裡的路徑**不計入**（預設 `docs/*.md`、`TODOS.md`、`tasks/todo.md`、
  `CHANGELOG.md`；`docs/*.md` 已經涵蓋巢狀，因為非 glob 的 pathspec 裡 `*` 會跨 `/`）。TODO 帳本與驗證文件依全域規則本來就要跟程式碼同一個 commit 更新，計進去
  等於讓帳本自己觸發重跑。**清單要窄**：第一版寫的是整批 `*.md`，結果讓閘門對「產品本身就是
  markdown」的 repo（就是這一個：`SKILL.md`、各 plugin 的 README）完全失明——簡化完再重寫
  300 行 SKILL.md，drift 算出來是 0。
- 上限 `= min( max(floor_lines, ratio_percent% × staged diff 總行數), max_lines )`（總行數同樣不含
  排除路徑），
  三個值都在 `pipeline-steps.json` 的 `round_drift`，現值 40 行 / 30% / 200 行。
- 實際套用的上限是上面那個數字與「這個步驟看過而且還在的行數」取小者（條件 5）。
- 超過上限會擋下，並印出實際行數與上限，此時重跑被點名的那一步是有意義的——它確實有一大塊沒看過。

**校準依據（2026-09-20，用當天與近兩週的真實 session 紀錄）**：simplify 蓋章後到 review 蓋章前
的實際變動，中位數約 29 行、p90 約 136 行，觸發這次修正的 PR #1190 本身只有約 8–25 行（程式碼
部分）。唯一的大案例是 390 行，那是「simplify 之後又寫了一大段新功能」，本來就該重跑。所以 200
行的絕對上限能容納觀察到的所有正常 review 修正，又擋得住 390 那種。要調整就改 `round_drift`。

這組數字是替 simplify 量的。2026-11-30 起 review 也用同一組，沒有另外量過「review 蓋章之後的
變動」；要讓 review 的上限比 simplify 緊，目前的設定檔表達不了，得改程式。

### pre-commit formatter（lint-staged／prettier）

commit 當下 formatter 改寫 staged 檔案 → hash 變 → **security 與 tests 的章過期並擋下**，緩解方式仍是
`pipeline-mark-done.sh` 蓋章前先跑一次同一個 formatter。

simplify 與 review 的章在這個情境下仍然有效（formatter 的改寫通常在變動量上限內），訊息會把它們
列在「不用重跑」那一段；擋下 commit 的是 security 與 tests，重蓋這兩個就通過。

## 純文件免審（`docs_only`）

staged 的**每一個**路徑都命中 `docs_only.paths`、且**沒有**任何一個命中
`docs_only.instruction_paths` 時，commit gate 直接放行，**不需要任何章**。只要有一個不符合，
就照常走完整判定。空的 staged diff 不豁免。

放行時會在 stderr 印一行 `docs-only staged diff — gate skipped（沒有任何檔案落在 docs_only.paths 之外）`，因為一個安靜的
豁免和一個壞掉的閘門長得一模一樣。差一點就免審時（全部是文件形狀、但其中有指令類）也會印出
是**哪些檔**讓它不算純文件。

**豁免同時短路 evidence 硬檢查**，這是刻意的：否則 `fix(docs): 錯字` 仍會被要求補 regression
test，舊的 `.tests` marker 也仍會要求它的證據檔案存在——那就等於沒豁免。短路只發生在「已經
判定為純文件」之後，非純文件的 commit 沒有任何路徑能跳過 evidence。

這個順序（repo 開關 → 純文件豁免 → 完整或輕量 gate → marker → evidence）住在 `pipeline_enforce()` 一個地方，兩支 guard 只呼叫
它、各自保留自己的 exit code 與後續建議。之前是三支各自照順序呼叫兩三個函式＋註解提醒，靠的是
「記得」。兩層測試守著：情境 R 用 grep 斷言 `hooks/` 底下不再直接出現 `pipeline_eval_gate`／
`pipeline_check_evidence`（擋「繞過單一入口」），S1–S3 則讓 evidence 真的執行並斷言三種結果
（擋「順序被改壞」）。R 單獨擋不住順序問題——把 evidence 搬到豁免之前，R 照樣綠。

### 這不是舊的 `^docs/` 規則

改版前 `pipeline_eval_gate` 有一個 `docs_only` 判斷，用的是 regex `^docs/|\.md$`，而且它只豁免
5 秒批次檢查、不是免章（實務效果是純文件一口氣連蓋三個章就過——形式上要求、實質上不檢查）。
2026-09-20 改成誠實的規則時**沒有沿用那個 regex**，因為它有兩個洞：

- `^docs/` 把 `docs/` 底下的**所有**檔案都當文件。platform 的 `docs/` 底下有 644 個非 `.md`
  檔案，包含 16 個 `.ts` 與 59 個 `.json`——其中 `docs/verification/config.yaml` 正是驅動
  evidence 規則的設定檔。豁免掉 5 秒檢查無傷大雅，完全免章就是洞。
- `\.md$` 把**所有** markdown 都當文件，包括 `CLAUDE.md`、`SKILL.md` 這些「就是 agent 指令」
  的檔案。改 agent 的行為規則正是最該被審的那種改動。

所以 `paths` 只收 markdown 加惰性素材（圖片、PDF），`instruction_paths` 再把指令類扣掉。

`*.txt` 進過初稿又拿掉了：`requirements.txt` 是依賴清單，不是文件。抓到它的是
`test-post-restart.sh` 的 installer 情境——它拿 `a.txt` 當一般檔案，於是「未跑 pipeline 卻
commit 成功」突然變紅。情境 Q15 現在守著這條。

### 指令類清單（寧可寬，不可窄）

| 樣式 | 為什麼 |
|---|---|
| `:(glob,icase)**/CLAUDE.md`、`:(glob,icase)**/AGENTS*.md`、`:(glob,icase)**/GEMINI.md` | agent 規則本身；`AGENTS*.md` 才蓋得到 `AGENTS-reference.md`。用 `:(glob)` 而不是 `*CLAUDE.md`，後者會連 `NOTCLAUDE.md` 一起命中 |
| `:(glob,icase)**/SKILL.md` | 外掛 repo 的 59 個 `.md` 裡有 13 個是它 |
| `:(glob,icase)**/skills/**` | `:(glob)` magic 下 `**/` 可以匹配零層目錄，一條就同時蓋頂層與巢狀；`icase` 是因為 macOS 把 `Claude.md` 與 `CLAUDE.md` 當同一個檔，而 git pathspec 預設分大小寫。不加 `:(glob)` 的話 `**/skills/**` 命中不到頂層 `skills/`（`~/.agents` 就是這種結構），要寫成兩條 |
| `:(glob,icase)**/commands/**`、`agents/**`、`hooks/**` | slash command、subagent、hook 的定義；也涵蓋 `skills/*/references/*.md` 這種被 skill 載入的參考檔 |
| `:(glob,icase)**/.claude/**`、`.agents/**`、`.codex/**` | 專案層級的 agent 設定。`:(glob)` 在這裡不只是精簡：舊的 `.claude/**` 只命中頂層，monorepo 的 `apps/x/.claude/skills/**` 會整個漏掉 |
| `:(glob,icase)**/prompts/**`、`:(glob,icase)**/.cursor/**` | 其他 agent 生態的指令目錄 |
| `:(glob,icase)**/.github/copilot-instructions.md`、`.github/instructions/**`、`.github/prompts/**`、`.cursorrules`、`.windsurfrules` | 目前沒有，先納管。單檔收了、同族的目錄形式也要收 |

### 與 `round_drift.exclude_paths` 的差別

兩份清單長得像，問的問題不同，所以**刻意分開**：

| | 問的問題 | 例子 |
|---|---|---|
| `docs_only.paths` | 這個 commit 整體需不需要被審？ | 只改 `TODOS.md` → 免審 |
| `round_drift.exclude_paths` | 算「round 步驟沒看過多少」時，這些行算不算？ | 程式碼 commit 附帶的 `TODOS.md` → 不計入 |

所以 `*.md` 在前者是文件、在後者**絕不能**整批排除（那正是 2026-09-20 修掉的 `SKILL.md` 盲點）。
反過來，`exclude_paths` 原本的 `docs/**` 也有同一個洞的小型版——simplify 蓋章後改 300 行
`docs/tools/gen.ts`，drift 會算成 0。同批收窄成 `docs/*.md`。

**但要誠實記一筆**：兩份清單問的問題不同，**盲點卻是共用的**。「markdown 不等於文件」這個教訓
在這裡修了兩次（2026-09-20 的 `SKILL.md`、這次的 `docs/**`），因為同一個判斷散在兩份資料裡。
長期該做的是一份路徑分類（`doc` / `asset` / `instruction`），兩個政策各自選集合——見 Roadmap B。

### 豁免自己的防線

這個判定的工作是**把閘門關掉**，所以每一種「讀不出來」都必須當成「不豁免」：

- **git 或 jq 失敗一律不豁免**。三個探針都檢查退出碼而不是只看輸出是否為空。少了這層，
  `instruction_paths` 裡放一個非字串會讓 jq 的 `@tsv` 中途 abort、指令清單看起來是空的，
  於是只改 `CLAUDE.md` 也會被豁免。
- **git 太舊（不支援 `:(exclude)`／`:(glob)`，< 1.9）也不豁免**。那種 git 會拒絕每一條
  pathspec，「沒有輸出」若被讀成「沒有非文件檔」，純程式碼的 commit 會被判成純文件並整個放行。
  退出碼檢查已經擋得住這條，開頭的 magic 探針是第二層。
- **PreToolUse 層遇到 `-a`／`--amend`／`-i`／`-o`（`--only`）／`-p`／`-- <pathspec>`、或同一條
  指令裡先有 `git add`／`rm`／`mv`／`restore`／`reset`／`checkout` 這類會動 index 的子命令時不豁免**。
  那一層在 git 之前執行、只看得到當下的 index，而這些形式會把 index 以外的內容放進 commit：
  docs-only 的 index 加上 `git commit -am` 曾經讓帶著程式碼的 commit 整個免審。git-native 層
  看到的是 git 已經更新過的 index，不受影響。**沒涵蓋**：不帶 `--` 的尾隨路徑
  （`git commit -m x app.py`），見「刻意接受的缺口」。
- **repo 設成忽略 submodule 也照樣看得到 gitlink 的變動**（每個探針都帶
  `--ignore-submodules=none`）。否則 submodule 指標更新配一份 `.md` 會被看成純文件。
- **樣式含反斜線、tab 或換行時整份清單不採信**，並印一行說明是 `pipeline-steps.json` 的清單
  讀不懂。這類字元經過 `@tsv` 與 `read -r` 之後會變形，對指令類清單來說「比對不到」等於放寬。

情境 T1–T5、Z12、Z14、Z15 守著這幾條，每一條都做過突變驗證。

## 輕量級（`light`）

staged 的**每一個**路徑都落在「文件＋資料檔」裡、且**沒有**指令類檔案時，`commit` gate 改用 `commit_light` 評估：只要 `review` 一章。
只要混進一個不在集合裡的檔案，就照完整四步走。

允許的集合是兩份清單的聯集：

| 來源 | 內容 |
|---|---|
| `docs_only.paths` | markdown 與惰性素材（跟純文件免審同一份） |
| `light.paths` | `*.csv` `*.tsv` `*.xlsx` `*.xls` `*.docx` `*.pptx` `*.eml` |

輕量版靠名字對應：`gates.commit_light` 就是 `commit` 的輕量版。
`gates` 裡沒有 `<名字>_light` 的 gate 不會被降級，所以打錯的 gate 名稱仍然照「未知 gate」擋下。

降級時 stderr 會印一行說明走的是哪個 gate、需要哪些步驟。

### 為什麼要有這一級

完整 gate 的四步是為程式碼設計的。
一份 csv、一個 docx 交給 simplify 與 security 沒有東西可看，要求了也只會得到補勾，而補勾的章不帶任何訊號（跟純文件免審的理由相同）。
留下 `review` 是因為資料改錯了一樣會出事，值得有一步在看。

### 清單為什麼這麼窄

`*.json` `*.yaml` `*.toml` `*.txt` `*.html` 都**不在**全域清單裡。
它們在多數 repo 是設定、依賴清單或產品本身：`docs/verification/config.yaml` 驅動 evidence 規則，`requirements.txt` 是依賴，`.html` 在簡報 repo 是簡報、在產品 repo 是程式。
整個 repo 都不是軟體的，用 `mode off`。

### 還沒有 repo 自己的清單（延後項）

2026-11 盤點時，受管的 repo 四週內沒有任何一個 commit 命中全域這七種副檔名。
那四週裡「不是程式邏輯卻跑了全套」的 commit 是翻譯文案的 json（4 次）和版本號加 CHANGELOG（6 次），兩者都要靠 repo 自己宣告路徑才分得出來：只有 repo 知道 `messages/*.json` 是文案不是設定。

第一版做過 `git config pre-commit-pipeline.lightPath`，review 時拿掉了，理由是它放錯地方：

- 「這個路徑是惰性的」是 repo 內容的事實，對每一份 clone 都一樣；放在不進版控的 git config，同一個 repo 會一份走輕量、一份走完整。`mode` 放 git config 的理由（這台機器要不要管）套不到它身上。
- 它是放寬 gate 的設定，卻不會出現在任何 diff 裡，也沒有人會 review 到。

要做的時候放進版控裡的檔案（Roadmap B 指名的 `docs/verification/config.yaml`，或 repo 根一個專屬小檔）。
那樣改清單的 commit 自己會走完整 gate。
`_pipeline_staged_fits` 已經收任意多個允許樣式，接上去只是多讀一份清單；要注意的是樣式必須是不帶 magic 的 git pathspec（見下一節），而那份 YAML 目前由語意相反的 `rx()` 在讀。

### 這一級自己的防線

- **指令類照擋**：判定與純文件免審走同一個函式（`_pipeline_staged_fits`）、讀同一次設定（`_pipeline_load_path_rules`），兩邊對「什麼是指令檔」不可能不一致。
- **會 commit index 以外內容的指令不降級**：`PIPELINE_NO_DOCS_EXEMPT` 的檢查住在 `_pipeline_staged_fits` 裡，那是唯一把「index 裡有什麼」翻成「可以放寬」的地方，所以純文件免審、輕量級、以及之後任何新的放寬層級都自動吃到。PreToolUse 層認得哪些寫法、認不出哪一種，見「豁免自己的防線」與「刻意接受的缺口」第 11 點。
- **至少要有一個檔案真的是資料檔**：允許集合裡有文件，是為了讓 csv 可以跟它的說明一起 commit。整個 commit 都是文件時由純文件免審決定，不由輕量級接走；否則把純文件免審關掉（`docs_only.gates = []`）想讓文件走完整 gate，結果會是只要一個章。
- **樣式只能是不帶 magic 的 pathspec**：它們會被接上 `:(exclude)`，而 `:(exclude):(glob)x` 不會報錯、只是什麼都不排除。
- **設定讀不懂就走完整 gate**：`light.paths` 有非字串、`gates` 裡沒有 `commit_light`，都不會變成「不用審」。
- **只降有輕量版的 gate**：別的 gate 名稱不會因為 diff 是資料檔就被換掉。

### 不跑 evidence（刻意的缺口）

`commit_light` 不在 `evidence_gates` 裡。
它唯一的步驟是 review，這一輪沒有新的 `tests` 章；跑 evidence 的話，檢查的會是同一條分支上先前 commit 留下的 `.tests`，`fix(data): …` 會被要求補一個跟資料無關的 regression test。
代價：資料檔如果剛好落在 repo 的 `layers.external_sources.paths` 底下，live 檢查不會被要求。
那份路徑比對走的是 `pipeline_check_evidence()` 裡另一套 matcher（見 Roadmap B），要補就得先收斂兩套 matcher。

### 跟 Roadmap B 的 `path_classes` 的關係

這次**沒有**把三份路徑清單合成一份。
合併要同時處理 exclude 與 magic 的組合、`:(glob)` 會改變既有樣式的意思、以及 Python `rx()` 那套語意相反的 matcher，每一項都能讓閘門靜默變寬。
輕量級只新增一份 `light.paths`，並把「讀清單」與「判斷 staged 是否都在集合內」收成兩個共用函式，讓純文件免審與輕量級先共用同一套實作；清單本身的合併仍記在 Roadmap B。

## 為什麼拿掉 /ship gate

原本 `hooks.json` 用 PreToolUse matcher `SlashCommand` 呼叫 `pre-ship-guard.sh`，要求
`gates.ship` 的五個章（commit 的三個 + `document_release` + `tidy_docs`）才放行 `/ship`。
2026-09-23 的 prompt audit 查 transcript 發現：現在的 Claude Code 是透過 Skill tool
（`{"skill":"ship"}`）呼叫 `/ship`，transcript 裡沒有任何 `SlashCommand` 呼叫，所以這道 gate
**從來沒觸發過**；而這段期間也沒有感覺到有東西因此漏掉。於是整道刪掉，而不是改接 Skill matcher：

- 刪掉的：`hooks.json` 的 `SlashCommand` 項目、`hooks/pre-ship-guard.sh`、`pipeline-steps.json`
  的 `gates.ship`，以及只在 ship gate 缺章時才會印出的 `help.document_release`／`help.tidy_docs`。
- 留著的：`aliases` 裡的 `document-release`／`tidy-docs`。`tidy-docs` skill 仍會呼叫
  `pipeline-mark-done.sh tidy-docs`，拿掉 alias 會讓那一步報錯。這些章照樣寫得進 state 檔，
  只是目前沒有任何 gate 讀它們。
- commit gate 完全不變：`evidence_gates`、`docs_only.gates` 仍只列 `commit`。

## 為什麼拿掉 5 秒批次規則

原本有一條反作弊規則：同一份 staged diff 的 ≥2 個章若 `first_marked_at` 落在
`batch_window_seconds`（5 秒）內，視為「沒真跑就打勾」並擋下。2026-09-20 移除，三個理由：

1. **在最該管的 repo 裡結構上不會觸發**：platform 有 lint-staged，`pipeline-mark-done.sh` 每次
   蓋章前會先跑一次 formatter（3–6 秒），所以連續蓋三個章天生就超過 5 秒。當天幾個 worktree 的
   章剛好各隔 6 秒，不是因為誰在等，而是 formatter 的耗時——這條規則實際上只擋得到沒有
   formatter 的小 repo，而那裡本來就沒什麼好防的。
2. **誤觸之後在同一輪內解不開**：`first_marked_at` 在同一個 HEAD、24 小時內會一直沿用，重蓋不會
   刷新它。一旦被判成批次，照著訊息「重跑再蓋」仍然被擋，唯一出路是 `PIPELINE_SKIP=1`、手改
   state 檔，或等 HEAD 變動。一條誤觸後只能靠繞過解決的規則，實際效果是在訓練使用者繞過閘門。
3. **它分不清要分的兩件事**：「工作做完後把章補齊」和「沒做就蓋章」在時間軸上長得一模一樣。
   任何時間訊號都有這個問題——把假打勾刻意拉開超過視窗即可，換一個秒數只是換一個要繞過的數字。

**移除後擋不住什麼，說清楚**：`simplify`／`review`「沒跑就蓋章」**現在沒有任何機制擋得住**，
不要以為拿掉之後有別的東西接手了。`tests` 只在兩種情況下有實質防線（`pipeline_check_evidence()`
的證據硬檢查）：repo 有 `docs/verification/config.yaml` 且這次 diff 命中對應 layer，或 commit
訊息以 `fix` 開頭；兩者都不成立時（例如這個 plugin repo 自己）它同樣只是一個時間戳。要真的擋住，
得走 Roadmap 的方案 A。

還有一個沒寫在上面三條裡、但份量最重的代價：誤觸時唯一的出路 `PIPELINE_SKIP=1` 關掉的是**整條
閘門**，包含 `tests` 那些真的有效的硬檢查。也就是說這條規則的淨效果，是用一個擋不到造假的檢查，
換到使用者定期練習繞過所有防線。

`first_marked_at` **繼續寫入但沒有讀者**，`first_marked_head` 則自 2026-09-20 起由 round 判定讀取（上方「步驟順序與綁定規則」條件 1）。`first_marked_at` 留著的理由是升級過渡：
已安裝的 plugin cache 裡那份 `pipeline-lib.sh` 還帶著批次檢查，若連寫入一起停掉，它會退回讀
`done_at`。有差別的情境是**重打**——一輪真的跑開了（三個章先後蓋），之後 diff 又動過所以三個
一起重蓋：沿用的分散時間戳會讓舊 cache 放行，不沿用則被它擋下。（同秒三連打在寫與不寫之下舊
cache 都會擋；docs-only 的 staged diff 則本來就豁免。）把 cache 同步成新版之後這個理由失效，
屆時 `first_marked_at` 可以清掉；`first_marked_head` 不行，round 判定靠它界定「這一輪」。

### 給未來開發者的慣例

- 新增一道關卡 → 只改 `pipeline-steps.json`，所有 guard + `pipeline-mark-done.sh` 自動同步。新步驟預設是 `content`（從嚴），要放寬成 `round` 必須確認它**後面**還有綁內容的步驟。
- 改 gate 規則 → 跑 `tests/gate-scenarios.sh`；改 `promote-plugin.sh` → 跑 `tests/promote-scenarios.sh`。上線見下方。
- 新增收尾/編排類 skill → 不用動本 plugin；git commit gate 自動涵蓋任何 commit。
- 會改 code 的 skill 跑完某關卡 → 呼叫 `pipeline-mark-done.sh <step>` 寫 marker。
- 完整 co-update map 見 `~/.agents/AGENTS-reference.md`。

## 元件

- **`skills/verify-tests/`** — 新 skill。分析 staged diff 判斷該跑哪些 unit / integration / e2e 測試。
- **`hooks/pre-commit-guard.sh`** — 攔 git commit，3-marker 檢查。`WIP:` / `wip:` / `backup:` 開頭的 commit message 自動放行。
- **`hooks/session-pipeline-status.sh`** — SessionStart 靜默提示。只對開了 gate 的 repo 說話，dirty diff + stale marker 才印一行；另外兩種情況不看 repo 乾不乾淨：mode 讀不懂（commit 會被擋），以及留著舊蓋章紀錄卻沒設 mode（提醒它現在沒人管）。
- **`scripts/pipeline-mark-done.sh`** — Claude 跑完 skill 後手動呼叫，寫 marker 進 `.claude/pipeline-state.json`。在沒開 gate 的 repo 不寫任何東西。
- **`scripts/install-git-hook.sh`** — 讓沒有 husky 的 repo 也在 git 層受管（`--uninstall` 反安裝）。不覆蓋既有 hook。
- **`scripts/promote-plugin.sh`** — 在 worktree 改完後上線：併進主 checkout ＋ 同步 plugin cache ＋ 自我驗證（見下方「上線」）。
- **`tests/gate-scenarios.sh`** — 閘門判定的情境測試（見下方「測試」）。
- **`tests/promote-scenarios.sh`** — `promote-plugin.sh` 的沙箱情境測試（假 HOME，不碰真實 checkout）。

## 安裝

```
claude plugins install pre-commit-pipeline@peter-claude-plugins
```

加入 `~/.claude/settings.json` 的 `enabledPlugins`。

## Marker 檔

`.claude/pipeline-state.json`（per-project，本機狀態，**加進 `.gitignore`**）：

```json
{
  "simplify":         { "done_at": "...", "first_marked_at": "...", "first_marked_head": "...", "branch": "...", "staged_hash": "...", "staged_tree": "..." },
  "review":           { "done_at": "...", "first_marked_at": "...", "first_marked_head": "...", "branch": "...", "staged_hash": "...", "staged_tree": "..." },
  "security":         { "done_at": "...", "first_marked_at": "...", "first_marked_head": "...", "branch": "...", "staged_hash": "...", "staged_tree": "..." },
  "tests":            { "verified_at": "...", "first_marked_at": "...", "first_marked_head": "...", "branch": "...", "staged_hash": "...", "staged_tree": "...",
                        "decisions": [...], "evidence_required": ["render"], "evidence": {...}, "regression": {...} }
}
```

`staged_hash` = `git diff --cached` 的 SHA256。回答「**還是不是**同一份內容」。

`staged_tree` = `git write-tree` 的結果，也就是蓋章當下 index 的快照。回答「這一步**看過什麼**」——hash 只能回答相同／不同，要算「內容後來走了多遠」需要真的能 diff 的東西。`git write-tree` 只是把既有 index 寫成 tree 物件，不會動到 index 或工作區；index 處於衝突狀態時會失敗，這時這個欄位會被**刪掉**（不是單純不寫——留著上一輪的 tree 會讓 hash 與 tree 描述不同內容，drift 就量到錯的基準），gate 退回嚴格 hash 比對。

`done_at` = 最後一次打勾（含重打）的時間，用於 24 小時陳舊警告。

`first_marked_at` = **這一輪**最早打勾的時間（重打時沿用）。gate 不讀它，留著的理由見上方專節末段。

`first_marked_head` = 寫下它時的 `HEAD`，「這一輪」就是靠它界定的——commit 會推進 HEAD，對不上就是另一輪。**round 判定的條件 1 讀的就是這個欄位**。

`branch` = 寫下它時所在的分支（detached HEAD 時不寫）。只用來判斷整份狀態檔是不是舊工作留下的，見下一節。

`tests` 專屬的三個欄位由 `/verify-tests` 寫入，並受 `pipeline_check_evidence()` 硬檢查（**會擋，不是慣例**）：`evidence_required` 是這次 diff 需要的證據種類（依 `docs/verification/config.yaml` 判定，例如改到 UI 就要 `render`）、`evidence` 是各種類對應的**真實產物路徑**、`regression` 則在 `fix` 開頭的 commit 上必填（`test` 指向回填的迴歸測試，或 `skip_reason` 說明為何無法自動化）。guard 驗每個證據路徑是存在且非空的檔案或目錄；`live` 由 guard 自己從 staged diff 對 `layers.external_sources.paths` 推導（不信 marker 的 `evidence_required`），並驗 probe JSON 的 `pass: true` 與它比命中的 staged 檔案新；無法真連線時在 `decisions[]` 記一筆 `type: live, status: skipped` 附理由。`repro`（`pipeline-mark-done.sh repro --report … --path … --spec|--probe|--integration …`，由 triage-report 寫）標記「這個 fix 回答哪個問題回報、使用者描述的路徑是什麼」：之後的 `fix` commit 必須讓那個 spec 或整合測試在這次改動裡新增或修改（刪除不算；或 probe 在改動後 pass），沒有 skip。內容是否真的對應這次改動仍由寫的人負責。

`--integration <測試檔> --why-not-e2e "…" --verified-fails-without-fix "…"` 是給**畫面和 API 都觸發不到**的路徑用的（背景 worker、排程、外部來源之後的重試）：預設仍是 e2e。
起因是 2026-11-11 platform 回報 267d6c76，bug 在 firm-stats worker 對 TIPO 的重試，e2e 把外部來源全 stub、TIPO 又只放行台灣 IP，只剩真 Postgres 的整合測試能重現，舊規則下只能 `PIPELINE_SKIP`。
gate 檢查四件事：測試檔在這次改動裡新增或修改（規則同 spec）、路徑看起來是測試檔（檔名符合 `*.test.*`、`*.spec.*`、`*_test.*`、`*_spec.*`、`test_*`，且是程式檔副檔名；只放在 `tests/` 底下不算，fixtures、helpers、`openapi.spec.yaml` 都不算）、路徑不在 `tests/e2e/`（是 e2e 就用 `--spec`）、`why_not_e2e` 與 `verified_fails_without_fix` 都不是空白。
「看起來是測試檔」是對抗式審查抓到的洞：只排除 e2e 的話，指名被修的原始碼檔（它一定在改動裡）再填兩個字串就能過，等於一個通用的 skip。
gate 逐欄位讀 marker、不 eval：`fix` commit 遇到 `.repro` 不是物件、或 `head` 不是 commit id 就直接擋；欄位是物件或陣列時照 JSON 文字比對，不會讓檢查讀成空的而被跳過。`head` 是合法 commit id 但不在目前分支的歷史上時，照原本的設計視為已失效的 marker（fix 已落地、或換了工作線），不檢查。
「有動到」只算新增、修改、改名，而且檔案要還在 index 裡；刪除不算。這條 spec 也適用（以前刪掉 spec 也會被當成有動到）。
仍然靠誠實的部分：兩個文字欄位只檢查不是空白（打一個字就過），測試檔判定只看命名（照 test runner 慣例取名的檔案就算）。
「拿掉修正測試會失敗」gate 沒辦法自己驗（要真的依賴，例如 Postgres），所以要求把驗證時看到的失敗斷言或輸出寫進 marker；它是一份紀錄，不是證明，跟 `--confirmed` 一樣留給 review 與稽核看。
這個欄位刻意要值、不是開關：布林旗標等於多打一個字就過，寫下失敗的那一行至少逼人真的跑過一次。

### 舊工作留下的狀態檔一律作廢

狀態檔是 gitignore 的，切分支不會帶走它。Claude 桌面 app 會把舊 session 的 worktree 資料夾重用給新 session，
新分支上就留著上一個任務的 `tests.evidence`（指向已經不存在的截圖）和 `regression` 要求，新工作的 commit 因此被擋，
而且 auto mode 不准 agent 自己清，每次都要使用者手動介入（FloenAi/platform，2026-10-24、10-26 各一次）。

所有讀寫狀態檔的地方（gate、evidence 檢查、`pipeline-mark-done.sh` 三種寫法、`read-marker.sh`、SessionStart 提示）
都經過同一個 `pipeline_read_state()`。只要有任何一個 entry 符合下列任一條，**整份**檔案視為不存在：

1. `branch` 跟目前分支不同（兩邊都不是 detached 時才比）。
2. `first_marked_head` 不是目前 `HEAD` 本身或祖先，或那個 commit 根本不存在。

只看第 2 條抓不到事故本身的形狀：章是在 commit **之前**蓋的，只有一個 commit 的分支留下的 `first_marked_head`
就是它的分岔點，之後從 main 開的每條新分支都包含它。第 1 條補這個洞；第 2 條則涵蓋還沒有 `branch` 欄位的舊 marker。

作廢的意思是「當作沒有任何 marker」：gate 照常列出缺少的步驟，並多印一行說明為什麼忽略舊檔；
不讀它的 evidence／regression。讀取路徑不刪檔，下一次 `pipeline-mark-done.sh` 寫入時從 `{}` 重建、覆蓋掉舊內容。
JSON 壞掉的檔案不算過期，照舊讓寫入失敗、保留原檔。

代價：rebase、`git reset` 掉蓋章時的 commit、或把分支改名，也會讓章作廢，要重跑一次全部步驟。方向只會更嚴，不會多放行。

## 工作流程

```
1. 改 code → git add
2. /simplify           → pipeline-mark-done simplify
3. /review             → pipeline-mark-done review
4. /security-review    → pipeline-mark-done security
5. /verify-tests       → skill 自帶寫 marker
6. git commit          → pre-commit-guard 放行 ✓
```

第 3 步的 review 如果改了東西（正常情況），**不需要回頭重跑 simplify**：security 與 tests 的章對得上最終內容，simplify 走 `round` 判定即可。第 4 步的 security 若改了東西，review 同樣走 `round` 判定，不用重跑，只要重蓋 security → tests。只有在 simplify 或 review 蓋章之後的新增超過上限時才會要求重跑那一步，訊息會印出實際數字與上限。

中間存檔：git 層用 `PIPELINE_SKIP=1 git commit -m "..."` 跳過（husky repo 的 `pre-commit` 階段讀不到訊息，故不能再靠 `WIP:` 前綴）；Claude 內建 PreToolUse hook 仍認 `WIP:`/`backup:` 前綴與 `PIPELINE_SKIP=1`。

## 刻意接受的缺口

這幾件事是想過之後決定不處理的，不是漏掉：

1. **變動量上限之內的內容，simplify 與 review 都可能沒看過**（security 與 tests 看過）。這是
   `round` 的定義本身，不是 bug。上限就是在框這個缺口的大小。
2. **沒跑步驟就蓋章，完全擋不住**（詳見「為什麼拿掉 5 秒批次規則」與 Roadmap 方案 A）。
3. **二進位檔的變動不計入變動量**（numstat 對二進位檔回報 `-`）。實務上 staged 二進位檔多半是
   截圖／測試素材，不是 simplify 要看的東西。
4. **`*.svg` 被當成惰性素材**，但 SVG 技術上可以內嵌 script。這裡只是「免審」不是「會被執行」，
   風險低；文件配圖是常態，為它加檢查不划算。
5. **`docs_only` 的判定只看路徑，不看內容**。一份 `docs/guide.md` 裡貼滿可執行指令、或一個
   名為 `notes.md` 的 symlink 指向別處，都會被當成文件放行。要再往下收就得讀內容，那不是 hook
   該做的事。
6. **指令類清單是 plugin 全域的**，各 repo 沒辦法補自己的特殊結構（`docs/skill-refs/*.md`
   之類）。要調整只能改 plugin 這份，權威來源下放到各 repo 的想法記在 Roadmap B。
7. **變動量只看行數，不看性質**：30 行的核心邏輯改寫和 30 行的字串常數變動一樣計。要分辨性質
   就得真的理解程式碼，那是 agent 的工作，不是 hook 的工作（hook 內有 120 秒預算，且不能 spawn
   agent CLI）。
8. **開關是 agent 自己改得動的**：`git config pre-commit-pipeline.mode off` 是一行指令，
   跟 `PIPELINE_SKIP=1` 一樣擋不住有心繞過的 agent。這個 plugin 從來不是 anti-gaming 機制（見「為什麼
   拿掉 5 秒批次規則」）；誰可以改這個設定是行為規則的事（`~/.agents/AGENTS.md` 那條「不得自行繞過
   gate」要把它列進去），hook 擋不住。gate 自己的訊息只說「由使用者決定」，不教人設 off。
9. **輕量級的判定只看副檔名**：一份改了公式的 xlsx 和一份改了數字的 xlsx 一樣只要 review。
   兩種情況特別薄：(a) 被程式讀取的資料檔，例如 `tests/fixtures/*.csv`、seed 資料、定價或權限
   對照表，改它可以讓紅的測試變綠，而輕量級不要求 `tests` 章；(b) xlsx／xls／docx／pptx 是
   二進位檔，`git diff` 只印 `Binary files differ`，`review` 那一步實際上看不到內容。要收的話是加
   一份「命中就不降級」的目錄清單，那是政策決定，而且又是一份路徑清單（Roadmap B）。
10. **另外 clone 的副本不繼承 mode**（worktree 會）。見「哪些 repo 受管」。
11. **PreToolUse 層靠讀指令字串判斷三件事，都有讀不到的寫法**（git-native 層都不受影響，所以
    受影響的是只靠 PreToolUse 的受管 repo，也就是沒有 husky、也沒跑過 `install-git-hook.sh` 的）：
    - *這條指令是不是 commit*：認得 `git`、零到多個全域選項、`commit` 這個形狀，中間隔幾個空格、
      tab 或反斜線換行都算（`git  commit`、`git --no-pager commit`、`git -c k=v -C <路徑> commit`、
      `git --git-dir <路徑> commit`）。選項的值可以帶引號、跳脫的空白、`$(…)`、`${…}`，而且可以
      混在同一個字裡（`-c user.name="A B"`、`--git-dir=".git dir"`、`-C /a/my\ repo`）。
      `commit-tree`、`commit-graph` 是別的子命令，不算；`-c commit.gpgsign=false` 的值不會被讀成
      子命令；沒有反斜線的換行是指令結束，不算同一條。值裡面有跳脫的引號（`"A \"B\" C"`）或
      巢狀的 `$(…)` 時字會斷錯，這時只要 `git` 後面緊接選項，而且同一行在 `commit` 之前出現過
      引號、反斜線、`$` 或反引號，就照寬鬆讀法算 commit（保底，確保不比 2026-11 修正前鬆；代價是
      `git -c core.pager="less -R" log --grep commit` 這種會被誤認）。
      「參數另外寫成一個字」的全域選項要列在 hook 的清單裡才認得（以 hook 裡的 `_OPT_NOT_C` 為準；
      寫這段時列的是 `-C`、`-c`、`--git-dir`、`--work-tree`、`--namespace`、`--super-prefix`、
      `--config-env`、`--attr-source`）；
      git 日後新增這種選項而清單沒跟上時，那個寫法會放行。`--選項=值` 是一個字，不用列。
      認不出來的：git alias（`git ci`）、把 `git` 或 `commit` 這兩個字本身拆開、加引號或放進變數
      （`"git" commit`、`g=git; $g commit`、用 `eval` 拼出來）、指令寫在腳本檔裡再執行、以及不經過
      Bash 工具的 commit（其他能跑 shell 的 MCP 工具；`hooks.json` 的 matcher 只有 `Bash`）。
      alias 以外，照一般習慣打指令不會碰到；有心繞過擋不住，跟第 8 點同一個結論，歸行為規則管。
      反方向有一種誤認：單引號裡的反斜線換行不是續行，但 hook 照樣把它接起來，
      `echo 'git \⏎commit'` 會被當成 commit。
    - *這條指令 commit 的是不是只有 index 裡的東西*：不帶 `--` 的尾隨路徑
      （`git commit -m x app.py`）認不出來。要分辨「路徑」和「某個旗標的參數」得真的解析指令，
      猜錯會讓所有用 heredoc 寫訊息的 commit 失去豁免。git 接受的長選項縮寫（`--amen`、`--inc`、
      `--onl`）與 `--pathspec-from-file=` 也認不出來；這幾種要刻意這樣寫才會出現。
    - *這條指令對哪個 repo commit*：認得行首的 `cd`／`pushd`（含括號裡的；後面接 `&&`、`;`、
      `||` 或換行，路徑後面帶重導向也行），但只看兩行：整條指令的第一行，和第一個 commit 所在的
      那一行，兩行都有就依序套用。另外認得 `git -C <路徑>`（前後夾著其他全域選項也認得；路徑
      可以整個包在引號裡或用反斜線跳脫空白）。認不出來、會退回工具 cwd 的：其他行或一行中段的
      `cd`（例如 `set -e`、`cd <repo>`、`git commit` 各佔一行）、放在變數或 `$(…)` 裡的路徑、
      引號只包住一部分的路徑（`~/"my repo"`）、`--git-dir`／`--work-tree` 指到別處。另外兩種只看一個目標：有兩個 `-C` 時只跟第一個
      （git 是累加的，`-C <不受管> -C <受管的絕對路徑>` 實際 commit 到後者）；一條指令裡有
      兩個 commit 時只判斷最後一個帶 `-C` 的。
      反方向防了三層：commit 訊息的文字長得像 `git -C <路徑> commit` 時，要落在指令位置
      （某一行開頭，或緊接 `;` `&` `|` `(`）、`commit` 後面接的是空白、`;` `&` `|` `<` `>` 或行尾
      （文章裡通常接 `)`、`"`、句點）、而且那個路徑真的是 git repo，三個都成立才會跟過去。
      訊息內文裡以 `cd` 開頭的行不會被跟：內文在 commit 之後，先寫進檔案的內文夾在第一行和
      commit 那一行之間，兩種都不在會看的那兩行裡。例外是先寫進檔案的內文裡剛好有一行完整的
      `cd <別處> && git commit …`：那一行會被當成「第一個 commit 所在的那一行」（cd 這條路不檢查
      目的地是不是 repo，因為 `cd <新資料夾> && git init && … && git commit` 是正常流程）。
      另外的縫是訊息內文某一行剛好是一條完整的
      `git -C <不受管 repo> commit …`，或訊息裡帶分號、後面接這樣一條。
      不受管是預設之後，看錯 repo 的結果是放行。
12. **review 改成 `round` 之後，`round` 原有的幾個量不到的地方也適用於 code review**（2026-11-30
    的 adversarial review 逐條實測過，這次沒有處理；security 與 tests 仍會看到這些 diff）：
    - *蓋章之後只刪不加，不計*：review 之後刪掉 HEAD 原有的 900 行、一行都沒加，變動量是 0。
      拿掉驗證或權限檢查本來是 review 要看的變更。只要同時有新增，條件 5 就會把被刪的行數從
      上限扣掉；純刪除要收的話是只對 review 計刪除側，目前的設定檔表達不了每個步驟各自的算法。
    - *上限的分母是最終 staged diff*：review 之後刪一個 700 行的舊檔，30% 那一項就被推到 200 行的
      絕對上限。條件 5 會因為那 700 行把實際上限扣到很低，分母本身沒有改。
    - *git 屬性可以讓檔案不計*：`.gitattributes` 把 lock 檔、snapshot、產生檔標成 `-diff` 或
      `binary` 時，numstat 回報 `-`，這些檔案之後怎麼變都不計。加 `--text` 可以收，但第 3 點的
      截圖類素材會跟著被當成文字算行數。
    - *`docs/*.md` 的排除蓋到 docs 底下的指令類 markdown*：`docs/prompts/agent.md` 在
      `instruction_paths` 是程式碼，在 `round_drift.exclude_paths` 卻整批不計。這是 Roadmap B
      「三套路徑分類」的同一個問題。
    - *只看行數*（第 7 點的延伸）：一行 40 KB 的 bundle 算 1 行；把檔案 `git mv` 到會被框架當成
      路由的位置算 0 行。
    - *Linux 上 `round` 永遠不成立*（靜態推論，沒有在 Linux 實測）：`_pipeline_iso_to_epoch` 只有
      BSD `date -j` 的寫法，GNU date 會失敗回 0，章一律被當成超過 24 小時。方向是偏嚴，不會漏放，
      但雲端 session 拿不到 `round` 省下的時間。要收的話是加 `date -u -d` 的 fallback，而且只能在
      確認是 GNU date 時走，否則 BSD date 上壞掉的時間戳可能被讀成現在。

## 測試

三支腳本，都不碰任何真實 repo（各自開暫存 git repo／假 HOME），可重跑：

```
bash <這個外掛>/tests/gate-scenarios.sh      # 閘門判定的情境
bash <這個外掛>/tests/promote-scenarios.sh   # 上線腳本（假 HOME 沙箱，含「失敗要還原」）
bash <這個外掛>/test-post-restart.sh          # hook 端點 + mark-done 寫入路徑 + installer
```

三支都從腳本自身位置推導外掛路徑，所以**在 worktree 裡跑測到的是你正在改的那份**
（`PIPELINE_PLUGIN_ROOT` 可覆寫）。`gate-scenarios.sh` 涵蓋的情境：

| | 情境 | 期望 |
|---|------|------|
| A | simplify@舊內容、review+tests@目前內容（2026-09-20 的死結） | 放行，且真實 commit 通過 |
| B | review 之後新增超過上限（400 行） | 擋下並要求重跑 review，且真實 commit 被擋 |
| B2 | review 之後小修 8 行，security+tests@目前內容 | 放行 |
| B3 | 四個章蓋好後又改 10 行 | 擋下；只要求重跑 security 與 tests，simplify 與 review 列為不用重跑 |
| B4 | 接 B3，只重蓋 security 與 tests | 放行 |
| B5 | security@舊內容，之後小修 8 行 | 擋下並要求重跑 security（security 沒有放寬） |
| B6 | simplify 與 review 蓋在空的 staged 內容上，之後才 stage 30 行 | 擋下並要求重跑 review（看過 0 行不能背書） |
| B7 | state 檔的 `staged_tree` 被改成 `--output=<檔名>` | 擋下，而且沒有檔案被寫出來 |
| B8 | 章蓋在 100 行的 `other.py` 上，之後整份拿掉、換成 30 行的 `feature.py` | 擋下並要求重跑 review（看過的行不在最終內容裡） |
| C | 完全沒蓋 simplify | 擋下 |
| D | HEAD 已換（上一輪的章） | 擋下 |
| E | 舊格式 state（無 `staged_tree`／`first_marked_head`） | 不報錯；hash 相符放行、過期擋下 |
| F | simplify 之後改動超過上限 | 擋下並印出行數與上限 |
| G | simplify 章超過 24 小時 | 擋下 |
| H | round 步驟後面沒有 content 步驟 | 退回嚴格比對 |
| J1 | simplify 之後只動 `exclude_paths` 裡的檔案（`docs/*.md`、`TODOS.md`） | 放行（不計入變動量） |
| J2 | simplify 之後重寫 300 行 `SKILL.md`（沒被排除的產品內容） | 擋下（第一版整批排除 `*.md` 時會放行） |
| M | 以刪除為主的修正（新增 5 行、刪除 248 行） | 放行（只算新增側；改成加總側這條會紅） |
| N | `exclude_paths` 是 `[]`／字串／物件，`round_drift` 的值不是整數 | 退回預設，閘門不能自己炸（bash 3.2 的空陣列展開） |
| O | index 有衝突讓 `git write-tree` 失敗 | `staged_tree` 被刪掉，不沿用上一輪的值 |
| Q1 | 全 `docs/*.md`、零個章 | 放行並印說明 |
| Q2 | 純文件混一個 `.ts` | 照常擋 |
| Q3/4/9 | `CLAUDE.md`／巢狀 `skills/**/SKILL.md`／頂層 `skills/*.md`／`apps/x/.claude/skills/**`／`docs/AGENTS.md` | 都擋，訊息指名該檔 |
| Q5 | 舊 JSON 沒有 `docs_only` 鍵 | 不豁免、不報錯 |
| Q6 | 真實 `git commit` 一正一反 | 純文件過、混程式碼擋 |
| Q7 | PreToolUse 與 git-native 兩條路徑 | 行為一致 |
| Q8/15 | `docs/tools/gen.ts`／`docs/verification/config.yaml`／`requirements.txt` | 都擋（舊 `^docs/` 與 `*.txt` 的洞） |
| Q10 | `.md` 配一張 `.png` | 放行 |
| Q11 | `docs_only.gates` 拿掉 `commit` | 不豁免（證明接線是活的，不是死碼） |
| Q12–Q13 | 2026-09-20 的兩個真實案例（`~/.agents` 改 `AGENTS*.md`／platform 純文件含 svg） | 擋／放行 |
| Q14 | simplify 後改 300 行 `docs/tools/gen.ts` | 計入變動量並擋下 |
| S1–S3 | 讓 evidence 真的有東西可擋：純文件豁免／commit gate／`evidence_gates` 不列 commit | 放行／擋下／放行（證明接線是活的） |
| S4 | 刪掉 `exclude_paths` 鍵 | 什麼都不排除（不得有硬編 fallback） |
| S5 | 空的 staged diff | 不豁免 |
| S6 | `evidence_gates` 型別壞掉 | 仍跑 evidence（fail-closed） |
| T1 | 帶 `-a`／`--amend`／`-i`／尾隨 pathspec 的 commit 形式（index 之外的內容；含 `git --no-pager commit -- <路徑>`，以及 `-am` 帶 80 KB 多行訊息：超過 pipe buffer 時偵測不能失效） | 都不吃豁免 |
| T2 | git 不支援 `:(exclude)`／`:(glob)` | 不豁免（fail-closed） |
| T3 | `instruction_paths` 裡有非字串 | 不豁免（不採信半份清單） |
| T4–T5 | `Claude.md` 大小寫變體／`.cursor/rules`、`prompts/`、`.github/instructions` | 都算指令類 |
| R | `hooks/` 直接呼叫 `pipeline_eval_gate`／`pipeline_check_evidence` | 變紅（不得繞過單一入口） |
| U | 不存在的 gate 名稱／`gates.commit` 是空陣列／`pipeline-steps.json` 讀不到（有／沒有 `set -u`，外加真的 PreToolUse hook） | 擋下並說明原因，hook 以 exit 2 結束（修正前三種都會放行） |
| K | 四個章同秒連打 | 放行（5 秒規則已移除） |
| L | `staged_tree` 指向已不存在的物件 | 擋下（算不出變動量就退回嚴格，不 fail open） |
| W1 | 舊分支（一個 commit）的狀態檔帶著不存在的截圖與 regression，切到新分支 | 照「沒有 marker」擋下並說明；重跑全部步驟後放行，真實 commit 通過，舊欄位消失 |
| W1b | 沒有 `branch` 欄位的舊 marker，蓋章 HEAD 在另一條分支上 | 過期 |
| W2 | 蓋章後同一條分支又 commit 了別的檔案 | 章照舊有效、放行 |
| W3 | `first_marked_head` 指向不存在的 commit | 過期；下一次寫入只留新章 |
| W4 | 狀態檔是壞 JSON | 寫入失敗、原檔保留（不被當成過期吞掉） |
| X1–X2 | 問題回報的 `repro --spec`：spec 在／不在這次 diff 裡；`feat:` 訊息 | 放行／擋下／不跑 repro（舊行為不變） |
| X3 | `repro --integration`，測試在 diff 裡、理由與驗證欄位齊全 | 放行；真實 commit（PreToolUse 與 commit-msg 兩條）都放行 |
| X4–X5 | integration 缺 `why_not_e2e`（空白）／缺 `verified_fails_without_fix` | CLI 拒絕；手改 marker 後 gate 擋下（X5 訊息說明怎麼驗），真實 commit 兩條都擋 |
| X6–X7 | integration 指向 `tests/e2e/`／測試檔沒在這次改動裡 | 擋下 |
| X8 | `--integration` 與 `--spec` 混用；`--why-not-e2e` 單獨出現 | CLI 拒絕 |
| X9 | 手改 marker：欄位是物件／陣列、`.repro` 是字串、`head` 不是 commit id | `fix` 一律擋下，marker 內容不會被執行；`feat` 不受壞 marker 影響 |
| X10 | `repro --probe`：pass 且較新／比 staged 檔舊／pass=false | 放行／擋下／擋下（舊行為不變） |
| X11 | marker 只有 report 與 path | 擋下 |
| X12 | 測試在 marker 之後的 WIP commit 裡，fix commit 只帶修正 | 放行 |
| X13 | integration 指向被修的原始碼、`openapi.spec.yaml`、`tests/fixtures/`、`tests/helpers.ts`；`./` 開頭的路徑 | 擋下（不是測試檔）；CLI 去掉 `./` |
| X14 | 刪掉既有測試 | 不算有動到，擋下 |
| X15 | marker 之後有 WIP commit，測試在最後的 fix commit 才 stage（兩條真實 commit 路徑） | 放行（第一版的 `git diff \| grep -q` 會因 SIGPIPE＋pipefail 誤擋） |
| Y1 | 有 `.claude/` 但沒設 mode，程式碼零個章 | 兩層都放行，真實 commit 通過 |
| Y2 | mode=off，程式碼零個章 | 兩層都放行；直接叫 `pipeline_enforce` 也放行（開關在入口本身，不只在 guard 的捷徑） |
| Y3 | mode=full、完全沒有 `.claude/` | 兩層都擋，真實 commit 被擋 |
| Y4 | mode 打錯字／空字串 | 兩層都擋，訊息說開關讀不懂（不能被讀成 off） |
| Y5 | 主 repo 設 full，在沒有 `.claude/` 的 worktree 裡 commit；主 repo 改 off | 擋／放行，兩層與真實 commit（hook 裡的 `GIT_DIR` 指向 worktree 自己的 gitdir）都一致 |
| Y6 | 在 off 的 repo 蓋章 | exit 0、說明原因、不建 `.claude/`、不動 `.gitignore`；改 full 後同一個指令會寫章 |
| Y7 | SessionStart 提示：full／off／值打錯 | 提示／靜默／先講 commit 會被擋 |
| Y8 | 全域設 full、repo 自己沒設；mode 寫在 `.git/config` 的 include 裡 | 放行（只認 repo 自己的設定）／受管 |
| Y9 | mode 打錯時蓋章 | exit 1、說明原因、不寫檔 |
| Y10 | 安裝器：沒設 mode／值打錯／husky repo 沒設／husky repo 設 full | 照裝並提醒／照裝並轉述說明／不說已涵蓋並提醒／說已涵蓋 |
| Y11 | 環境繼承來的 `_PIPELINE_REPO_MODE=off` 或亂值 | 不採信，照擋 |
| Y12 | `pipeline-lib.sh` 語法壞掉：repo 沒設 mode／設 full | 放行（不拖累不相干的 repo）／擋下並說是 lib 讀不到 |
| Y13 | 留著舊蓋章紀錄卻沒設 mode；明確設成 off | 開場提示它現在沒人管／不提示 |
| Y14 | 環境有舊式 `GIT_CONFIG`、repo 沒設 mode | 兩層都放行 |
| Y15 | hook 在不受管的資料夾裡跑，指令是 `git -C <受管 repo> commit`（含前後夾著 `-c k=v`）／`(cd … && …)`／`pushd … && …` | 都擋（認得目標 repo） |
| Y15 | hook 在受管的 repo 裡跑，commit 訊息的文字提到 `git -C <別的資料夾> commit`（訊息中間、或分號後面接一個不是 repo 的資料夾） | 不被帶走，照擋 |
| Y15 | 同上，訊息文字是 `(git -C <不受管 repo> commit)`、`x; git -C <不受管 repo> commit`（`commit` 後面接 `)` 或 `"`），或訊息內文有一行以 `cd <別的資料夾> &&` 開頭（內文寫在 `-m` 裡，或先用 heredoc 寫進檔案再 `commit -F`） | 不被帶走，照擋 |
| Y16 | 受管 repo、零個章，指令是 `git  commit`（兩個空格）／tab／反斜線換行（含斷在 `comm\` 中間）／`git --no-pager commit`／`git -P commit`／`git --git-dir … --work-tree … commit`／`git commit-graph write && git commit`／`git add app.py;git commit`／`-c user.name="A B"`、`-c "…"`、`-c '…'`、`-c user.name=$'A B'`、`--git-dir=".git"`、`-c core.pager="less \| cat"` 這些值帶引號的寫法／值裡有跳脫引號或巢狀 `$(…)`（走保底）／`--namespace=`（空值） | 都認得是 commit，擋下 |
| Y16 | hook 在不受管的資料夾裡跑，`-C <受管 repo>` 前後夾著 `--no-pager` 這類全域選項、兩側多了空格或 tab、路徑包在引號裡、路徑含空白（引號或反斜線跳脫）、後面再接一個 `-C .`；或開頭是 `cd "<受管 repo>" &&`、`cd … ⏎`、`cd … \|\| exit 1;`、`pushd … >/dev/null &&`、`cd … > /dev/null 2>&1 &&`；或 `cd <受管 repo> && git commit` 前面先有一行註解或 `set -e`；或 `-C <受管 repo> commit` 後面緊接 `\|` 或 `;` | 看對 repo，擋下 |
| Y16 | 受管 repo、零個章，指令是 `git commit-tree`／`git commit-graph write`／`git log --grep commit`／`git --no-pager show commit`／`git -C <repo> log -- commit`／`git --no-pager stash push -m commit`／`git -c commit.gpgsign=false log`（`rebase --continue`、`cherry-pick` 同）／`git --version;echo commit done`／`git --help\|grep -i commit`／沒有反斜線的換行（上一行結尾 `git`、下一行開頭 `commit=1`） | 不是 commit，不管 |
| Z1 | 只有 csv、零個章；蓋了 review；之後 csv 再變 | 擋且只要求 review；兩層都放行並印說明；章過期照擋 |
| Z2／Z4 | csv 混 `.py`／csv 配 `SKILL.md` | 完整 gate |
| Z3 | csv 配 `.md`，只有 review 章 | 放行 |
| Z5 | index 只有 csv，指令是 `git commit -am` | 完整 gate（同 T1） |
| Z6 | 只有 json／`requirements.txt`／yaml／html／toml，只蓋 review | 都走完整 gate（這些不是資料檔） |
| Z7 | 分支上留著壞掉的 `.tests`，資料 commit 用 `fix:` 訊息 | 放行（輕量級不跑 evidence）；同一份壞證據在完整 gate 會擋 |
| Z8–Z10 | `gates` 沒有 `commit_light`／沒有 `light` 鍵／`light.paths` 有非字串 | 都走完整 gate |
| Z11 | 對沒有輕量版的 gate 名稱送資料 commit | 不降級，未知 gate 照擋並指名原本的名稱 |
| Z12 | index 只有 csv，指令是 `git commit --only app.py`／`git add app.py && git commit`／`git --no-pager add app.py && git commit` | 完整 gate |
| Z13 | `docs_only.gates = []`，staged 只有 `.md`，只蓋 review | 完整 gate（純文件不被輕量級接走） |
| Z14 | `diff.ignoreSubmodules=all`，staged 是 gitlink 變動配一份 `.md` | 不算純文件，照擋 |
| Z15 | `instruction_paths` 多一個含反斜線的樣式 | 不豁免，並說明是清單讀不懂 |

## 上線（在 worktree 改完之後）

```
bash <這個外掛>/scripts/promote-plugin.sh
```

四步，順序是 **cache 先、main 後**：把 worktree 的內容 rsync 進 `~/.claude/plugins/cache/…`
（Claude Code 的 PreToolUse 層讀的是 cache 副本）→ 印出兩處 `pipeline-lib.sh` 的 SHA256 確認一致
→ 用 worktree 的版本重跑情境測試 → 都通過才把分支併進主 checkout（git 層與蓋章腳本讀的是它）。
會先印出要做什麼並等你輸入 `yes`（非互動請設 `PROMOTE_ASSUME_YES=1`）。

驗證發生在 cache 已經被換掉**之後**，所以先把 cache 備份起來，雜湊不符／檔案有 drift／情境測試
沒過時還原回去並明講「已還原」。那時主 checkout 還沒動，兩邊都停在舊版。
`tests/promote-scenarios.sh` 的 P7 就在驗這條路徑。

**為什麼是這個順序（2026-11 調整，原本先合併再同步）**：兩份副本不一致時，只有一個方向相容。

- *cache 新、main 舊*：新 guard 擋下，agent 去跑主 checkout 的舊蓋章腳本，章照樣寫得出來。
- *main 新、cache 舊*：舊 guard 照舊規則擋下（例如「有 `.claude/` 就管」），新蓋章腳本在沒開
  gate 的 repo 不寫章，章永遠補不齊，出口只剩 `PIPELINE_SKIP=1`。

原本的順序會經過第二種狀態，而且驗證失敗時只還原 cache、不退回已經 fast-forward 的 main，
不一致就留在那裡。squash merge 之後手動同步時也一樣：**先 rsync 進 cache，再 pull 主 checkout**。

> 2026-10-26 的「舊工作狀態檔作廢」讓閘門在 rebase／reset／改分支名時變嚴，但進行中的 session 不受影響：
> 舊版 mark-done 寫的 marker 沒有 `branch`，只走祖先判定，同一條分支上照常有效。
>
> **這支腳本的前提**：2026-09-20 這次的改動只會讓閘門**變寬**，且新舊 state 格式雙向相容，
> 所以上線時間點不必避開進行中的 session。**日後若改成更嚴的規則，這個假設不成立**——那時要先
> 確認沒有 session 正卡在 commit 中途，或改成分階段上線。
>
> **2026-11 的「repo 明確開關」就是不成立的那一種**：新規則下沒設 `pre-commit-pipeline.mode` 的 repo
> 一律不管，所以上線**之前**要先在每個該管的 repo 設好 `full`，否則它們會在上線那一刻靜默失去 gate。
> 順序是：各 repo 先設 mode（舊規則不讀它，沒有副作用）→ 再跑這支腳本。反過來，以前在 worktree 裡
> 不受管的 repo（`.claude/` 沒進版控的那些）設了 `full` 之後會開始被擋，進行中的 session 下一次 commit
> 就會遇到。state 格式沒有變。

## Roadmap（已知延後項，回來改時看這裡）

> 2026-06-26 把 commit gate 改成 git-native（涵蓋 Codex/Fugu/Conductor）+ 抽 `pipeline-steps.json` 單一清單 + 加批次打勾偵測（該偵測已於 2026-09-20 移除）。當時刻意延後以下兩項：

- **A — 讓「打勾」綁定真實 evidence**（防止「沒跑 review 卻 mark」）。**`tests` 這一步已經做完了，`simplify` / `review` 還沒。**

  **已完成（2026-07-05，`fc81fd1` + `8ae7af3` + `9c02134`）**：
  - `verify-tests` skill 依 `docs/verification/config.yaml` 判定這次 diff 需不需要 `render` / `real_sample` 證據，寫進 marker 的 `evidence_required`。
  - `pipeline_check_evidence()`（`pipeline-lib.sh`）是**會擋的硬檢查**，不只是格式約定：`evidence_required` 裡每個 key 都必須有非空的 `evidence[key]`；`fix` 開頭的 commit 必須有 `regression.test` 或 `regression.skip_reason`。
  - git-native 與 PreToolUse **兩層都接上**了這個檢查。

  **未完成**：`simplify` 與 `review` 的 marker 仍只有時間戳與 hash，沒有任何 evidence 要求 —— **「沒真跑 review 卻打勾」目前沒有任何防線**。2026-09-20 移除批次打勾偵測（C）之後，這件事完全沒有機制在擋（移除理由見上方專節：C 擋不住它要擋的行為，卻會誤擋而且誤擋後只能靠 `PIPELINE_SKIP=1` 脫身）。這一項因此從「有部分防線」升級為 **pipeline 目前最大的漏放面**。

  **回來做時**：`pipeline_check_evidence()` 目前寫死只讀 `.tests`，把它參數化成能檢查任一 step，就能沿用整套機制 —— 缺的是「`simplify`/`review` 的 evidence 由誰寫入」這個決定，不是機制。evidence 定義成「**查了什麼**」而非「找到什麼」即可繞開 `simplify` 可能合法無產出的難題（`tests` 的 `decisions[]` 本來就允許 `skip` 條目）。不要直接改 gstack skill（`review`/`simplify` 是 symlink，升級會被覆蓋）；由 orchestrator（`shipit` 或一支 wrapper）在真的跑完之後寫入。
  - 原本記著「使用者要求 `shipit`/`afk`/`end` 維持現有 scope，故未動」——**該約束 2026-07-29 起已不成立**，`shipit` 當日為了偵測 repo 自有 ship 機制而改過 step 4/7。現在缺的是決定，不是阻礙。
  - 這個 repo 沒有 TODO 帳本，所以這一段就是帳本。為了讓下次回來時不用重新想，缺的決定寫成三個具體選項：(1) **誰寫入**——`shipit` orchestrator，還是一支包住 `/simplify`／`/review` 的 wrapper skill？(2) **evidence 的 schema**——沿用 `tests` 的 `evidence`／`decisions[]` 形狀，記「查了哪些檔案／哪幾條規則」，還是只記一個 agent session id？(3) **無產出時怎麼過**——沿用 `decisions[] {status: skipped, reason}`，還是要求至少列出檢查清單。
- **B — round 綁定的四個已知弱點**（2026-09-20 的 review 提出，當次評估後延後，理由寫在這裡以免下次重新想一遍）：
  - **背書關係是隱含的**：「後面有 content 步驟」靠 `gates` 陣列位置推導；日後往
    `gates.commit` 尾端加一個 `lint`，`lint` 就自動變成 simplify 的背書人，即使它根本不看程式碼品質。更深的做法是把關係寫成資料
    （`"simplify": {"binding":"round","vouched_by":["security","tests"]}`），或抽一份 canonical 的有序
    `steps` 清單、各 gate 只列子集。當初沒做的理由是只有一個 round 步驟、一個背書人。
    2026-11-30 起這個前提不成立：simplify 與 review 都是 round，背書人是 security 與 tests，
    兩者都不看程式碼品質。目前的處理是把「背書」的語意明講成「最終內容有綁 content 的步驟
    看過」（見「為什麼需要 round」）；往 `gates.commit` 加步驟時仍要自己確認它改了誰的背書關係。
  - **同一個 lib 裡現在有三套路徑分類**：`round_drift.exclude_paths`（算不算 drift）、
    `docs_only`（要不要審）、以及 `pipeline_check_evidence()` 讀專案 `docs/verification/config.yaml`
    的 `layers.*.paths`（要不要證據）。三套問的是不同政策問題，但分類本身應該只有一份：
    `path_classes: {doc, asset, instruction}`，各政策選自己要的集合。這樣「markdown 不等於文件」
    這種教訓只需要修一個地方（目前修了兩次）。2026-11 加輕量級時多了第四份（`light.paths`），
    但它與 `docs_only` 已共用同一次讀取與同一個判定函式；還沒收進來的是 drift 的排除清單與
    evidence 的 `layers.*.paths`（理由見「輕量級」一節的最後一段）。
  - **而且兩套 matcher 語意相反**：drift 與 docs_only 走 git pathspec，evidence 走
    `pipeline_check_evidence()` 裡的 Python `rx()`。同一個字串在兩邊意思不同——`*.md` 在 git
    命中 `docs/a.md`、在 `rx()` 不命中；`**/skills/**` 在 git 不加 `:(glob)` 命中不到頂層、在
    `rx()` 命中。要收斂就全部走 git pathspec（統一加 `:(glob)`），Python 只負責讀 YAML。
  - **`instruction_paths` 硬編在 plugin 層**，對所有 repo 生效。知道 `prompts/`、
    `docs/skill-refs/*.md` 算不算指令的是 repo 不是 plugin；權威來源應該下放到各 repo 的
    `docs/verification/config.yaml`，plugin 這份當**地板**（repo 只能加不能減）。
  - **`staged_tree` 與 `staged_hash` 是同一個概念的兩個欄位**：tree OID 本身就是 index 的正規
    內容雜湊，可比較也可 diff，理論上能取代 `staged_hash` 並讓 `compute-staged-hash.sh` 整支
    消失。沒做的理由：那會改變 marker 格式，而這次的硬性限制是對進行中 session 的舊 state
    雙向相容。要做的話得單獨一輪、配合 cache 同步。
  - **「每個步驟各自負責哪些檔案」缺一等公民**：drift 的排除清單與「文件變動讓 security／tests
    的章過期」是同一個缺概念的兩面。做出 per-step scope 可以一次關掉兩者，但
    **它不會取代 round**——review 之後的修正本身就是程式碼，死結還在。
- **C — 兩支測試腳本的共用樣板**（`mkrepo`／`pass`／`fail`／`gate_run` 各寫兩份）可以抽成
  `tests/lib.sh`；`scripts/read-marker.sh` 全 repo 零引用，是既有死碼，一併處理。
- **D — 壞設定的測試只蓋到 PreToolUse 層**（2026-09-23 PR #4 審查提出）：情境 U 用截斷的
  `pipeline-steps.json` 驗了 lib 與 `hooks/pre-commit-guard.sh`（exit 2），但 git 層的
  `hooks/git-commit-msg-guard.sh` 遇到同樣的壞設定要以非 0（exit 1）結束、擋下 commit，這條沒有測試；
  「設定檔無讀取權限」（`chmod 000`）這種讀不到的形式兩層都沒測。**回來做時**：在 U 裡對
  git-native guard 補一筆截斷設定、兩層各補一筆 `chmod 000`（測完要 `chmod` 回來，否則暫存目錄清不掉）。
- **E — `promote-plugin.sh` 不支援「PR 已經 squash merge」**（2026-09-23 PR #4 上線時遇到）：
  第 1 步把 worktree 分支 `merge --ff-only` 進主 checkout，但 squash merge 之後 main 已經有等價內容、
  分支的 commit 卻永遠不會是 main 的祖先，第 1 步必定以「無法 fast-forward」中止；錯誤訊息說
  「完成後重跑會偵測到已經併好」，在 squash 的情況下重跑也一樣卡住。當次改成手動只做第 2 步
  （`rsync -a --delete --exclude='.in_use/'` 主 checkout → cache）。**回來做時**：偵測「分支內容
  已在 main」（例如 `git diff main <branch> -- $REL` 為空）就跳過第 1 步、直接從主 checkout 同步。
  順帶：正向同步（第 106 行）已排除 `.in_use`，但失敗時的還原（`restore_cache`，第 99 行）是用
  備份整份 `rsync --delete` 回寫，會把同步期間 Claude Code 新建或移除的 `.in_use` 標記換回備份時的狀態；
  還原時也該 `--exclude='.in_use'`。
- **G — PreToolUse 只掛在 `Bash` 工具上**（2026-11-30 審查提出，待使用者決定）：其他能跑 shell 的工具
  （終端機 MCP 的 `run_in_terminal`、Desktop Commander 的 `start_process`）參數欄位也叫 `command`，
  把 `hooks.json` 的 matcher 改成 `Bash|mcp__terminal__run_in_terminal|mcp__.*__start_process` 就能讓同一支
  hook 擋到它們。沒做的原因：matcher 要重開 session 才生效，當時驗證不了 hook 對這些工具是否真的會觸發；
  另外沿用舊分頁的終端機，hook 拿不到它實際的 cwd。跟「刻意接受的缺口」第 11 點其他項不同，這一種不需要
  刻意換寫法，Bash 被擋後改用別的工具就會碰到。
- **H — 語系不是 C／UTF-8 時 hook 會以 rc=1 結束**（2026-11-30 審查實測）：`LANG=zh_TW.Big5` 配上 UTF-8 的
  中文訊息，sed／grep 回報 illegal byte sequence，hook 以 1 結束，Claude Code 把非 0 非 2 當成放行。
  2026-11-30 之前的版本就是這樣。目前使用的機器是 C 語系，碰不到；要收的話是在 hook 開頭固定語系，
  但 lib 裡處理路徑的部分要一起驗。
- ~~**F — PreToolUse 解析 `cd ~/<repo> && …` 時不展開 `~`**~~ —— **2026-09-30 完成**，與下一個同源問題一起修：
  - 開頭是 `~` 或 `~/` 的 `cd` 路徑會先換成 `$HOME`。
  - hook 以 payload 的 `cwd`（Bash 工具實際所在的目錄）為基準，不再用 hook 行程自己的 cwd。
    worktree session（`.claude/worktrees/<name>/`）的 hook 行程可能停在主 checkout，原本會評估主 checkout 空的 index，
    staged hash 變成空 diff 的 `e3b0c442…`，每次 commit 都被誤擋（2026-09-30 platform #1383、#1384 都因此改用 `PIPELINE_SKIP=1`）。
  - gate-scenarios 情境 V 覆蓋三種情況：payload cwd 是 worktree 時放行、`cd ~/…` 會展開、payload cwd 的 repo 沒蓋章仍擋下。
- ~~**非-husky repo 的一鍵 installer**~~ —— **2026-07-29 完成**，見 `scripts/install-git-hook.sh`（上方「強制是 git-native 的」一節）。
  - 當初記的兩條路裡，「由 installer **設定** `core.hooksPath`」沒有採用：那是整個 hooks 目錄的替換而非疊加，會讓 repo 既有的 `.git/hooks/` 全部失效。改用塞 stub。但**讀取**既有的 `core.hooksPath` 是必要的——repo 自己設了的話，git 只從那裡找 hook。
