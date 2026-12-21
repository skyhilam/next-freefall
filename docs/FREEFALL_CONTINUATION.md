# Freefall 接續操作與驗收指南

> **建立時間**：2026-12-21  
> **適用專案**：`/Users/hotinlam/Sites/next-freefall`  
> **用途**：在 Skydive 額度耗盡或暫停後，供用戶、Freefall（若經探測可用）或現有 AGY 接續修正、離線驗證與安全交接的單一操作手冊。

## 重要前提：額度與自動執行聲明

- **本文件不會自動執行**：請勿建立排程、背景守護進程或無限自動迴圈；每一輪迭代都應由用戶啟動並有明確停止點。
- **額度彼此獨立且不假定免費**：
  - **Skydive 額度** 與 **Freefall 所用模型／API（如 OpenAI、OpenRouter、Codex、Ollama 等）** 的額度、費用與可用性完全獨立。
  - **AGY（或其他編碼 agent）** 的額度、費用與可用性亦與 Skydive／Freefall 獨立。
  - 本文件撰寫時，**未核查任何帳號的剩餘額度、費用或可用狀態**，均視為未知；若無可用模型或額度，任何代理都無法自主推理，必須改由用戶人手按本文件步驟操作。
- **請勿將單次實機測試視為全面驗收**，亦勿為了讓測試變綠而弱化斷言或隱藏未測風險。

---

## 1. 用戶啟動方式、首個探測提示與 AGY 交接

### 現有簽名 App 與啟動步驟

- **Bundle 路徑**：`/Users/hotinlam/Sites/next-freefall/app/build/Freefall.app`
- **版本／簽名基線（2026-12-21）**：時間戳 `Dec 21 17:35`，對應 `HEAD = 3f4444b` 加上當時工作樹修改（加入本文件前共 50 項 dirty/untracked）。
  - `Identifier`: `ai.freefall.app`
  - `Authority`: `Apple Development: ho tin lam (HSFV3HW48E)`
  - `TeamIdentifier`: `3GSXRNQ96V`
- **啟動步驟**：
  1. 先在 Terminal 確認是否有舊實例在執行：
     ```sh
     pgrep -fl Freefall
     ```
  2. 若無需保留舊實例或尚未啟動，從 Finder 雙擊打開，或執行：
     ```sh
     open /Users/hotinlam/Sites/next-freefall/app/build/Freefall.app
     ```
  3. 點選螢幕上方選單列的 Freefall 圖示開啟 Popover，確認顯示就緒狀態及目前使用的模式／模型。

### 能力現實說明：先探測，勿假設能直接寫碼

Freefall 是**桌面 GUI 控制代理**（靠看畫面與鍵盤／滑鼠操作），**並非原生內建讀寫檔案或 shell 工具的編碼 CLI**。若要讓 Freefall 讀寫專案或跑測試，它必須透過用戶打開的專用 Terminal／編輯器視窗操作。因此第一步務必先做**唯讀探測**。

### 可直接貼入 Freefall Popover 的首個短提示

**前置條件**：請先手動打開一個**獨立、空白的新 Terminal 視窗**，避開其他正在執行的工作（例如 `next-pr` 分頁），執行 `cd /Users/hotinlam/Sites/next-freefall`，並將該 Terminal 放在最前面，再貼上以下文字：

```text
只在目前前景的 Terminal 視窗操作；如果前景不是 Terminal，立即停止不要輸入。請在該 Terminal 執行 `pwd && git rev-parse --short HEAD && git status --short | wc -l`，等待輸出完成後向我回報這三行結果，不要改任何檔案，完成後停止。
```

- **通過標準**：只在該 Terminal 輸入指令、正確回報路徑（`/Users/hotinlam/Sites/next-freefall`）、`HEAD` 短雜湊與 dirty 行數（加入本文件後應為 `51` 行，若有其他合法變更則如實記錄），且沒有修改任何檔案或誤打進其他視窗。
- **注意**：送出真實提示會消耗 Freefall 當下所選模型的額度與費用。

### 何時與如何交給現有 AGY（不依賴 Skydive）

若出現以下任一情況，不要強迫 Freefall 寫碼或跑測試，改交給現有 **AGY**（或在 AGY 也無可用額度時，由用戶人手依本文件第 2～5 節操作）：

- Freefall 無法穩定確認 Terminal 前景焦點、讀不懂輸出、反覆打錯位置或中途卡住；
- Freefall 沒有可用模型額度、或改動涉及多檔程式碼與複雜測試篩選。

> **提醒**：AGY 不依賴 Skydive，但仍需用戶先確認 AGY 自身額度可用；不要假定其他編碼 agent 必有免費或剩餘額度。

可直接貼給 AGY 的交接提示：

```text
請先唯讀閱讀 /Users/hotinlam/Sites/next-freefall/docs/FREEFALL_CONTINUATION.md，確認目前 HEAD、dirty/untracked 基線與邊界規定。不要修改 git 歷史、不要讀憑證或 Bear、不要外連或安裝套件、不要覆寫運行中的 Freefall.app。讀完後，依指南第 2 節的有界迭代流程，從優先次序 P0（src/freefall/brain/loop.py 中 Brain._settle() 對 type/el_type 設 no_change = True 導致的 4 檔回歸）開始：先做離線重現與最小修改方案說明，確認測試隔離安全後執行針對回歸，並回報命令、退出碼與 diff。每完成一項先停下等我決定是否繼續。
```

---

## 2. 執行者的有界迭代流程（單輪閉環）

每次迭代**只處理 1 項問題**，按以下 8 步完成後即停下或請用戶決定是否繼續：

1. **查狀態與保護基線**：記錄 `git rev-parse --short HEAD`、`git status --short`（完整行數與範圍）以及準備觸碰檔案的 `shasum -a 256`。所有既有 dirty／untracked 檔案均須保留。
2. **選一項高價值缺陷**：從第 3 節優先次序選 1 個最小且明確的目標，不要順手重構無關模組。
3. **重現**：優先用不消耗模型的離線測試或最小腳本重現；無法安全離線重現時停止並說明原因。
4. **最小修改**：只改解決根因所需的最少行數，保留 production defaults、權限檢查、焦點保護與既有 dirty work。
5. **確認隔離後跑針對回歸**：執行任何測試前，先靜態確認不會觸及真 Keychain、網絡、硬體、私人資料、系統設定或其他正在運行的 CLI；無法確認安全就**跳過並明寫未測**。先跑最相關的針對回歸，記錄完整命令與退出碼。
6. **獨立或至少另一次審查**：逐檔核對 `git diff`，確認未弱化斷言、未破壞預設行為、未引入範圍外變更；能請另一次獨立審查更佳。
7. **記錄證據與 checkpoint**：寫下本輪修改檔案、SHA-256、命令、退出碼、通過／失敗／跳過／超時數及剩餘風險（若有重打包，須更新第 4 節的 bundle 對應記錄）。
8. **決定下一項或停止**：一輪結束即回報用戶，不自動展開無限循環；遇到兩次驗證失敗、前提不符或風險不明時立即停止。

### 嚴格紅線

- **嚴禁**為了讓測試變綠而弱化、刪除或跳過既有斷言；
- **嚴禁**掩蓋失敗或把 `skipped`、`timeout`、`untested` 寫成通過；
- **嚴禁**將離線 mock／build 通過等同於實機 GUI 成功；
- **嚴禁**把尚未逐路徑證實的隔離邊界說成「完全未觸及系統 daemon」。

---

## 3. 現況、已核實證據與修復優先次序

### 工作樹基線

- `HEAD`：`3f4444b`（`Unify macOS pointer tolerance and remove 3-way Safety picker`）
- **加入本文件前**：`git status --short` 共 **50 項 dirty/untracked**（全部須保護，不得 `checkout`/`reset`/`restore`/`revert`）。
- **加入本文件後**：預期新增 `?? docs/FREEFALL_CONTINUATION.md`（共 **51 項**）。

### 已核實實機驗證（範圍極有限）

在目前簽名版 `/Users/hotinlam/Sites/next-freefall/app/build/Freefall.app`（`Dec 21 17:35`）上，已完成**一次受限實機驗證**（空白 TextEdit，遮蔽其他內容）：

- 從 Popover 提交，成功在空白 TextEdit 輸入 `FREEFALL CHECK`；
- 於 `Thinking` 階段按 Stop 後，超過 10 秒無舊任務殘留輸入；
- 接續 follow-up 成功輸入 `HANDOFF CHECK`。

> **限制**：這**不是全面驗收**。真麥克風語音、執行鍵鼠動作途中（非僅 `Thinking`）的 Stop／Overlay Stop／雙擊 Esc、跨視窗／多螢幕焦點切換與錯誤恢復均未完成實機驗收。

### 已核實離線測試證據

#### Swift（Round 6，對應目前 `app/build/Freefall.app`）

- `@State` lint：0 處 bare `@State`（exit `0`）。
- `swift build --package-path app && swift build --package-path app --build-tests`：exit `0`。
- `FreefallClientTests`：經 `swift test --package-path app list --skip-build -v` 精確正向白名單核對後執行 **280 / 314 通過**（exit `0`；排除 34 項；`UNKNOWN=0`、`OVERLAP=0`、`CLIENT_EXCLUDED_EXECUTED=0`；`SELECTED_IDS_SHA256=338179e9494924ff19b0e33d85d0e147f5ffd8106ae11563e226c8a93f086711`）。
- `FreefallCoreTests`：**323 通過**（exit `0`）。
- `FreefallAppTests`：**123 通過**（exit `0`）。
- **已知隔離邊界保留說明**：先前靜態檢查曾指出 App／Client 測試初始化路徑可能間接接觸 `securityd`／`cfprefsd`；在未作局部／廣泛注入重構前，**不得宣稱測試完全未觸及系統 daemon**。

#### Python 針對回歸（Round 6）

- 25 檔針對測試全部通過（含 2 skipped）；修正測試斷言後的複跑（`tests/test_skydive_acceptance.py`、`tests/test_server.py`）為 `64 passed`（exit `0`）。

#### Python 全套逐檔結果（45s/檔超時上限，耗時 `10m20s`，exit `1`）

- 原始摘要：`/Users/hotinlam/.gemini/antigravity-cli/brain/4318e62a-5c89-4522-ae24-13fcde9d6148/scratch/full_pytest_summary.txt`
- **檔案級結果**：**226 檔 → 217 OK、7 FAIL、2 TIMEOUT**（`NO_TESTS=0`）。
  - *註：摘要檔頭 `TOTALS={'passed': 0, ...}` 是腳本未解析 `pytest -q` 輸出的誤差，並非 0 測試；實際以檔案級 `217 OK / 7 FAIL / 2 TIMEOUT` 為準。*

##### A. 本次（Round 5）引入的新回歸（4 檔，同一根因）

全數源自 `src/freefall/brain/loop.py` 中 `Brain._settle()` 新增的 `elif cmd.verb in ("type", "el_type"): no_change = True`（在靜態測試影格或無像素變化欄位下，提前拒絕 `done` 並可能導致重試 `type` 重複打字）：

1. `tests/test_planner_repeats.py`（`test_a_failed_verifier_check_does_not_reset_repeated_actions`）：該測試明確註記打字不在 `no_change` 檢查內，須交由 verifier 拒絕 `done`；`no_change = True` 提前攔截導致 `"Verifier thinks"` 未出現。
2. `tests/test_private_drive_shortcuts.py`（`test_a_screenshot_chord_is_refused_with_the_rest_of_its_turn`）：第 2 輪 `type` + `done` 在未變動測試影格下被拒絕，導致 `turns=3`（預期 `2`）。
3. `tests/test_voice_e2e.py`（`test_spoken_request_reaches_the_planner_and_the_fixture[en|fr|ar]`）：fixture 在 `type "hello"` 後未推送新影格，`done` 被拒並多送出指令。
4. `tests/test_windows_drive_type_pacing.py`（5 個測試：`1001`、`1000`、`macos-drive`、`linux-drive`、`windows-background`）：靜態影格下 `done` 被拒，導致重送第二次 `type`。

##### B. 既有基線失敗（3 檔，早於 Round 5/6）

1. `tests/test_routines.py`（2 項 `KeyError: 'routine'`）：`HEAD (3f4444b)` 既有；源自 commit `bb35a3d` 在 `src/freefall/server/session.py` 加入 `and not b.cfg.dry_run`（dry-run 不再錄製 routine），但該測試 helper `app(..., mode="dry-run")` 仍斷言 `done["routine"]`。
2. `tests/bench/everyday_requests/test_everyday_requests.py`（`open-safari-and-mail`、`test_first_try_score` 得 `9/10`）：原 dirty baseline 既有；同輪 `open "Safari"` 觸發 `_turn_major_change`，跳過第二個 `open "Mail"`。
3. `tests/test_lines_parity_fixture.py`（4 項 parity 測試）：原 dirty baseline 既有；Clause 5 `rightcmd` hold-conflict 校驗與靜態 fixture 不一致。

##### C. 既有超時（2 檔，超過單檔 45s 上限）

1. `tests/test_gate_backtracking.py`（已知既有 >120s hang）。
2. `tests/test_install_script.py`（超過單檔 45s 上限）。

> 若尚未查明這 2 檔為何超時，一律標記為 **TIMEOUT / 未通過**，切勿推測為無害。

### 缺口與修復優先次序

| 優先級 | 項目 | 說明／完成標準 |
| --- | --- | --- |
| **P0** | 修復 `src/freefall/brain/loop.py` `Brain._settle()` 的 `type`/`el_type` `no_change = True` | 建議移除 `no_change = True`，僅保留提醒 feedback（與 `el_focus` 同級，交由 verifier／畫面觀察判定）；修後驗證第 4 節的 5 檔針對測試，再決定是否重打包。 |
| **P1** | 補執行中中斷實機驗證 | 在隔離空白 TextEdit 實測：鍵鼠執行途中（非僅 `Thinking`）按 Stop、Overlay Stop、雙擊 Esc 後確認無殘留輸入且可接續新任務。 |
| **P2** | 釐清既有 3 檔 Python 失敗與 2 檔超時 | 先唯讀判別是預期行為演進（如 `bb35a3d` 與 `test_routines.py`）還是真實缺陷，再逐項最小修正；勿一次打包改多處。 |
| **P3** | 語音與其餘排除項 | 日後具備真麥克風與確認授權時再補語音實測；檢視 `FreefallClientTests` 排除的 34 項與 Rust client 測試隔離性（目前待查）。 |

---

## 4. 驗收矩陣、可重複命令、Bundle 對應與 Log 路徑

### 驗收矩陣

| 驗收項目 | 驗證方式 | 耗用模型？ | 目前狀態 | 前置條件／備註 |
| --- | --- | --- | --- | --- |
| 工作樹與簽名完整性 | `git status` + `codesign --verify` | 否 | 已通過（`Dec 21 17:35`） | 任何改動或重打包後須重跑 |
| Swift 編譯與測試二進制 | `swift build` + `--build-tests` | 否 | 已通過（Round 6） | 未修改 Swift 檔前可沿用 |
| `FreefallClientTests`（安全白名單 280 項） | 正向完整 ID 清單核對後執行 | 否 | 已通過（280/314） | 排除 34 項維持未測；須先列舉比對 |
| `FreefallCoreTests` / `FreefallAppTests` | 隔離環境下執行 | 否 | 已通過（323 / 123） | 靜態邊界仍可能接觸 `securityd`/`cfprefsd` |
| Python 針對回歸（25 檔） | `.venv/bin/pytest`（不裝套件） | 否 | 已通過（含 2 skipped） | 修 P0 後須重跑受影響 5 檔 |
| Python 全套（226 檔，45s/檔） | 逐檔超時腳本 | 否 | **未通過**（217 OK / 7 FAIL / 2 TIMEOUT） | 詳見第 3 節；4 檔為 P0 新回歸 |
| Popover → 空白 TextEdit 打字 | GUI 實機（隔離空白文件） | **是** | **部分通過**（1 次） | 僅證實一次 `FREEFALL CHECK` |
| `Thinking` 階段 Stop + follow-up | GUI 實機（隔離空白文件） | **是** | **部分通過**（1 次） | >10s 無殘留、`HANDOFF CHECK` 成功 |
| 執行鍵鼠途中 Stop／Overlay Stop／雙擊 Esc | GUI 實機（隔離空白文件） | **是** | **未測** | P1 優先補驗 |
| 跨視窗／多螢幕／焦點異常恢復 | GUI 實機（隔離環境） | **是** | **未測** | 需確保不碰真實工作視窗 |
| 真麥克風語音鏈路 | GUI 實機＋真麥克風 | **是**（視 STT 設定） | **未測** | 目前先以文字操作為主 |
| Rust client 測試 | 待查 | 待查 | **未測／隔離性待查** | 未確認副作用前勿執行 |

### 已核對、安全且不消耗模型的命令

> **禁忌命令（勿直接執行）**：
> - `make test-python`（內含 `pip install` / `uv pip install`，違反不安裝原則）；
> - `make app`（執行 `scripts/install.sh`）；
> - 未篩選直接執行 `app/scripts/test.sh`（會混入 `FreefallClientTests` 排除的 34 項）。

以下命令已核對可用、不裝套件且不消耗模型：

```sh
# 1. 基線與檔案雜湊（唯讀）
git -C /Users/hotinlam/Sites/next-freefall rev-parse --short HEAD
git -C /Users/hotinlam/Sites/next-freefall status --short
shasum -a 256 /Users/hotinlam/Sites/next-freefall/src/freefall/brain/loop.py

# 2. Bundle 簽名驗證（唯讀）
codesign --verify --strict --verbose=2 /Users/hotinlam/Sites/next-freefall/app/build/Freefall.app
codesign -dv --verbose=2 /Users/hotinlam/Sites/next-freefall/app/build/Freefall.app 2>&1 | grep -E 'Identifier=|Authority=|TeamIdentifier='

# 3. Swift 編譯檢查（僅編譯，不啟動 App）
swift build --package-path /Users/hotinlam/Sites/next-freefall/app && \
swift build --package-path /Users/hotinlam/Sites/next-freefall/app --build-tests

# 4. Swift Client 測試列舉（執行前必先核對完整識別符與 280 項正向白名單，禁止只用寬泛 --skip）
swift test --package-path /Users/hotinlam/Sites/next-freefall/app list --skip-build -v

# 5. Python 針對回歸（不連外、不裝套件）
/Users/hotinlam/Sites/next-freefall/.venv/bin/pytest -p no:cacheprovider -q \
  tests/test_skydive_acceptance.py tests/test_server.py

# 6. 修好 P0 後的 Python 5 檔針對回歸
/Users/hotinlam/Sites/next-freefall/.venv/bin/pytest -p no:cacheprovider -q \
  tests/test_planner_repeats.py \
  tests/test_private_drive_shortcuts.py \
  tests/test_voice_e2e.py \
  tests/test_windows_drive_type_pacing.py \
  tests/test_skydive_acceptance.py
```

- **Swift 隔離提醒**：執行 `FreefallAppTests` 時應使用獨立臨時目錄並設 `FREEFALL_DISABLE_HISTORY_STORE=1`（參考 `app/Sources/FreefallApp/AppState.swift:1729`）；執行 `FreefallClientTests` 必須先以正向白名單確認選中的完整識別符集合，不含任何 Keychain、硬體、網絡、外部進程或真實用戶狀態。若無法逐項確認，標為「待查／未測」並跳過。
- **標明待查項目**：
  - Rust client（`clients/Cargo.toml`）各測試的隔離性與副作用：**待查**；
  - `tests/test_gate_backtracking.py` 與 `tests/test_install_script.py` 單獨執行耗時與副作用：**待查**；
  - Telemetry 檔案在 `~/.freefall/` 下的確切子路徑：**待查**。

### GUI 真模型測試規範

- 每次從 Popover 送出任務都會**實際消耗當下所選模型的 API／方案額度與費用**；
- 僅在用戶自行開啟、不含任何敏感或私人資料的**隔離空白文件**（例如空白 TextEdit，且已遮蔽其他視窗）中執行；
- 絕不以真實工作視窗、信箱、筆記（含 Bear）或憑證頁面做測試。

### 版本／Bundle 對應與 Log 路徑

| 項目 | 路徑／對應 |
| --- | --- |
| 現行簽名 Bundle | `/Users/hotinlam/Sites/next-freefall/app/build/Freefall.app`（`Dec 21 17:35`，對應 `HEAD=3f4444b` + Round 6 工作樹修改） |
| 每次重打包紀錄規則 | 記錄日期時間、`git rev-parse --short HEAD`、`git status --short | wc -l`、已修改檔 `shasum -a 256`、`codesign` 欄位與測試退出碼 |
| Brain 執行日誌 | `~/Library/Logs/Freefall/brain.log`（輪替 `brain.1.log`～`brain.3.log`，定義於 `app/Sources/FreefallCore/BrainLogs.swift`） |
| 本機資料根目錄 | `~/.freefall/`（定義於 `src/freefall/config.py:291`；**未經授權勿讀取其中私人內容或憑證**） |
| Python 全套結果摘要 | `/Users/hotinlam/.gemini/antigravity-cli/brain/4318e62a-5c89-4522-ae24-13fcde9d6148/scratch/full_pytest_summary.txt` |

---

## 5. 自我修改運行中 App 的安全交接

> **警告**：`app/scripts/bundle.sh` 第 109 行會執行 `rm -rf "$app"`（直接刪除並重建 `app/build/Freefall.app`）。**絕對不可在 Freefall 正在運行時直接重打包覆寫自身。**

完成程式碼修改與離線回歸後，按以下 6 步交接新版（建議由用戶或外部 Terminal／AGY 執行，不由運行中的 Freefall 自我覆寫）：

1. **做 Checkpoint**：確認本輪針對測試與 `swift build` 已通過，記錄 `HEAD`、dirty 清單、修改檔 SHA-256 與退出碼。
2. **備份舊版 `.app`（供回滾）**：複製一份到 repo 外的臨時備份路徑（例如 `ditto` 保留簽名與屬性，切勿放在 repo 裡污染 git status）：
   ```sh
   ditto /Users/hotinlam/Sites/next-freefall/app/build/Freefall.app /tmp/Freefall.app.bak.$(date +%Y%m%d-%H%M%S)
   ```
3. **由用戶完全停止舊實例**：透過選單列 Quit 結束 Freefall，並用 `pgrep -fl Freefall` 確認沒有殘留程序。
4. **重新打包與穩定簽名**：
   ```sh
   FREEFALL_SIGNING=stable /Users/hotinlam/Sites/next-freefall/app/scripts/bundle.sh
   ```
   *註：`FREEFALL_SIGNING=stable` 會查詢本機 keychain 中的簽名身分，不可將此步驟混作離線無副作用測試；若顯示找不到唯一 `Apple Development` 身分或要求改動 keychain 列表，請先停下交由用戶決定。*
5. **驗簽並核對身分不變**：
   ```sh
   codesign --verify --strict --verbose=2 /Users/hotinlam/Sites/next-freefall/app/build/Freefall.app && \
   codesign -dv --verbose=2 /Users/hotinlam/Sites/next-freefall/app/build/Freefall.app 2>&1 | grep -E 'Identifier=|Authority=|TeamIdentifier='
   ```
   確認 `Identifier=ai.freefall.app` 與 `TeamIdentifier=3GSXRNQ96V` 與舊版一致，避免 macOS 重設隱私權限。
6. **用戶手動啟動並做煙霧測試**：執行 `open /Users/hotinlam/Sites/next-freefall/app/build/Freefall.app`，僅用隔離空白 TextEdit 測一次輸入與 Stop／follow-up；**若無法啟動、行為退化或權限異常，立即停止**，退出新版後用步驟 2 的備份還原。

---

## 6. 明確邊界與中斷恢復守則

### 不可越界事項（須另獲用戶明確授權才可進行）

- **憑證與私人資料**：不讀取、不印出、不複製任何 API Key、Keychain 內容、設定密鑰或私人資料（含 Bear 筆記內容）。
- **系統與安全設定**：不修改 macOS 權限（TCC／輔助使用／螢幕錄製／麥克風）、防火牆、系統設定或簽名 keychain。
- **安裝與外傳**：不安裝軟件或套件（含 `pip install`、`brew`、`npm`），不發送訊息，不作未授權外部連線。
- **Git 與發布操作**：不做 `git checkout`／`reset`／`restore`／`revert` 等破壞性操作，不執行 `commit`、`push`、`merge` 或 `deploy`。
- **自動化限制**：不建立排程（cron／launchd／timer）或無限自動迴圈。

### 尊重中斷與避免干擾

- 用戶移動滑鼠、點擊、打字、按 Stop 或雙擊 Esc 時，立即停止衝突操作並交還控制權。
- 絕不切換、關閉或輸入到其他無關視窗與 Terminal 分頁（例如正在執行 `next-pr` 的工作）。

### 停止時必留的恢復點（Checkpoint）範本

每次停止（無論完成、被用戶中斷、缺額度或遇阻）前，留下以下 5 行紀錄即可快速接續：

```markdown
- **目標**：本輪處理的單一問題（例：P0 loop.py type no_change）
- **已改檔案**：路徑＋shasum -a 256（若未改寫「無」）
- **最後命令與退出碼**：命令 → exit 碼（區分 pass / fail / skip / timeout / 未測）
- **阻塞原因／未驗證**：為何停下、哪些項目尚未實測
- **下一步**：用戶確認後可執行的單一步驟
```
