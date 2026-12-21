# Freefall 具體操作行為驗收矩陣（條款 1–6）

> 本文件把所有驗收要求寫成**具體、可觀察、可執行的條款與正反例**，不再使用「對齊 Skydive」之類的籠統代稱。
>
> **範圍與真實性聲明**
> - 本文件只規範可觀察的操作行為，**不虛構或聲稱**任何外部產品的底層錄影管線、採樣頻率、模型架構或未提供的數值門檻。
> - 未由本專案實測證實或外部未提供的門檻（例如實際超時毫秒數、取樣頻率、動畫穩定等待時間）一律標記為 **`待確認 (TBD)`**。
> - 所有既有安全防線（`SafetyGate`、未知焦點／高風險目標確認、Esc 連按停止、Drive takeover、不可信資料防提示注入規則）均**不得削弱**。
> - 本次所有自動驗證均為離線模擬／單元測試（無外網、無真實金鑰、無麥克風、不改系統權限）。

## 總覽矩陣

| 條款 | 具體核心標準 | 主要實作位置 | 離線自動測試狀態 | 未驗證項 / 架構限制 |
| --- | --- | --- | --- | --- |
| 條款 1 | 命令在近期成功命令列或收到結果前維持 `in-flight`；無近期命令列時須見畫面效果或結果才解除；收到結果後不再 `in-flight`；不可單憑已發送判成功 | `src/freefall/server/dispatch.py`、`src/freefall/brain/loop.py`、`src/freefall/live/agent.py`、`src/freefall/brain/prompt.py` | 已離線自動驗證 | 結果只代表 OS 輸入事件已派發（`ok: true`），不等於背景進程 exit code；`LocalDecider` 對 `step_done` 固定回 `0.5`；精確超時閾值 `待確認 (TBD)` |
| 條款 2 | 開 app、開視窗／menu、切換或選擇輸入欄等重大 UI 變化後停止串接輸入並等新畫面；輸入前確認目標欄位活躍；打字後核對文字在正確欄位才 Enter／提交 | `src/freefall/brain/loop.py`、`src/freefall/brain/prompt.py`、`src/freefall/server/dispatch.py` | 已離線自動驗證 | 既有 `test_gate_focus_holds.py` 保留明確 `AXSearchField` 同回合 `type #N -> press return`；真實畫面中打字像素核對依賴提示規範與模型視覺觀察；等待新畫面閾值 `待確認 (TBD)` |
| 條款 3 | 看不清時單獨請求高解析 `inspect`，按其完整畫面座標操作；回普通畫面後重新用普通畫面座標；仍不清須明說不確定，不猜不可見細節 | `src/freefall/capture/backends.py`、`src/freefall/capture/capturer.py`、`src/freefall/server/dispatch.py`、`src/freefall/brain/loop.py`、`app/Sources/FreefallClient/Capture.swift`、`app/Sources/FreefallClient/ClientSession.swift` | 已離線自動驗證（Python＋Swift） | 實機 ScreenCaptureKit 原生 Retina 擷取清晰度與延遲需手測；Freefall 採附加 ROI 截圖並保留原圖座標系，而非整幅切換成高解析座標系 |
| 條款 4 | `pointer` NACK 中斷 click／drag start；`keyboard` 或 `all` 中斷鍵鼠命令；可能部分執行，保留已完成動作並釋放衝突 holds；先重看畫面再重試；未受影響命令可繼續 | `src/freefall/server/session.py`、`src/freefall/live/agent.py`、`src/freefall/server/dispatch.py`、`app/Sources/FreefallCore/Protocol.swift`、`app/Sources/FreefallClient/ClientSession.swift`、`clients/protocol/src/lib.rs` | 已離線自動驗證（Python＋Swift） | 本機未安裝 `cargo`，Rust `clients/protocol` 未執行編譯／測試；實機 OS 層已派發輸入無法回滾，僅保留已完成紀錄與釋放 holds |
| 條款 5 | holds 跨回覆及畫面持續；禁止 tap 已 held 的鍵或 click 已 held 的按鈕（須先 release）；shortcut／drag 結束時 release（除非下一步確需保持）；symbolic hotkey 須先 release 並獨立送出 | `src/freefall/act/events.py`、`src/freefall/brain/loop.py`、`src/freefall/server/dispatch.py`、`src/freefall/brain/prompt.py` | 已離線自動驗證 | 本機事件規劃層與 Brain 層均已攔截重複按壓與帶 hold 的 symbolic hotkey；真實 macOS 多 app 焦點下的系統熱鍵時序需手測 |
| 條款 6 | 多顯示器須分辨大畫面所屬顯示器與游標所在顯示器；縮圖可能陳舊，`peek` 後等新畫面；絕對座標依當前畫面像素，不可直接套用其他顯示器或舊畫面座標 | `src/freefall/server/dispatch.py`、`src/freefall/server/session.py`、`src/freefall/brain/prompt.py`、`src/freefall/act/mapping.py`、`app/Sources/FreefallCore/Safety.swift`、`app/Sources/FreefallClient/ClientSession.swift` | 已離線自動驗證（Python＋Swift；縮圖/peek 為已知缺口） | Freefall 目前一次只擷取單一顯示器，尚無多顯示器縮圖列與 `peek` UI；`peek` 後等新畫面與異質 DPI 精度為未實測／**`待確認 (TBD)`** |

---

## 條款 1：命令 `in-flight` 狀態與結果確認

- **具體標準**：
  1. 命令發出後即視為 `in-flight`，直到收到近期成功命令列確認，或收到命令結果（`computer.command.results`）才解除。
  2. 若沒有近期成功命令列確認，必須觀察到可見畫面效果，或收到明確結果，才可以解除 `in-flight`；否則維持未確認。
  3. 結果返回後（無論成功、失敗或超時），該命令不再維持 `in-flight`。
  4. **絕不能**單憑「已發送」或「已排隊」就判定成功；失敗、跳過、拒絕、held、busy、超時均不得當成功，也不得寫入去重快取。

| 項目 | 內容 |
| --- | --- |
| **前置條件** | 遠端或模擬 session 已建立並收到至少一幀畫面；可控制模擬 `request()` 回傳 `ok: true`、`ok: false` 或 `None`（超時）。 |
| **步驟** | 1) 發送 `click 10 20` 並於 `request()` 未返回時檢查 `s.in_flight_cmds`。2) 分別回傳 ack（`ok: true`）與 timeout（`None`）。3) 對 `LiveAgent.tool_act` / `tool_draw` 注入 timeout、skip、held、refused、`not drawn` 結果後立刻重試。4) 在螢幕畫面完全不變的情況下發送 `click`（回 `ok: true`）並緊接 `done`。5) 在 `dry-run` 模式執行任務並檢查結果記錄。 |
| **可觀察預期** | 1) 等待期間 `s.in_flight_cmds` 包含該 `cmd_id`、`verb`、`frame_seq`、`display`、`sent_t`。2) ack 或 timeout 返回後 `s.in_flight_cmds` 被清空（`{}`）。3) 失敗／跳過／超時／refused／held 的 `tool_act` 與 `tool_draw` 均回傳 `ok: False`，且失敗的 `tool_act` 不進入去重快取，可再次重試。4) 已 ack 但畫面無變化時，系統附帶 `No visible screen change` 回饋並拒絕把該 `done` 判為已驗證完成。5) `dry-run` 僅記錄為 preview，不宣稱已執行或已驗證。 |
| **反例／失敗條件** | 命令尚未收到 ack 前 `in_flight_cmds` 已空；超時或失敗後 `in_flight_cmds` 洩漏殘留；失敗後 `tool_act`／`tool_draw` 誤報 `ok: True`；失敗動作觸發 `skipped_duplicate` 導致無法重試；已送出且畫面無變化卻直接 `done` 報成功；`dry-run` 偽報真實執行完成。 |
| **自動測試／手測證據** | `tests/test_skydive_acceptance.py::test_ac2_in_flight_cmds_tracked_and_cleared_on_ack_and_timeout`、`test_ac2_live_act_and_draw_never_report_ok_on_failure_and_skip_dedupe_cache`、`test_c1_acked_click_with_no_visible_change_refuses_done_and_dry_run_is_preview_only`；既有 `tests/test_settle_race.py`、`tests/test_dry_run_preview_and_stop_reasons.py`。 |
| **待確認項與限制** | `computer.command.results` 的 `ok: true` 僅確認 OS 事件已派發，不代表背景 shell/build 進程的 exit code；`LocalDecider` 對 `step_done` 固定回傳 `0.5`（無法單靠本地 decider 證明畫面已完成）；最佳超時與 settle 等待門檻為 **`待確認 (TBD)`**。 |

---

## 條款 2：重大 UI 狀態變更停止串接與分階段核實

- **具體標準**：
  1. 執行開 app（`open "..."`）、開視窗／選單、系統切換熱鍵（如 `cmd+space` / `cmd+tab`）、切換或選擇輸入欄等重大 UI 狀態變更後，必須**停止同一回合內後續串接輸入**，等待新畫面抵達再決策。
  2. 輸入文字前，須確認目標輸入欄位處於活躍焦點。
  3. 打字後，須核對文字已落入正確欄位，才能按 Enter／Submit 提交。
  4. 焦點不明或命中高風險控件時，保留既有 `SafetyGate` 確認閘門，不得為了減少步驟而跳過確認。

| 項目 | 內容 |
| --- | --- |
| **前置條件** | Live 模式（非 `dry-run`／非 `guide`），具備螢幕幀與 AX 元素表（或模擬 `ax_focus` 回報）。 |
| **步驟** | 1) Turn 1 回覆 `open "Safari"\nclick 400 200\ntype "hi"\npress return\ndone "sent"`。2) Live Drive Turn 1 回覆 `press cmd+space\ntype "Safari"\npress return\ndone "opened"`。3) 對比 `open "Safari"\ndone "opened"`（無後續變更動作）。4) 執行 `focus #1\ndone "ready"`，分別模擬 `ax_focus` 為不符（`AXButton "Delete"`）與相符（`AXTextField "Search"`）。5) 在焦點未知狀態下執行 `press return`。 |
| **可觀察預期** | 1) `open "Safari"` 成功後，同回合的 `click`、`type`、`press return` 與 trailing `done` 全部被跳過，註記 `waiting for fresh frame`，直到 Turn 2 收到新畫面。2) Live Drive 下 `press cmd+space` 成功後，同回合後續 `type`、`press return`、`done` 全部被跳過並等新畫面。3) 無後續動作的 `open "Safari"\ndone "opened"` 可照常完成。4) `ax_focus` 不符時記錄 `Post-action focus check:` 並拒絕 `done`（`_verify_done() == 0.0`）；相符時正常完成。5) 未知焦點下的 `press return` 必須觸發 `confirm.request`，拒絕時不得執行。 |
| **反例／失敗條件** | `open` 或系統切換熱鍵後同回合仍盲送 `click`/`type`/`press return`；跳過後續動作後仍執行 trailing `done`；`ax_focus` 與目標不符仍判 `done`；未知焦點下的 `press return` 繞過確認直接送出。 |
| **自動測試／手測證據** | `tests/test_skydive_acceptance.py::test_ac1_live_open_skips_same_turn_mutating_actions_and_premature_done`、`test_ac1_live_open_then_done_without_followup_action_still_finishes`、`test_c2_live_drive_symbolic_hotkey_stops_same_turn_chaining_until_fresh_frame`、`test_ac3_focus_mismatch_refuses_done_while_matching_focus_passes`、`test_ac3_unknown_focus_return_still_requires_confirmation`；既有 `tests/test_gate_focus_holds.py`、`tests/test_background_open_note.py`。 |
| **待確認項與限制** | 為保留既有安全／回歸契約（`tests/test_gate_focus_holds.py:226-232`），對明確 `AXSearchField` 執行 `type #3 "Jev"\npress return` 仍允許同回合執行；「打字後確認像素文字在正確欄位再 Enter」在缺乏獨立 OCR/VLM 回讀前，由系統提示規範與模型視覺觀察承擔；重大狀態變更後的實際動畫穩定等待時間為 **`待確認 (TBD)`**。 |

---

## 條款 3：單獨高解析 `inspect`、座標空間切換與誠實不確定性

- **具體標準**：
  1. 畫面文字或細節看不清時，單獨請求高解析 `inspect` 檢視目標區域。
  2. 操作時使用對應的完整畫面座標（`inspect` ROI 附帶明確 `(left, top, right, bottom)` 邊界，螢幕動作座標維持完整截圖空間）。
  3. 返回普通畫面回合後，重新使用普通畫面座標，不殘留上一回合的 zoom 區域。
  4. 若高解析（或僅有放大後備圖）仍看不清楚，必須明確承認不確定（以 `say "..."` 說明），**絕不猜測**不可見細節。

| 項目 | 內容 |
| --- | --- |
| **前置條件** | 具備高解析度原始截圖（如 Retina `2560x1600` 降採樣至 `1280x800`）與／或遠端 client 回傳 `observed.inspect` PNG/JPEG payload，或僅有縮圖 fallback。 |
| **步驟** | 1) 對含 1px 高頻條紋的縮圖呼叫 `Capturer.grab_region()`。2) 對 `_decode_inspect_crop()` 傳入合法 PNG 與損壞/過大/空 payload。3) 透過 `SessionBrain` + `WireSink` 執行 3 回合：Turn 1 單獨 `inspect 10 20 80 60`（mock client 回傳 `observed.inspect` 高解析 PNG）；Turn 2 在完整畫面座標執行 `click 50 50`；Turn 3 確認已無殘留 zoom 圖。4) 在無原生高解析來源下觸發 `inspect 10 10 40 40` fallback，再以 `say` 回覆。 |
| **可觀察預期** | 1) 原生裁切標記 `inspect_source="high_res"`，像素對比度顯著高於降採樣截圖裁切。2) 合法 payload 成功解碼並保留 `label="inspect (10, 20, 90, 80)"`；非 base64、垃圾位元組、缺欄位均回 `None` 拒絕。3) Turn 2 收到 `[完整截圖, 高解析裁切]` 且 context 明確提示 `High-resolution region capture attached` 與 `Use image 1 for screen coordinates`；Turn 3 恢復僅附帶普通截圖（無殘留 zoom）。4) fallback 僅為放大圖時，context 明確警告 `upscaled from the downscaled screenshot` 與 `state uncertainty with say instead of guessing`；`SYSTEM_PROMPT` 保留不確定與防注入條款。 |
| **反例／失敗條件** | 聲稱高解析但實際只放大已模糊的縮圖且無警告；損壞或畸形 `observed.inspect` 未被過濾導致崩潰；Turn 3 仍殘留舊 `inspect` 附件或套錯座標範圍；細節不可見時模型仍硬猜內容或數值。 |
| **自動測試／手測證據** | Python：`tests/test_skydive_acceptance.py::test_ac6_capturer_grab_region_uses_native_pixels_not_downscaled_blur`、`test_ac6_remote_inspect_accepts_valid_high_res_crop_and_rejects_corrupt`、`test_c3_remote_high_res_inspect_replaces_crop_and_returns_to_normal_coords`、`test_ac6_upscaled_inspect_warns_uncertainty_and_prompt_keeps_safety_rules`、`test_protocol_schema_accepts_all_six_nack_scopes_and_swift_high_res_inspect_result`；Swift：`app/Tests/FreefallClientTests/SkydiveClientGapTests.swift`（`inspectPlanComputesRetinaNativeSizeAndRejectsInvalidOrCrossDisplay`、`captureInspectRegionPreservesContrastRedactsPasswordsAndRespectsHolds`、`captureInspectRegionMasksOutsideWindowInPrivateMode`、`sessionInspectAttachesCropFallsBackOnNilAndTimeoutAndCancelsOnNack`）；既有 `tests/test_inspect_context.py`、`tests/test_inspect_never_aborts.py`。 |
| **待確認項與限制** | Swift client 已實作原生 ROI 裁切、密碼欄遮罩、Private 模式視窗遮罩、超時後備與 `observed.inspect` 上傳，但離線測試使用合成 `CVPixelBuffer` 與 mock `snapshot`；實機 `SCScreenshotManager` 在 Retina 螢幕上的清晰度與延遲仍為 **`待確認 (TBD)`**（見文末手測清單）。Freefall 的 `inspect` 採用「完整畫面＋附帶裁切圖」雙圖模式（動作座標始終使用完整畫面空間），非整體畫幅動態切換解像度；高解析尺寸上限（目前 4 MB / 4096 px）是否需調整為 **`待確認 (TBD)`**。 |

---

## 條款 4：分範圍 NACK 與部分執行恢復

- **具體標準**：
  1. `pointer` NACK 中斷 `click`／`drag` 等指標操作及滑鼠 hold。
  2. `keyboard` 或 `all` NACK 中斷鍵盤與滑鼠命令。
  3. 中斷發生時可能已有**部分動作完成**：保留已完成動作紀錄於中斷恢復上下文（`_last_interrupted`），並釋放衝突 holds。
  4. 收到 NACK 後須設定 `fresh_after`（強制先觀察當前畫面再重新判斷／重試），並失效舊 Live refs。
  5. 若 `pointer` NACK 發生時僅有**未受影響的非指標命令**正在執行（無 `cmd_ids` 命中、無指標命令 in-flight、未持有滑鼠按鍵），該非指標命令可繼續執行，並附帶重看畫面的回饋。

| 項目 | 內容 |
| --- | --- |
| **前置條件** | Session 處於活動狀態，可注入 `in_flight_cmds`、`pending`、`held`、已完成步驟 `confirmed` 及 `live_stop` mock。 |
| **步驟** | 1) 分別發送 `scope="user-input" | "keyboard" | "escape" | "permission" | "all"` 的 `computer.input.nack`（帶 `cmd_ids` 與 `released`）。2) 模擬已完成 `click 10 20`、正有 `drag` in-flight 且持有 `"mouse"`，再發送 `scope="pointer"` NACK。3) 模擬僅有 `type` 命令 in-flight、持有 `"shift"`（無 `"mouse"`）、`cmd_ids=[]`，再發送 `scope="pointer"` NACK。4) 在 Live 狀態下於顯示器切換、`barge_in` 與 `spoken_stop` 後解析舊 `@tN` ref。 |
| **可觀察預期** | 1) 列於 `cmd_ids` 的 `pending` 均以 `{"ok": False, "error": "nack:<scope>"}` 結束；`held` 與 `in_flight_cmds` 清空；`fresh_after` 已更新；`escape` / `permission` / `all` 會呼叫 `live_stop()`，`user-input` / `keyboard` 保留 Live 連線。2) `pointer` NACK 停止衝突的 `drag`、清除 `"mouse"` hold、於 `_last_interrupted` 保留已完成的 `click 10 20`、設定 `fresh_after` 且保留 Live。3) 僅有未受影響的 `type` 時不停止任務、保留 `"shift"` hold、失效 Live refs、更新 `fresh_after` 並向 `planning.feedback` 寫入重看畫面提示。4) 顯示器切換、`barge_in`、`spoken_stop` 均使舊 `@tN` ref 失效或清空。 |
| **反例／失敗條件** | NACK 後衝突命令仍停在 `pending` 或 `in_flight_cmds`；衝突 hold 未釋放；未設定 `fresh_after` 直接盲重試；已完成步驟在中斷記錄中被清空；`pointer` NACK 誤殺完全無關且無滑鼠 hold 的非指標命令；`all` / `escape` / `permission` 未停止 Live。 |
| **自動測試／手測證據** | Python：`tests/test_skydive_acceptance.py::test_ac4_scoped_nack_resolves_pending_clears_holds_and_handles_live`、`test_c4_pointer_nack_interrupts_drag_preserves_completed_and_releases_mouse_hold`、`test_c4_pointer_nack_keeps_unaffected_non_pointer_command_running`、`test_ac4_live_refs_invalidated_on_barge_in_stop_and_screen_geometry_change`、`test_protocol_schema_accepts_all_six_nack_scopes_and_swift_high_res_inspect_result`；Swift：`app/Tests/FreefallClientTests/SkydiveClientGapTests.swift`（`nackScopeMappingMatchesObservedInputKind`、`mouseInputEmitsPointerNackAndDropsPointerCommand`、`keyboardAndAllAndEscapeNacksStopWorkAndEmitExactScopes`、`pointerNackPreservesUnaffectedNonPointerCommandAndDropsOnlyQueuedPointer`、`executorReleaseMouseOnlyLeavesHeldKeysIntact`）、`app/Tests/FreefallCoreTests/ProtocolTests.swift`、`app/Tests/FreefallCoreTests/ProtocolSpecTests.swift`；既有 `tests/test_frame_hold_recovery.py`、`tests/test_stop_before_send.py`。 |
| **待確認項與限制** | `protocol/freefall-protocol.v1.json`、Swift `NackScope` 與 Rust `clients/protocol/src/lib.rs` 均已同步全部 6 個 scope（`user-input \| pointer \| keyboard \| all \| escape \| permission`）；Swift client 已按觀察到的輸入事件送出 `.pointer` / `.keyboard` 並在非指標命令單獨執行且無滑鼠 hold 時保留該命令繼續。**未測限制**：本機未安裝 `cargo`，Rust crate 尚未編譯或執行 `cargo test`；真實 OS 層部分輸入事件無法回滾，僅能保留已完成進度紀錄並釋放 hold 後重新觀察。 |

---

## 條款 5：跨回合 Holds 持續性與 Symbolic Hotkey 獨立發送

- **具體標準**：
  1. holds（已按住的鍵與滑鼠按鍵）會**跨回覆及跨畫面持續**，並在每回合上下文中清楚顯示。
  2. **禁止**在按鍵已被 hold 時再次 tap 該鍵（`press` 包含已 held 鍵，含左右手修飾鍵正規化），或滑鼠按鍵已被 hold 時再次 `click`／`double`／`drag` 該按鍵；必須先 `release`。
  3. shortcut（`press cmd+c` 等）與 `drag` 結束時應釋放按鍵／滑鼠，除非下一步確需保持。
  4. symbolic／系統熱鍵（如 `cmd+space`、`cmd+tab` 等）必須先釋放所有 holds，再獨立送出。

| 項目 | 內容 |
| --- | --- |
| **前置條件** | 可透過 `plan_events()` 直接驗證事件序列，並可透過 `Brain` 執行多回合操作與 Live Drive 測試。 |
| **步驟** | 1) 在 `HeldState` 持有 `shift` 時呼叫 `plan_events()` 執行 `press shift` / `press shift+a`；持有 `left` 時執行 `click` / `double` / `drag` 與 `right` click；並檢查 `press cmd+c` 與 `drag` 後的 `HeldState` 與 up 事件。2) 多回合 `Brain.run()`：`hold shift` -> 檢查 Turn 2 context 含 `Held modifiers: shift` -> 嘗試 `press shift` -> Turn 3 `release shift` 後 `press shift`。3) Live Drive：`hold shift\npress cmd+tab`，次輪 `release shift\npress cmd+tab`。4) `move 10 10\nhold mouse\nclick 20 20`，次輪 `release mouse\nclick 20 20`。 |
| **可觀察預期** | 1) `plan_events()` 對重複按壓已 held 鍵／同按鈕 `click`/`double`/`drag` 拋出 `ValueError`；不同滑鼠鍵（如 held `left` 下 `click right`）仍允許；`release` 後正常通過；`press cmd+c` 與 `drag` 結尾發出 `key_up` / `mouse_up`，`HeldState` 清空。2) `hold shift` 跨回合保留於 `Held modifiers: shift`；`press shift` 被軟拒絕並提示先 release；`release shift` 後可正常 `press shift`。3) 帶 hold 的 `press cmd+tab` 被拒絕（提示先 release 並獨立發送）；`release shift` 後 `press cmd+tab` 獨立送出。4) held `mouse` 時 `click 20 20` 被拒絕；`release mouse` 後可正常 `click 20 20`。 |
| **反例／失敗條件** | holds 在回合切換時無故遺失；已 held 鍵或按鈕仍可被直接 tap/click/drag 而無須 release；shortcut 或 drag 結束後遺留未釋放按鍵；帶 hold 狀態下仍發出系統 symbolic hotkey；`hold` 的冪等保護（`test_act.py` / `test_mouse_hold.py`）或 Background 模式拒絕優先序（`test_windows_input.py:312`）被破壞。 |
| **自動測試／手測證據** | `tests/test_skydive_acceptance.py::test_c5_plan_events_holds_conflicts_and_auto_release_for_shortcut_and_drag`、`test_c5_brain_holds_persist_refuse_held_tap_click_and_symbolic_hotkey_until_released`；既有 `tests/test_act.py`、`tests/test_mouse_hold.py`、`tests/test_hold_bypass_probes.py`、`tests/test_let_go_where_pressed.py`、`tests/test_windows_input.py`。 |
| **待確認項與限制** | `hold` 保持既有冪等契約（重覆 `hold` 同一鍵或滑鼠鍵回傳 `[]`），不會誤拒；在真實 macOS 不同鍵盤佈局與跨 app 焦點下，系統熱鍵觸發與釋放時序仍須實機手測確認。 |

---

## 條款 6：多顯示器歸屬、縮圖陳舊性與絕對座標一致性

- **具體標準**：
  1. 多顯示器環境下，必須清楚分辨**主畫面（截圖）所屬顯示器**與**游標所在顯示器**。
  2. 顯示器縮圖可能陳舊；若進行 `peek` 切換預覽，必須等新畫面抵達後再操作（**缺口標註**：見下表限制欄）。
  3. 絕對座標必須依據當前畫面的像素空間計算，**嚴禁**將其他顯示器或舊畫面（尺寸／顯示器／擷取區域已變）的座標直接套用於操作。

| 項目 | 內容 |
| --- | --- |
| **前置條件** | 配置雙顯示器幾何資訊（例如 display 1 位於 `[0, 0]`、display 2 位於 `[-1920, 0]`），並提供具 `display`、`region`、`width`、`height`、`client_ts` 與 `captured` 的畫面幀。 |
| **步驟** | 1) 以 `Mapping.for_frame()` 與 `pointer_in_frame()` 測試跨顯示器點位映射與反算。2) 傳入負時間戳或 `captured > client_ts` 的 `media.frame.meta` 並更新 `display`。3) 在 `1.5s` 時間窗內改變畫面 `display`、`size` 或 `region`，呼叫 `stale()`。4) 在 `build_context()` 傳入 `cursor_px=None, cursor_display=2`（frame 屬 display 1）；於雙顯示器 `Session` 設定 `request_pointer` 落在 display 2 而截圖屬 display 1，檢查 `s.brain(planning=True).hints`。 |
| **可觀察預期** | 1) 落於另一顯示器的點位經 `to_shot()` 與 `pointer_in_frame()` 均回 `None`；同顯示器點位可正確往復換算。2) 不合法的 `captured`（負數或晚於 `client_ts`）被忽略；`display` 正確寫入 `s.display` 與 context。3) `display`／`size`／`region` 任一結構不符時，即使仍在 `1.5s` 視窗內，`stale()` 亦立刻回 `True` 拒絕。4) `build_context()` 與 `Session.brain().hints` 明確區分 `screenshot is from display 1` 與 `cursor is on display 2`，並指示只使用當前畫面像素座標。 |
| **反例／失敗條件** | 跨顯示器游標座標被誤當當前畫面座標使用；結構不符（切換顯示器／縮放／移動擷取框）因未逾 `1.5s` 而放行；負或未來時間戳污染 `_settle` 判斷；模型 context 未標示主畫面與游標所在顯示器不同。 |
| **自動測試／手測證據** | Python：`tests/test_skydive_acceptance.py::test_ac1_stale_rejects_structural_mismatch_within_1_5s_window`、`test_ac5_multi_display_mapping_and_pointer_in_frame`、`test_ac5_frame_meta_display_and_negative_timestamp_and_context`、`test_c6_multi_display_distinguishes_frame_display_and_cursor_display`；Swift：`app/Tests/FreefallClientTests/SkydiveClientGapTests.swift::frameHistoryRejectsStructuralMismatchWithinTimeWindow`；既有 `tests/test_coordinates.py`、`tests/test_windows_display.py`、`tests/test_frame_receive.py`。 |
| **待確認項與限制** | Swift `FrameHistory` 已在 `staleMs` 視窗內立即拒絕 `display`／`size`／`region` 結構不符的舊命令。**未實作缺口**：Freefall 目前一次只擷取單一顯示器，尚未提供多顯示器縮圖列與 `peek` 操作介面，因此「縮圖陳舊、`peek` 後等新畫面」尚無對應 UI 與自動化端對端測試；多螢幕不同 DPI／縮放比例下的實機點擊誤差與 `1.5s` stale 判斷門檻均標記為 **`待確認 (TBD)`**（見文末具體手測步驟）。 |

---

## 待確認（TBD）與實機／多顯示器具體手測清單

> 以下項目因涉及真實硬體顯示器、macOS `ScreenCaptureKit`／`CGEventTap` 權限、未安裝的工具鏈（`cargo`）或尚未實裝的縮圖列／`peek` UI，**不假稱已由離線測試通過**；須於具備對應環境時依下列步驟手測確認。

### 1. 多顯示器（Retina 2x + 外接 1x）歸屬與絕對座標精度（TBD）
- **前置條件**：Mac 同時連接內建 Retina（2x）與外接螢幕（1x，設負座標或右側延伸），Freefall 已取得 Screen Recording 與 Accessibility 權限，於非敏感測試視窗（如空白 TextEdit / 測試 HTML 頁）開啟目標按鈕。
- **步驟**：1) 將滑鼠移至外接螢幕並啟動擷取內建 Retina 的任務。2) 檢視送給模型的 context 是否同時區分主截圖 `display` 與游標所在 `display`。3) 在兩個螢幕上各執行一次中心點擊測試按鈕。4) 在執行中途將目標視窗拖移到另一螢幕。
- **預期**：步驟 2 明確顯示主畫面與游標分屬不同顯示器且禁止混用座標；步驟 3 兩次點擊均落於按鈕幾何範圍內；步驟 4 舊座標命令立即因 `display`／`region` 變更回傳 `stale_target` 而非誤點舊位置。

### 2. 多顯示器縮圖列與 `peek` 後等待新畫面（尚未實作 UI 缺口 / TBD）
- **狀態**：Freefall 目前一次只擷取單一顯示器，**無縮圖列與 `peek` 介面**；下列為未來實裝後的驗收步驟。
- **前置條件**：支援多顯示器縮圖列與 `peek` 指令的 client。
- **步驟**：1) 在副螢幕改變內容使縮圖陳舊。2) 發出 `peek` 切至副螢幕。3) 在新畫面抵達前嘗試送出點擊。
- **預期**：系統在 `peek` 後維持等待直至收到副螢幕的新幀（含有效 `display` 與 `captured` 時間），新畫面抵達前不得套用舊縮圖座標操作。

### 3. 實機 ScreenCaptureKit 原生 Retina `inspect` 與密碼欄遮罩（TBD）
- **前置條件**：已開啟 Screen Recording 與 Accessibility 權限；準備含極小字體標籤的測試視窗與含測試密碼框（`AXSecureTextField`）的本地頁面。
- **步驟**：1) 對極小字體區域單獨觸發 `inspect X Y W H`，檢視 client 回傳的 `observed.inspect` 寬高與文字清晰度。2) 在 `inspect` 範圍覆蓋密碼框時再次觸發。3) 暫時撤銷 Accessibility 或讓焦點元素回報無 bounds，再次觸發。4) 下一回合回歸普通畫面執行操作。
- **預期**：步驟 1 回傳高於降採樣截圖的原解析度 JPEG（`inspect_source=high_res`）；步驟 2 密碼框區域被塗黑；步驟 3 `captureInspectRegion` 回 `nil` 且不洩漏像素（後備僅附帶模糊警告）；步驟 4 Turn 3 無殘留 zoom 附件並回到普通畫面座標。

### 4. 實機 Drive 模式分範圍 NACK、部分執行與系統熱鍵時序（TBD）
- **前置條件**：於隔離測試視窗開啟 Drive 模式（已安裝 Input Monitoring 權限）。
- **步驟**：1) 在 `drag` 進行中大幅移動實體滑鼠或點擊。2) 在鍵盤輸入任務中按實體鍵盤。3) 在只執行非指標輸入（如 `type` 且無滑鼠 hold）期間輕觸滑鼠。4) 連按兩下 `Esc`。5) 觀察 `hold shift` 期間模型嘗試 `press cmd+tab` 是否先釋放 hold 再獨立送出。
- **預期**：步驟 1 送出 `scope=pointer`、釋放滑鼠並中斷 drag，保留已完成步驟；步驟 2 送出 `scope=keyboard` 停止鍵鼠並保留 Live；步驟 3 若無指標命令排隊則不誤殺純 `type`；步驟 4 送出 `scope=escape` 並停止 Live；步驟 5 必須先 release 並於系統熱鍵後等新畫面。

### 5. 工具鏈與未提供閾值限制
- **Rust `clients/protocol` 未測**：本機無 `cargo`，僅完成 `clients/protocol/src/lib.rs` 中 `NackScope` enum 的原始碼同步；須於裝有 Rust 工具鏈的環境執行 `cargo test --locked --manifest-path clients/Cargo.toml -p freefall-protocol --test spec` 與 `-p freefall-client-core --test spec`。
- **其他保留限制**：
  1. 背景命令真實 exit code 與 OS 事件派發結果（`ok: true`）之間仍有落差；`LocalDecider` 對 `step_done` 固定回 `0.5`。
  2. 真實 LLM 在複雜粵語／中英混說、長動畫延遲下的穩定度未以遠端模型實測。
  3. 精確數值門檻（timeout、settle 等待、fps、stale 時間窗 `1.5s`、高解析尺寸上限 `4 MB / 4096 px`）均標記為 **`待確認 (TBD)`**。
