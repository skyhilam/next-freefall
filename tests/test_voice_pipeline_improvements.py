"""Offline regression tests for voice understanding, segmentation, partial
revision, Cantonese/code-switching, deduplication, and interruption flows.

No network, no real models, no microphone hardware.
"""

from __future__ import annotations

import asyncio
from contextlib import contextmanager
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from freefall.audio import VoicePipeline
from freefall.audio.utterance import (
    clean_transcript,
    is_incomplete_utterance,
    is_stop,
    join_fragments,
    normalize_for_dedupe,
)
from freefall.brain.loop import Brain
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.config import Config
from freefall.decide import base as dq
from freefall.decide.base import Answer
from freefall.decide.local import LocalDecider, risk_level
from freefall.live.agent import LiveAgent
from freefall.live.base import LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.server.session import Session
from freefall.types import Frame

RATE = 16_000
SPEECH = b"\x40\x1f" * 1440  # ~90 ms voiced chunk at 16 kHz
SILENCE_700MS = bytes(int(RATE * 0.7) * 2)
SILENCE_1800MS = bytes(int(RATE * 1.8) * 2)


async def _stream(*items):
    for item in items:
        if callable(item):
            res = item()
            if asyncio.iscoroutine(res):
                await res
        else:
            yield item, RATE


def _answers(questions, prob: float):
    return [Answer(q.name, q.kind, probability=prob, backend="stub") for q in questions]


# ------------------------------------------- 1. Cantonese & code-switching


@pytest.mark.parametrize(
    "text",
    ["幫我開 Safari 搵 GitHub", "睇吓呢張截圖", "開 Chrome", "熄 Slack"],
)
def test_local_decider_scores_cantonese_and_mixed_commands_as_addressed_and_complete(text):
    qs = [dq.addressed_to_agent(), dq.Question("intent_complete", "predicate", "complete?")]
    ans = asyncio.run(LocalDecider().decide(qs, text=text))
    assert ans[0].probability == 0.85
    assert ans[1].probability == 0.8


@pytest.mark.parametrize("text", ["今日天氣幾好", "好開心呀"])
def test_local_decider_keeps_cantonese_chatter_low_confidence(text):
    ans = asyncio.run(LocalDecider().decide([dq.addressed_to_agent()], text=text))
    assert ans[0].probability == 0.3


@pytest.mark.parametrize(
    "text",
    ["幫我傳送電郵", "刪咗呢個檔案", "過數俾佢", "輸入密碼"],
)
def test_local_decider_scores_cantonese_risky_requests_at_top_level(text):
    assert risk_level(text) == 4.0


@pytest.mark.parametrize(
    "text",
    ["停低啦", "算啦唔該", "喂 停呀", "唔使做啦", "停一停"],
)
def test_cantonese_stop_phrases_match(text):
    assert is_stop(text)


@pytest.mark.parametrize(
    "text",
    ["唔好撳呢個，撳隔離嗰個", "stop the timer", "cancel my subscription"],
)
def test_non_stop_sentences_do_not_match_stop(text):
    assert not is_stop(text)


# ------------------------------------------- 2. Background & hallucinations


@pytest.mark.parametrize(
    "text",
    [
        "謝謝觀看",
        "感謝收看",
        "請訂閱",
        "Thank you for watching",
        "字幕由某某提供",
        "[BLANK_AUDIO]",
    ],
)
def test_clean_transcript_drops_known_silence_hallucinations(text):
    assert clean_transcript(text) == ""


@pytest.mark.parametrize(
    "text",
    ["click subscribe button", "unsubscribe from newsletter", "幫我訂閱呢個頻道"],
)
def test_clean_transcript_preserves_real_requests(text):
    assert clean_transcript(text) == text


def test_fragment_join_and_dedupe_helpers():
    assert join_fragments("幫我開", "Safari 搵資料") == "幫我開 Safari 搵資料"
    assert join_fragments("幫我開", "幫我開 Safari") == "幫我開 Safari"
    assert join_fragments("幫我開", "幫我開") == "幫我開"
    assert join_fragments("幫我打開", "截圖") == "幫我打開截圖"
    assert normalize_for_dedupe("幫我開 Safari。") == normalize_for_dedupe("幫我開 safari!")


# ---------------------------------- 3. Pauses, incomplete fragments, merging


@pytest.mark.parametrize("text", ["幫我開", "open the", "幫我開 Safari 然後", "嗯", "幫我打開..."])
def test_incomplete_utterances_are_detected(text):
    assert is_incomplete_utterance(text)


@pytest.mark.parametrize("text", ["scroll", "scroll down", "open mail", "幫我開 Safari", "算啦"])
def test_complete_utterances_are_not_marked_incomplete(text):
    assert not is_incomplete_utterance(text)


def test_pipeline_holds_incomplete_partial_and_merges_paused_cantonese_continuation():
    partial_seen = asyncio.Event()
    transcripts = iter(["幫我開", "幫我開", "Safari 搵資料"])
    intents, finals = [], []
    seen_states = []

    async def transcribe(pcm, rate):
        text = next(transcripts)
        if not partial_seen.is_set():
            partial_seen.set()
        return text

    async def decide(questions, *, text, state=None):
        seen_states.append(state)
        return _answers(questions, 0.9)

    pipe = VoicePipeline(
        SimpleNamespace(transcribe=transcribe),
        SimpleNamespace(decide=decide),
        partial_every_s=0,
        continuation_window_s=1.5,
        on_intent=intents.append,
        on_final=finals.append,
        context_provider=lambda: {"active_task": None},
    )

    events = asyncio.run(
        pipe.run(
            _stream(
                SPEECH,
                SPEECH,
                partial_seen.wait,
                SILENCE_700MS,
                SPEECH,
                SPEECH,
                SILENCE_700MS,
            )
        )
    )
    assert intents == ["幫我開 Safari 搵資料"]
    assert finals == ["幫我開 Safari 搵資料"]
    assert any(e.kind == "final" and e.text == "幫我開 Safari 搵資料" for e in events)
    assert all(e.kind != "intent" or e.text != "幫我開" for e in events)
    assert seen_states and seen_states[-1] == {"active_task": None}


def test_pipeline_ignores_dangling_fragment_when_window_expires():
    intents, finals = [], []

    async def transcribe(pcm, rate):
        return "幫我打開"

    async def decide(questions, *, text):
        return _answers(questions, 0.9)

    pipe = VoicePipeline(
        SimpleNamespace(transcribe=transcribe),
        SimpleNamespace(decide=decide),
        partial_every_s=0,
        continuation_window_s=0.5,
        on_intent=intents.append,
        on_final=finals.append,
    )
    events = asyncio.run(pipe.run(_stream(SPEECH, SPEECH, SILENCE_1800MS)))
    assert intents == []
    assert finals == []
    assert any(e.kind == "ignored" and e.text == "幫我打開" for e in events)


def test_pipeline_stop_clears_pending_fragment_without_merging():
    transcripts = iter(["幫我打開", "算啦"])
    intents, finals, stops = [], [], []

    async def transcribe(pcm, rate):
        return next(transcripts)

    pipe = VoicePipeline(
        SimpleNamespace(transcribe=transcribe),
        None,
        partial_every_s=10,
        continuation_window_s=1.5,
        on_intent=intents.append,
        on_final=finals.append,
        on_stop=stops.append,
    )
    events = asyncio.run(pipe.run(_stream(SPEECH, SPEECH, SILENCE_700MS, SPEECH, SPEECH, SILENCE_700MS)))
    assert intents == []
    assert finals == []
    assert stops == ["算啦"]
    assert [e.kind for e in events if e.kind in ("stop", "final", "intent")] == ["stop"]


# ------------------------- 4. Partial revision, cancel, & context forwarding


def test_early_partial_revised_to_background_talk_cancels_instead_of_trusting():
    early_fired = asyncio.Event()
    transcripts = iter(["open my notes app", "open my notes app is what she said"])
    intents, finals, cancels = [], [], []

    async def transcribe(pcm, rate):
        return next(transcripts)

    async def decide(questions, *, text):
        prob = 0.95 if text == "open my notes app" else 0.05
        return _answers(questions, prob)

    def on_intent(text):
        intents.append(text)
        early_fired.set()

    pipe = VoicePipeline(
        SimpleNamespace(transcribe=transcribe),
        SimpleNamespace(decide=decide),
        partial_every_s=0,
        on_intent=on_intent,
        on_final=finals.append,
        on_cancel=cancels.append,
    )
    events = asyncio.run(pipe.run(_stream(SPEECH, SPEECH, early_fired.wait, SILENCE_700MS)))
    assert intents == ["open my notes app"]
    assert finals == []
    assert cancels == ["open my notes app is what she said"]
    assert any(e.kind == "cancelled" for e in events)


def test_early_partial_revised_to_stop_cancels_and_stops():
    early_fired = asyncio.Event()
    transcripts = iter(["幫我開 Safari", "算啦唔使做"])
    intents, finals, stops, cancels = [], [], [], []

    async def transcribe(pcm, rate):
        return next(transcripts)

    async def decide(questions, *, text):
        return _answers(questions, 0.95)

    def on_intent(text):
        intents.append(text)
        early_fired.set()

    pipe = VoicePipeline(
        SimpleNamespace(transcribe=transcribe),
        SimpleNamespace(decide=decide),
        partial_every_s=0,
        on_intent=on_intent,
        on_final=finals.append,
        on_stop=stops.append,
        on_cancel=cancels.append,
    )
    events = asyncio.run(pipe.run(_stream(SPEECH, SPEECH, early_fired.wait, SILENCE_700MS)))
    assert intents == ["幫我開 Safari"]
    assert finals == []
    assert stops == ["算啦唔使做"]
    assert any(e.kind == "stop" for e in events)


def test_pipeline_forwards_recent_utterances_and_context_to_decider():
    calls = []
    transcripts = iter(["open Safari", "open Chrome"])

    async def transcribe(pcm, rate):
        return next(transcripts)

    async def decide(questions, *, text, state=None):
        calls.append((text, state))
        return _answers(questions, 0.9)

    pipe = VoicePipeline(
        SimpleNamespace(transcribe=transcribe),
        SimpleNamespace(decide=decide),
        partial_every_s=10,
        context_provider=lambda: {"active_task": "check mail"},
    )
    asyncio.run(pipe.run(_stream(SPEECH, SPEECH, SILENCE_700MS, SPEECH, SPEECH, SILENCE_700MS)))
    assert calls[0] == ("open Safari", {"active_task": "check mail"})
    assert calls[1] == ("open Chrome", {"active_task": "check mail", "recent_utterances": ["open Safari"]})


# ------------------- 5. Mid-task spoken corrections & duplicate suppression


def test_brain_add_utterance_dedupes_revises_and_stops():
    brain = Brain.__new__(Brain)
    brain.transcript = []
    brain.feedback = []
    brain.task_from_partial = True
    brain.task = "幫我開 Safari"
    brain.interrupt = lambda reason="": brain.feedback.append(f"INTERRUPTED:{reason}")

    # Punctuation-only final does not add duplicate revision feedback.
    brain.add_utterance("幫我開 Safari。")
    assert brain.feedback == []
    assert brain.task == "幫我開 Safari"

    # Identical repeat while active is ignored.
    brain.add_utterance("幫我開 safari!")
    assert brain.feedback == []

    # Mid-task spoken correction appends update feedback.
    brain.add_utterance("改開 Chrome")
    assert len(brain.feedback) == 1
    assert "改開 Chrome" in brain.feedback[0]
    assert "without repeating" in brain.feedback[0]
    assert "(update: 改開 Chrome)" in brain.task

    # Spoken stop interrupts immediately.
    brain.add_utterance("停低啦")
    assert brain.feedback[-1] == "INTERRUPTED:spoken stop"


def test_session_listen_updates_running_task_dedupes_and_stops():
    async def run():
        s = Session(Config(provider="fake:scripted", decider="local", stt="fake"))
        s.emit = AsyncMock()
        s.publish_tasks = AsyncMock()
        s.stop = AsyncMock()
        task = s.tasks.add("幫我開 Safari", activate=True)
        s.current = task.id

        fake_brain = SimpleNamespace(
            task="幫我開 Safari",
            updates=[],
        )
        fake_brain.add_utterance = fake_brain.updates.append
        s.planning = fake_brain
        s.job = asyncio.create_task(asyncio.sleep(5))
        try:
            # Exact duplicate while busy is ignored quietly.
            await s.listen(b"", transcript="幫我開 Safari。")
            assert fake_brain.updates == []

            # Spoken correction updates the active brain and notes the task.
            await s.listen(b"", transcript="改開 Chrome")
            assert fake_brain.updates == ["改開 Chrome"]
            assert any("Spoken update: 改開 Chrome" in n for n in s.tasks.notes(task.id))
            s.publish_tasks.assert_awaited()

            # Spoken stop calls s.stop().
            await s.listen(b"", transcript="停低啦")
            s.stop.assert_awaited_once()
        finally:
            s.job.cancel()
            await asyncio.gather(s.job, return_exceptions=True)
            await s.close()

    asyncio.run(run())


def test_live_agent_non_duplex_stop_resume_and_duplicate_act_guard():
    async def run():
        ran: list[list[str]] = []

        async def live_act(lines):
            ran.append(lines)
            return [f"{lines[-1]} (ok)"]

        @contextmanager
        def live_turn():
            yield True

        ring = FrameRing()
        ring.push(Frame(b"jpg", 320, 200, 0.0, seq=1))
        s = SimpleNamespace(
            ring=ring,
            clock=SessionClock(),
            live=None,
            emit=AsyncMock(),
            emit_media=AsyncMock(),
            live_act=live_act,
            live_turn=live_turn,
        )
        backend = FakeLiveBackend()
        agent = LiveAgent(s, backend, None, None, speak=False)
        agent._resolve_line = AsyncMock(side_effect=lambda line: (line, None))
        s.stop = AsyncMock()
        assert agent.duplex is False

        # Non-duplex spoken stop cancels work and blocks late tool calls.
        await agent._on_event(LiveEvent("transcript_in", text="停呀", final=True))
        s.stop.assert_awaited_once()
        assert agent.heard_stop is True

        # Subsequent non-stop speech resumes execution.
        await agent._on_event(LiveEvent("transcript_in", text="幫我開 Safari", final=True))
        assert agent.heard_stop is False

        # Duplicate mutating act on same turn + frame is skipped once.
        first = await agent.tool_act(["click 10 20"])
        dup = await agent.tool_act(["click 10 20"])
        assert first["ok"] is True and dup.get("skipped_duplicate") is True
        assert ran == [["click 10 20"]]

        # Scroll navigation is repeatable on the same turn + frame.
        await agent.tool_act(["scroll 10 20 0 5"])
        await agent.tool_act(["scroll 10 20 0 5"])
        assert len(ran) == 3

        # A new user turn allows the same click again.
        await agent._on_event(LiveEvent("activity", active=True))
        again = await agent.tool_act(["click 10 20"])
        assert again["ok"] is True and not again.get("skipped_duplicate")
        assert len(ran) == 4

        # A new screen frame also allows the same click again.
        ring.push(Frame(b"jpg2", 320, 200, 0.2, seq=2))
        on_new_frame = await agent.tool_act(["click 10 20"])
        assert on_new_frame["ok"] is True and not on_new_frame.get("skipped_duplicate")
        assert len(ran) == 5

    asyncio.run(run())
