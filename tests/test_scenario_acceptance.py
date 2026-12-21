"""Tier 1 offline scenario acceptance matrix for root-cause fixes."""

from __future__ import annotations

import asyncio
import json
from io import BytesIO
from types import SimpleNamespace

from PIL import Image

from brain_host import as_brain_host
from freefall.brain import Brain, BrainConfig
from freefall.brain.loop import MAX_EXTRA_WAIT_TURNS, RunResult
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.commands import parse_line
from freefall.providers.fake import FakeProvider
from freefall.safety import SafetyGate
from freefall.server.dispatch import stale
from freefall.server.session import failure_message
from freefall.tasks.routing import is_standalone_new_task
from freefall.types import Frame
from test_server import ack, client, frame, send, until


def _rgb_frame(seq: int, size: tuple[int, int], rgb: tuple[int, int, int], *, t: float = 0.0, display: int = 7, tweak=None) -> Frame:
    im = Image.new("RGB", size, rgb)
    if tweak is not None:
        tweak(im)
    buf = BytesIO()
    im.save(buf, "PNG")  # lossless so noise tests test exact pixel delta
    return Frame(jpeg=buf.getvalue(), width=size[0], height=size[1], t=t, seq=seq, meta={"display": display})


def _install_planner(monkeypatch, turns, seen):
    class Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            seen.append((messages[0].content, messages[-1].content))
            idx = min(len(seen), len(turns)) - 1
            for line in turns[idx]:
                yield line + "\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Planner())
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")


async def _refuse(ws, cmd, error):
    await send(ws, "computer.command.results", results=[dict(cmd_id=cmd["cmd_id"], at=1, ok=False, error=error)])


def test_scenario_slow_streaming_wait_does_not_exhaust_action_turns():
    seen: list[str] = []
    # 1 inspect + 3 mutating + 7 waits + done (would exceed 10 turns if wait burned action turns).
    script = (
        [["inspect 10 10 80 40"]]
        + [["click 40 30"]]
        + [['type "status"']]
        + [["press return"]]
        + [["wait 10"]] * 7
        + [['done "AGY finished"']]
    )

    class ScriptProvider(FakeProvider):
        name = "script"

        async def stream(self, messages, *a, **kw):
            seen.append(messages[-1].content)
            for line in script[min(len(seen), len(script)) - 1]:
                yield line + "\n"

    class NoopExecutor:
        held = SimpleNamespace(keys=[], button=None)
        killswitch = SimpleNamespace(stopped=False, reason="")

        def release_all(self):
            return []

        async def execute(self, cmd, frame):
            return SimpleNamespace(error=None, events=[], posted_t=0.0, posted_client_t=None, inspect_frame=None)

    async def run():
        ring = FrameRing(4)
        clock = SessionClock()
        ring.push(Frame(jpeg=b"x", width=800, height=600, t=clock.now(), seq=1))
        brain = Brain(
            provider=ScriptProvider(),
            decider=None,
            ring=ring,
            executor=NoopExecutor(),
            gate=SafetyGate(decider=None, live=False),
            clock=clock,
            config=BrainConfig(max_turns=10, dry_run=False, verify_done=False),
        )
        return await brain.run("繼續跟進 terminal agy")

    result = asyncio.run(run())
    assert result.status == "done"
    assert result.waited_turns == MAX_EXTRA_WAIT_TURNS
    assert any("waited multiple turns in a row" in ctx for ctx in seen)
    assert result.turns == 6


def test_scenario_wait_budget_exhaustion_reports_already_ran_truthfully():
    script = [["click 40 30"], ['type "status"'], ["press return"]] + [["wait 10"]] * 20

    class WaitForeverProvider(FakeProvider):
        name = "wait-forever"

        def __init__(self):
            self.calls = 0

        async def stream(self, messages, *a, **kw):
            idx = min(self.calls, len(script) - 1)
            self.calls += 1
            for line in script[idx]:
                yield line + "\n"

    class NoopExecutor:
        held = SimpleNamespace(keys=[], button=None)
        killswitch = SimpleNamespace(stopped=False, reason="")

        def release_all(self):
            return []

        async def execute(self, cmd, frame):
            return SimpleNamespace(error=None, events=[], posted_t=0.0, posted_client_t=None, inspect_frame=None)

    async def run():
        ring = FrameRing(4)
        clock = SessionClock()
        ring.push(Frame(jpeg=b"x", width=800, height=600, t=clock.now(), seq=1))
        brain = Brain(
            provider=WaitForeverProvider(),
            decider=None,
            ring=ring,
            executor=NoopExecutor(),
            gate=SafetyGate(decider=None, live=False),
            clock=clock,
            config=BrainConfig(max_turns=6, dry_run=False, verify_done=False),
        )
        return await brain.run("等 AGY 回覆")

    result = asyncio.run(run())
    assert result.status == "max_turns"
    assert result.waited_turns == MAX_EXTRA_WAIT_TURNS
    msg = failure_message(result)
    assert "Paused at turn limit while waiting for screen updates" in msg
    assert "already ran:" in msg
    assert "click" in msg and "type" in msg and "press return" in msg
    assert "Stopped after" not in msg
    assert "verification" not in msg
    assert "status" not in msg
    done_filtered = failure_message(
        RunResult(
            "max_turns",
            turns=10,
            completed_actions=["press cmd+down (ok)", "type [text] (ok)", 'done "x" (ok)'],
        )
    )
    assert "already ran: press cmd+down, type)" in done_filtered
    assert "done" not in done_filtered


def test_scenario_perceptual_stale_ignores_minor_noise_but_catches_real_and_structural_changes():
    cmd = parse_line("click 40 30")
    base = _rgb_frame(1, (128, 96), (255, 255, 255), t=10.0)
    # Uniform +/-2 JPEG-like noise inside target box -> NOT stale.
    noisy = _rgb_frame(2, (128, 96), (253, 253, 253), t=12.0)
    assert not stale(cmd, base, noisy, 12.0)
    # Single hot pixel inside 17x17 box (1/289 < 0.05, mean < 1.0) -> NOT stale.
    single_px = _rgb_frame(3, (128, 96), (255, 255, 255), t=12.0, tweak=lambda im: im.putpixel((40, 30), (0, 0, 0)))
    assert not stale(cmd, base, single_px, 12.0)
    # Real target change -> stale.
    real_change = _rgb_frame(4, (128, 96), (255, 0, 0), t=12.0)
    assert stale(cmd, base, real_change, 12.0)
    # Structural resize even within 1.5s -> immediately stale.
    resized = _rgb_frame(5, (256, 192), (255, 255, 255), t=10.1)
    assert stale(cmd, base, resized, 10.1)


def test_scenario_diagnostics_jsonl_is_structural_and_privacy_redacted(monkeypatch, tmp_path):
    as_brain_host(monkeypatch, "macos")
    diag_file = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag_file))
    seen = []
    _install_planner(
        monkeypatch,
        [['type "SECRET_TOKEN_XYZ"', 'done "typed"']],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "client.state", held=[], frontmost_app="TextEdit")
            await send(ws, "input.text.append", text="my private password")
            c1 = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, c1)
            await ws.send(frame(18, color="black"))
            await send(ws, "media.frame.meta", seq=18, display=7)
            c2 = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, c2)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    raw = diag_file.read_text(encoding="utf-8")
    assert "SECRET_TOKEN_XYZ" not in raw
    assert "my private password" not in raw
    lines = [ln for ln in raw.splitlines() if ln.strip()]
    assert len(lines) == 1
    entry = json.loads(lines[0])
    assert entry["status"] == "done"
    assert entry["outcome_class"] == "done"
    assert entry["turns"] == 1
    assert entry["wait_turns"] == 0
    assert entry["frontmost_start"] == "TextEdit"
    assert entry["frontmost_end"] == "TextEdit"
    assert entry["stale_count"] == 0
    assert entry["steps"] and entry["steps"][0]["verb"] == "type" and entry["steps"][0]["ok"] is True


def test_scenario_cantonese_stale_refuses_hallucinated_done_keeps_update_and_recovers(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    _install_planner(
        monkeypatch,
        [
            ["click 40 30"],
            ['done "已回覆完畢"'],
            ["click 40 30", 'type "草稿"'],
            ['done "已打草稿"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="回覆 agy")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await _refuse(ws, first, "stale_target")
            await ws.send(frame(18))
            await send(ws, "media.frame.meta", seq=18, display=7)
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == 'done "已回覆完畢"'
            await ack(ws, second)
            third = (await until(ws, "computer.commands"))["cmds"][0]
            assert third["line"] == "click 40 30"
            await ack(ws, third)
            fourth = (await until(ws, "computer.commands"))["cmds"][0]
            assert fourth["line"] == 'type "草稿"'
            # Apply mid-task Cantonese correction after recovery starts.
            s.planning.apply_user_update("唔好發送，淨係打草稿", source="typed")
            await ack(ws, fourth)
            await ws.send(frame(19, color="black"))
            await send(ws, "media.frame.meta", seq=19, display=7)
            fifth = (await until(ws, "computer.commands"))["cmds"][0]
            assert fifth["line"] == 'done "已打草稿"'
            await ack(ws, fifth)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert "Do NOT claim completion" in seen[2][1]
    assert "唔好發送，淨係打草稿" in seen[3][1]


def test_scenario_standalone_new_task_not_hijacked_by_pending_clarification(monkeypatch):
    for short_reply in (
        "open Downloads",
        "第二個分頁，淨係寫草稿唔好發送",
        "開左",
        "/Users/hotinlam/Sites/next-freefall\n3f4444b\n60",
    ):
        assert is_standalone_new_task(short_reply) is False, short_reply

    standalone = "喺目前 TextEdit 文件末尾另起一行輸入 RC ACCEPTANCE LINE 1，再空一行，再輸入 廣東話驗收✨。唔好保存、唔好操作其他 app。完成後停止。"
    assert is_standalone_new_task(standalone) is True

    as_brain_host(monkeypatch, "macos")
    seen = []
    _install_planner(
        monkeypatch,
        [
            ['say "目前 TextEdit 視窗入面冇任何提問，你想我回覆邊條問題？"'],
            ['done "typed multiline"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="回覆目前 TextEdit 視窗入面條問題")
            c1 = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, c1)
            asked_task = await until(ws, "task.updated", state="done")
            assert s._awaiting_clarification is not None

            await send(ws, "input.text.append", text=standalone)
            c2 = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, c2)
            new_task = await until(ws, "task.updated", state="done")
            assert new_task["task_id"] != asked_task["task_id"]
            assert s._awaiting_clarification is None

    asyncio.run(run())
    assert "Task continuation context" not in seen[1][1]


def test_scenario_short_cantonese_daily_request_not_hijacked_by_13kb_guide(monkeypatch):
    for follow_up in (
        "可以，交畀佢處理",
        "授權，幫我做",
        "open Downloads",
        "第二個分頁，淨係寫草稿唔好發送",
    ):
        assert is_standalone_new_task(follow_up) is False, follow_up

    daily_req = "看看terminal仲有邊度係未完成幫我處理一下"
    assert is_standalone_new_task(daily_req) is True

    guide_prompt = "# Freefall 接續操作與驗收指南\n" + ("長內容基線說明。" * 1400)
    as_brain_host(monkeypatch, "macos")
    seen = []
    _install_planner(
        monkeypatch,
        [
            ['say "專用 Terminal 準備好後，請話我知"'],
            ['done "checked terminal"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text=guide_prompt)
            c1 = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, c1)
            asked_task = await until(ws, "task.updated", state="done")
            assert s._awaiting_clarification is not None

            await send(ws, "input.text.append", text=daily_req)
            c2 = (await until(ws, "computer.commands"))["cmds"][0]
            await ack(ws, c2)
            new_task = await until(ws, "task.updated", state="done")
            assert new_task["task_id"] != asked_task["task_id"]
            assert s._awaiting_clarification is None

    asyncio.run(run())
    assert "Task continuation context" not in seen[1][1]


def test_scenario_answer_plus_say_ends_as_asked_without_duplicate_turn():
    class AnswerSayProvider(FakeProvider):
        name = "answer-say"

        def __init__(self):
            self.calls = 0

        async def stream(self, messages, *a, **kw):
            self.calls += 1
            yield 'answer "詳情..."\nsay "可以繼續嗎？"\n'

    class NoopExecutor:
        held = SimpleNamespace(keys=[], button=None)
        killswitch = SimpleNamespace(stopped=False, reason="")

        def release_all(self):
            return []

        async def execute(self, cmd, frame):
            return SimpleNamespace(error=None, events=[], posted_t=0.0, posted_client_t=None, inspect_frame=None)

    async def run():
        ring = FrameRing(4)
        clock = SessionClock()
        ring.push(Frame(jpeg=b"x", width=800, height=600, t=clock.now(), seq=1))
        provider = AnswerSayProvider()
        brain = Brain(
            provider=provider,
            decider=None,
            ring=ring,
            executor=NoopExecutor(),
            gate=SafetyGate(decider=None, live=False),
            clock=clock,
            config=BrainConfig(max_turns=6, dry_run=False, verify_done=False),
        )
        return await brain.run("檢查狀態"), provider.calls

    result, calls = asyncio.run(run())
    assert result.status == "asked"
    assert result.turns == 1
    assert calls == 1


def test_scenario_repeated_micro_inspect_injects_wide_crop_nudge():
    seen: list[str] = []
    script = [["inspect 0 40 200 70"], ["inspect 0 90 200 70"], ['done "ok"']]

    class InspectProvider(FakeProvider):
        name = "inspector"

        async def stream(self, messages, *a, **kw):
            seen.append(messages[-1].content)
            for line in script[min(len(seen), len(script)) - 1]:
                yield line + "\n"

    class NoopExecutor:
        held = SimpleNamespace(keys=[], button=None)
        killswitch = SimpleNamespace(stopped=False, reason="")

        def release_all(self):
            return []

        async def execute(self, cmd, frame):
            return SimpleNamespace(error=None, events=[], posted_t=0.0, posted_client_t=None, inspect_frame=None)

    async def run():
        ring = FrameRing(4)
        clock = SessionClock()
        ring.push(Frame(jpeg=b"x", width=800, height=600, t=clock.now(), seq=1))
        brain = Brain(
            provider=InspectProvider(),
            decider=None,
            ring=ring,
            executor=NoopExecutor(),
            gate=SafetyGate(decider=None, live=False),
            clock=clock,
            config=BrainConfig(max_turns=6, dry_run=False, verify_done=False),
        )
        return await brain.run("檢查 Terminal")

    result = asyncio.run(run())
    assert result.status == "done"
    assert len(seen) == 3
    assert "Do NOT keep slicing tiny overlapping strips" in seen[2]
