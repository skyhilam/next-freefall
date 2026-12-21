"""Offline regressions for multi-dimensional voice understanding:
scene/dialogue STT biasing, incomplete & vague-destructive clarification,
multimodal visual decider fusion, voice confirmation decline, Live pre-act
incomplete-utterance guarding, and zero-leak diagnostics.
"""

from __future__ import annotations

import asyncio
import json
from io import BytesIO
from types import SimpleNamespace
from unittest.mock import AsyncMock

from PIL import Image

from freefall.audio.stt import CANTONESE_STT_PROMPT, GeminiTranscription, OpenAITranscription
from freefall.audio.understanding import (
    DialogueContext,
    SceneContext,
    VoiceSignal,
    build_stt_context_prompt,
    understand_voice_utterance,
)
from freefall.audio.voice import VoicePipeline
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.config import Config
from freefall.decide.base import Answer
from freefall.live.agent import LiveAgent, LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.live.openai import OpenAIRealtimeBackend
from freefall.server.session import Session
from freefall.types import Frame


def _frame() -> Frame:
    buf = BytesIO()
    Image.new("RGB", (1280, 800), "white").save(buf, "JPEG")
    return Frame(buf.getvalue(), 1280, 800, 1.0, seq=1)


class _SpyDecider:
    def __init__(self, probs: dict[str, float]):
        self.name = "spy-visual"
        self.probs = probs
        self.calls: list[dict] = []

    async def decide(self, questions, *, text="", images=(), state=None):
        self.calls.append({"questions": [q.name for q in questions], "text": text, "images": list(images), "state": state})
        return [Answer(q.name, q.kind, probability=self.probs.get(q.name, 0.5), backend=self.name) for q in questions]


def test_stt_context_hint_is_backward_compatible_and_filters_secrets():
    scene = SceneContext(
        frontmost_app="Terminal",
        target_app="",
        ax_focus={"role": "AXTextField", "title": "password 123456"},
    )
    dialogue = DialogueContext(
        active_task="Check AGY status in Git repo",
        recent_history=("Open TextEdit",),
    )
    hint = build_stt_context_prompt("yue", scene, dialogue)
    assert "Terminal" in hint
    assert "AGY" in hint
    assert "Git" in hint
    assert "TextEdit" in hint
    assert "password" not in hint.lower()
    assert "123456" not in hint
    assert len(hint) <= 120

    # Empty context_hint preserves original STT form & prompt byte-for-byte.
    plain_oai = OpenAITranscription("gpt-4o-mini-transcribe", "k", "https://api.openai.com/v1", language="yue")
    assert plain_oai.form()["prompt"] == CANTONESE_STT_PROMPT
    biased_oai = OpenAITranscription(
        "gpt-4o-mini-transcribe", "k", "https://api.openai.com/v1", language="yue", context_hint=hint
    )
    assert CANTONESE_STT_PROMPT in biased_oai.form()["prompt"]
    assert "Terminal" in biased_oai.form()["prompt"]

    plain_gem = GeminiTranscription("gemini-3.5-flash-lite", "k", "https://example.invalid", language="yue")
    biased_gem = GeminiTranscription(
        "gemini-3.5-flash-lite", "k", "https://example.invalid", language="yue", context_hint=hint
    )
    assert "On-screen context terms" not in plain_gem.prompt
    assert "On-screen context terms" in biased_gem.prompt and "Terminal" in biased_gem.prompt

    rt = OpenAIRealtimeBackend(api_key="k", language="yue", context_hint=hint)
    tx_prompt = rt.session_update("sys", [])["session"]["audio"]["input"]["transcription"]["prompt"]
    assert "Terminal" in tx_prompt


def test_incomplete_cantonese_utterance_clarifies_with_scene_app():
    async def run():
        sig = VoiceSignal("幫我開", "幫我開", audio_s=0.9, peak_dbfs=-22.0, language="yue")
        scene = SceneContext(frontmost_app="TextEdit", has_frame=True)
        d = await understand_voice_utterance(sig, scene, DialogueContext(), frame=_frame())
        assert d.action == "clarify"
        assert d.reason_code == "incomplete_utterance"
        assert "TextEdit" in d.clarify_question
        assert "幫我開" in d.clarify_question

        # PTT allows complete 1-word pointer/instant commands ('click', 'search'), while still blocking fillers & bare verbs.
        for complete_ptt in ("click", "search"):
            dc = await understand_voice_utterance(
                VoiceSignal(complete_ptt, complete_ptt, source="ptt", language="en"),
                SceneContext(frontmost_app="Chrome", pointer_px=(200, 300), has_frame=True),
                DialogueContext(),
                frame=_frame(),
            )
            assert dc.action == "execute", (complete_ptt, dc)
        for bad_ptt in ("open the", "喂"):
            db = await understand_voice_utterance(
                VoiceSignal(bad_ptt, bad_ptt, source="ptt", language="yue"),
                scene,
                DialogueContext(),
                frame=_frame(),
            )
            assert db.action == "clarify" and db.reason_code == "incomplete_utterance", (bad_ptt, db)

    asyncio.run(run())


def test_vague_destructive_voice_fails_closed_without_visual_confidence():
    async def run():
        scene = SceneContext(frontmost_app="Chrome", has_frame=True)
        sig = VoiceSignal("關咗佢", "關咗佢", audio_s=1.0, language="yue")

        # No decider -> fail closed to clarify.
        d_none = await understand_voice_utterance(sig, scene, DialogueContext(), frame=_frame(), decider=None)
        assert d_none.action == "clarify"
        assert d_none.reason_code == "ambiguous_destructive_voice"
        assert "Chrome" in d_none.clarify_question

        # Low visual confidence / destructive -> still clarify.
        spy_low = _SpyDecider({"voice_actionable_in_scene": 0.4, "voice_destructive_or_close": 0.9})
        d_low = await understand_voice_utterance(sig, scene, DialogueContext(), frame=_frame(), decider=spy_low)
        assert d_low.action == "clarify"
        assert spy_low.calls and len(spy_low.calls[0]["images"]) == 1
        assert spy_low.calls[0]["state"]["frontmost_app"] == "Chrome"

        # Named non-vague command passes directly without vague-destructive block.
        named = VoiceSignal("幫我開 Safari", "幫我開 Safari", audio_s=1.2, language="yue")
        d_named = await understand_voice_utterance(named, scene, DialogueContext(), frame=_frame(), decider=None)
        assert d_named.action == "execute"
        assert "frontmost_app=Chrome" in d_named.planner_context_hint

    asyncio.run(run())


def test_deictic_multimodal_fusion_and_voice_pipeline_frame_support():
    async def run():
        f = _frame()
        scene = SceneContext(frontmost_app="Terminal", pointer_px=(120, 340), has_frame=True)
        sig = VoiceSignal("睇吓呢個", "睇吓呢個", audio_s=1.0, language="yue")
        spy_ambig = _SpyDecider({"voice_actionable_in_scene": 0.3, "voice_destructive_or_close": 0.1})
        d1 = await understand_voice_utterance(sig, scene, DialogueContext(), frame=f, decider=spy_ambig)
        assert d1.action == "clarify"
        assert d1.reason_code == "ambiguous_in_scene"
        assert "visual_decider" in d1.dimensions_used

        spy_clear = _SpyDecider({"voice_actionable_in_scene": 0.9, "voice_destructive_or_close": 0.05})
        d2 = await understand_voice_utterance(sig, scene, DialogueContext(), frame=f, decider=spy_clear)
        assert d2.action == "execute"
        assert "Deictic grounding" in d2.planner_context_hint
        assert "pointer_px=(120, 340)" in d2.planner_context_hint

        # VoicePipeline._addressed forwards _frame as images=[frame] and strips _frame from state.
        vp_spy = _SpyDecider({"addressed_to_agent": 0.92})
        vp = VoicePipeline(stt=SimpleNamespace(name="fake"), decider=vp_spy)
        p, _ = await vp._addressed("幫我睇吓呢個", partial=False, state={"frontmost_app": "Terminal", "_frame": f})
        assert p == 0.92
        assert vp_spy.calls[0]["images"] == [f]
        assert "_frame" not in vp_spy.calls[0]["state"]

    asyncio.run(run())


def test_session_multiturn_voice_clarification_and_confirmation_safety(tmp_path, monkeypatch):
    diag = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag))
    monkeypatch.delenv("FREEFALL_DIAGNOSTICS", raising=False)

    async def run():
        s = Session(Config(provider="fake:ok", decider="local", stt="fake:", stt_language="yue"))
        s.modes = {"dry-run", "drive"}
        s.mode = "drive"
        s.state = {"frontmost_app": "TextEdit"}
        s.ring.push(_frame(), seq=1)
        emitted = []

        async def fake_emit(kind, **kw):
            emitted.append((kind, kw))

        s.emit = fake_emit
        s.publish_tasks = AsyncMock()
        s.start = AsyncMock()

        # Incomplete Cantonese utterance asks for clarification and arms _awaiting_clarification.
        await s.listen(b"", transcript="幫我開")
        s.start.assert_not_awaited()
        assert s._awaiting_clarification is not None
        assert any(k == "say" and "TextEdit" in kw.get("text", "") for k, kw in emitted)

        # Next short voice reply continues cleanly and passes voice context hint.
        await s.listen(b"", transcript="Safari")
        s.start.assert_awaited_once()
        assert s.start.await_args.args[0] == "Safari"
        assert s.start.await_args.kwargs.get("extra_hints")

        # Pending confirmation: voice "ok / yes" must NEVER auto-approve.
        s.start.reset_mock()
        emitted.clear()
        s.confirming.add("c1")
        resolved = []
        s.resolve = lambda key, val: resolved.append((key, val))
        await s.listen(b"", transcript="好啊，繼續")
        s.start.assert_not_awaited()
        assert resolved == []
        assert any(k == "say" and "確認" in kw.get("text", "") for k, kw in emitted)

        # Voice "取消" safely declines pending confirmation.
        await s.listen(b"", transcript="取消")
        assert resolved == [("c1", False)]

        raw = diag.read_text(encoding="utf-8")
        assert "幫我開" not in raw
        rows = [json.loads(line) for line in raw.splitlines() if line.strip()]
        assert any(r.get("voice_decision") == "clarify" and r.get("error_code") == "incomplete_utterance" for r in rows)
        assert any(r.get("voice_decision") == "decline_confirm" for r in rows)

    asyncio.run(run())


def test_live_agent_blocks_incomplete_mutating_act_and_returns_scene():
    async def run():
        ring = FrameRing(4)
        ring.push(_frame(), seq=1)
        s = SimpleNamespace(
            ring=ring,
            clock=SessionClock(),
            live=None,
            state={"frontmost_app": "TextEdit", "ax_focus": {"role": "AXTextArea", "title": "Untitled", "value": "SECRET"}},
            target_app=None,
            planning=None,
            _awaiting_clarification=None,
            emit=AsyncMock(),
            emit_media=AsyncMock(),
            live_act=AsyncMock(return_value=["click 10 20 (ok)"]),
        )
        resolver = SimpleNamespace(find=AsyncMock(return_value=None), stats={})
        agent = LiveAgent(s, FakeLiveBackend(), resolver, None)

        # Incomplete live utterance blocks mutating act and includes sanitized scene (never focus value).
        agent.user_text = "幫我開"
        res = await agent.tool_act(['click @"Safari"'])
        assert not res["ok"]
        assert "incomplete" in res["error"].lower()
        assert res["scene"]["frontmost_app"] == "TextEdit"
        assert "SECRET" not in json.dumps(res)
        s.live_act.assert_not_awaited()

        # Missing target from find also returns scene context.
        found = await agent.tool_find("唔存在")
        assert found["found"] is False
        assert found["scene"]["frontmost_app"] == "TextEdit"

    asyncio.run(run())
