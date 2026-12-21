"""Autonomy, focus settling, stale_target feedback, and empty-turn guard regressions.

All tests run offline over in-memory WebSockets against fake providers.
"""

import asyncio
from types import SimpleNamespace

import pytest

from brain_host import as_brain_host
from freefall.brain import Brain, BrainConfig
from freefall.brain.loop import EMPTY_TURNS_LIMIT, EMPTY_TURNS_STUCK, RunResult
from freefall.brain.prompt import system_prompt
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.providers.fake import FakeProvider
from freefall.safety import SafetyGate
from freefall.server.dispatch import DRIVE_RECOVERY_HINTS, MAX_RECOVERIES, SessionBrain, recoverable
from freefall.server.session import failure_message
from freefall.types import Frame
from test_server import ack, client, frame, send, until


def planner(monkeypatch, turns, seen):
    class Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            seen.append((messages[0].content, messages[-1].content))
            for line in turns[min(len(seen), len(turns)) - 1]:
                yield line + "\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Planner())
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")


async def refuse(ws, cmd, error):
    await send(ws, "computer.command.results", results=[dict(cmd_id=cmd["cmd_id"], at=1, ok=False, error=error)])


def test_drive_recoverable_matrix_allows_only_safe_obstacles():
    for code in ("open_not_found", "element_disabled", "off_target_element", "ax_focus_failed"):
        assert recoverable(code, "drive") == DRIVE_RECOVERY_HINTS[code]
        assert recoverable(f"{code}: detail", "drive") == DRIVE_RECOVERY_HINTS[code]
    for code in (
        "no_target_app",
        "background_focus",
        "off_target_app",
        "target_changed",
        "denied:risky",
        "stale_target",
        "unknown_error",
    ):
        assert recoverable(code, "drive") is None
    assert recoverable("ax_focus_failed", "guide") is None


def test_drive_ax_focus_failed_recovers_with_coordinate_click_and_done(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(
        monkeypatch,
        [
            ["focus #7"],
            ["click 40 30", 'type "OK"', 'done "recovered"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True, target_app="TextEdit") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(
                ws,
                "ax.elements",
                table="t1",
                frame_seq=17,
                frame=[128, 96],
                elements=[dict(n=7, role="AXTextArea", title="Body", x=10, y=10, w=60, h=40)],
            )
            await send(ws, "input.text.append", text="type OK into the editor")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == "focus #7"
            await refuse(ws, first, "ax_focus_failed")
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == "click 40 30"
            await ack(ws, second)
            third = (await until(ws, "computer.commands"))["cmds"][0]
            assert third["line"] == 'type "OK"'
            await ack(ws, third)
            fourth = (await until(ws, "computer.commands"))["cmds"][0]
            assert fourth["line"] == 'done "recovered"'
            await ack(ws, fourth)
            await until(ws, "task.updated", state="done")
            assert not s.stopped

    asyncio.run(run())
    assert "ax_focus_failed" in seen[1][1]
    assert "coordinates" in seen[1][1]


def test_drive_recovery_stops_after_max_retries(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [[f'open "MissingApp{i}"'] for i in range(1, MAX_RECOVERIES + 3)], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="launch MissingApp and confirm when it opens")
            for _ in range(MAX_RECOVERIES + 1):
                c = (await until(ws, "computer.commands"))["cmds"][0]
                await refuse(ws, c, "open_not_found")
            await until(ws, "task.updated", state="stopped")

    asyncio.run(run())
    assert len(seen) == MAX_RECOVERIES + 1


@pytest.mark.parametrize("error", ["no_target_app", "denied:confirm required"])
def test_drive_fail_closed_stops_on_first_turn(monkeypatch, error):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [["click 40 30"], ['done "nope"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="click button")
            c = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, c, error)
            await until(ws, "task.updated", state="stopped")

    asyncio.run(run())
    assert len(seen) == 1


def test_stale_target_gives_actionable_feedback_not_user_interrupted(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [["click 40 30"], ["click 50 40", 'done "clicked"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="click the target")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, first, "stale_target")
            await ws.send(frame(18))
            await send(ws, "media.frame.meta", seq=18, display=7)
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == "click 50 40"
            await ack(ws, second)
            await ws.send(frame(19, color="black"))
            await send(ws, "media.frame.meta", seq=19, display=7)
            third = (await until(ws, "computer.commands"))["cmds"][0]
            assert third["line"] == 'done "clicked"'
            await ack(ws, third)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    feedback = seen[1][1]
    assert "stale_target" in feedback
    assert "The user interrupted" not in feedback


def test_consecutive_empty_turns_stop_early_instead_of_ten_turns():
    class EmptyProvider(FakeProvider):
        name = "empty"

        def __init__(self):
            self.calls = 0

        async def stream(self, messages, *a, **kw):
            self.calls += 1
            yield "just thinking out loud with no valid command\n"

    class NoopExecutor:
        held = SimpleNamespace(keys=[], button=None)
        killswitch = SimpleNamespace(stopped=False, reason="")

        def release_all(self):
            return []

    async def run():
        ring = FrameRing(4)
        clock = SessionClock()
        ring.push(Frame(jpeg=b"x", width=800, height=600, t=clock.now(), seq=1))
        provider = EmptyProvider()
        brain = Brain(
            provider=provider,
            decider=None,
            ring=ring,
            executor=NoopExecutor(),
            gate=SafetyGate(decider=None, live=False),
            clock=clock,
            config=BrainConfig(max_turns=10, dry_run=True, verify_done=False),
        )
        res = await brain.run("do something")
        return res, provider.calls

    result, calls = asyncio.run(run())
    assert result.status == "stuck", f"status={result.status} error={result.error}"
    assert result.turns == EMPTY_TURNS_LIMIT
    assert calls == EMPTY_TURNS_LIMIT
    assert EMPTY_TURNS_STUCK in (result.error or "")
    assert "no valid actions ran" in failure_message(RunResult("stuck", error=result.error, turns=result.turns))


def test_wait_external_frontmost_settles_off_freefall():
    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.focus_settle_s = 0.5
            s.state["frontmost_app"] = "Freefall"
            waiter = asyncio.create_task(s._wait_external_frontmost())
            await asyncio.sleep(0.05)
            assert not waiter.done()
            await send(ws, "client.state", held=[], frontmost_app="Terminal", drive_consent=True)
            await asyncio.wait_for(waiter, timeout=0.4)
            assert s.state["frontmost_app"] == "Terminal"

    asyncio.run(run())


def test_client_state_hint_adds_own_ui_focus_guidance_only_for_freefall_in_drive():
    fake_session_freefall = SimpleNamespace(state={"frontmost_app": "Freefall"}, mode="drive", state_t=0.0)
    b = SessionBrain.__new__(SessionBrain)
    b.executor = SimpleNamespace(s=fake_session_freefall)
    hint_ff = b.client_state_hint()
    assert hint_ff is not None
    assert "Freefall's own UI" in hint_ff
    assert 'open "App"' in hint_ff

    fake_session_safari = SimpleNamespace(state={"frontmost_app": "Safari"}, mode="drive", state_t=0.0)
    b.executor = SimpleNamespace(s=fake_session_safari)
    hint_safari = b.client_state_hint()
    assert hint_safari is not None and "Freefall's own UI" not in hint_safari

    fake_session_bg = SimpleNamespace(state={"frontmost_app": "Freefall"}, mode="background", state_t=0.0)
    b.executor = SimpleNamespace(s=fake_session_bg)
    hint_bg = b.client_state_hint()
    assert hint_bg is not None and "Freefall's own UI" not in hint_bg


def test_system_prompt_encourages_safe_autonomy_while_keeping_boundaries():
    prompt = system_prompt(platform="macos", app_client=True)
    assert "Handle safe, authorized obstacles yourself" in prompt
    assert 'fall back\n  from #N to coordinates' in prompt or "fall back" in prompt
    assert "Stop and ask with say" in prompt
    assert "missing OS permissions/login/credentials" in prompt
    assert "Never send, delete, buy, post or submit anything" in prompt
