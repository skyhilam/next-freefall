# Freefall Autonomy & UX 交付報告（2026-12-21）

## 1. 問題證據與根因分類

### 已觀察事實（`history.json` / `brain.log` / 進程狀態）
- **目前背景運行的是舊版 `Freefall-prev-1735.app`（PID `47540`，brain PID `47542` 監聽 `127.0.0.1:8765`）**，不是 20:01 交付的 `app/build/Freefall.app`，也不是本輪新建的 `app/build/Freefall-next.app`。本輪全程未停止、未重啟 PID `47540`/`47542`。
- **`ITEM[0]`**（`EBFC48C0-CF53-4709-AEB0-EAF69D20F86F`，`17.84s`，`state=stopped`，標題 `'你幫我回覆一下terminial agy 既問題'`）：
  - `steps` 只有 `inspect`（`ok=true`）與 `click 359 623`（`ok=false`，`"Clicked (stale_target)"`）。
  - `notes`: `["Stopped after 10 turns without finishing"]`（`brain.log`: `task 996494031600002 max_turns: Stopped after 10 turns without finishing`）。
- **`ITEM[1]`**（`B5AC397F-DA02-4573-8A5B-DC7FF89E47F7`，`8.85s`，`state=done`，貼上約 10KB 的 `FREEFALL_CONTINUATION.md`）：
  - 回覆叫用戶手動開 Terminal 執行 `pwd && git rev-parse --short HEAD && git status --short | wc -l` 再貼回輸出（用戶貼回 `/Users/hotinlam/Sites/next-freefall`、`3f4444b`、`60`）。

### 已證實根因
1. **運行二進制過舊**：PID `47540` 仍是 17:35 舊包，缺乏先前已修的焦點交還、多行輸入 chunking、Stop 後新任務分流與 yield/resume 修復。
2. **`stale_target` 誤觸「The user interrupted」與空轉 10 輪**：`dispatch.py` 在 `stale_target` 時呼叫 `interrupt("command rejected")`，`loop.py` 原本把所有非 yield 中斷都當成用戶打斷去等 `user_idle` 並注入 `"The user interrupted"`；且連續無有效動作沒有早停保護，直接消耗 10 輪。
3. **焦點交還與自主復原缺口**：即使最新原始碼原本也缺乏 `NSApp.yieldActivation(to:)` / 最頂層外部視窗後備、server 端 `_wait_external_frontmost()`、Drive 模式安全障礙提示（`DRIVE_RECOVERY_HINTS`），以及當 `frontmost_app == "Freefall"` 時明確提醒模型用 `open "App"` 或座標點擊。
4. **顯示與長內容可讀性缺口**：Popover 寬度僅 `360`、輸入欄單行、回答卡缺少格式化 Markdown 區塊與捲動、`guide` `kind == "answer"` 未同步到 `AppState.answer`、`HistoryView` 對貼上 10KB prompt 缺少收合與 Markdown 排版、overlay `AnswerCard` 點擊卡片主體會誤關。

### 推測與未知
- 用戶先前貼回的 `60` 項 dirty/untracked 與更早指南 `51` 項相差 `9` 項，屬於中途正常新增/修改檔案（截至本文件寫入前 `git status --short` 為 `65` 項，寫入本文件後為 `66` 項）；但無法逐一確認用戶手動命令當時的退出碼與完整輸出。
- `Freefall-prev-1735.app` 當時實際選擇的視覺模型回傳品質、延遲及與 `ITEM[1]` 長 prompt 的互動細節未重放真模型請求，故屬未知。

---

## 2. 本輪改動檔案

### 自主性、焦點交還、復原與早停
- `app/Sources/FreefallApp/main.swift`：新增 `topExternalApplication()`（無紀錄時後備最頂層 layer-0 非 Freefall 視窗擁有者）與 `activateExternalApp()`（macOS 14+ 先 `NSApp.yieldActivation(to:)` 再啟動目標 app），接上 `activatePreviousApp` 與 `state.retryActivateExternalApp`。
- `app/Sources/FreefallApp/AppState.swift`：新增 `retryActivateExternalApp`（`ask()` 等待焦點交還期間最多重試一次）、將 `s.events.guide`（`kind == "answer"`）鏡像到 `showAnswer(text)`，並新增 `TaskRecord.outcomeLabel`、`isLongPrompt`、`displayTitle`。
- `src/freefall/server/session.py`：匯入並處理 `EMPTY_TURNS_STUCK`、新增 `_state_event` / `focus_settle_s = 0.4` 與 `_wait_external_frontmost()`（在 `plan()` 非 local 且非 routine 時等待前景離開 Freefall）。
- `src/freefall/server/dispatch.py`：新增 `DRIVE_RECOVERY_HINTS`（僅限 `open_not_found`、`element_disabled`、`off_target_element`、`ax_focus_failed`；安全/權限拒絕與未知錯誤仍 fail-closed 回傳 `None`）、`stale_target` 改為可執行提示、Drive 模式下 `frontmost_app == "Freefall"` 時於 `client_state_hint()` 補充提示。
- `src/freefall/brain/loop.py`：新增 `EMPTY_TURNS_LIMIT = 4`、`EMPTY_TURNS_STUCK = "no valid actions ran"`、`_empty_turn_streak` 與 `_interrupt_reason`；`command rejected` / `needs_replan` 不再假裝用戶打斷；連續 4 輪無有效動作即早停為 `status="stuck"`。
- `src/freefall/brain/prompt.py`：在 `How to work:` 增加兩條簡短安全自主原則，保留既有安全與確認邊界。

### 可讀性與排版
- `app/Sources/FreefallApp/FormattedAnswerView.swift`（新增）：以 `FreefallCore.AnswerBlock.parse(text)` 排版段落/清單/程式碼區塊，移除所有 `.link` run（避免點擊跳轉），支援水平捲動與 `.textSelection(.enabled)`。
- `app/Sources/FreefallApp/PopoverView.swift`：新增 `static let popoverWidth: CGFloat = 430`（自 `360` 擴寬）、多行草稿輸入框（`axis: .vertical`, `.lineLimit(1...5)` 與行/字數提示）、可捲動格式化 `answerCard`（`maxHeight: 260`，固定 Copy/Insert/Dismiss）、強化 `now(t)` 與 `recent` 狀態徽章/摘要顯示，並在 `activityHeight > 0` 時包覆外層捲動。
- `app/Sources/FreefallApp/HistoryView.swift`：視窗 `860x580`、側欄 `250`、長 prompt 可收合（切換任務時自動重置）、筆記套用 `FormattedAnswerView` 與分隔線、加寬 `actionRow`。
- `app/Sources/FreefallClient/UI/DrawLayer.swift`：`answerWidth = 440`、`answerMaxHeight = 500`、行距 `3`，移除 `AnswerCard` 主體點擊即關閉（保留關閉鈕與 `Esc`）。

### 測試新增與同步
- `tests/test_autonomy_and_recovery.py`（新增，10 項離線 WebSocket / fake provider 測試）：本輪修正其中 2 項測試 fixture（`test_drive_recovery_stops_after_max_retries` 避開 instant-command 捷徑改走 planner 迴圈；`test_stale_target_gives_actionable_feedback_not_user_interrupted` 補送 `frame(19, color="black")` 驗證畫面變更後完成 `done`）。
- `app/Tests/FreefallAppTests/StreamlinedUXTests.swift`：寬度斷言對齊 `PopoverView.popoverWidth`，新增 `displayTitle`/`FormattedAnswerView`/guide 鏡像、焦點交還重試一次、及長多行離屏渲染測試。
- `app/Tests/FreefallAppTests/PopoverLayoutTests.swift`：將 5 處硬編碼 `360` 更新為 `PopoverView.popoverWidth`。

---

## 3. 驗證結果（僅列實際已跑命令與結果）

### 本輪最終執行通過
- `@State` 靜態檢查（排除註解）：`AT_STATE_LINT=OK (0 bare @State)`，RC=`0`。
- `swift build --package-path app --build-tests`：Build complete（2.45s），RC=`0`。
- `FreefallCoreTests`（本輪較早執行，之後無 Core 變更）：`325 tests in 39 suites passed`（2.815s），RC=`0`。
- `FreefallAppTests`（隔離 `HOME`/`TMPDIR`/`FREEFALL_UPDATE_PROFILE`/`FREEFALL_KEYCHAIN_SERVICE=ai.freefall.offline-tests`/`FREEFALL_DISABLE_HISTORY_STORE=1`）：`127 tests in 5 suites passed`（9.756s），RC=`0`。
- `FreefallClientTests` 精確正向白名單：
  - 列舉驗證：`ENUM_EXIT=0 CLIENT_TOTAL=318 SAFE=284 EXCLUDED=34 UNKNOWN=0 SELECTED=284 OVERLAP=0 SET_EQUALITY=True DIFF_LINES=0`
  - SHA-256：`37410b6e13a34218e63a851a7054acfe7747a7cb4965211d43db3563cf946f0d`
  - 執行結果：`284 tests in 24 suites passed`（1.106s），RC=`0`，`CLIENT_EXCLUDED_EXECUTED=0`。
- Python（`.venv/bin/pytest -q tests/test_autonomy_and_recovery.py tests/test_background_recovery.py`）：`30 passed`（10 + 20，25s），RC=`0`。
- 其餘 11 套相關 Python 套件（本輪較早執行通過，之後無相關程式碼變更，共計 13 套目標套件合計 `309` 項）：`test_bundle_signing.py` (12)、`test_first_model.py` (11)、`test_planner_repeats.py` (11)、`test_private_drive_shortcuts.py` (21)、`test_protocol_spec.py` (10)、`test_server.py` (30)、`test_skydive_acceptance.py` (34)、`test_task_workflow_improvements.py` (67)、`test_user_yield_resume.py` (18)、`test_voice_e2e.py` (54)、`test_windows_drive_type_pacing.py` (11)。
- 離屏視覺渲染檢查（PNG 已檢視無截斷重疊；`HistoryView` 側欄在 `bitmapImageRepForCachingDisplay` 下延遲載入為空白）：
  - `/Users/hotinlam/.gemini/antigravity-cli/brain/4318e62a-5c89-4522-ae24-13fcde9d6148/scratch/ui-audit-20261221/popover-long.png`
  - `/Users/hotinlam/.gemini/antigravity-cli/brain/4318e62a-5c89-4522-ae24-13fcde9d6148/scratch/ui-audit-20261221/history-long.png`
  - `/Users/hotinlam/.gemini/antigravity-cli/brain/4318e62a-5c89-4522-ae24-13fcde9d6148/scratch/ui-audit-20261221/popover-active-confirm.png`

### 既有未修復失敗 / 超時（不可宣稱全套通過）
- `tests/test_routines.py`：RC=`1`（2 項 dry-run recording 測試，既有失敗）。
- `tests/bench/everyday_requests/test_everyday_requests.py`：RC=`1`（`open-safari-and-mail` 9/10，既有失敗）。
- `tests/test_lines_parity_fixture.py`：RC=`1`（4 項 `rightcmd` hold-conflict 測試，既有失敗）。
- `tests/test_gate_backtracking.py`：TIMEOUT（>45s，既有超時）。
- `tests/test_install_script.py`：TIMEOUT（>45s，既有超時）。

---

## 4. App Bundle 與備份路徑

| 路徑 | 狀態 | 簽章 / 備註 |
| --- | --- | --- |
| `/Users/hotinlam/Sites/next-freefall/app/build/Freefall-next.app` | **本輪新候選包（20:29）** | `codesign --verify --strict` 有效；`Identifier=ai.freefall.app`、`TeamIdentifier=3GSXRNQ96V`、`Authority=Apple Development: ho tin lam (HSFV3HW48E)` |
| `/Users/hotinlam/Sites/next-freefall/app/build/Freefall.app` | 保留未動（20:01） | 先前通過空白 TextEdit 6/6 真機 E2E 的穩定包 |
| `/Users/hotinlam/Sites/next-freefall/app/build/Freefall-prev-1816.app` | 保留未動（18:16） | 舊備份 |
| `/Users/hotinlam/Sites/next-freefall/app/build/Freefall-prev-1735.app` | **運行中未動（17:35）** | PID `47540` + brain PID `47542`（`127.0.0.1:8765`） |
| `/Users/hotinlam/.gemini/antigravity-cli/brain/4318e62a-5c89-4522-ae24-13fcde9d6148/scratch/dirty-backup-20261221-2015.patch` | 保留 | dirty tree 增量備份（另有 `dirty-backup-20261221.patch`） |

---

## 5. 未驗證項目與限制（勿視為已完成）
- **`Freefall-next.app` 尚未跑真模型／真桌面端到端（E2E）驗收**：為避免重啟用戶正在運行的 PID `47540` 及佔用 port `8765`，本輪僅完成離線 Swift/Python 回歸與離屏 PNG 檢視；未對 `Freefall-next.app` 實測切去隔離 Terminal 執行唯讀命令、TextEdit 多行、Stop/新任務或 yield/resume。
- **macOS `Input Monitoring` 權限缺失**：先前實測 `CGGetEventTapList` 顯示 `keyDown`/`keyUp` 遭 TCC 過濾（`has_keyDown=False, has_keyUp=False`）；在用戶於系統設定手動授權前，一般打字中斷與實體雙 `Esc` 不可用（滑鼠與 `flagsChanged` 可用）。
- **實體雙 `Esc`、語音（真咪／STT／TTS）、34 項被排除的 `FreefallClientTests`、Rust 測試**：本輪未執行／未驗證。
- **系統服務邊界**：隔離 `FreefallAppTests` 使用臨時 `HOME`/`TMPDIR` 與獨立 `FREEFALL_KEYCHAIN_SERVICE`，但仍無法靜態證明零接觸 `securityd`/`cfprefsd` 命名空間查詢。

---

## 6. 用戶安全切換與試用最短步驟
1. 先正常結束目前舊版 Freefall（menu bar 選 Quit，或確認 PID `47540` 與 `47542` 已結束）。
2. 啟動新候選包：
   ```sh
   open "/Users/hotinlam/Sites/next-freefall/app/build/Freefall-next.app"
   ```
3. 先用**隔離空白目標**做 3 個小驗收（不碰私人文件與真憑證）：
   - 在隔離 Terminal 視窗開啟狀態下，從 Freefall Popover 貼上唯讀小測：`run pwd and git rev-parse --short HEAD in the open Terminal window and tell me the output`。確認焦點切回 Terminal 且不再叫你手動貼命令。
   - 在空白 TextEdit 測試多行輸入（含空行與中文）。
   - 任務進行中試 `Stop task`（確認不續跑）再送新指示；以及滑鼠短暫移開後停手觀察自動續作。
4. 若候選包體驗滿意再手動替換為 `app/build/Freefall.app`（保留前版備份）；若異常直接退回 `app/build/Freefall.app`（20:01 版）。如需一般鍵盤打字中斷或實體雙 Esc，須由你本人在「系統設定 → 隱私權與安全性 → 輸入監控」授權。

---

## 7. 20:55 需求理解、上下文傳遞與失敗防誤報聚焦查修

### 三宗真實 History 案例分類（區分理解 / 觀察 / 目標 / 操作 / 舊版包 / 未知）
- **目前運行狀態**：`Freefall-next.app`（PID `28455`，20:49:59 啟動）+ brain PID `28464`（`openai:gpt-6.3-astra`、`--stt-language yue`、直讀本 repo `.venv` Python）。本輪全程**未重啟** PID `28455`/`28464`，因此執行中的 brain 記憶體仍載入修改前的 Python 程式碼。
- **`ITEM[2]`（`B5AC397F`，20:07，舊版 `Freefall-prev-1735.app`，13,780 字指南 prompt）**：
  - **已證實**：模型其實有按指南規則在非 Terminal 目標前停手；真正拖垮的是舊版缺乏焦點交還（`yieldActivation` / `_wait_external_frontmost` / own-UI focus hint），令 Freefall 彈窗留在前景並把命令推回用戶。
- **`ITEM[1]`（`EBFC48C0`，20:14，舊版 `Freefall-prev-1735.app`，`"你幫我回覆一下terminial agy 既問題"`）**：
  - **已證實**：需求有理解到（先 `inspect 198 529 969 83`），但 `click 359 623` 在推論期間畫面像素變動觸發 `stale_target`；舊版 `dispatch.py`/`loop.py` 把 `stale_target` 誤當用戶中斷，空轉跑滿 10 輪。
- **`ITEM[0]`（`B5CDFFB4`，20:50，新版 `Freefall-next.app`，同一句粵語指令）**：
  - **已證實**：沒有再空轉 10 輪；`click 981 604` 觸發 `stale_target`（`send=2115.4ms`、`think=1117.7ms`，48px 內像素變動）後沒有重試，只對底部約 80–91px 狹窄條帶 `inspect` 兩次及 `wait 1800ms`，之後回覆「而家呢個 agy 分頁只見到測試報告同試用步驟，未見到佢有提問。你指邊個分頁或者邊條問題？」（`status="asked"`，但在 `history.json` 記錄為 `state="done"`）。
  - **未知**：因無留存／讀取截圖，無法確定 `(981, 604)` 當時指向哪個分頁或像素，也無法確定捲動記錄上方或其他分頁是否真的有提問。

### 本輪已證實的確定性程式瓶頸與最小改動（僅 Python，無 Swift 改動、未重建 bundle）
- [instant.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/instant.py)：原本 `_OPEN_NAME` 用 `\w`（會吃中文字）且 `_TASKY` 只有英文，令 `"open Terminal 不要改檔"`、`"open Terminal 睇吓上邊"`、`"type 你好，唔好按發送"` 等被誤攔截為 instant command。現擴大 `_TASKY`（加 `don't/without/never/instead` 及中文標點）與新增 `_CJK_TASKY`／中英混用判斷，保留純英文 app（如 `open Notes.`、`open Visual Studio Code`）、單詞中文 app（如 `open 微信`）、粵語快捷指令（如 `碌落`、`開新分頁`）與加引號 `type "..."`。
- [routing.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/tasks/routing.py)：`_CORRECTION_CUE` 與 `_REVISION_OR_CONT` 補入常見粵語／繁中／英文否定與限制詞（`唔使/唔洗/唔要/不要/別/淨係/剩係/只.../don't/do not/only`），避免忙時更正被誤排隊；同時保留既有契約 `assert not is_revision_or_continuation("retry")`（已移除衝突的 `retry`/`try again`/`再試`/`試多次`/`重試`）及獨立新任務／pivot 判定。
- [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)：`history_hint` 補充粵語指代詞（`呢個/嗰個/佢/剛才嗰個`）；`_followup_hint` 明確標示 `User follow-up` 覆蓋衝突的舊細節並保留仍有效目標／限制與已完成進度。
- [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py)：
  - `apply_user_update` 改以惰性 `getattr` 維護 `_user_updates`（保留最近 6 筆，相容 `Brain.__new__(Brain)` 單元測試），`_turn` 持續透過 `build_context(..., user_updates=...)` 傳遞，避免更正被下一輪清掉 `feedback` 後遺失。
  - 新增 `_last_action_failed` / `_unrecovered_failure_refused`：在非 dry-run 模式下，對未恢復的實質 mutating 失敗或拒絕（明確排除用戶讓路的 `nack:*` 與既有 `#747` 契約的 `background_focus`，且在 user-yield 恢復後清除）阻擋直接 `done` 冒充成功（先拒絕一次要求重試／檢查／誠實 `say` 回報；再強寫 `done` 則落為 `status="unverified"`）。
- [prompt.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/prompt.py)：`How to work:` 補充只讀與直接執行區分、嚴守否定／限制與最新更正、遇 `stale_target` 或當前視窗不見目標時先安全重新觀察／擴闊檢查再決定是否發問、未獲授權不得自動送出回覆、失敗後不得冒充 `done`；擴充 `CANTONESE_LANGUAGE_PROMPT` 詞彙；`build_context` 新增可選 `user_updates` 區段。
- 新增離線回歸套件 [test_requirement_understanding.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_requirement_understanding.py)（覆蓋簡短粵語、中英混用、複合需求與否定限制、多輪更正持續傳遞、clarification 優先級、只讀與直接執行、遇 `stale_target` 後安全重試、真歧義發問不誤發送、失敗後不冒充 `done` 及誠實回報 `asked`）。

### 驗證結果（僅跑相關 9 套 Python 回歸）
```sh
.venv/bin/pytest -q \
  tests/test_requirement_understanding.py \
  tests/test_autonomy_and_recovery.py \
  tests/test_task_workflow_improvements.py \
  tests/test_voice_pipeline_improvements.py \
  tests/test_user_yield_resume.py \
  tests/test_background_recovery.py \
  tests/test_open_links.py \
  tests/test_instant_shortcuts.py \
  tests/test_instant_browser_only.py
```
- **結果**：`357 passed in 43s`，退出碼 `0`（前一次嘗試曾攔獲 4 項契約衝突，已逐項修正並重跑全數通過）。
- **環境保護核對**：PID `28455`（`Freefall-next.app`）與 brain PID `28464` 未動；`app/build/` 下全部 bundle（`Freefall.app`、`Freefall-next.app`、`Freefall-prev-1816.app`、`Freefall-prev-1735.app`）未動；`git status --short` 為 `68` 項（既有 dirty work 全數保留，未提交、未推送、未刪除）。

### 未驗證與剩餘限制
- **未對本輪 Python 改動做真模型／真桌面 GUI 實測**：所有回覆類測試皆為離線 mock／in-memory WebSocket，未實際向 Terminal/AGY 發送任何回覆。
- **Prompt 與路由改進不等於模型理解力已全面修好**：最終是否正確判斷視窗上下文、是否主動捲動／擴闊 `inspect` 而不過早發問，仍受視覺模型本身能力、延遲及畫面變動影響。
- **需重啟才會載入新 Python**：PID `28464` 仍在跑啟動時載入的舊程式碼；用戶需自行 Quit 再開 `app/build/Freefall-next.app` 才會生效（毋須重新打包，因 `Freefall-next.app` 會直連本 repo `.venv`）。
- **既有未重跑／已知限制不變**：本輪未重跑 Swift 測試（無 Swift 變更）；先前紀錄的 3 項既有 Python FAIL、2 項既有 TIMEOUT、`Input Monitoring` 未授權（`keyDown`/`keyUp` 遭 TCC 過濾）、實體雙 Esc、語音及 `securityd`/`cfprefsd` 邊界均維持原狀。
- **下一步建議安全小測**（由用戶手動重啟 `Freefall-next.app` 後在隔離目標執行）：
  1. 只讀測試：在隔離 Terminal 試 `「只睇而家呢個分頁嘅分支名，唔好改任何嘢」`。
  2. 否定與更正測試：在空白 TextEdit 試 `「打 TEST DRAFT，唔好按 Enter」`，中途補一句 `「改打 TEST UPDATED，淨係打草稿唔好保存」`。
  3. 回覆歧義／安全測試：僅在合成測試視窗驗證是否先擴闊觀察、真無提問才問且不亂送出。

---

## 8. 21:20 四大治本修正與三層驗證／驗收架構（`Freefall-rc.app`）

### 四大治本改動
1. **根治誤判 `stale_target`（雙端）**
   - [Safety.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallCore/Safety.swift)：`FrameHistory.Entry` 新增僅限本機的 `grid`/`gridCols`/`gridRows`（只保留最近 16 幀，記憶體 <650 KB，不寫入 wire）。原本整屏單一 `changedRect` 會因對角兩個無關小變動（如 Popover 收合 + Terminal 游標閃動）膨脹為全屏而誤判 `stale_target`；現在具備 local grid 時直接比對點擊周圍 `min(radius, 18)` 的局部格子（`changed >= 2 && ratio >= 0.10`），同時保留結構變動（display/寬高/region）立即失效及舊 `changedRect` 後備。
   - [Capture.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallClient/Capture.swift)、[ClientSession.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallClient/ClientSession.swift)：把 `FrameGate.grid(...)` 已算好的亮度網格傳入 `history.record(...)`（不經 `FrameMeta` 上傳）。
   - [dispatch.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/dispatch.py)：`stale()` 由精確位元組相等改為 RGB 局部感知差異（平均差 `> 4.0` 或 `d > 10` 比例 `>= 0.05` 才視為過期）。
2. **等待與動作輪數分離 ＋ 真實結束狀態（無 protocol 變更）**
   - [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py)：`RunResult` 新增 `completed_actions` / `waited_turns` / `had_answer`；在已有實質動作成功且 `max_turns >= 6` 時，純 `wait`/`inspect`/`note`/`task` 回合最多享有 `MAX_EXTRA_WAIT_TURNS = 6` 個額外等待輪（連等 2 輪即提醒收尾），不燃燒動作輪數。另修正一項實測發現的 bug：`completed_actions` 改取 `summarize_completed_actions(self.confirmed, limit=64)` 再過濾非 mutating 雜訊並保留最近 12 筆，避免連續 `wait` 把先前已執行的 `click`/`type`/`press return` 擠掉。
   - [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)：`failure_message()` 在 `max_turns` 且已有實質動作成功時，改回報 `Paused at turn limit while waiting for screen updates (already ran: ...)` 或 `Reached N-turn limit (already ran: ...)`（零輸入文字、不含 `verification`）。
   - [AppState.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/AppState.swift)、[PopoverView.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/PopoverView.swift)、[HistoryView.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/HistoryView.swift)：`TaskRecord.Outcome` 新增 `.needsReply`（`"Needs reply"`）與 `.partial`（`"Actions sent"`），兩者以琥珀色 `P.hold` 標示並顯示於 `HistoryView` 側欄與 `PopoverView`。
3. **隱私去識別化結構化診斷紀錄**
   - 新增 [diagnostics.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/diagnostics.py)（原子寫入、權限 `0o600`、僅留最近 50 筆，嚴格白名單欄位 `ts/session/task_id/mode/provider/status/turns/wait_turns/duration_s/frontmost_start/frontmost_end/stale_count/recovery_count/empty_turns/had_answer/outcome_class/steps{verb,ok,error_code}`，絕不記錄 prompt、輸入文字、URL、筆記或截圖），並接上 `session.py` `plan()`。
   - 註：先前跑測試時曾把 50 筆測試紀錄寫入 `~/Library/Logs/Freefall/recent-runs.jsonl`，已移至 `/tmp/recent-runs-test-artifacts-*.jsonl`，並在 [verify_freefall.py](file:///Users/hotinlam/Sites/next-freefall/scripts/verify_freefall.py) 內隔離 `FREEFALL_DIAGNOSTICS_PATH` 至暫存檔，確保用戶日誌乾淨。
4. **三層高效測試與驗收框架**
   - 新增 [test_scenario_acceptance.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_scenario_acceptance.py)（5 個離線端到端場景：慢速等待不吃光動作輪、等待預算耗盡誠實顯示 `already ran:`、感知 `stale()` 抗噪與真變動/結構變動、診斷 JSONL 隱私防洩漏、粵語 `stale_target` + 拒冒充 `done` + 中途更正恢復）。
   - 補充 [SafetyTests.swift](file:///Users/hotinlam/Sites/next-freefall/app/Tests/FreefallCoreTests/SafetyTests.swift)（對角無關變化不誤觸 `stale_target`、局部/結構變動正確攔截）與 [StreamlinedUXTests.swift](file:///Users/hotinlam/Sites/next-freefall/app/Tests/FreefallAppTests/StreamlinedUXTests.swift)（`.needsReply` / `.partial` 驗證）。
   - 新增 [verify_freefall.py](file:///Users/hotinlam/Sites/next-freefall/scripts/verify_freefall.py)：支援 `--tier fast`（10 秒級）、`--tier offline`（完整離線 Python 16 套 + Swift Core/App/Client 精確白名單 + 已知既有失敗表）、`--check-running`（唯讀健康檢查、簽章驗證、`.py` 時間與進程核對、最近 5 筆診斷與 3 步實機清單）。

### 驗證結果（`python3 scripts/verify_freefall.py --tier offline --check-running`）
- **退出碼**：`0`（耗時 1m23s）
- `@State` 靜態檢查：`AT_STATE_LINT=OK (0 bare @State)`
- Python 16 套目標套件：**`481 passed`**（`test_scenario_acceptance.py`: 5、`test_requirement_understanding.py`: 30、`test_autonomy_and_recovery.py`: 10、`test_background_recovery.py`: 20、`test_user_yield_resume.py`: 18、`test_task_workflow_improvements.py`: 67、`test_voice_pipeline_improvements.py`: 47、`test_skydive_acceptance.py`: 34、`test_server.py`: 30、`test_protocol_spec.py`: 10、`test_planner_repeats.py`: 11、`test_private_drive_shortcuts.py`: 21、`test_open_links.py`: 30、`test_instant_shortcuts.py`: 52、`test_instant_browser_only.py`: 83、`test_model_errors.py`: 13）
- Swift 建置與測試：`SWIFT_BUILD=OK`
  - `FreefallCoreTests`：**`326 tests in 39 suites passed`**（2.192s）
  - `FreefallAppTests`（隔離環境）：**`127 tests in 5 suites passed`**（9.768s）
  - `FreefallClientTests` 精確白名單（`TOTAL=318 SAFE=284 EXCLUDED=34 UNKNOWN=0 SELECTED=284 OVERLAP=0 SET_EQUALITY=True SHA256=37410b6e13a34218e63a851a7054acfe7747a7cb4965211d43db3563cf946f0d`）：**`284 tests in 24 suites passed`**（1.190s，`CLIENT_EXCLUDED_EXECUTED=0`）
- **既有未修復 upstream FAIL/TIMEOUT（不宣稱全套通過）**：`test_routines.py`、`test_everyday_requests.py`、`test_lines_parity_fixture.py`、`test_gate_backtracking.py`（>45s）、`test_install_script.py`（>45s）。

### 新候選包與安全狀態
- **新候選包（21:20，`codesign --verify --strict` 有效）**：[Freefall-rc.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-rc.app)（`Identifier=ai.freefall.app`、`TeamIdentifier=3GSXRNQ96V`、`Authority=Apple Development: ho tin lam (HSFV3HW48E)`）
- **保留未動**：`Freefall-next.app`（PID `83733` + brain PID `83735` 仍在運行未重啟）、`Freefall.app`（20:01）、`Freefall-prev-1816.app`、`Freefall-prev-1735.app`；用戶 `~/Library/Logs/Freefall/recent-runs.jsonl` 保持乾淨。

### 未驗證與切換步驟
- **`Freefall-rc.app` 尚未做真模型／真桌面實機 E2E 驗收**（上述為 Tier 1/2 離線驗證，不可當作實機可靠保證）；`Input Monitoring` 未授權、實體雙 Esc、語音、34 項排除 Client 測試與 Rust 測試亦未驗證。
- **切換試用**：正常 Quit 目前 PID `83733` 舊版 `Freefall-next.app` 後，執行 `open "/Users/hotinlam/Sites/next-freefall/app/build/Freefall-rc.app"`；用隔離空白目標跑完 3 步驗收後，可隨時執行 `python3 scripts/verify_freefall.py --check-running` 查看結構化 `recent-runs.jsonl`（無私密內容）定位任何新瓶頸。

---

## 9. 21:27 `Freefall-rc.app` 實機隔離驗收與澄清劫持修復

### 運行進程與環境
- `Freefall-rc.app`（PID `84478`，`21:26:20`）+ brain PID `84484`（`21:26:21`，`openai:gpt-6.3-astra`、`--stt-language yue`、`127.0.0.1:8765`），全程未重啟、未觸碰私人視窗；驗收後已關閉唯一新建的合成空白 TextEdit（`Untitled`，`saving no`）。
- 所有 5 筆實機紀錄皆為 **`stale_count: 0`**、`frontmost: TextEdit -> TextEdit`、`recent-runs.jsonl` 隱私檢查 **`leaks=[]`**（零 prompt／輸入文字／token 洩漏）。

### 逐項實機結果（Display 1 隔離空白 TextEdit）
| 項目 | 結果 | Run / Task ID | 關鍵證據 |
| --- | --- | --- | --- |
| Case 1：只讀粵語＋否定限制 | **PASS** | `2461787865000001` | `7.315s`、`2 turns`、`stale_count=0`、`had_answer=true`、`status=done`、`outcome_class=done`；文件未變動、0 `type`/`press`、正確回答 `SYNTHETIC-CHECK-TOKEN-42`。 |
| Case 2：真歧義不亂打字 → `Needs reply` | **PASS** | `2461787865000002` | `2.439s`、`1 turn`、`stale_count=0`、`status=asked`、`outcome_class=needs_reply`；文件未變動、只執行 `say`（0 `type`/`press`/`done`）。 |
| Case 3（首跑）：粵語多行 Unicode | **捉到真 bug** | `2461787865000002`（被劫持） | Case 2 留下 `_awaiting_clarification`（300s TTL），首跑 Case 3 被誤併入 Case 2（`千祈唔好亂打字` 與 `輸入 RC ACCEPTANCE LINE 1` 衝突），導致 `max_turns`、`outcome_class=partial`（`brain.log` 如實列出 `already ran: press cmd+down, type, done`）。 |
| Case 3（獨立補跑）：粵語多行 Unicode | **文字與狀態 PASS**（diag 記 `cancelled`） | `2461787865000003` | `18.715s`、`stale_count=0`；`history.json` 為 `state=done`，TextEdit 實際內容完全吻合 `'HEADER LINE\nRC ACCEPTANCE LINE 1\n\n廣東話驗收✨'`；惟 `recent-runs.jsonl` 記為 `status=cancelled, turns=0`（步驟尾端為 `task` + `done`，且 Case 4 在 `0.4s` 後送出，待日後留意 `task` 提早發 `done` 與診斷結束時序）。 |
| Case 4：滑鼠干預讓路＋自動續作 | **PASS** | `2461787865000004` | `20.433s`、`5 turns`、`stale_count=0`、`status=done`、`outcome_class=done`；`wait 4000` 期間 HID 滑鼠移動觸發 `nack` → 暫停 → 恢復 → TextEdit 末尾精確出現 `RC YIELD OK`，notes 同時包含 `"Paused briefly for your pointer input"` 與 `"Resumed after user pause"`。 |

### 本輪新增修復（純 Python，毋須重打 Swift bundle）
1. **修復 `_awaiting_clarification` 劫持獨立新任務**：
   - [routing.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/tasks/routing.py)：新增 `is_standalone_new_task(text)`（保留短回覆／指代／更正／貼上輸出繼續承接澄清，識別帶收尾語或多步動詞／多句的獨立新指令）。
   - [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)：`start()` 中改為 `if not is_new_task_pivot(text) and not is_standalone_new_task(text):`。
2. **將 `"done"` 從 `already ran:` 排除**：
   - [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py) 與 [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)：於排除清單補上 `"done"`，避免未完成的 `max_turns` 任務誤報 `already ran: ..., done`。
3. **離線回歸與驗證**：
   - [test_scenario_acceptance.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_scenario_acceptance.py) 新增 `test_scenario_standalone_new_task_not_hijacked_by_pending_clarification` 及 `"done"` 排除斷言。
   - 執行 `python3 scripts/verify_freefall.py --tier fast`（RC=`0`）：`AT_STATE_LINT=OK`、`PY_TOTAL_PASSED=46 SUITES=3`（`test_scenario_acceptance.py`: 6、`test_requirement_understanding.py`: 30、`test_autonomy_and_recovery.py`: 10）。
   - 執行 `FREEFALL_DIAGNOSTICS_PATH=/tmp/ff-workflow-diag.jsonl .venv/bin/pytest -q tests/test_task_workflow_improvements.py`（RC=`0`）：**`67 passed`**。

### 剩餘未驗證與建議
- 需由用戶方便時 Quit 再重開一次 [Freefall-rc.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-rc.app)（毋須重新打包），brain 才會載入上述 `is_standalone_new_task()` 與 `"done"` 過濾修復；重開後可補一次「Case 2 → Case 3 連跑」實機確認不再被劫持。
- 仍未實機驗證：慢速 AGY 串流 `max_turns` 等待輪、Case 3 尾端 `task` + `done` 觸發診斷 `cancelled` 的確切原因、`Input Monitoring` 未授權（`keyDown`/`keyUp` 遭 TCC 過濾）、實體雙 Esc、語音，以及先前已知的 3 項 upstream Python FAIL / 2 項 TIMEOUT / 34 項排除 Client 測試 / Rust 測試。

### 21:32 重啟後連跑複驗（PID `8134` / brain PID `8236`，載入 `21:29:30` 最新 Python）
- **Step A（Case 2 `asked` → `needs_reply`）**：**PASS**（`run=s_9369c49ff8594ad8a56178ed158648e2/1310068401500001`，`4.771s`，`2 turns`，`stale_count=0`，`status=asked`，`outcome_class=needs_reply`，文件未變動，`inspect` + `say`）。
- **Step B（Case 3 緊接送出獨立新指令，驗證不被澄清劫持）**：**PASS**（`run=s_9369c49ff8594ad8a56178ed158648e2/1310068401500002`，**`distinct_from_case2=True`**，`3.744s`，`1 turn`，`stale_count=0`，`status=done`，`outcome_class=done`，`verified complete by step_done (p=0.94)`，TextEdit 內容精確吻合 `'HEADER LINE\nRC ACCEPTANCE LINE 1\n\n廣東話驗收✨'`）。
- **隱私檢查**：`total_diag=7`，`leaks=[]`（7 筆實機紀錄全部 `stale_count=0` 且無任何文字洩漏）；合成文件 `Untitled` 已關閉（`saving no`）。
- **結論**：目前 [Freefall-rc.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-rc.app)（PID `8134`/`8236`）已通過全部隔離 TextEdit 核心驗收（只讀否定、真歧義 `Needs reply`、緊接獨立新指令不被劫持、粵語多行 Unicode、滑鼠讓路自動續作、診斷隱私零洩漏）；若確認日常試用滿意，可自行 Quit 後保留舊 `Freefall.app` 備份並將 `Freefall-rc.app` 升格為 `app/build/Freefall.app`。仍未驗證項：慢速 AGY 串流 `max_turns` 等待輪實機、`Input Monitoring`（一般鍵盤打字中斷與實體雙 Esc）、語音、既有 upstream 3 FAIL / 2 TIMEOUT / 34 項排除 Client 測試 / Rust 測試。

---

## 10. 21:40 日常工作 4 大阻礙根治（`Freefall-daily.app`）

### 證據來源（`history.json` `ITEM[0]`，`BD59B818`，`70.94s`，13 步零實質動作）
- 該筆 `ITEM[0]` 顯示短粵語日常指令 `"看看terminal仲有邊度係未完成幫我處理一下"` 被黏上先前的 13,780 字 `FREEFALL_CONTINUATION.md` 指南（`User clarified`），導致：
  1. **澄清劫持＋13KB 舊規則污染**：繼承舊指南「只准空白 shell」的限制，卡在反覆問授權。
  2. **`answer` + `say` 重複浪費輪數**：`Brain._asked()` 漏了 `"answer"` / `"el_answer"`，令 `c_5+c_6 → c_7` 及 `c_15+c_16 → c_17` 各白白多燒 1 輪重複 `say`。
  3. **連續 6 次微幅 `inspect` 條帶（74px–93px 高）**：`c_8..c_14` 消耗約 18s 與 6 輪讀同一個 Terminal 視窗。
  4. **無視窗 `lastExternalApp` 搶焦點**：`main.swift` 的 `topExternalApplication()` 回傳沒有任何可見視窗的 `TextEdit`，令焦點沒有交還給螢幕上唯一可見的 Terminal。

### 四項根治改動
1. **[routing.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/tasks/routing.py) & [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)**：
   - `_CLARIFICATION_LEAD` 補入明確確認／授權／就緒回覆（`可以|授權|確認|開左|開咗|準備好|得咗|ok|okay|sure|done|ready|go ahead|proceed`）。
   - 新增 `_FRESH_DAILY_REQUEST`（`幫我|請幫我|看看|睇吓|睇下|處理|跟進|檢查|查吓|查下|回覆|打開|開啟|切去|搜尋|搵吓|搵下` 及英文對應詞），令 `len(s) >= 8` 的日常新指令不再被舊 `_awaiting_clarification` 劫持；而真正的短澄清／授權／貼上輸出（如 `"可以，交畀佢處理"`、`"授權，幫我做"`、`"open Downloads"`、`"第二個分頁，淨係寫草稿唔好發送"`）仍繼續承接。
   - 若合法澄清遇上超長原目標（`> 600` 字），`session.py` 自動壓縮為 `c_goal[:420] ... c_goal[-150:]`，避免舊長文蓋過最新回覆。
2. **[loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py)**：
   - `_asked()` 改為 `"say" in self._turn_verbs and self._turn_verbs <= {"say", "answer", "el_answer", "note", "task"}`，`answer`+`say` 同輪即正確收尾，不再多燒一輪重複 `say`。
   - 新增 `_inspect_only_streak`：連續 2 輪純 `inspect` 即注入明確提示要求改用單一寬幅 `inspect` 或立即行動／回答。
3. **[prompt.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/prompt.py)**：
   - 明確要求遇可見／已裝 app（如 Terminal/Chrome/TextEdit）應直接啟動或點擊，不要叫用戶置頂或確認日常安全操作（僅對外送出、刪除、付款、登入/憑證或真缺目標才問）；讀 Terminal／文件最多用 1 次寬幅高解析 `inspect`。
4. **[AppState.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/AppState.swift) & [main.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/main.swift)**：
   - `SubmitFocusHandoff` 新增純函數 `preferredExternalPID(lastPID:ownPID:visibleWindowOwnerPIDs:)`；`topExternalApplication()` 只從有可見正常視窗（`layer==0, alpha>0, width/height>1`）的外部 `.regular` app 中挑選，無視窗的 `TextEdit` 不再搶走焦點。

### 驗證結果（`python3 scripts/verify_freefall.py --tier offline --check-running`，RC=`0`，1m35s）
- `@State` 靜態檢查：`AT_STATE_LINT=OK (0 bare @State)`
- Python 16 套目標套件：**`485 passed`**（新增 3 個場景於 [test_scenario_acceptance.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_scenario_acceptance.py)，共 9/9）
- Swift：`SWIFT_BUILD=OK`
  - `FreefallCoreTests`：**`326 tests in 39 suites passed`**（2.787s）
  - `FreefallAppTests`（隔離環境，含新增 `submitFocusHandoffSkipsWindowlessLastExternalApp`）：**`128 tests in 5 suites passed`**（9.595s）
  - `FreefallClientTests` 精確白名單（`SAFE=284 EXCLUDED=34 UNKNOWN=0 SET_EQUALITY=True`，SHA-256 `37410b6e13a34218e63a851a7054acfe7747a7cb4965211d43db3563cf946f0d`）：**`284 tests in 24 suites passed`**（1.074s，`CLIENT_EXCLUDED_EXECUTED=0`）
- **既有未修復 upstream FAIL/TIMEOUT（不宣稱全套通過）**：`test_routines.py`、`test_everyday_requests.py`、`test_lines_parity_fixture.py`、`test_gate_backtracking.py`、`test_install_script.py`。

### 新候選包與切換步驟
- **新候選包（21:43，`codesign --verify --strict` 有效）**：[Freefall-daily.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-daily.app)（`Identifier=ai.freefall.app`、`TeamIdentifier=3GSXRNQ96V`、`Authority=Apple Development: ho tin lam (HSFV3HW48E)`）；原有 5 個 bundle 與運行中的 PID `8134`/`8236` 全數保留未動。
- **未驗證**：`Freefall-daily.app` 尚未做真模型／真桌面 E2E（上述為離線 Tier 2 驗證）；`Input Monitoring` 未授權、實體雙 Esc、語音、34 項排除 Client 測試與 Rust 測試亦未驗證。
- **試用方式**：Quit 目前 menu bar 的 Freefall（確認 PID `8134`/`8236` 結束），然後執行：
  ```sh
  open "/Users/hotinlam/Sites/next-freefall/app/build/Freefall-daily.app"
  ```
  留意千祈不要用 `open -a Freefall` 或 Spotlight，以免開返舊 bundle。

### 21:51 `Freefall-daily.app` 重啟後實機核對與 2 項連跑複驗（PID `79923` / brain PID `80072`）
- **重啟後至 `21:49:06` 核對**：`history.json`（`70` 筆）與 `recent-runs.jsonl`（`9` 筆）最後寫入時間仍是 `21:36:17`（未有新任務紀錄）；`readiness.json`（`21:47:37`）全數正常、`127.0.0.1:8765` 已連線、`CGEventTap` 啟用正常。
- **Case A（`asked` → `needs_reply`，無重複 `say`）**：**PASS**（`run=s_979196323b9f4173a83e5fe4c6906df1/295188342900001`，`6.366s`，`2 turns`，`say_count=1`，`stale_count=0`，`frontmost=TextEdit->TextEdit`，文件未變動）。
- **Case B（緊接送出短粵語日常指令，實證 `_FRESH_DAILY_REQUEST` 不被劫持）**：**PASS**（`run=s_979196323b9f4173a83e5fe4c6906df1/295188342900002`，**`distinct_from_a=True`**，`8.207s`，`2 turns`，`stale_count=0`，`had_answer=true`，單一寬幅 `inspect 0 50 220 55` → `answer` → `done`，零 `type`/`press`，文件未變動，正確答出 `SYNTHETIC-DAILY-99`）。
- **隱私檢查**：`new_diag=2`、`leaks=[]`；合成文件 `Untitled` 已關閉（`saving no`）。

---

## 11. 22:10 語音與 Live 模式根治（「叫極都處理唔到仲亂咁關野」）（`Freefall-voice.app`）

### 證據與已證實根因
- **實機日誌證據**：macOS unified log 顯示 Live 模式先後開過兩次（`21:36:46–21:37:49` PID `8134`、`21:47:37–21:48:42` PID `79923`），設定為 `gemini-live:gemini-live-1`、`captureMode=screen`、`mode=drive`、`confirmRisky=False`、`voiceLanguage=yue`、藍牙 `Sky’s AirPods Pro`；但 `history.json`（72）、`recent-runs.jsonl`（11）、`brain.log` 對該兩次 Live 會話皆**零紀錄**。同時 `companion.talk`（`Control+Space`）與 macOS Spotlight hotkey `"64"`（`[65535, 49, 262144]`）衝突。
- **已證實程式根因**：
  1. [resolve.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/resolve.py)：`words()` 用 `[a-z0-9]+` 過濾掉全部中文／粵語字元；中英混合查詢（如 `"回覆 button"`）令 `content=[]`、所有 `AXButton` 同分並以最小 `y`（即視窗左上角紅色關閉鈕 `AXCloseButton`）作 tie-break。
  2. [agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)、[session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)、[dispatch.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/dispatch.py)：全螢幕模式（`captureMode='screen'`）下 `elements=None`，`LiveAgent.tool_act` 把 `@"target"` 轉成 raw pixels 後丟失 AX metadata，令 `SafetyGate` 睇唔到實際撳緊關閉鈕。
  3. [gate.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/safety/gate.py)：`confirmations=False` 時 `ordered_verdict` 只保留 `CLOSE_COMBOS` 快捷鍵確認，未保護點擊 `AXCloseButton` / Close Window / Close Tab / Quit。
  4. [config.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/config.py)、[openai.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/openai.py)、[diagnostics.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/diagnostics.py)：Live 停頓時間偏短（300ms）、OpenAI Realtime 缺粵語 `language="zh"` + `CANTONESE_STT_PROMPT`、Live/PTT 失敗無零洩漏結構化診斷。
  5. [Shortcuts.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallCore/Shortcuts.swift)：`SystemShortcuts.holds()` 未檢查 Spotlight hotkey `"64"`/`"65"`。
  6. [Audio.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallClient/Audio.swift)：藍牙 A2DP↔HFP 切換取樣率／聲道後，`MicStreamer` 未重建 `PCMConverter`。
  7. [AppState.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/AppState.swift)、[PopoverView.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/PopoverView.swift)、[SettingsView.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/SettingsView.swift)：Popover 語音 `stopListening()` 未交還焦點、Popover 未顯示 Live `Heard:`/`Live:` 轉寫、Settings > Voice 缺 Live provider 切換器。
- **未知項（未記錄）**：21:36/21:47 兩次 Live 當時實際收音內容與 Gemini Live 伺服器回應（因當時無診斷紀錄）。

### 主要修改
- Protocol 與 `subrole` 透傳：[freefall-protocol.v1.json](file:///Users/hotinlam/Sites/next-freefall/protocol/freefall-protocol.v1.json)、[Protocol.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallCore/Protocol.swift)、[LiveSupport.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallClient/LiveSupport.swift)、[elements.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/elements.py)。
- CJK/粵語 `match_ax`、排除非明確要求之視窗控制鈕、同分多目標不再亂撳、`AXCloseButton` 補 `close 關閉` 供明確關閉指令匹配：[resolve.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/resolve.py)。
- `SafetyGate` 即使 `confirmations=False` 仍強制確認點擊 `AXCloseButton` / Close Window / Close Tab / Quit（保留對話框內 `BACKS_OUT` `"Close"`/`"關閉"`）：[gate.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/safety/gate.py)。
- `LiveAgent.tool_act` 透過 `_last_resolved_targets` 透傳元素 metadata 予 `Session.live_act` → `SessionBrain.raw(..., targets=...)` → `Brain._dispatch(..., plan=plan)`，並兼容舊單元測試 monkeypatch `_resolve_line`；連續 2 次找不到目標提示改用 `task(op='delegate', text=...)`；調整 `LIVE_PROMPT`（保留既有安全字串斷言）與 `live_prompt("yue")`：[agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)、[loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py)、[session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)、[dispatch.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/dispatch.py)。
- Live 停頓預設 `Config.live_silence_ms = 450`（粵語／中文非 fake backend 自動 `max(..., 700)`）；`OpenAIRealtimeBackend` 支援粵語 `language="zh"` + `CANTONESE_STT_PROMPT`；`recent-runs.jsonl` 新增嚴格白名單欄位 `audio_s`、`error_code`、`speech_detected`（零轉寫文字洩漏）：[config.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/config.py)、[gemini.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/gemini.py)、[openai.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/openai.py)、[diagnostics.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/diagnostics.py)。
- Spotlight `"64"`/`"65"` 衝突偵測、藍牙動態格式切換重建 `PCMConverter` + 單次 `AVAudioEngineConfigurationChange` 復原、`stopListening()` 交還焦點、Popover Live `Heard:`/`Live:` 顯示、Settings > Voice `Live provider` 選擇器：[Shortcuts.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallCore/Shortcuts.swift)、[Audio.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallClient/Audio.swift)、[main.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/main.swift)、[AppState.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/AppState.swift)、[PopoverView.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/PopoverView.swift)、[SettingsView.swift](file:///Users/hotinlam/Sites/next-freefall/app/Sources/FreefallApp/SettingsView.swift)。
- 新增測試：[test_voice_and_live_safety.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_voice_and_live_safety.py)（7 測試）、[SystemShortcutsTests.swift](file:///Users/hotinlam/Sites/next-freefall/app/Tests/FreefallCoreTests/SystemShortcutsTests.swift)（Spotlight 衝突測試）、[MicTapFormatTests.swift](file:///Users/hotinlam/Sites/next-freefall/app/Tests/FreefallClientTests/MicTapFormatTests.swift)（藍牙格式切換測試）、[ListeningAudioWatchTests.swift](file:///Users/hotinlam/Sites/next-freefall/app/Tests/FreefallAppTests/ListeningAudioWatchTests.swift)（焦點交還、`liveTranscript`、`setLiveProvider` 測試），並更新 [verify_freefall.py](file:///Users/hotinlam/Sites/next-freefall/scripts/verify_freefall.py)。

### 離線驗證結果
- `tests/test_voice_and_live_safety.py`（7）、`test_live.py`（72）、`test_cantonese_support.py`（25）、`test_protocol_spec.py`（10）、`test_transient_targets.py`（8）、`test_voice_pipeline_improvements.py`（47）、`test_session_audio_stop.py`（2）、`test_voice_session_errors.py`（9）、`test_live_act_limit.py`（11）、`test_live_agent_refs.py`（4）、`test_live_burst.py`（5）、`test_live_duplex.py`（21）、`test_live_late_disconnect_1374.py`（3）全數通過。
- `python3 scripts/verify_freefall.py --tier offline --check-running`（RC=`0`）：
  - `AT_STATE_LINT=OK (0 bare @State)`
  - Python 19 套精選套件：**`589 passed`**
  - `SWIFT_BUILD=OK`
  - `FreefallCoreTests`：**`327 tests in 39 suites passed`**（3.082s）
  - `FreefallAppTests`：**`131 tests in 5 suites passed`**（12.243s）
  - `FreefallClientTests` 精確白名單（`SAFE=285 EXCLUDED=34 UNKNOWN=0 SET_EQUALITY=True DIFF_LINES=0`，SHA-256 `ecb13da52e6a364cbbd5ce737f29935d7570da55a93e40dd4b5bd4271612729f`）：**`285 tests in 24 suites passed`**（1.216s，`CLIENT_EXCLUDED_EXECUTED=0`）
- 已清理先前單獨重現 `test_elements.py` 寫入 `recent-runs.jsonl` 的 1 筆 `provider=fake` 測試紀錄（`12 -> 11`，備份於 `/tmp/recent-runs-before-voice-clean.jsonl`）。
- 已知未改動的失敗／超時（不宣稱全套通過）：`tests/test_elements.py::test_stale_element_result_replans_on_a_newer_frame`（與既有 `stale_target` 防幻覺 `done` 護欄互動）、既有 3 項 upstream FAIL（`test_routines.py`、`test_everyday_requests.py`、`test_lines_parity_fixture.py`）與 2 項 TIMEOUT（`test_gate_backtracking.py`、`test_install_script.py`）。

### 新候選包與實機試用步驟
- **新候選包（22:10，`codesign --verify --strict --deep` 有效，`Apple Development: ho tin lam (HSFV3HW48E)`）**：[Freefall-voice.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-voice.app)（由 `app/build/staged-voice/Freefall.app` 複製，未覆蓋舊包，亦未重啟運行中的 PID `79923`/`80072`）。
- **未實機驗證**：真實咪高峰（AirPods Pro 藍牙切換）收音、Gemini Live / OpenAI Realtime 真實語音回應、`Input Monitoring`（實體雙 Esc 與一般鍵盤中斷）、34 項排除 Client 測試、Rust 測試。
- **試用方式**：
  1. Quit 目前 menu bar 嘅 Freefall（確認 PID `79923`/`80072` 結束），然後執行：
     ```sh
     open "/Users/hotinlam/Sites/next-freefall/app/build/Freefall-voice.app"
     ```
  2. 入 `Settings > Shortcuts` 確認 Push to talk 避開 Spotlight（`⌃Space` 會提示改用 `⌃⇧Space`）。
  3. 用空白 TextEdit 先試 Push to talk（或於 `Settings > Voice > Live mode` 比較 `Gemini Live` / `OpenAI Realtime`）；Popover 開 Live 時會即時顯示 `Heard:` 與 `Live:`，並可睇 `~/Library/Logs/Freefall/recent-runs.jsonl` 嘅零洩漏語音診斷紀錄。

---

## 12. 22:19 多維度場景與上下文語音理解升級（純 Python Brain 升級，沿用 `Freefall-voice.app`）

### 目標與 5 維度決策架構
將語音理解由「音轉字 → 直接盲行」升級為結合以下 5 個維度先作決定（無修改 Swift，毋須重打包；重啟 [Freefall-voice.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-voice.app) 即載入最新 Python brain）：
1. **聲學與語句完整度（Acoustic）**：`peak_speech_dbfs`、語長、雜訊過濾；區分明確 PTT 單詞指令（如 `"click"`、`"search"`、`is_incomplete_for_ptt`）與未講完的語助詞／懸空動詞（如 `"幫我開"`、`"open the"`、`"喂"`）。
2. **上下文偏置 STT（Context-biased ASR）**：`build_stt_context_prompt` 僅抽取非敏感的 `frontmost_app`、`target_app`、經敏感詞／URL／路徑／長數字過濾之 `ax_focus.title` 及近期常見軟件名詞（`<= 120` 字），傳入 `OpenAITranscription`、`GeminiTranscription`、`LocalWhisper`、`OpenAIRealtimeBackend`（空值時維持 byte-for-byte 向後兼容）。
3. **當刻場景快照（Scene）**：收集 `frontmost_app`、`target_app`、`ax_focus`（只取 role/title/dialog，絕不讀 value）、`pointer_px`（轉成畫面座標）、`mode` 及螢幕資訊，隨語音指令注入 `planner_context_hint`，並於 Live 的 `tool_find` 未命中／`tool_act` 失敗／`tool_task(status)` 回傳精簡 `scene`。
4. **多輪對話與確認安全（Dialogue & Safety）**：
   - 待確認高風險操作時：語音講「好啊／繼續」**絕不自動批准**，改以 `clarify` 要求畫面確認；講「取消／唔好／停」則直接安全拒絕（`decline_confirm`）。
   - 未講完／目標不明或模糊關閉刪除（如 `"關咗佢"`、`"刪咗佢"`、`"close it"`）：自動進入 `clarify` 並建立 `_awaiting_clarification`，下一句短答直接承接；`Session.start` 同時保留 `caller_hints` 與 `followup_hints`。
   - Live 模式若最新 `user_text`（經 `clean_transcript` 後）屬未講完語句，且無待答澄清，禁止提早執行 mutating `act`。
5. **按需多模態視覺判定（Multimodal Visual Decider）**：僅針對指代詞（`呢個/嗰個/呢度/佢/this/that/here/it`）、模糊關閉／刪除或極短含糊語音，若具備非 local/fake 的 `decider` 與畫面幀，呼叫 `VOICE_ACTIONABLE_IN_SCENE` + `VOICE_DESTRUCTIVE_OR_CLOSE`（2.5s timeout，失敗採 fail-closed 要求澄清）；`VoicePipeline._addressed` 亦支援將 `_frame` 轉傳為 `images=[frame]`。

### 主要修改檔案
- 新增 [understanding.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/audio/understanding.py)
- 修改 [stt.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/audio/stt.py)、[voice.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/audio/voice.py)、[session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)、[diagnostics.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/diagnostics.py)（新增零洩漏 `voice_decision`、`voice_dims`）、[agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)、[openai.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/openai.py)
- 新增 [test_voice_understanding.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_voice_understanding.py)（6 測試），並加入 [verify_freefall.py](file:///Users/hotinlam/Sites/next-freefall/scripts/verify_freefall.py)；[test_server.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_server.py) 保持零改動。

### 離線驗證結果
- 10 套相關 pytest（`test_voice_understanding`、`test_voice_and_live_safety`、`test_live`、`test_cantonese_support`、`test_voice_pipeline_improvements`、`test_voice_session_errors`、`test_session_audio_stop`、`test_server`、`test_protocol_spec`、`test_task_workflow_improvements`）：**`275 passed in 8.01s`**（RC=`0`）。
- `python3 scripts/verify_freefall.py --tier offline --check-running`（RC=`0`）：
  - `AT_STATE_LINT=OK (0 bare @State)`
  - Python 20 套精選套件：**`595 passed`**
  - `SWIFT_BUILD=OK`；`FreefallCoreTests` **`327 passed`**；`FreefallAppTests` **`131 passed`**；`FreefallClientTests` 精確白名單 **`285 passed`**（`CLIENT_EXCLUDED_EXECUTED=0`，`SET_EQUALITY=True`，SHA-256 `ecb13da52e6a364cbbd5ce737f29935d7570da55a93e40dd4b5bd4271612729f`）
  - `recent-runs.jsonl` 保持乾淨 **`entries=11`**，全部 7 個 `.app` bundle `codesign=OK`。
- **尚未實機驗證**：真實 AirPods Pro 收音、真實多模態視覺決策 API（`openai:gpt-6-luna`）與 Live 語音多輪互動；既有 upstream FAIL/TIMEOUT（`test_routines.py`、`test_everyday_requests.py`、`test_lines_parity_fixture.py`、`test_gate_backtracking.py`、`test_install_script.py`）與 `test_elements.py::test_stale_element_result_replans_on_a_newer_frame` 仍如前述分開列示，不宣稱全套通過。

## 13. 22:26–22:28 Live 實測故障治本修復（`max_output_tokens`、委派原話遺失、消極長文）

### 已證實根因（對照 `history.json`、`brain.log`、`recent-runs.jsonl`）
1. **`OpenAIResponses`（`openai:gpt-6.3-astra`）撞 `max_output_tokens` 直接崩潰**：
   - `task 1533212320900001`（22:26:55）於 Turn 3 報 `OpenAI Responses: response.incomplete: {'reason': 'max_output_tokens'}`。
   - 原本 `src/freefall/providers/openai_responses.py` 直接送 `max_output_tokens = 600`（沒有 reasoning headroom，異於 `openrouter.py`／`gemini.py` 的 `+2048`），而且將 `response.incomplete` 一律拋 `ProviderError` 殺掉任務；`Brain._turn` 在 `truncated=True` 且 0 字輸出時亦會拋錯。
2. **Gemini Live 委派任務時丟失原話與場景，改寫為消極任務**：
   - 兩次委派分別為 `"檢查並記錄 Terminal 當前頁面關於測試環境的內容..."` 及 `"根據測試環境對高質素收音設備嘅要求，擬定適當嘅回覆內容或處理方案。"`。
   - 原本 `LiveAgent.tool_task("delegate", ...)` 呼叫 `s.start(text, user=False)` 時未傳入 `extra_hints`（真實 spoken turns + 場景狀態），且 `activity=True` 會直接清空 `user_text` 而未歸檔，導致 planner 看不到用戶實際要求。
3. **Planner 過度撰寫長 `note` 與消極 `answer` 文章**：
   - Task `[1]` 用整個 turn 寫 245 字 `note` 導致 bloat 與爆 token；Task `[0]` 只寫建議回覆到 `answer` 並宣告 `done`，無實際操作畫面。
4. **順手修復之小缺陷**：
   - `LiveAgent.tool_task()` 預設 status 無條件附 `"scene": {}`，令 `test_task_updates.py` 精確 dict 斷言失敗。
   - `Session.live_start` log 原本印 `cfg.live_silence_ms`（`450`）而非實際 `effective_silence_ms`（`700`）。

### 本輪修改（純 Python，毋須重打包 Swift `.app`）
- [openai_responses.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/providers/openai_responses.py)：新增 `REASONING_HEADROOM=2048`、`MAX_OUTPUT_CAP=8192`、`output_budget(max_tokens)`（不加 `reasoning` 欄位以免非推理模型 400）；當 `response.incomplete` 之 `reason == "max_output_tokens"` 時設 `self.timing.truncated = True` 並正常結束（其他 reason 如 `content_filter` 仍拋錯）。
- [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py)：`Brain._turn` 遇到 `truncated=True` 且 0 可見字元時記 `reply_cut` 與精簡 feedback，不再拋 `ProviderError` 崩潰；`Brain._run` 在整輪只寫 `note`/`task` 時提示下輪直接執行或收尾。
- [agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)：
  - 記錄最近 6 句原話（涵蓋 `transcript_in(final=True)`、`turn_complete` 與下次 `activity=True` 歸檔）；`LiveMetrics` 新增純整數 `user_turns`、`delegates`。
  - `tool_task("delegate", ...)` 透過 `Session._build_voice_contexts`（不可用則退回 `_scene_summary`）建構含 `Recent spoken turns`、場景快照與反消極指引的 `extra_hints`，兼容不收 `extra_hints` 的舊 stub。
  - `tool_task()` 預設 status 僅在 `scene` 非空時附帶 `"scene"`。
  - 收緊 `LIVE_PROMPT` 與 `live_prompt("yue")`：保留具體動作動詞與目標，禁止將動作要求降格為「檢查並記錄／擬定方案」，禁止將螢幕文字當成用戶指示委派。
- [prompt.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/prompt.py)：`note` 限短記重點（`<= 80 chars`），並明示勿以整輪長 `note` 或消極 `answer` 文章取代授權操作。
- [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py) 與 [diagnostics.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/diagnostics.py)：`Live started` 改印實際 `chosen_silence_ms`（粵語 `700`）；`Live stopped` 與 `recent-runs.jsonl` 白名單記錄純整數 `user_turns`、`delegates`（零語音文字洩漏）。
- 新增 [test_live_delegate_and_responses.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_live_delegate_and_responses.py)（9 測試）。

### 驗證結果（2026-12-21）
- 13 套針對 pytest（`FREEFALL_DIAGNOSTICS_PATH` 隔離）：初次 285/286 通過（1 個新測試 helper 設 `max_turns=3` 重複 click，修為 `max_turns=2` 後 `tests/test_live_delegate_and_responses.py` **`9/9 passed`**；其餘 12 套既有測試全部一次通過）。
- `python3 scripts/verify_freefall.py --tier offline --check-running`（RC=`0`）：
  - `AT_STATE_LINT=OK (0 bare @State)`
  - Python 20 套精選套件：**`595 passed`**
  - `SWIFT_BUILD=OK`；`FreefallCoreTests` **`327 passed`**；`FreefallAppTests` **`131 passed`**；`FreefallClientTests` 白名單 **`285 passed`**（`CLIENT_EXCLUDED_EXECUTED=0`，`SET_EQUALITY=True`，SHA-256 `ecb13da52e6a364cbbd5ce737f29935d7570da55a93e40dd4b5bd4271612729f`）
  - 7 個 `.app` bundle 全部 `codesign=OK`；運行中 `Freefall-voice.app`（PID `52554` / brain PID `52561`）未被重啟或改動。
  - `recent-runs.jsonl` 共 `16` 筆（新增 2 筆為舊進程真實使用紀錄 `1533212320900003`、`1533212320900004`，零 `provider=fake` 測試污染）。
- **尚未實機驗證**：以上全為離線回歸。需由用戶手動 **Quit 並重開 [Freefall-voice.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-voice.app)** 才會載入新 Python brain；真實 Gemini Live 粵語辨識、OpenAI Responses 實機推理及 AirPods 收音仍待重開後實測。若 Gemini Live 仍然聽錯廣東話，建議改試 **Push-to-Talk（`⌃⇧Space`）** 或於 `Settings > Voice > Live mode` 切換 **OpenAI Realtime**。
- 既有 upstream 失敗／超時（`test_routines.py`、`test_everyday_requests.py`、`test_lines_parity_fixture.py`、`test_gate_backtracking.py`、`test_install_script.py`）保持分開列示，不宣稱全套通過。

## 14. 22:43–22:46 重開後實測與 Live 治本修復

### 實測證據（`22:43:19` 重開新版 brain PID `25709`，`silence_ms=700`）
- **Planner（`openai:gpt-6.3-astra`）已大幅改善**（`HISTORY[0]`，48.7s）：
  - 同一句指令「把舊的 terminal 逐一放返去新戈度，以 1 開 4 管理」：**25/25 步 `ok=True`**、0 次 `stale_target`、0 次 `max_output_tokens`、0 次長 `note`；成功觸發滑鼠讓路及自動續作，建好 `AGY-2` 四格 `tmux`，並主動問「可以繼續嗎？」（進入 `asked`／`_awaiting_clarification`）。
- **Live（`gemini-live:gemini-live-1`）仍結構性失敗**（`22:44:38–22:46:46`，128.3s）：
  - `user_turns=10`、**`delegates=0`**、`act` 12 次中 **8 次失敗、4 次成功**，且無 `error_code`。

### 本輪治本根因與修改（純 Python，毋須重打包 Swift `.app`）
1. **Live <-> Planner 雙向斷裂**：
   - [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)：`Session.start` 新增 `allow_followup: bool = False`，容許 Live `delegate` 喺 `user=False`（絕不寫入 `user_tasks`／routines／Recording）下續接 `_awaiting_clarification`／`_last_interrupted`。
   - [agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)：`LiveAgent.start()` 僅於存在待答澄清（`asked`）或運行中任務時送出 `[Freefall context]` 導引至 `delegate`/`update`/`stop`；`_watch_delegate` 改為同時檢查 `task_id in self.s.asked`（修復 `Session.describe` 永不回 `"asked"` 之實際缺陷），送出 `"needs user reply"` 指示。
2. **串流半句誤擋 `tool_act`**：
   - [agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)：新增 `_user_text_final`，僅於語音已定稿（或單測直接設定 `user_text`）時才執行 `is_incomplete_utterance` pre-act 守門；非 final 串流片段不再誤擋原生音訊模型嘅 `act`。
3. **分工錯配與連敗硬試**：
   - [agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)：新增 `_COMPLEX_PLANNER_APPS`（Terminal/iTerm/Warp/Ghostty/Xcode/VS Code/Cursor 等）與 `_record_act_failure`；複雜 app 第 1 次失敗即推薦 `task(op='delegate')`、一般 app 第 2 次推薦；同輪連敗 3 次或跨輪連敗 4 次即短截回傳 `delegate_required:`（安全 `denied` 絕不誘導委派，成功 `act`／`delegate`／`stop` 或 spoken stop 時歸零，VAD `activity` 不再清零連敗計數）；收緊 `LIVE_PROMPT` 與 `live_prompt("yue")`，明示 Terminal／tmux／編輯器／多步驟／回覆確認問題直接 `delegate`。
4. **`Resolver._choose` 安全補漏**：
   - [resolve.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/resolve.py)：`ax+choice` 決策層與 `match_ax` 同步過濾視窗控制按鈕（`AXCloseButton` 等），除非用戶明言關閉／最小化／全螢幕。
5. **零洩漏 Live `error_code` 與 `tool_errs`**：
   - [agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py) 新增 `_classify_live_error` 白名單枚舉（`not_found`/`stale_ref`/`raw_coords`/`denied`/`busy`/`bad_line`/`incomplete_utterance`/`delegate_required`/`exec_failed`）；[session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py) 寫入 `recent-runs.jsonl` 步驟 `error_code` 及 `brain.log` 之 `tool_errs=...`（零語音／目標文字洩漏）。
- 新增 [test_live_root_cause_routing.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_live_root_cause_routing.py)（8 測試），並將 [test_live_delegate_and_responses.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_live_delegate_and_responses.py) 與本檔納入 [verify_freefall.py](file:///Users/hotinlam/Sites/next-freefall/scripts/verify_freefall.py)（共 22 套 Python）。

### 驗證結果（2026-12-21）
- `FREEFALL_DIAGNOSTICS_PATH=... .venv/bin/pytest -q` 14 套相關測試：初次 292/294（揭露真實 `Session.describe` 缺陷並修復；新測試補 `s.consent = True` 及調整 `await asyncio.gather` 順序後 `test_live_root_cause_routing.py` **`8/8 passed`**，其餘 13 套既有測試全部一次通過）。
- `python3 scripts/verify_freefall.py --tier offline --check-running`（exit `1`，唯獨並行負載下 1 個未改動之 Swift App 測試 flake）：
  - `AT_STATE_LINT=OK (0 bare @State)`
  - Python 22 套精選套件：**`612 passed`**（全部通過）
  - `SWIFT_BUILD=OK`；`FreefallCoreTests` **`327 passed`**；`FreefallClientTests` 白名單 **`285 passed`**（`CLIENT_EXCLUDED_EXECUTED=0`、`SET_EQUALITY=True`）
  - `FreefallAppTests` 首次 `130/131`（`submitFocusHandoffClosesPopoverAndCommandPanelAndAskWaitsUntilOwnAppYields` 失敗）；單獨重跑 `swift test --filter submitFocusHandoffClosesPopoverAndCommandPanelAndAskWaitsUntilOwnAppYields`：**`1/1 passed in 0.360s`（exit `0`）**（本輪未改動任何 Swift 檔）。
  - 7 個 `.app` bundle `codesign=OK`；運行中 `Freefall-voice.app`（PID `25705` / brain PID `25709`）未被重啟或改動；`recent-runs.jsonl` 保持 `18` 筆真實紀錄（零 `provider=fake` 污染）。
- **尚未實機驗證**：需手動 **Quit 並重開 [Freefall-voice.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-voice.app)** 載入新 Python brain；重開後再以真實 Gemini Live／AirPods 驗收，如仍失敗可從 `brain.log` 的 `tool_errs=...` 及 `recent-runs.jsonl` 的 `error_code` 直接定位。既有 upstream 失敗／超時清單保持不變。

## 15. Planner Loop 複雜任務治本升級（P1 + P2 + P3）

### 背景與根因
對照 `23:01:51`（PID `12484` / brain `12664`，`HISTORY[0]` 7/7 `ok=True`、`asked`）與先前多步任務實證，確認舊 planner loop 專為 3–6 步短指令設計，存在 4 個結構性硬傷：每輪無狀態失憶（只靠 `confirmed[-12:]`、`notes[-5:]`）、死限 `10 turns`（有進展照斬、空轉照燒）、單圖 `early_done` 誤斬多步任務、缺乏拒絕／確認／最大 dispatch 耗時指標。

### 本輪修改（純 Python，毋須重打包 Swift `.app`）
1. **P1 — 結構化 Working Memory（防失憶）**
   - [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py) & [prompt.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/prompt.py)：`Brain` 維護 `_run_subtasks`（`task add`/`task done` 子步驟 `[done]`/`[todo]` 清單）、`_run_facts`（關鍵事實最多 6 條）及超出 `confirmed[-12:]` 之 `Earlier completed actions` 摘要，固定注入 `build_context(..., working_memory=...)`（短單步任務零額外雜訊）；prompt 補充多步任務同步記 checklist。
2. **P1 — 進展驅動動態 Turn 預算＋振盪／空轉早停**
   - [config.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/config.py)：維持 `DEFAULT_MAX_TURNS=6`、`DRIVE_MAX_TURNS=10`，新增 `DRIVE_PROGRESS_TURNS=14`（Drive 最高 `24` turns）與 `BACKGROUND_PROGRESS_TURNS=10`（Background 最高 `16` turns）；`Config.max_seconds` 由 `120.0` 放寬至 `180.0`。
   - [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py) & [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)：`BrainConfig.max_progress_turns` 預設 `0`（保持單測語義不變）；`Session.brain()` 僅於 `cfg.max_turns == 0` 時啟用。每輪有可驗證進展（動作成功＋畫面推進且非重複／振盪）時自動續航 1 turn；2-turn 振盪（`A -> B -> A -> B -> A`）先警告後早停 `stuck`；連續 4 輪無進展（啟用 `max_progress_turns` 時）早停 `stuck`。
3. **P2 — 複合任務／未完子任務跳過單圖 `early_done`**
   - [routing.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/tasks/routing.py)：新增 `is_multistep_task`（中／粵／英多步、批次、條件順序詞）。
   - [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py)：`_allow_early_done()` 於多步指令、尚有未完 `_run_subtasks` 或 queued 任務時停用並行 `early_done`，避免做到一半被單圖誤判完成，並節省每輪 `gpt-6-luna` 截圖呼叫。
4. **P3 — 零洩漏純數字診斷細項**
   - [loop.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py)、[session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)、[diagnostics.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/diagnostics.py)：白名單新增 `progress_turns`、`rejected_turns`、`confirm_count`、`max_dispatch_ms`、`early_done_skipped`（全純數值／bool，零私密文字）。
- 新增 [test_complex_loop_upgrade.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_complex_loop_upgrade.py)（6 測試），已納入 [verify_freefall.py](file:///Users/hotinlam/Sites/next-freefall/scripts/verify_freefall.py)（23 套 Python）。

### 驗證結果（2026-12-21）
- 9 套針對 pytest（隔離 `FREEFALL_DIAGNOSTICS_PATH`）：8 套既有測試全數一次通過（209/209）；新測試檔修正測試 fixture 參數與 `FakeProvider(script=...)` 用法後 `tests/test_complex_loop_upgrade.py` **`6/6 passed`**。
- `python3 scripts/verify_freefall.py --tier offline --check-running`（exit **`0`**）：
  - `AT_STATE_LINT=OK (0 bare @State)`
  - Python 23 套精選套件：**`618 passed`**
  - `SWIFT_BUILD=OK`；`FreefallCoreTests` **`327 passed`**；`FreefallAppTests` **`131 passed`**；`FreefallClientTests` 白名單 **`285 passed`**（`CLIENT_EXCLUDED_EXECUTED=0`、`SET_EQUALITY=True`）
  - 7 個 `.app` bundle `codesign=OK`；運行中 `Freefall-voice.app`（PID `12484` / brain PID `12664`）未被重啟或改動；`recent-runs.jsonl` 保持 `19` 筆真實紀錄（零 `provider=fake` 污染）。
- **尚未實機驗證**：需手動 **Quit 並重開 [Freefall-voice.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-voice.app)** 才會同時載入 Section 14（Live 治本）與 Section 15（Planner Loop 複雜任務升級）；真實多步任務、動態 turn 延長與 Live 語音均待重開後實測。既有 upstream 失敗／超時清單保持不變。

## 16. 23:34–23:38 實機發現：殭屍子任務與 Live `delegate` ⇄ `update` 雙向修復

### 實測證據（`23:34:01 → 23:38:13`）
- **已驗證生效**：Live 0 次盲試 `act`、直接 `delegate`；新 Planner Loop 32/32 `ok=True`、`early_done_skipped=true`、`stale_count=0`、`rejected_turns=0`、`confirm_count=0`、`max_dispatch_ms=1354.2ms`，成功查齊 6 個舊 Terminal cwd 並精準發問。
- **捉出 2 個缺陷**：
  1. Planner 按提示呼叫 `task add`／`task activate` 拆成 3 張 History 卡，主任務結束後 `1486577310100002` 卡死 `active`、`1486577310100003` 卡死 `queued`。
  2. Live 呼叫 `task` 7 次中 5 次報 `exec_failed`（`Session.idle()` 拋逗號版 `busy,` 未被分類，且運行中 `delegate` 未轉 `update`；結束後 `asked` 狀態下 `update` 未轉 `delegate` 重啟 planner，亦缺少 `task:<op>` 細項紀錄）。

### 本輪修改（純 Python，毋須重打包 Swift `.app`）
1. [prompt.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/brain/prompt.py)：改用簡短 `note "..."`（`<= 80 chars`）追蹤多步進度，明文禁止對當前任務子步驟呼叫 `task add`／`task activate`。
2. [session.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/server/session.py)：
   - `Session.plan` 結束清理時，若 `self.tasks.active()` 屬於本輪 `_run_subtasks`（非主任務），自動標為 `done`（保留用戶另外排隊的 queued 任務）。
   - `Session.live_stop` 寫入 `recent-runs.jsonl` 之 `verb` 改為 `task:<op>`（如 `task:delegate`、`task:update`）。
3. [agent.py](file:///Users/hotinlam/Sites/next-freefall/src/freefall/live/agent.py)：
   - **雙向容錯**：主任務跑緊時 `delegate`（非重複、非 `s.acting`、無待確認）自動轉 `_apply_running_planner_update(..., routed_from_delegate=True)`；任務已結束且有可續接之 `_awaiting_clarification`／`_last_interrupted` 時，`update` 自動轉 `delegate`（`allow_followup=True`、`routed_from_update=True`、`user=False`）重啟 planner。
   - **細分零洩漏 `error_code`**：`_classify_live_error` 補齊 `busy`（含 `busy,`）、`confirmation_pending`、`missing_text`、`bad_args`、`no_active_task`、`unknown_tool`；`_tool` 為 `task` 附帶白名單 `op` 欄位。
- 擴充 [test_live_root_cause_routing.py](file:///Users/hotinlam/Sites/next-freefall/tests/test_live_root_cause_routing.py)（增至 11 測試）。

### 驗證結果（2026-12-21）
- 7 套針對 pytest（隔離 `FREEFALL_DIAGNOSTICS_PATH`）：6 套既有測試全數一次通過（209/210；新測試補 `s.request` mock 後 `test_live_root_cause_routing.py` **`11/11 passed`**）。
- `python3 scripts/verify_freefall.py --tier offline --check-running`（exit **`0`**）：
  - `AT_STATE_LINT=OK (0 bare @State)`
  - Python 23 套精選套件：**`621 passed`**
  - `SWIFT_BUILD=OK`；`FreefallCoreTests` **`327 passed`**；`FreefallAppTests` **`131 passed`**；`FreefallClientTests` 白名單 **`285 passed`**（`CLIENT_EXCLUDED_EXECUTED=0`、`SET_EQUALITY=True`）
  - 7 個 `.app` bundle `codesign=OK`；`recent-runs.jsonl` 保持 `21` 筆真實紀錄（零 `provider=fake` 污染）。
- **尚未實機驗證**：待重開 [Freefall-voice.app](file:///Users/hotinlam/Sites/next-freefall/app/build/Freefall-voice.app) 實測 Live `delegate` ⇄ `update` 續接與零殭屍子任務。既有 upstream 失敗／超時清單保持不變。




