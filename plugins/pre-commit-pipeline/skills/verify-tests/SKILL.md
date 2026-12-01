---
description: >
  分析當前 staged diff，判斷該跑哪些測試（unit / integration / e2e / skip），輸出建議清單後寫進
  `.claude/pipeline-state.json` 的 `tests` marker。pre-commit-pipeline plugin 的核心 skill。
  觸發時機：
  (1) 使用者輸入 /verify-tests；
  (2) pre-commit-guard hook 失敗訊息指出 tests marker 缺失/過期；
  (3) Claude 完成 code 改動準備 commit 前，主動跑一次確保測試覆蓋。
  Do NOT trigger for: 沒開 gate 的 repo（`git config --local pre-commit-pipeline.mode` 沒設或是 off）、gate 已豁免的純文件 commit（staged 全是 docs、沒有 SKILL.md／commands／agents／hooks 這類指令檔）、只有資料檔與文件的 commit（csv／xlsx／docx 這類，gate 走輕量級只要 review）、純 config 改動且無 logic 影響。指令類 markdown 仍要 tests marker。
allowed-tools: Bash, Read, Glob, Grep
---

# verify-tests — 測試決策 skill

職責：根據 staged diff 客觀判斷該跑哪些測試，把決策寫進 marker。**不自動跑測試**——只決策、寫 marker、詢問使用者要不要跑。

## Step 0 — 這個 repo 有開 gate 嗎

```bash
git config --local --get pre-commit-pipeline.mode
```

印出 `full` 才往下做。
沒有輸出或印出 `off` → 這個 repo 不受 commit gate 管：告訴使用者「這個 repo 沒有開 commit gate，不需要 tests marker」，結束。
這時 Step 6 的 `pipeline-mark-done.sh` 不會寫任何東西，接著補 `decisions[]` 的那一步會因為讀不到檔而失敗。
印出別的值 → 設定打錯了，commit 會被擋；把值回報給使用者，由使用者決定要改成 `full` 還是 `off`，不要自己改。

## Step 1 — 讀取 staged diff

```bash
git diff --cached --name-status
git diff --cached --stat
```

如果沒有 staged 內容 → 告訴使用者「沒有 staged 改動，先 `git add` 後再跑」，結束。

## Step 2 — 分類每個改動檔案

對每個改動檔案，照下列規則歸到一個 bucket：

### Bucket A：unit test
觸發條件：
- 改 `src/**/*.{ts,tsx,js,jsx,py,rb,go}` 且**有對應的 test file**
- 找 test file 的位置（按優先順序）：
  1. 同目錄：`src/foo.ts` → `src/foo.test.ts` / `src/foo.spec.ts`
  2. 平行 tests 目錄：`tests/foo.test.*`、`__tests__/foo.test.*`
  3. Python: `tests/test_foo.py`
- 用 `Glob` / `Bash find` 找

### Bucket B：integration test
觸發條件：
- 改 `app/api/**`、`routes/**`、`endpoints/**`、`server/**`、`pages/api/**`
- 改 DB schema（`schema.sql`、`migrations/**`、`prisma/schema.prisma`）→ **強制** integration + e2e

### Bucket C：e2e test
觸發條件：
- 改 UI 元件（`.tsx`/`.vue`/`.svelte` in `components/`、`app/`、`pages/`）且專案有 e2e test list
- E2E test list 位置（按優先順序找）：
  1. `docs/e2e-tests.md`
  2. `e2e/tests.json`
  3. `tests/e2e/` 目錄
  4. `playwright.config.*` 存在 → e2e infra ready
- 從 list 挑跟改動相關的測試（用元件名 / route 比對）

### Bucket D：skip（標記原因）
觸發條件：
- 純 `.md` / `.txt` / docs 改動
- `.gitignore`、`.editorconfig`、`prettier`/`eslint` config（不影響 runtime）
- comment-only 改動（用 `git diff --cached` 比對只有 `+//` / `+#`）

如果無法歸類 → 歸到 unit + 標 `confidence: low` 讓使用者確認。

## Step 3 — 輸出建議清單

格式：

```
[verify-tests] staged diff: 3 files, 47 lines

Recommended tests:
  ✅ unit  → tests/auth.test.ts (covers src/auth/login.ts)
  ✅ unit  → tests/session.test.ts (covers src/auth/session.ts)
  ⚠️  e2e   → e2e/login.spec.ts (UI component LoginForm.tsx changed)
  ⏭️  skip  → docs/CHANGELOG.md (pure docs)

Migration changes detected → e2e is REQUIRED, not optional.
```

如果有 missing test file（改了 source 但找不到對應 test）→ 提出來：

```
⚠️ src/auth/oauth.ts changed but no test file found.
   Suggest creating tests/oauth.test.ts before committing.
```

## Step 4 — 詢問使用者

```
要跑哪些？
  [a] 全部跑
  [u] 只跑 unit
  [s] skip 全部（標記為 manual smoke OK）
  [c] 取消（不寫 marker，hook 會繼續擋 commit）
```

如果使用者選 skip，**要求一個原因**（例如：「manual smoke OK」、「only docs」、「reverting prior commit」）。寫進 decisions[].reason。

## Step 5 — 跑選中的測試（如果使用者選了）

用該專案的 test runner（`npm test`、`pytest`、`go test ./...`、`bun test` 等）。從 `package.json` / `pyproject.toml` / `Makefile` 偵測。

跑完抓 pass/fail 數，寫進每個 decision 的 status 欄位。

## Step 6 — 寫 marker

跑這兩行：

```bash
# Step 1: 寫基本 done_at + staged_hash
bash ~/peter-claude-plugins/plugins/pre-commit-pipeline/scripts/pipeline-mark-done.sh verify-tests

# Step 2: 把 decisions[] 補進 marker（保留 done_at + staged_hash）
STATE_FILE="$(git rev-parse --show-toplevel)/.claude/pipeline-state.json"
jq --argjson decisions '<把上面的決策 array 序列化成 JSON>' \
  '.tests.decisions = $decisions' "$STATE_FILE" > "$STATE_FILE.tmp" \
  && mv "$STATE_FILE.tmp" "$STATE_FILE"
```

Decisions array 範例：

```json
[
  {"type": "unit", "target": "tests/auth.test.ts", "status": "passed"},
  {"type": "e2e",  "target": "e2e/login.spec.ts",   "status": "skipped", "reason": "manual smoke OK"},
  {"type": "skip", "target": "docs/CHANGELOG.md",   "reason": "pure docs"}
]
```

`status` 欄位值：`passed` / `failed` / `skipped`。

## Evidence 規則（雙迴路 B-2）

讀 `docs/verification/config.yaml`（不存在則本節全部跳過，marker 不含 evidence 欄位）：

1. staged diff 有檔案 match `layers.ui.paths` → `evidence_required` 加 `"render"`。
   render 證據 = 真實 render 過的具體產物路徑：跑過的 Playwright spec（附 pass 輸出）或 walkthrough 截圖檔路徑。
2. staged diff 有檔案 match `layers.real_sample_pipeline.paths` → `evidence_required` 加 `"real_sample"`。
   real_sample 證據 = runner 對 corpus 的執行結果摘要路徑（測試報告或輸出檔）。
   跑哪一支 runner 用反查：schema v3 的 `runners[]` 逐支比對 `covers` glob，都沒命中就取 `default: true` 那支；
   schema v2 的單數 `runner: '<指令>'` 仍相容（等價於單一免費 runner）。
   命中多支時由便宜到貴依序跑，累加到下一支會超過 `budget_usd`（未設視為 US$1）就停，並註明哪幾支因預算沒跑。
   **判定綠紅不要只看 exit code** —— 多數 eval runner 分數再爛也 exit 0，要比對它印出的指標。
3. staged diff 有檔案 match `layers.external_sources.paths` → `evidence_required` 加 `"live"`。
   live 證據 = repo 的外部來源 probe（`layers.external_sources.tool`，platform 是
   `scripts/probe-external-source.ts`）對**這個 bug 自己的識別碼**跑出來的 JSON 路徑，
   內容必須是 `pass: true`。mock 單元測試全綠、e2e（外部來源全被 stub）全綠都**不算**：
   2026-09-14 一個 WIPO 修法就是這樣在 mock 下全綠、真打才發現 UA 被 403。
   guard 會**自己**從 staged diff 比對這條 paths，命中就強制要 `evidence.live`，不看你有沒有宣告；
   JSON 還必須比每個命中的 staged 檔案新（改完再跑一次 probe）。沒有網路或來源當機時，
   在 `decisions[]` 加一筆 `{"type": "live", "status": "skipped", "reason": "<為什麼>"}`
   （跟其他 skip 同一個位置；guard 會印 NOTE 放行），不要填舊的 JSON。
4. 修的是**問題回報**（triage-report 已用 `pipeline-mark-done.sh repro` 寫入 `.tests.repro`）
   且 commit 將以 `fix` 開頭 → 回報的路徑必須是這次改動裡的測試，三選一：
   - **預設：`repro.spec`**，這次 staged diff（或回報接手後的 commit）裡新增或修改的 `tests/e2e/*.spec.ts`；
   - 外部來源 bug：`repro.probe`，改動後跑過、pass=true 的 live probe JSON；
   - **例外：`repro.integration`**，只限畫面操作和 API 呼叫都觸發不到的路徑（背景 worker、排程、外部來源回應之後的重試邏輯）。
     測試檔同樣要在這次改動裡新增或修改（刪除不算），檔名要照 test runner 慣例取（`*.test.*`、`*.spec.*`、`*_test.*`、`*_spec.*`、`test_*`，程式檔副檔名；只放在 `tests/` 底下不算），而且不能放在 `tests/e2e/`（那是 e2e，走 `--spec`）。
     另外要記兩件 gate 驗不了、所以必須寫下來的事：`--why-not-e2e` 說明為什麼畫面／API 觸發不到；
     `--verified-fails-without-fix` 記下實際驗過的結果：只把修正拿掉（保留新測試）跑一次、確認失敗、還原修正再跑、確認通過，把失敗那行斷言或輸出貼進來。
     整合測試要打真的依賴（例如真 Postgres），把回報的那段邏輯 mock 掉就不算重現。
     例：2026-11-11 回報 267d6c76，firm-stats worker 對 TIPO 的重試，用 `apps/firm-stats/tests/ranking-v3-capture-sessions.int.test.ts` 重現。
     能用 e2e 觸發的路徑不能改用 integration：「e2e 比較難寫」不是理由。
   這條**沒有 skip**：三種都做不到就回去跟使用者說，不要 commit。
5. commit 訊息將以 `fix` 開頭（conventional commit）→ marker 必須含 `regression`：
   `{"test": "<新增/更新的 regression test 路徑>"}` 或 `{"skip_reason": "<為何無法自動化>"}`。
   用 CLI 寫，不要手改 JSON：`bash ${CLAUDE_PLUGIN_ROOT}/scripts/pipeline-mark-done.sh regression --test "<路徑>"`（或 `--skip "<原因>"`）。

Marker payload 範例（在既有欄位之外新增）：

```json
{
  "tests": {
    "staged_hash": "…",
    "done_at": "2026-07-05T12:00:00Z",
    "evidence_required": ["render"],
    "evidence": { "render": "docs/test-report/verify-2026-07-05-foo.md" },
    "regression": { "test": "apps/reader/tests/download-retry.test.ts" }
  }
}
```

證據必須真實存在：guard 會驗每個路徑是存在且非空的檔案或目錄；`live` 還會驗 JSON 內 `pass: true`、`source`/`id`，以及它比每個命中的 staged 檔案新。填假路徑、空檔或舊 JSON 都會被擋。
無法提供時照舊走 `[s]` skip + 理由。

## Step 7 — 回報

跟使用者確認 tests marker 寫好。commit gate 另外還要 simplify、review、security 的 marker（清單以 `pipeline-steps.json` 的 `gates.commit` 為準），而且 staged diff 之後再變，security 與 tests 的 marker 就要重蓋（simplify 與 review 容許小修，超過上限才要重跑，gate 的訊息會點名）——回報時照實說還缺哪些，不要說「下個 commit 不會被擋」。

---

## 重要原則

- **不自動 commit**——這個 skill 只做測試決策，commit 由 hook 守門 + 使用者決定
- **這個 skill 只決策、不修**——測試 fail 就把結果寫進 `decisions[].status` 並回報；要不要修、怎麼修由呼叫端照專案規則處理，不在這個 skill 裡做
- **判斷理由要透明**——每個決策都附 reason，讓 marker 可以被審視
- **找不到 test file 時主動提**——missing coverage 比 false-pass 還危險
