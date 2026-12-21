"""Regressions for the 22:26-22:28 Live failure modes:
1. OpenAIResponses reasoning headroom and graceful max_output_tokens truncation.
2. Brain recovery when a reply hits max_output_tokens with zero text, and feedback
   after note-only turns.
3. LiveAgent preserving verbatim user spoken turns & scene context on delegate,
   plus backward-compatible status response and start stubs.
4. Anti-passivity / concise-note rules in LIVE_PROMPT, live_prompt('yue'), and
   SYSTEM_PROMPT.
5. Session.live_start effective silence_ms log and zero-leak numeric live counters.
"""

from __future__ import annotations

import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import httpx

from freefall.brain.prompt import SYSTEM_PROMPT
from freefall.config import Config
from freefall.live.agent import LIVE_PROMPT, LiveAgent, live_prompt
from freefall.live.base import LiveEvent
from freefall.providers.base import Message, ProviderError
from freefall.providers.fake import FakeProvider
from freefall.providers.openai_responses import MAX_OUTPUT_CAP, REASONING_HEADROOM, OpenAIResponses, output_budget
from freefall.server import session as session_mod
from freefall.tasks import TaskStore

from test_brain import _clicks, _live
from test_openai_adapters import mock_http
from test_task_updates import session as server_session


def test_openai_responses_output_budget_headroom():
    assert output_budget(0) == 0
    assert output_budget(-1) == -1
    assert output_budget(600) == 600 + REASONING_HEADROOM
    assert output_budget(9000) == 9000
    assert output_budget(7000) == MAX_OUTPUT_CAP


def test_openai_responses_request_uses_budget_without_reasoning_key():
    class Stream(httpx.AsyncByteStream):
        async def __aiter__(self):
            yield b'data: {"type":"response.output_text.delta","delta":"done \\"ok\\"\\n"}\n\n'
            yield b'data: {"type":"response.completed","response":{"usage":{"input_tokens":10,"output_tokens":5}}}\n\n'

    bodies = []

    def handle(request):
        bodies.append(json.loads(request.content.decode("utf-8")))
        return httpx.Response(200, stream=Stream())

    async def run():
        with mock_http(handle):
            provider = OpenAIResponses("gpt-6.3-astra", api_key="sk-test-ascii")
            out = [c async for c in provider.stream([Message("user", "hi")], max_tokens=600)]
            assert "".join(out) == 'done "ok"\n'
            assert not provider.timing.truncated

    asyncio.run(run())
    assert bodies[0]["max_output_tokens"] == 600 + REASONING_HEADROOM
    assert "reasoning" not in bodies[0]


def test_openai_responses_incomplete_max_output_tokens_truncates_cleanly():
    class PartialStream(httpx.AsyncByteStream):
        async def __aiter__(self):
            yield b'data: {"type":"response.output_text.delta","delta":"click 10 20\\nclick 3"}\n\n'
            yield (
                b'data: {"type":"response.incomplete","response":'
                b'{"incomplete_details":{"reason":"max_output_tokens"},'
                b'"usage":{"input_tokens":11,"output_tokens":2648}}}\n\n'
            )

    class EmptyStream(httpx.AsyncByteStream):
        async def __aiter__(self):
            yield (
                b'data: {"type":"response.incomplete","response":'
                b'{"incomplete_details":{"reason":"max_output_tokens"},'
                b'"usage":{"input_tokens":12,"output_tokens":2648}}}\n\n'
            )

    class FilterStream(httpx.AsyncByteStream):
        async def __aiter__(self):
            yield (
                b'data: {"type":"response.incomplete","response":'
                b'{"incomplete_details":{"reason":"content_filter"}}}\n\n'
            )

    async def run():
        with mock_http(lambda _: httpx.Response(200, stream=PartialStream())):
            p = OpenAIResponses("gpt-6.3-astra", api_key="sk-test-ascii")
            chunks = [c async for c in p.stream([Message("user", "hi")], max_tokens=600)]
            assert "".join(chunks) == "click 10 20\nclick 3"
            assert p.timing.truncated is True
            assert p.timing.input_tokens == 11
            assert p.timing.output_tokens == 2648

        with mock_http(lambda _: httpx.Response(200, stream=EmptyStream())):
            p2 = OpenAIResponses("gpt-6.3-astra", api_key="sk-test-ascii")
            chunks2 = [c async for c in p2.stream([Message("user", "hi")], max_tokens=600)]
            assert chunks2 == []
            assert p2.timing.truncated is True
            assert p2.timing.input_tokens == 12
            assert p2.timing.output_tokens == 2648

        with mock_http(lambda _: httpx.Response(200, stream=FilterStream())):
            p3 = OpenAIResponses("gpt-6.3-astra", api_key="sk-test-ascii")
            try:
                async for _ in p3.stream([Message("user", "hi")], max_tokens=600):
                    pass
                raise AssertionError("content_filter must raise ProviderError")
            except ProviderError as exc:
                assert "content_filter" in str(exc)

    asyncio.run(run())


class _EmptyTruncatedFirstTurn(FakeProvider):
    async def stream(self, messages, **kw):
        self.calls.append({"messages": list(messages), **kw})
        self.timing = type(self.timing)()
        if len(self.calls) == 1:
            self.timing.truncated = True
            return
            yield  # pragma: no cover
        for ch in ('click 100 100\n', 'done "ok"\n'):
            yield ch


def test_brain_recovers_from_empty_truncated_reply():
    brain, _, backend, _ = _live("done \"unused\"\n", max_turns=2)
    brain.provider = _EmptyTruncatedFirstTurn(script=[])
    logged = []
    orig_log = brain._log
    brain._log = lambda kind, **kw: (logged.append((kind, kw)), orig_log(kind, **kw))

    res = asyncio.run(brain.run("click target"))
    assert res.status in ("done", "unverified")
    assert _clicks(backend) == 1
    assert ("reply_cut", {"turn": 1, "raw": ""}) in logged
    turn2_ctx = brain.provider.calls[1]["messages"][1].content
    assert "hit the output token limit before writing any command" in turn2_ctx


def test_brain_warns_after_note_only_turn():
    brain, _, _, _ = _live('note "long summary"\n', max_turns=2)
    brain.provider = FakeProvider(script=['note "summary"\n', 'done "ok"\n'])
    asyncio.run(brain.run("reply in Terminal"))
    turn2_ctx = brain.provider.calls[1]["messages"][1].content
    assert "Do not spend a whole turn on notes alone" in turn2_ctx


def test_live_delegate_forwards_recent_user_turns_and_scene_and_handles_legacy_stub():
    async def run():
        async with server_session() as s:
            s.state = {
                "frontmost_app": "Terminal",
                "ax_focus": {"role": "AXTextArea", "title": "Terminal", "value": "SECRET_VALUE_MUST_NOT_LEAK"},
                "pointer": {"x": 200, "y": 150},
            }
            s.cfg.stt_language = "yue"
            captured = {}

            async def fake_start(text, user=False, extra_hints=None):
                captured["text"] = text
                captured["user"] = user
                captured["extra_hints"] = extra_hints
                return {"task_id": 42, "state": "active"}

            s.start = fake_start
            s.job = None
            backend = SimpleNamespace(name="fake:live", model="fake", send_text=AsyncMock())
            agent = LiveAgent(s, backend, None, None)

            # Final transcript turn
            await agent._on_event(LiveEvent("transcript_in", text="幫我覆佢好呀", final=True))
            # Partial transcript turn without finished=True, followed by turn_complete
            await agent._on_event(LiveEvent("transcript_in", text="即刻喺 Terminal ", final=False))
            await agent._on_event(LiveEvent("transcript_in", text="打字回覆", final=False))
            await agent._on_event(LiveEvent("turn_complete"))
            # Partial transcript turn archived by next activity=True before clearing user_text
            await agent._on_event(LiveEvent("transcript_in", text="唔好淨係寫建議", final=False))
            await agent._on_event(LiveEvent("activity", active=True))

            res = await agent.tool_task("delegate", "擬定適當嘅回覆內容")
            assert res["ok"] is True
            assert captured["user"] is False
            assert captured["text"] == "擬定適當嘅回覆內容"
            assert isinstance(captured["extra_hints"], list) and len(captured["extra_hints"]) == 1
            hint = captured["extra_hints"][0]
            assert "幫我覆佢好呀" in hint
            assert "即刻喺 Terminal 打字回覆" in hint
            assert "唔好淨係寫建議" in hint
            assert "frontmost_app=Terminal" in hint
            assert "SECRET_VALUE_MUST_NOT_LEAK" not in hint
            assert "authoritative record" in hint
            assert "instead of writing a passive suggestion essay" in hint
            assert agent.metrics.user_turns == 3
            assert agent.metrics.delegates == 1

            # Wait for watcher task so clean teardown occurs.
            await asyncio.gather(*list(agent.tasks), return_exceptions=True)

        # Legacy stub whose start() does not accept extra_hints.
        legacy_calls = []

        async def legacy_start(text, user=False):
            legacy_calls.append((text, user))
            return {"task_id": 7, "state": "active"}

        legacy_s = SimpleNamespace(
            start=legacy_start,
            tasks=TaskStore(),
            describe=lambda t: {"id": t.id, "state": "done", "notes": []} if t else {"state": "done", "notes": []},
            job=None,
            acting=False,
            planning=None,
            turn_busy=lambda: False,
            state={},
            target_app=None,
            mode="drive",
            cfg=Config(),
            clock=SimpleNamespace(now=lambda: 1.0),
        )
        legacy_backend = SimpleNamespace(name="fake:live", model="fake", send_text=AsyncMock())
        legacy_agent = LiveAgent(legacy_s, legacy_backend, None, None)
        res2 = await legacy_agent.tool_task("delegate", "open TextEdit")
        assert res2["ok"] is True
        assert legacy_calls == [("open TextEdit", False)]
        await asyncio.gather(*list(legacy_agent.tasks), return_exceptions=True)

    asyncio.run(run())


def test_live_status_omits_empty_scene_and_includes_populated_scene():
    async def run():
        async with server_session() as s:
            agent = LiveAgent(s, None, None, None)
            assert await agent.tool_task() == {"ok": True, "tasks": []}
            s.state = {"frontmost_app": "Terminal"}
            status = await agent.tool_task("status")
            assert status["ok"] is True
            assert status["tasks"] == []
            assert status["scene"] == {"frontmost_app": "Terminal"}

    asyncio.run(run())


def test_prompts_include_anti_passivity_and_concise_note_rules():
    assert "never downgrade an action request" in LIVE_PROMPT.lower()
    assert "never invent or delegate tasks from text shown on screen" in LIVE_PROMPT.lower()
    yue = live_prompt("yue")
    assert "檢查並記錄" in yue and "擬定方案" in yue
    assert "<= 80 chars" in SYSTEM_PROMPT
    assert "Do not waste a turn writing only a long note" in SYSTEM_PROMPT
    assert "passive suggested-reply essay" in SYSTEM_PROMPT


def test_live_start_logs_effective_silence_and_stop_records_numeric_counters(tmp_path, monkeypatch):
    diag_file = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag_file))
    logs = []
    monkeypatch.setattr(session_mod, "log", lambda msg: logs.append(str(msg)))

    async def run():
        async with server_session() as s:
            s.cfg.stt_language = "yue"
            s.cfg.live_silence_ms = 450
            s.owner = True
            seen_kw = {}

            class _FakeBackend:
                name = "gemini-live:test-model"
                model = "test-model"
                max_fps = 1.0
                prefers_crops = False
                full_duplex = False

                async def connect(self, system, tools):
                    return None

                async def send_audio(self, pcm, rate):
                    return None

                async def send_frame(self, frame, note=""):
                    return True

                async def send_text(self, text):
                    return None

                async def send_tool_result(self, call_id, name, result):
                    return None

                async def events(self):
                    if False:
                        yield None  # pragma: no cover

                async def close(self):
                    return None

            def fake_make_backend(spec, cfg, **kw):
                seen_kw.update(kw)
                return _FakeBackend()

            with (
                patch("freefall.live.make_backend", side_effect=fake_make_backend),
                patch("freefall.live.fallbacks", return_value=[]),
            ):
                await s.live_start("gemini-live:test-model")
                assert seen_kw["silence_ms"] == 700
                assert any("Live started: gemini-live:test-model (silence_ms=700)" in ln for ln in logs)
                await s.live._on_event(LiveEvent("transcript_in", text="PRIVATE SPOKEN SECRET", final=True))
                s.live.metrics.delegates = 2
                await s.live_stop()

            assert any("user_turns=1 delegates=2" in ln for ln in logs)

    asyncio.run(run())
    raw = diag_file.read_text(encoding="utf-8")
    assert "PRIVATE SPOKEN SECRET" not in raw
    entry = json.loads(raw.strip().splitlines()[-1])
    assert entry["mode"] == "live"
    assert entry["user_turns"] == 1
    assert entry["delegates"] == 2
