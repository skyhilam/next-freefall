"""Offline deterministic tests for safe yield -> wait for quiet -> re-observe -> auto-resume.

No network, no real models, no Keychain, no OS input, no system settings.
"""

from __future__ import annotations

import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from freefall.decide.fake import FakeDecider
from freefall.providers.fake import FakeProvider
from test_server import ack, client, frame, send


async def _wait_event(ws, predicate, *, timeout: float = 3.0, auto_ack_done: bool = False):
    seen = []
    async with asyncio.timeout(timeout):
        while True:
            ev = json.loads(await ws.recv())
            seen.append(ev)
            if auto_ack_done and ev["type"] == "computer.commands":
                for c in ev["data"].get("cmds", []):
                    if c.get("line", "").startswith("done "):
                        await ack(ws, c, ok=True)
            if predicate(ev):
                return ev, seen


async def _wait_label(ws, label: str, *, timeout: float = 3.0):
    return await _wait_event(
        ws,
        lambda ev: ev["type"] == "computer.label.updated" and ev["data"].get("label") == label,
        timeout=timeout,
    )


async def _wait_cmd(ws, *, timeout: float = 3.0):
    ev, seen = await _wait_event(ws, lambda ev: ev["type"] == "computer.commands", timeout=timeout)
    return ev["data"]["cmds"][0], seen


def _configure_yield(s, *, quiet=0.06, frame_wait=0.35, max_wait=1.5, max_yields=5):
    s.user_yield_quiet_s = quiet
    s.user_yield_frame_wait_s = frame_wait
    s.user_yield_max_wait_s = max_wait
    s.max_user_yields = max_yields


def _install_provider(monkeypatch, provider, decider=None):
    monkeypatch.setattr("freefall.server.session.scripted", lambda *_: False)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: provider)
    monkeypatch.setattr(
        "freefall.server.session.get_decider",
        lambda *_: decider or FakeDecider({"risk": 0, "step_done": 0.95}),
    )


def test_short_keyboard_interrupt_during_thinking_yields_aborts_stream_and_resumes(monkeypatch):
    async def run():
        stream_started = asyncio.Event()
        stream_closed = asyncio.Event()
        seen_contexts: list[str] = []

        class BlockingFirstTurnProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                seen_contexts.append(messages[1].content)
                if self.turn == 1:
                    stream_started.set()
                    try:
                        await asyncio.sleep(10.0)
                        yield 'done "stale"\n'
                    finally:
                        stream_closed.set()
                else:
                    yield 'done "resumed safely"\n'

        provider = BlockingFirstTurnProvider()
        _install_provider(monkeypatch, provider)

        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s)
            await send(ws, "client.state", held=["shift"], frontmost_app="TextEdit", pointer={"x": 100, "y": 100})
            await send(ws, "input.text.append", text="type a note")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=["shift"])
            ev, _ = await _wait_label(ws, "Waiting for you")
            assert ev["data"].get("detail") == "Paused · resumes when idle"
            await asyncio.wait_for(stream_closed.wait(), timeout=1.0)
            assert "shift" not in s.held

            await asyncio.sleep(0.08)
            await ws.send(frame(18, color="gray"))
            await send(ws, "media.frame.meta", seq=18, display=7)

            resume_ev, _ = await _wait_event(
                ws,
                lambda e: e["type"] == "computer.label.updated"
                and e["data"].get("label") == "Thinking"
                and e["data"].get("detail") == "Resuming",
            )
            assert resume_ev is not None
            await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            assert provider.turn == 2
            assert "User keyboard ended and the screen is quiet" in seen_contexts[1]
            assert "Your last reply had no valid command lines" not in seen_contexts[1]

    asyncio.run(run())


def test_short_pointer_interrupt_releases_mouse_and_resumes_after_fresh_frame(monkeypatch):
    async def run():
        seen_contexts: list[str] = []

        class RecordingProvider(FakeProvider):
            async def stream(self, messages, images=(), max_tokens=600):
                seen_contexts.append(messages[1].content)
                async for chunk in super().stream(messages, images=images, max_tokens=max_tokens):
                    yield chunk

        provider = RecordingProvider(script=['click 10 20\n', 'done "done after pointer"\n'])
        _install_provider(monkeypatch, provider)

        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 50, "y": 50})
            await send(ws, "input.text.append", text="click field")
            cmd, _ = await _wait_cmd(ws)
            assert cmd["line"] == "click 10 20"
            s.held.add("mouse")

            await send(
                ws,
                "computer.input.nack",
                scope="pointer",
                cmd_ids=[cmd["cmd_id"]],
                released=["mouse_left"],
            )
            await _wait_label(ws, "Waiting for you")
            assert "mouse" not in s.held and "mouse_left" not in s.held

            await asyncio.sleep(0.08)
            await ws.send(frame(18, color="blue"))
            await send(ws, "media.frame.meta", seq=18, display=7)

            await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            assert len(seen_contexts) == 2
            assert "User pointer ended and the screen is quiet" in seen_contexts[1]
            assert "click" in seen_contexts[1]
            assert "Do NOT blindly replay" in seen_contexts[1]

    asyncio.run(run())


def test_continuous_activity_heartbeats_extend_quiet_wait_without_counting_extra_yields(monkeypatch):
    async def run():
        stream_started = asyncio.Event()

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                if self.turn == 1:
                    stream_started.set()
                    await asyncio.sleep(5.0)
                    yield 'done "old"\n'
                else:
                    yield 'done "after long user work"\n'

        provider = WaitProvider()
        _install_provider(monkeypatch, provider)

        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s, quiet=0.08, frame_wait=0.5, max_wait=2.0, max_yields=2)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 50, "y": 50})
            await send(ws, "input.text.append", text="finish doc")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")
            brain = s.planning
            assert brain is not None and brain._user_yield_count == 1

            # Send heartbeats every 40 ms for ~160 ms (well past quiet=80 ms).
            for _ in range(4):
                await asyncio.sleep(0.04)
                await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
                assert brain._user_yield_active is True
                assert brain._user_yield_count == 1

            # Now stop touching and supply a fresh frame.
            await asyncio.sleep(0.11)
            await ws.send(frame(18, color="green"))
            await send(ws, "media.frame.meta", seq=18, display=7)

            await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            assert brain._user_yield_count == 1
            assert provider.turn == 2

    asyncio.run(run())


def test_partial_execution_empty_cmd_ids_race_resolves_pending_and_warns_not_to_replay(monkeypatch):
    async def run():
        seen_contexts: list[str] = []

        class RecordingProvider(FakeProvider):
            async def stream(self, messages, images=(), max_tokens=600):
                seen_contexts.append(messages[1].content)
                async for chunk in super().stream(messages, images=images, max_tokens=max_tokens):
                    yield chunk

        provider = RecordingProvider(script=['click 10 20\ntype "hello"\n', 'done "verified"\n'])
        _install_provider(monkeypatch, provider)

        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="click and type")
            cmd1, _ = await _wait_cmd(ws)
            assert cmd1["line"] == "click 10 20"
            await ack(ws, cmd1, ok=True)
            cmd2, _ = await _wait_cmd(ws)
            assert cmd2["line"] == 'type "hello"'

            # Empty cmd_ids race: server must STILL resolve cmd2 immediately and warn about it.
            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")
            assert cmd2["cmd_id"] not in s.pending

            await asyncio.sleep(0.08)
            await ws.send(frame(18, color="yellow"))
            await send(ws, "media.frame.meta", seq=18, display=7)

            await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            assert len(seen_contexts) == 2
            ctx = seen_contexts[1]
            assert "click 10 20 (ok)" in ctx
            assert "Interrupted mid-execution (may have partially taken effect): type" in ctx
            assert "Do NOT blindly replay" in ctx

    asyncio.run(run())


@pytest.mark.parametrize("stop_mode", ["escape", "all", "direct_stop"])
def test_explicit_stop_during_yield_never_auto_resumes(monkeypatch, stop_mode):
    async def run():
        stream_started = asyncio.Event()

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                if self.turn == 1:
                    stream_started.set()
                    await asyncio.sleep(5.0)
                    yield 'done "old"\n'
                else:
                    yield 'done "SHOULD NEVER RUN"\n'

        provider = WaitProvider()
        _install_provider(monkeypatch, provider)

        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s, quiet=0.15)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="old task")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")

            if stop_mode == "direct_stop":
                await s.stop(reason="Stopped by user.")
            else:
                await send(ws, "computer.input.nack", scope=stop_mode, cmd_ids=[], released=[])
            await _wait_label(ws, "Paused")

            await asyncio.sleep(0.22)
            await ws.send(frame(18, color="white"))
            await send(ws, "media.frame.meta", seq=18, display=7)
            await asyncio.sleep(0.08)
            assert provider.turn == 1
            assert s.current is None

    asyncio.run(run())


def test_new_instruction_during_yield_replaces_old_task_without_auto_resuming(monkeypatch):
    async def run():
        stream_started = asyncio.Event()
        seen_contexts: list[str] = []

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                seen_contexts.append(messages[1].content)
                if self.turn == 1:
                    stream_started.set()
                    await asyncio.sleep(5.0)
                    yield 'done "old"\n'
                else:
                    yield 'done "new task done"\n'

        provider = WaitProvider()
        _install_provider(monkeypatch, provider)

        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s, quiet=0.2)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="old task")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")

            await send(ws, "input.text.append", text="brand new task")
            await asyncio.sleep(0.05)
            await ws.send(frame(18, color="cyan"))
            await send(ws, "media.frame.meta", seq=18, display=7)

            ev, _ = await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            assert "brand new task" in ev["data"]["title"]
            assert provider.turn == 2
            assert "brand new task" in seen_contexts[1]
            assert "old task" not in seen_contexts[1]
            assert s._last_interrupted is None

    asyncio.run(run())


@pytest.mark.parametrize("reason_case", ["app_switch", "missing_frame", "confirming", "private_target_lost"])
def test_unsafe_resume_conditions_stay_paused_without_error_event(monkeypatch, reason_case):
    async def run():
        stream_started = asyncio.Event()

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                if self.turn == 1:
                    stream_started.set()
                    await asyncio.sleep(5.0)
                    yield 'done "old"\n'
                else:
                    yield 'done "UNSAFE RESUME"\n'

        provider = WaitProvider()
        _install_provider(monkeypatch, provider)
        create_kwargs = {"capabilities": ["takeover.resume"], "drive_consent": True}
        if reason_case == "private_target_lost":
            create_kwargs.update(capture="app", target_app="TextEdit")

        async with client("drive", **create_kwargs) as (ws, s):
            _configure_yield(s, quiet=0.05, frame_wait=0.12, max_wait=0.6)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="work in TextEdit")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")

            if reason_case == "app_switch":
                await send(ws, "client.state", held=[], frontmost_app="Safari", pointer={"x": 10, "y": 10})
                await asyncio.sleep(0.08)
                await ws.send(frame(18, color="red"))
                await send(ws, "media.frame.meta", seq=18, display=7)
            elif reason_case == "private_target_lost":
                await send(ws, "client.state", held=[], frontmost_app=None, pointer={"x": 10, "y": 10})
                await asyncio.sleep(0.08)
                await ws.send(frame(18, color="red"))
                await send(ws, "media.frame.meta", seq=18, display=7)
            elif reason_case == "confirming":
                s.confirming.add("cf_1")
            # missing_frame sends no new frame

            _, seen = await _wait_label(ws, "Paused")
            assert provider.turn == 1
            assert not any(e["type"] == "error" for e in seen)

    asyncio.run(run())


def test_freefall_to_textedit_focus_handoff_resumes_safely(monkeypatch):
    async def run():
        stream_started = asyncio.Event()
        seen_contexts: list[str] = []

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                seen_contexts.append(messages[1].content)
                if self.turn == 1:
                    stream_started.set()
                    await asyncio.sleep(5.0)
                    yield 'done "old"\n'
                else:
                    yield 'done "typed in TextEdit"\n'

        provider = WaitProvider()
        _install_provider(monkeypatch, provider)

        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s)
            await send(ws, "client.state", held=[], frontmost_app="Freefall", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="type in editor")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")

            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await asyncio.sleep(0.08)
            await ws.send(frame(18, color="white"))
            await send(ws, "media.frame.meta", seq=18, display=7)

            await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            assert "Active app is now TextEdit." in seen_contexts[1]

    asyncio.run(run())


def test_yield_count_and_max_wait_caps_stop_cleanly(monkeypatch):
    async def run_count_cap():
        stream_started = asyncio.Event()

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                stream_started.set()
                await asyncio.sleep(5.0)
                yield 'done "old"\n'

        _install_provider(monkeypatch, WaitProvider())
        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s, quiet=0.04, frame_wait=0.3, max_wait=1.0, max_yields=1)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="bounded task")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            # First yield resumes cleanly.
            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")
            stream_started.clear()
            await asyncio.sleep(0.06)
            await ws.send(frame(18, color="pink"))
            await send(ws, "media.frame.meta", seq=18, display=7)
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            # Second yield exceeds max_yields=1 -> stops permanently.
            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Paused")
            assert s.current is None

    async def run_wait_cap():
        stream_started = asyncio.Event()

        class WaitProvider(FakeProvider):
            async def stream(self, messages, images=(), max_tokens=600):
                stream_started.set()
                await asyncio.sleep(5.0)
                yield 'done "old"\n'

        _install_provider(monkeypatch, WaitProvider())
        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s, quiet=0.5, frame_wait=0.3, max_wait=0.12, max_yields=5)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="long pause task")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")
            await _wait_label(ws, "Paused")
            assert s.current is None

    asyncio.run(run_count_cap())
    asyncio.run(run_wait_cap())


def test_legacy_client_without_capability_stops_permanently(monkeypatch):
    async def run():
        stream_started = asyncio.Event()

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                stream_started.set()
                await asyncio.sleep(5.0)
                yield 'done "old"\n'

        provider = WaitProvider()
        _install_provider(monkeypatch, provider)
        async with client("drive", drive_consent=True) as (ws, s):
            _configure_yield(s)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="legacy stop")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)

            await send(ws, "computer.input.nack", scope="keyboard", cmd_ids=[], released=[])
            await _wait_label(ws, "Paused")
            assert provider.turn == 1
            assert s.current is None

    asyncio.run(run())


def test_python_plan_events_multiline_tabs_and_unicode_chunk_boundaries():
    from freefall.act.events import HeldState, plan_events
    from freefall.commands import Command

    h = HeldState()
    e1 = plan_events(Command("type", {"text": "\nYIELD RESUME TEST"}, raw=""), None, h)
    assert [e.kind for e in e1] == ["key_down", "key_up", "unicode"]
    assert e1[0].key == "return" and e1[2].text == "YIELD RESUME TEST"

    e2 = plan_events(Command("type", {"text": "\nSTOP SHOULD NOT APPEAR"}, raw=""), None, h)
    assert [e.kind for e in e2] == ["key_down", "key_up", "unicode", "unicode"]
    assert e2[2].text == "STOP SHOULD NOT APPE" and e2[3].text == "AR"

    e3 = plan_events(Command("type", {"text": "L1\n\nL3"}, raw=""), None, h)
    assert [e.kind for e in e3] == ["unicode", "key_down", "key_up", "key_down", "key_up", "unicode"]

    e4 = plan_events(Command("type", {"text": "A\r\nB\tC"}, raw=""), None, h)
    assert [(e.kind, e.key or e.text) for e in e4] == [
        ("unicode", "A"),
        ("key_down", "return"),
        ("key_up", "return"),
        ("unicode", "B"),
        ("key_down", "tab"),
        ("key_up", "tab"),
        ("unicode", "C"),
    ]

    e5 = plan_events(Command("type", {"text": "x" * 20 + "\n中文第三行✨\U0001f600"}, raw=""), None, h)
    assert [e.kind for e in e5] == ["unicode", "key_down", "key_up", "unicode"]
    assert len(e5[0].text.encode("utf-16-le")) // 2 == 20 and e5[3].text == "中文第三行✨\U0001f600"


def test_stop_then_new_task_with_negated_continue_opens_fresh_task_id(monkeypatch):
    from freefall.tasks.routing import is_new_task_pivot, is_revision_or_continuation

    pivot_msg = "新任務：只在 TextEdit 輸入 HANDOFF ONLY，不要繼續上一任務，完成後停止。"
    assert is_new_task_pivot(pivot_msg) is True
    assert is_revision_or_continuation(pivot_msg) is False
    assert is_revision_or_continuation("do not continue the old task") is False
    assert is_revision_or_continuation("繼續") is True
    assert is_revision_or_continuation("instead use Safari") is True

    async def run():
        stream_started = asyncio.Event()
        seen_contexts: list[str] = []

        class WaitProvider(FakeProvider):
            def __init__(self):
                super().__init__(script=[])
                self.turn = 0

            async def stream(self, messages, images=(), max_tokens=600):
                self.turn += 1
                seen_contexts.append(messages[1].content)
                if self.turn == 1:
                    stream_started.set()
                    await asyncio.sleep(5.0)
                    yield 'done "old"\n'
                else:
                    yield 'done "handoff ok"\n'

        provider = WaitProvider()
        _install_provider(monkeypatch, provider)
        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})
            await send(ws, "input.text.append", text="STOP SHOULD NOT APPEAR")
            await asyncio.wait_for(stream_started.wait(), timeout=2.0)
            old_id = s.current

            await send(ws, "computer.input.nack", scope="escape", cmd_ids=[], released=[])
            await _wait_label(ws, "Paused")

            await send(ws, "input.text.append", text=pivot_msg)
            await asyncio.sleep(0.05)
            await ws.send(frame(18, color="white"))
            await send(ws, "media.frame.meta", seq=18, display=7)
            ev, _ = await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            assert ev["data"]["task_id"] != old_id
            assert "HANDOFF ONLY" in ev["data"]["title"]
            assert "STOP SHOULD NOT APPEAR" not in seen_contexts[1]
            assert "Task continuation context" not in seen_contexts[1]

    asyncio.run(run())


def test_startup_race_soft_nack_before_planning_and_late_empty_nack_after_done(monkeypatch):
    async def run():
        provider = FakeProvider(script=['done "after startup yield"\n'])
        _install_provider(monkeypatch, provider)
        async with client("drive", drive_consent=True, capabilities=["takeover.resume"]) as (ws, s):
            _configure_yield(s, quiet=0.05, frame_wait=0.4, max_wait=1.0)
            await send(ws, "client.state", held=[], frontmost_app="TextEdit", pointer={"x": 10, "y": 10})

            # Hold self.fresh() so self.planning is still None while self._active_brain is set.
            in_fresh = asyncio.Event()
            release_fresh = asyncio.Event()
            orig_fresh = s.fresh

            async def gated_fresh(*args, **kwargs):
                in_fresh.set()
                await release_fresh.wait()
                return await orig_fresh(*args, **kwargs)

            monkeypatch.setattr(s, "fresh", gated_fresh)
            await send(ws, "input.text.append", text="startup race task")
            await asyncio.wait_for(in_fresh.wait(), timeout=2.0)
            assert s.planning is None and s._active_brain is not None

            await send(ws, "computer.input.nack", scope="pointer", cmd_ids=[], released=[])
            await _wait_label(ws, "Waiting for you")
            release_fresh.set()

            await asyncio.sleep(0.08)
            await ws.send(frame(18, color="white"))
            await send(ws, "media.frame.meta", seq=18, display=7)
            await _wait_event(
                ws,
                lambda e: e["type"] == "task.updated" and e["data"].get("state") == "done",
                auto_ack_done=True,
            )
            await _wait_label(ws, "Listening")

            # Late empty soft NACK after task already finished must NOT flip Listening -> Paused.
            await send(ws, "computer.input.nack", scope="pointer", cmd_ids=[], released=[])
            await asyncio.sleep(0.05)
            assert s.status == "Listening"

    asyncio.run(run())
