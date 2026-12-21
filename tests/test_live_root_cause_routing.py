"""Root-cause regressions for Live <-> Planner architecture (22:44-22:46 run):
1. Startup context sent ONLY when a pending clarification or active task exists.
2. Live delegate resumes _awaiting_clarification via allow_followup=True while
   staying user=False (never enters user_tasks).
3. _watch_delegate gives reply-routing guidance when delegated task ends 'asked'.
4. Partial streaming transcript_in(final=False) does not false-block tool_act,
   while finalized incomplete utterances still block.
5. Immediate delegate escalation on complex apps (Terminal), failure #2 escalation
   on generic apps, fail-fast delegate_required short-circuit after 3 same-turn
   (or 4 cross-turn) failures, no escalation on safety denial, reset on success.
6. Resolver._choose filters out AXCloseButton / window controls unless named.
7. Zero-leak error_code recorded in tool_calls, recent-runs.jsonl, and brain.log
   (tool_errs=...).
"""

from __future__ import annotations

import asyncio
import json
from io import BytesIO
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from PIL import Image

from freefall.decide.base import Answer
from freefall.live.agent import LIVE_PROMPT, LiveAgent, LiveEvent, live_prompt
from freefall.live.resolve import Resolver
from freefall.server import session as session_mod
from freefall.types import Frame

from test_task_updates import session as server_session


def _frame() -> Frame:
    buf = BytesIO()
    Image.new("RGB", (1280, 800), "white").save(buf, "JPEG")
    return Frame(buf.getvalue(), 1280, 800, 1.0, seq=1)


def _dummy_backend():
    class _Backend:
        name = "gemini-live:test-model"
        model = "test-model"
        max_fps = 1.0
        prefers_crops = False
        full_duplex = False

        def __init__(self):
            self.sent_texts: list[str] = []

        async def connect(self, system, tools):
            return None

        async def send_audio(self, pcm, rate):
            return None

        async def send_frame(self, frame, note=""):
            return True

        async def send_text(self, text):
            self.sent_texts.append(text)

        async def send_tool_result(self, call_id, name, result):
            return None

        async def events(self):
            if False:
                yield None  # pragma: no cover

        async def close(self):
            return None

    return _Backend()


def test_live_startup_context_only_when_pending_or_active():
    async def run():
        # Idle session -> sends nothing.
        async with server_session() as s:
            backend = _dummy_backend()
            agent = LiveAgent(s, backend, None, None)
            await agent.start()
            assert backend.sent_texts == []
            await agent.close()

        # Pending clarification -> sends [Freefall context] pointing to delegate.
        async with server_session() as s:
            t = s.tasks.add("搬 7 個舊 AGY 入 tmux")
            s.asked.add(t.id)
            s._awaiting_clarification = (t.id, t.title, "可以繼續嗎？", ["tmux new-window"], "drive", 0.0)
            backend = _dummy_backend()
            agent = LiveAgent(s, backend, None, None)
            await agent.start()
            assert len(backend.sent_texts) == 1
            msg = backend.sent_texts[0]
            assert "[Freefall context]" in msg
            assert "可以繼續嗎？" in msg
            assert "task(op='delegate'" in msg
            assert "do NOT use act" in msg
            await agent.close()

        # Active planner task -> sends active task guidance.
        async with server_session() as s:
            t = s.tasks.add("跑測試")
            s.current = t.id
            s.planning = SimpleNamespace(task="跑測試")
            s.turn_busy = lambda: True
            backend = _dummy_backend()
            agent = LiveAgent(s, backend, None, None)
            await agent.start()
            assert len(backend.sent_texts) == 1
            msg = backend.sent_texts[0]
            assert "[Freefall context] Active planner task" in msg
            assert "task(op='update'" in msg
            await agent.close()

    asyncio.run(run())


def test_live_delegate_resumes_awaiting_clarification_without_becoming_user_task():
    async def run():
        async with server_session() as s:
            s.modes = {"dry-run", "drive"}
            s.mode = "drive"
            s.consent = True
            s.cfg.provider = "openai:gpt-6.3-astra"
            s.require_key = lambda *_: None
            t = s.tasks.add("搬舊 Terminal 入 tmux")
            s.asked.add(t.id)
            s._awaiting_clarification = (t.id, t.title, "可以繼續嗎？", ["opened AGY-2"], "drive", s.clock.now())
            captured = {}

            def fake_brain(provider=None, decider=None, planning=False, model=None):
                b = SimpleNamespace(hints=[], private_hints=[], cfg=SimpleNamespace(guide=False, dry_run=True))
                captured["brain"] = b
                return b

            async def fake_plan(b, task_row, routine=None, run_text=None):
                captured["task_id"] = task_row.id
                captured["run_text"] = run_text

            s.brain = fake_brain
            s.plan = fake_plan
            backend = _dummy_backend()
            agent = LiveAgent(s, backend, None, None)

            res = await agent.tool_task("delegate", "可以繼續")
            await asyncio.gather(*list(agent.tasks), return_exceptions=True)
            assert res["ok"] is True
            assert res["task_id"] == t.id
            assert t.id not in s.user_tasks
            assert s._awaiting_clarification is None
            assert captured["task_id"] == t.id
            assert "clarification: 可以繼續" in (captured["run_text"] or "")
            assert any("opened AGY-2" in h for h in captured["brain"].hints)

    asyncio.run(run())


def test_watch_delegate_guides_reply_when_asked():
    async def run():
        async with server_session() as s:
            t = s.tasks.add("搬 AGY")
            s.tasks.note("可以繼續嗎？", t.id)
            s.tasks.done(t.id)
            s.asked.add(t.id)
            s.job = None
            backend = _dummy_backend()
            agent = LiveAgent(s, backend, None, None)
            await agent._watch_delegate(t.id)
            assert len(backend.sent_texts) == 1
            msg = backend.sent_texts[0]
            assert "needs user reply" in msg
            assert "task(op='delegate'" in msg

    asyncio.run(run())


def test_partial_transcript_does_not_block_act_but_final_incomplete_does():
    async def run():
        async with server_session() as s:
            s.ring.push(_frame(), seq=1)
            s.live_act = AsyncMock(return_value=['type "hi" (ok)'])
            resolver = SimpleNamespace(find=AsyncMock(return_value=None), stats={})
            agent = LiveAgent(s, _dummy_backend(), resolver, None)

            # Partial streaming fragment should NOT block native-audio tool_act.
            await agent._on_event(LiveEvent("activity", active=True))
            await agent._on_event(LiveEvent("transcript_in", text="幫我", final=False))
            r_partial = await agent.tool_act(['type "hi"'])
            assert r_partial["ok"] is True
            s.live_act.assert_awaited_once()

            # Finalized incomplete utterance MUST still block.
            s.live_act.reset_mock()
            await agent._on_event(LiveEvent("transcript_in", text="幫我開", final=True))
            r_final = await agent.tool_act(['type "hi"'])
            assert r_final["ok"] is False
            assert "incomplete" in r_final["error"].lower()
            s.live_act.assert_not_awaited()

    asyncio.run(run())


def test_act_escalation_terminal_immediate_short_circuit_denial_and_reset():
    async def run():
        # Complex app (Terminal): failure #1 immediately recommends delegate.
        async with server_session() as s:
            s.ring.push(_frame(), seq=1)
            s.state = {"frontmost_app": "Terminal"}
            resolver = SimpleNamespace(find=AsyncMock(return_value=None), stats={})
            agent = LiveAgent(s, _dummy_backend(), resolver, None)
            r1 = await agent.tool_act(['click @"pane 1"'])
            assert r1["ok"] is False
            assert r1.get("recommended_tool") == "task"
            assert r1.get("recommended_op") == "delegate"
            assert "STOP retrying act" in r1["error"]

            # Noisy VAD start does NOT wipe _act_fail_streak.
            await agent._on_event(LiveEvent("activity", active=True))
            assert agent._act_fail_streak == 1

            # 2 more failures in same turn -> streak=3 -> next mutating call short-circuits.
            await agent.tool_act(['click @"pane 2"'])
            await agent.tool_act(['click @"pane 3"'])
            assert agent._act_fail_streak == 3
            s.live_act = AsyncMock(return_value=["click 1 2 (ok)"])
            r_sc = await agent.tool_act(['type "echo hi"'])
            assert r_sc["ok"] is False
            assert r_sc["error"].startswith("delegate_required:")
            assert r_sc.get("recommended_op") == "delegate"
            s.live_act.assert_not_awaited()

            # Successful delegate resets streak.
            s.start = AsyncMock(return_value={"task_id": 99, "state": "active"})
            s.job = None
            rd = await agent.tool_task("delegate", "run command in Terminal")
            assert rd["ok"] is True
            assert agent._act_fail_streak == 0
            await asyncio.gather(*list(agent.tasks), return_exceptions=True)

        # Cross-turn failures >= 4 also short-circuit; safety denial does NOT escalate or bump streak.
        async with server_session() as s:
            s.ring.push(_frame(), seq=1)
            s.state = {"frontmost_app": "TextEdit"}
            resolver = SimpleNamespace(find=AsyncMock(return_value=None), stats={})
            agent = LiveAgent(s, _dummy_backend(), resolver, None)
            s.live_act = AsyncMock(return_value=["click 10 10 (denied: closes window)"])
            r_den = await agent.tool_act(['type "close"'])
            assert r_den["ok"] is False
            assert "recommended_op" not in r_den
            assert agent._act_fail_streak == 0

            for turn_i in range(4):
                await agent._on_event(LiveEvent("transcript_in", text=f"try {turn_i}", final=True))
                await agent.tool_act([f'click @"missing {turn_i}"'])
            assert agent._act_fail_streak == 4
            r_cross = await agent.tool_act(['type "after 4"'])
            assert r_cross["ok"] is False
            assert r_cross["error"].startswith("delegate_required:")

        # Generic app: failure #1 does NOT recommend delegate; failure #2 does; success resets.
        async with server_session() as s:
            s.ring.push(_frame(), seq=1)
            s.state = {"frontmost_app": "Safari"}
            resolver = SimpleNamespace(find=AsyncMock(return_value=None), stats={})
            agent = LiveAgent(s, _dummy_backend(), resolver, None)
            g1 = await agent.tool_act(['click @"missing"'])
            assert g1["ok"] is False
            assert "recommended_op" not in g1
            g2 = await agent.tool_act(['click @"missing"'])
            assert g2["ok"] is False
            assert g2.get("recommended_op") == "delegate"
            s.live_act = AsyncMock(return_value=['type "ok" (ok)'])
            gs = await agent.tool_act(['type "ok"'])
            assert gs["ok"] is True
            assert agent._act_fail_streak == 0

    asyncio.run(run())


def test_resolver_choose_filters_window_controls_unless_named():
    cands = [
        {"role": "AXButton", "subrole": "AXCloseButton", "label": "close button", "x": 14, "y": 14, "w": 14, "h": 14},
        {"role": "AXButton", "title": "Continue", "x": 400, "y": 300, "w": 90, "h": 28},
    ]

    class _PickFirst:
        async def decide(self, questions):
            # Intentionally tries to choose option "1. ..."
            return [Answer("target", "choice", choice=questions[0].options[0], confidence=0.95)]

    async def run():
        resolver = Resolver(None, None, _frame, chooser=_PickFirst())
        # Generic query must NOT see AXCloseButton in options.
        picked = await resolver._choose("something blue", cands)
        assert picked is not None
        assert picked["title"] == "Continue"
        # Explicit close query keeps AXCloseButton eligible.
        picked_close = await resolver._choose("close button", cands)
        assert picked_close is not None
        assert picked_close.get("subrole") == "AXCloseButton"

    asyncio.run(run())


def test_live_error_codes_and_brain_log_summary_are_zero_leak(tmp_path, monkeypatch):
    diag_file = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag_file))
    logs: list[str] = []
    monkeypatch.setattr(session_mod, "log", lambda msg: logs.append(str(msg)))

    async def run():
        async with server_session() as s:
            s.ring.push(_frame(), seq=1)
            s.owner = True
            backend = _dummy_backend()
            resolver = SimpleNamespace(find=AsyncMock(return_value=None), stats={})
            with (
                patch("freefall.live.make_backend", return_value=backend),
                patch("freefall.live.fallbacks", return_value=[]),
            ):
                await s.live_start("gemini-live:test-model")
                s.live.resolver = resolver
                # Trigger not_found, raw_coords, and denied error codes.
                await s.live._tool(LiveEvent("tool_call", call_id="c1", name="act", args={"lines": ['click @"SECRET_EL"']}))
                await s.live._tool(LiveEvent("tool_call", call_id="c2", name="act", args={"lines": ["click 500 500"]}))
                s.live.live_act = None
                s.live_act = AsyncMock(return_value=["click 10 10 (denied: SECRET_REASON)"])
                await s.live._tool(LiveEvent("tool_call", call_id="c3", name="act", args={"lines": ['type "SECRET_TEXT"']}))
                await s.live_stop()

    asyncio.run(run())
    joined_logs = "\n".join(logs)
    assert "tool_errs=" in joined_logs
    assert "not_found:1" in joined_logs
    assert "raw_coords:1" in joined_logs
    assert "denied:1" in joined_logs
    for secret in ("SECRET_EL", "SECRET_REASON", "SECRET_TEXT"):
        assert secret not in joined_logs
    raw = diag_file.read_text(encoding="utf-8")
    for secret in ("SECRET_EL", "SECRET_REASON", "SECRET_TEXT"):
        assert secret not in raw
    entry = json.loads(raw.strip().splitlines()[-1])
    assert entry["steps"] == [
        {"verb": "act", "ok": False, "error_code": "not_found"},
        {"verb": "act", "ok": False, "error_code": "raw_coords"},
        {"verb": "act", "ok": False, "error_code": "denied"},
    ]


def test_prompts_define_live_vs_planner_division():
    assert "low-res 1 fps video" in LIVE_PROMPT.lower()
    assert 'default immediately to task(op="delegate", text=...) without trying act first' in LIVE_PROMPT.lower()
    assert "唔好用 act 硬試" in live_prompt("yue")


def test_live_delegate_and_update_route_bidirectionally_and_respect_safety():
    async def run():
        # Running planner task: delegate with revised text routes to in-place update,
        # while identical text deduplicates, and confirmation/acting still refuse.
        async with server_session() as s:
            t = s.tasks.add("check terminals")
            updates = []
            s.current = t.id
            s.planning = SimpleNamespace(
                task="check terminals",
                apply_user_update=lambda text, source="user": updates.append((text, source)) or True,
            )
            s.job = asyncio.create_task(asyncio.sleep(5))
            agent = LiveAgent(s, _dummy_backend(), None, None)
            try:
                dup = await agent.tool_task("delegate", "Check terminals!")
                assert dup["ok"] and dup.get("deduplicated") is True

                s.confirming.add("c1")
                blocked = await agent.tool_task("delegate", "also check AGY-2")
                assert not blocked["ok"] and "confirmation" in blocked["error"]
                s.confirming.clear()

                s.acting = True
                busy_r = await agent.tool_task("delegate", "also check AGY-2")
                assert not busy_r["ok"] and busy_r["error"].startswith("busy:")
                s.acting = False

                routed = await agent.tool_task("delegate", "also check AGY-2")
                assert routed["ok"] is True
                assert routed.get("updated") is True
                assert routed.get("routed_from_delegate") is True
                assert updates == [("also check AGY-2", "live")]
            finally:
                s.job.cancel()
                await asyncio.gather(s.job, return_exceptions=True)

        # Finished asked task with a zombie active subtask: op="update" routes to delegate & resumes!
        async with server_session() as s:
            s.modes = {"dry-run", "drive"}
            s.mode = "drive"
            s.consent = True
            s.cfg.provider = "openai:gpt-6.3-astra"
            s.require_key = lambda *_: None
            parent = s.tasks.add("搬舊 Terminal")
            s.tasks.done(parent.id)
            s.asked.add(parent.id)
            zombie = s.tasks.add("zombie substep", activate=True)
            assert s.tasks.active().id == zombie.id
            s._awaiting_clarification = (parent.id, parent.title, "邊四個？", [], "drive", s.clock.now())
            captured = {}

            def fake_brain(provider=None, decider=None, planning=False, model=None):
                b = SimpleNamespace(hints=[], private_hints=[], cfg=SimpleNamespace(guide=False, dry_run=True))
                captured["brain"] = b
                return b

            async def fake_plan(b, task_row, routine=None, run_text=None):
                captured["task_id"] = task_row.id
                captured["run_text"] = run_text

            s.brain = fake_brain
            s.plan = fake_plan
            agent = LiveAgent(s, _dummy_backend(), None, None)
            res = await agent.tool_task("update", "左上 next-freefall")
            await asyncio.gather(*list(agent.tasks), return_exceptions=True)
            assert res["ok"] is True
            assert res.get("routed_from_update") is True
            assert res["task_id"] == parent.id
            assert parent.id not in s.user_tasks
            assert captured["task_id"] == parent.id
            assert "clarification: 左上 next-freefall" in (captured["run_text"] or "")

    asyncio.run(run())


def test_session_plan_cleans_up_activated_subtask_and_prompt_forbids_substep_task_add(tmp_path, monkeypatch):
    from freefall.brain.prompt import SYSTEM_PROMPT
    from freefall.providers.fake import FakeProvider

    assert "do not call task add or task activate for substeps" in SYSTEM_PROMPT.lower()
    diag_file = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag_file))

    async def run():
        async with server_session() as s:
            s.modes = {"dry-run"}
            s.mode = "dry-run"
            s.request = AsyncMock(return_value={"ok": True})
            buf = BytesIO()
            Image.new("RGB", (1280, 800), (255, 255, 255)).save(buf, "JPEG")
            s.ring.push(Frame(buf.getvalue(), 1280, 800, 1.0, seq=1))
            b = s.brain(
                model=FakeProvider(
                    script=['task add "substep 1"\ntask add "later queued"\ntask activate 2\ndone "ok"\n']
                )
            )
            b.cfg.verify_done = False
            b.cfg.early_done_threshold = None
            parent = s.tasks.add("parent job")
            await s.plan(b, parent)
            assert s.tasks.active() is None
            assert s.tasks.get(2).status == "done"
            # Queued non-activated task stays queued untouched.
            assert s.tasks.get(3).status == "queued"

    asyncio.run(run())


def test_classify_live_error_granularity_and_task_op_logging(tmp_path, monkeypatch):
    from freefall.live.agent import _classify_live_error

    assert _classify_live_error("busy, stop the active task first") == "busy"
    assert _classify_live_error("busy: another action is running") == "busy"
    assert _classify_live_error("waiting for user confirmation on a risky action") == "confirmation_pending"
    assert _classify_live_error("delegate needs text") == "missing_text"
    assert _classify_live_error("update needs text") == "missing_text"
    assert _classify_live_error("bad arguments: unexpected kwarg") == "bad_args"
    assert _classify_live_error("no active task to update") == "no_active_task"
    assert _classify_live_error("unknown tool foo") == "unknown_tool"

    diag_file = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag_file))

    async def run():
        async with server_session() as s:
            s.owner = True
            backend = _dummy_backend()
            with (
                patch("freefall.live.make_backend", return_value=backend),
                patch("freefall.live.fallbacks", return_value=[]),
            ):
                await s.live_start("gemini-live:test-model")
                await s.live._tool(LiveEvent("tool_call", call_id="t1", name="task", args={"op": "delegate", "text": ""}))
                await s.live._tool(LiveEvent("tool_call", call_id="t2", name="task", args={"op": "update", "text": "SECRET_REPLY"}))
                await s.live_stop()

    asyncio.run(run())
    raw = diag_file.read_text(encoding="utf-8")
    assert "SECRET_REPLY" not in raw
    entry = json.loads(raw.strip().splitlines()[-1])
    assert entry["steps"] == [
        {"verb": "task:delegate", "ok": False, "error_code": "missing_text"},
        {"verb": "task:update", "ok": False, "error_code": "no_active_task"},
    ]
