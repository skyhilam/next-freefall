"""Offline regressions for Cantonese Live resolution, close-button safety gating,
OpenAI Realtime Cantonese STT config, delegation guidance, and zero-leak voice diagnostics.
"""

from __future__ import annotations

import asyncio
import json
from io import BytesIO
from types import SimpleNamespace

import pytest
from PIL import Image

from freefall.audio.stt import CANTONESE_STT_PROMPT
from freefall.commands import parse_line
from freefall.config import Config
from freefall.decide.local import LocalDecider
from freefall.elements import parse_table
from freefall.live import Resolver, match_ax
from freefall.live.agent import LIVE_PROMPT, LiveAgent, live_prompt
from freefall.live.fake import FakeLiveBackend
from freefall.live.openai import OpenAIRealtimeBackend
from freefall.safety.gate import CLOSE_TARGET_PREFIX, SafetyGate, is_close_target
from freefall.server.diagnostics import record_run_diagnostic
from freefall.server.session import Session
from freefall.types import Frame


def _jpeg(w: int = 1280, h: int = 800) -> bytes:
    buf = BytesIO()
    Image.new("RGB", (w, h), "white").save(buf, "JPEG")
    return buf.getvalue()


def _frame(w: int = 1280, h: int = 800) -> Frame:
    return Frame(_jpeg(w, h), w, h, 1.0, seq=1)


MAC_WINDOW_BUTTONS = [
    {"role": "AXButton", "subrole": "AXCloseButton", "label": "close button", "x": 14, "y": 14, "w": 14, "h": 14},
    {"role": "AXButton", "subrole": "AXMinimizeButton", "label": "minimize button", "x": 34, "y": 14, "w": 14, "h": 14},
    {"role": "AXButton", "subrole": "AXFullScreenButton", "label": "full screen button", "x": 54, "y": 14, "w": 14, "h": 14},
    {"role": "AXButton", "title": "Submit", "x": 900, "y": 600, "w": 80, "h": 28},
    {"role": "AXButton", "title": "回覆", "x": 760, "y": 600, "w": 80, "h": 28},
    {"role": "AXTextField", "placeholder": "搜尋訊息", "x": 200, "y": 120, "w": 240, "h": 28},
    {"role": "AXButton", "title": "取消", "x": 660, "y": 600, "w": 80, "h": 28},
]


def test_match_ax_cantonese_and_never_falls_back_to_close_button():
    # Mixed CJK + English role must NOT drop CJK and pick top-left AXCloseButton.
    assert match_ax("回覆 button", MAC_WINDOW_BUTTONS)[0]["title"] == "回覆"
    assert match_ax("回覆按鈕", MAC_WINDOW_BUTTONS)[0]["title"] == "回覆"
    assert match_ax("幫我撳回覆掣", MAC_WINDOW_BUTTONS)[0]["title"] == "回覆"
    assert match_ax("搜尋框", MAC_WINDOW_BUTTONS)[0]["placeholder"] == "搜尋訊息"
    assert match_ax("唔存在 button", MAC_WINDOW_BUTTONS) is None
    assert match_ax("button", MAC_WINDOW_BUTTONS) is None
    # Explicit close target still resolves when the user truly asks to close.
    assert match_ax("close button", MAC_WINDOW_BUTTONS)[0]["subrole"] == "AXCloseButton"
    assert match_ax("關閉按鈕", MAC_WINDOW_BUTTONS)[0]["subrole"] == "AXCloseButton"


def test_elements_parse_table_preserves_subrole():
    table = parse_table(
        {
            "table": "t1",
            "frame_seq": 1,
            "frame": [1280, 800],
            "elements": [
                {"n": 1, "role": "AXButton", "subrole": "AXCloseButton", "label": "close button", "x": 14, "y": 14, "w": 14, "h": 14}
            ],
        }
    )
    assert table.get(1)["subrole"] == "AXCloseButton"


def test_safety_gate_protects_close_and_quit_even_when_confirmations_off():
    gate = SafetyGate(LocalDecider(), live=True, confirmations=False)

    async def run():
        close_el = {"role": "AXButton", "subrole": "AXCloseButton", "label": "close button", "x": 14, "y": 14, "w": 14, "h": 14}
        close_win = {"role": "AXButton", "title": "Close Window", "x": 100, "y": 40, "w": 90, "h": 24}
        quit_item = {"role": "AXMenuItem", "title": "Quit TextEdit", "x": 100, "y": 80, "w": 120, "h": 22}
        close_cjk = {"role": "AXButton", "title": "關閉按鈕", "x": 14, "y": 14, "w": 14, "h": 14}
        dialog_close = {"role": "AXButton", "title": "Close", "dialog": "Info panel", "x": 200, "y": 200, "w": 80, "h": 24}
        dialog_close_cjk = {"role": "AXButton", "title": "關閉", "dialog": "提示視窗", "x": 200, "y": 200, "w": 80, "h": 24}

        for el in (close_el, close_win, quit_item, close_cjk):
            assert is_close_target(el)
            cmd = parse_line("click 14 14", width=1280, height=800)
            v = await gate.assess(cmd, _frame(), targets=[el])
            assert v.action == "confirm"
            assert v.reason.startswith(CLOSE_TARGET_PREFIX)
            final = gate.ordered_verdict(cmd, v)
            assert final.action == "confirm", f"expected confirm kept for {el}"

        # Element command with confirmations=False also stays protected.
        el_cmd = parse_line("press #1", elements=parse_table({
            "table": "t1", "frame_seq": 1, "frame": [1280, 800],
            "elements": [{"n": 1, **close_el}],
        }))
        v_el = await gate.assess(el_cmd, _frame())
        assert gate.ordered_verdict(el_cmd, v_el).action == "confirm"

        # Dialog "Close" / "關閉" keeps BACKS_OUT behavior (not treated as window close).
        assert not is_close_target(dialog_close)
        assert not is_close_target(dialog_close_cjk)

    asyncio.run(run())


def test_live_agent_whole_screen_passes_resolved_close_element_to_safety_gate():
    async def run():
        cfg = Config(provider="fake:ok", decider="local", confirmations=False)
        s = Session(cfg)
        s.modes = {"dry-run", "drive"}
        s.mode = "drive"
        s.consent = True
        s.confirmations = False
        s.ring.push(_frame(), seq=1)
        # Whole-screen mode has no target_app element table on session.brain().
        assert s.target_app is None

        async def fake_ax():
            return list(MAC_WINDOW_BUTTONS)

        resolver = Resolver(fake_ax, None, s.ring.newest, chooser=None, elements=None, ring=s.ring)
        backend = FakeLiveBackend()
        backend.name = "stub-live:test"
        agent = LiveAgent(s, backend, resolver, LocalDecider())
        s.live = agent

        denied_confirm = []

        async def fake_request(key, kind, timeout, **kw):
            denied_confirm.append((kind, kw.get("summary", "")))
            return False

        s.request = fake_request
        res = await agent.tool_act(['click @"close button"'])
        assert not res["ok"]
        assert any(kind == "confirm.request" for kind, _ in denied_confirm), (res, denied_confirm)
        assert "closes window, tab or app" in res["error"].lower() or "not confirmed" in res["error"].lower()

    asyncio.run(run())


def test_live_agent_repeated_miss_suggests_delegation():
    async def run():
        cfg = Config(provider="fake:ok", decider="local")
        s = Session(cfg)
        s.ring.push(_frame(), seq=1)

        async def fake_ax():
            return list(MAC_WINDOW_BUTTONS)

        resolver = Resolver(fake_ax, None, s.ring.newest, chooser=None, elements=None, ring=s.ring)
        agent = LiveAgent(s, FakeLiveBackend(), resolver, LocalDecider())

        r1 = await agent.tool_act(['click @"唔存在 button"'])
        assert not r1["ok"]
        assert "task(op='delegate'" not in r1["error"]

        r2 = await agent.tool_act(['click @"另一個唔存在"'])
        assert not r2["ok"]
        assert "task(op='delegate'" in r2["error"]

    asyncio.run(run())


def test_openai_realtime_and_config_cantonese_defaults():
    cfg = Config()
    assert cfg.live_silence_ms == 450
    backend = OpenAIRealtimeBackend(api_key="test-key", language="yue")
    assert backend.silence_ms == 700
    upd = backend.session_update(LIVE_PROMPT, [])
    tx = upd["session"]["audio"]["input"]["transcription"]
    assert tx["language"] == "zh"
    assert tx["prompt"] == CANTONESE_STT_PROMPT

    yue_prompt = live_prompt("yue")
    assert "task(op=\"delegate\"" in yue_prompt
    assert "Never close" in yue_prompt
    assert "even mid-sentence" not in LIVE_PROMPT


def test_voice_and_live_diagnostics_are_zero_leak(tmp_path, monkeypatch):
    diag = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag))
    monkeypatch.delenv("FREEFALL_DIAGNOSTICS", raising=False)

    async def run():
        secret_text = "PRIVATE-TRANSCRIPT-SHOULD-NEVER-LEAK-9876"
        cfg = Config(provider="fake:ok", decider="local", stt="fake:")
        s = Session(cfg)
        emitted = []

        async def fake_emit(kind, **kw):
            emitted.append((kind, kw))

        s.emit = fake_emit
        await s.listen(b"", transcript=f"[BLANK_AUDIO] ")
        assert any(k == "error" and kw.get("code") == "audio" for k, kw in emitted)

        # Even if a caller passes an unexpected transcript field, diagnostics strips it.
        record_run_diagnostic(
            {
                "mode": "live",
                "provider": "gemini-live:gemini-live-1",
                "status": "live_error",
                "outcome_class": "error",
                "audio_s": 12.3456,
                "speech_detected": True,
                "error_code": "disconnected: secret",
                "transcript": secret_text,
                "steps": [{"verb": "act", "ok": False, "error_code": "denied: secret"}],
            }
        )
        raw = diag.read_text(encoding="utf-8")
        assert secret_text not in raw
        rows = [json.loads(line) for line in raw.splitlines() if line.strip()]
        assert rows[0]["mode"] == "ptt"
        assert rows[0]["status"] == "no_speech"
        assert rows[0]["error_code"] == "no_speech"
        assert rows[1]["mode"] == "live"
        assert rows[1]["audio_s"] == 12.346
        assert rows[1]["error_code"] == "disconnected"
        assert rows[1]["steps"] == [{"verb": "act", "ok": False, "error_code": "denied"}]

    asyncio.run(run())
