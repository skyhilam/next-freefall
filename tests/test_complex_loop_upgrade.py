"""Offline regressions for the complex-task planner loop upgrade (P1 + P2 + P3):
1. Working memory preserves subtask checklist ([done]/[todo]), key facts (note),
   and earlier completed actions when confirmed commands exceed 12.
2. Progress-driven turn budget extends beyond max_turns when making verified
   progress (up to max_progress_turns), while max_progress_turns=0 keeps exact
   fixed max_turns behavior.
3. 2-turn oscillation (A -> B -> A -> B -> A -> B) warns then stops early as stuck,
   and 4 consecutive no-progress turns stop early as stuck when progress budget
   is enabled.
4. is_multistep_task matches CJK/English multi-step commands and stays False for
   simple 1-step commands; early_done is skipped for multi-step tasks and open
   subtasks, while still firing for simple 1-step tasks.
5. Session.brain() wires DRIVE_PROGRESS_TURNS / BACKGROUND_PROGRESS_TURNS only
   when cfg.max_turns == 0, and diagnostics record pure numeric counters with
   zero private text leakage.
"""

from __future__ import annotations

import asyncio
import json
from io import BytesIO
from types import SimpleNamespace

from PIL import Image

from freefall.act.executor import ExecResult
from freefall.act.quartz import DryRunBackend
from freefall.brain.loop import Brain, BrainConfig
from freefall.clock import SessionClock
from freefall.config import BACKGROUND_PROGRESS_TURNS, DRIVE_PROGRESS_TURNS, Config
from freefall.decide.local import LocalDecider
from freefall.providers.fake import FakeProvider
from freefall.safety.gate import SafetyGate
from freefall.tasks import TaskStore
from freefall.tasks.routing import is_multistep_task
from freefall.types import Frame

from test_brain import _clicks, _live, make
from test_task_updates import session as server_session


def _jpeg_frame(color: tuple[int, int, int], seq: int, t: float, *, changed: bool = True) -> Frame:
    buf = BytesIO()
    Image.new("RGB", (1280, 800), color).save(buf, "JPEG")
    return Frame(buf.getvalue(), 1280, 800, t, seq=seq, changed=changed)


class _ChangingExecutor:
    """Fake live executor that optionally advances the frame ring on every command."""

    def __init__(self, ring, *, change_screen: bool = True, error: str | None = None):
        self.ring = ring
        self.change_screen = change_screen
        self.error = error
        self.backend = DryRunBackend()
        self.held = SimpleNamespace(keys=[], button=None)
        self.killswitch = SimpleNamespace(stopped=False, reason="")
        self._seq = 10
        self.commands = []

    async def execute(self, cmd, frame):
        self.commands.append(cmd)
        if self.error:
            return ExecResult(cmd, error=self.error)
        if self.change_screen:
            self._seq += 1
            c = ((self._seq * 37) % 255, (self._seq * 73) % 255, (self._seq * 19) % 255)
            self.ring.push(_jpeg_frame(c, seq=self._seq, t=float(self._seq), changed=True))
        return ExecResult(cmd, posted_t=float(self._seq))

    def release_all(self):
        return []


def test_is_multistep_task_classification():
    for multi in (
        "好，把舊的terminal逐一放返去新戈度，如果多就開另一個新，以 1 開 4 咁管理",
        "先查狀態再改檔",
        "Open Terminal and then split it into four panes",
        "Move each window one by one",
    ):
        assert is_multistep_task(multi), multi

    for simple in (
        "",
        "open Safari",
        "click the button",
        "search for Jev",
        "開 Safari",
        "幫我睇吓呢個",
    ):
        assert not is_multistep_task(simple), simple


def test_working_memory_keeps_checklist_facts_and_overflow_history():
    scripts = [
        'task add "Step A"\ntask add "Step B"\nnote "PID 42 active"\nclick 10 10\n',
        'task done 2\nclick 20 20\nclick 30 30\nclick 40 40\nclick 50 50\nclick 60 60\n',
        'click 70 70\nclick 80 80\nclick 90 90\nclick 100 100\nclick 110 110\nclick 120 120\n',
        'done "finished"\n',
    ]
    brain, provider, _, _ = make(
        scripts,
        dry_run=True,
        verify_done=False,
        max_turns=6,
        early_done_threshold=None,
    )
    res = asyncio.run(brain.run("do complex job"))
    assert res.status == "done"

    turn2_ctx = provider.calls[1]["messages"][1].content
    assert "Working memory (verified progress & facts so far; do not repeat completed items):" in turn2_ctx
    assert "[todo] #2 Step A" in turn2_ctx
    assert "[todo] #3 Step B" in turn2_ctx
    assert "Key facts: PID 42 active" in turn2_ctx

    turn4_ctx = provider.calls[3]["messages"][1].content
    assert "[done] #2 Step A" in turn4_ctx
    assert "[todo] #3 Step B" in turn4_ctx
    assert "Earlier completed actions (before last 12):" in turn4_ctx
    assert "click 10 10" in turn4_ctx


def test_progress_turn_budget_extends_on_verified_progress_and_keeps_fixed_default():
    scripts = [f"click {100 + i * 20} 200\n" for i in range(5)] + ['done "all done"\n']

    # With max_progress_turns=4: progresses smoothly past max_turns=4 and finishes on turn 6.
    brain, _, _, _ = _live("done \"unused\"\n", max_turns=4)
    brain.provider = FakeProvider(script=scripts)
    brain.executor = _ChangingExecutor(brain.ring, change_screen=True)
    brain.gate = SafetyGate(LocalDecider(), live=True, confirmations=False)
    brain.cfg.max_progress_turns = 4
    brain.cfg.early_done_threshold = None
    brain.cfg.verify_done = False
    res = asyncio.run(brain.run("do 5 steps"))
    assert res.status == "done"
    assert res.turns == 6
    assert res.progress_turns == 2

    # With default max_progress_turns=0: stops strictly at max_turns=4.
    brain_fixed, _, _, _ = _live("done \"unused\"\n", max_turns=4)
    brain_fixed.provider = FakeProvider(script=scripts)
    brain_fixed.executor = _ChangingExecutor(brain_fixed.ring, change_screen=True)
    brain_fixed.gate = SafetyGate(LocalDecider(), live=True, confirmations=False)
    brain_fixed.cfg.max_progress_turns = 0
    brain_fixed.cfg.early_done_threshold = None
    res_fixed = asyncio.run(brain_fixed.run("do 5 steps"))
    assert res_fixed.status == "max_turns"
    assert res_fixed.turns == 4
    assert res_fixed.progress_turns == 0


def test_oscillation_and_no_progress_stop_early():
    # A -> B -> A -> B -> A -> B oscillates and stops early as stuck (turn 6 < max_turns 10).
    osc = ["click 100 100\n", "click 300 300\n"] * 5
    brain, _, _, _ = _live("done \"unused\"\n", max_turns=10)
    brain.provider = FakeProvider(script=osc)
    brain.executor = _ChangingExecutor(brain.ring, change_screen=True)
    brain.gate = SafetyGate(LocalDecider(), live=True, confirmations=False)
    brain.cfg.max_progress_turns = 10
    brain.cfg.early_done_threshold = None
    res = asyncio.run(brain.run("do job"))
    assert res.status == "stuck"
    assert "oscillating" in (res.error or "")
    assert res.turns == 5
    # Turn 5 got the warning after turn 4 completed A -> B -> A -> B.
    assert any("oscillating between two action sets" in m.content for m in brain.provider.calls[4]["messages"])

    # 4 consecutive stalled turns (no screen change) stop early as stuck.
    stalled_scripts = [f"click {100 + i * 30} 150\n" for i in range(8)]
    brain2, _, _, _ = _live("done \"unused\"\n", max_turns=10)
    brain2.provider = FakeProvider(script=stalled_scripts)
    brain2.executor = _ChangingExecutor(brain2.ring, change_screen=False)
    brain2.gate = SafetyGate(LocalDecider(), live=True, confirmations=False)
    brain2.cfg.max_progress_turns = 10
    brain2.cfg.early_done_threshold = None
    res2 = asyncio.run(brain2.run("do job"))
    assert res2.status == "stuck"
    assert "no measurable progress" in (res2.error or "")
    assert res2.turns == 4


def test_early_done_skipped_for_multistep_and_open_subtasks_but_runs_for_simple():
    class _AlwaysDoneDecider(LocalDecider):
        def __init__(self):
            super().__init__()
            self.step_done_calls = 0

        async def decide(self, questions, *, text="", images=(), state=None):
            from freefall.decide.base import Answer

            out = []
            for q in questions:
                if q.name == "step_done":
                    self.step_done_calls += 1
                    out.append(Answer(q.name, q.kind, probability=0.95, backend="spy"))
                else:
                    out.append(Answer(q.name, q.kind, score=0, backend="spy"))
            return out

    # Multi-step prompt skips early_done on turn 2.
    dec_multi = _AlwaysDoneDecider()
    brain_m, _, _, _ = _live("done \"unused\"\n", max_turns=3)
    brain_m.provider = FakeProvider(script=["click 100 100\n", "click 200 200\n", 'done "all done"\n'])
    brain_m.decider = dec_multi
    brain_m.executor = _ChangingExecutor(brain_m.ring, change_screen=True)
    brain_m.gate = SafetyGate(LocalDecider(), live=True, confirmations=False)
    brain_m.cfg.early_done_threshold = 0.8
    res_m = asyncio.run(brain_m.run("Open Terminal and then split it into four panes"))
    assert res_m.status == "done"
    assert brain_m._early_done_skipped is True
    assert dec_multi.step_done_calls == 1  # only final _verify_done

    # Open subtask checklist also skips early_done on turn 2.
    dec_sub = _AlwaysDoneDecider()
    brain_s, _, _, _ = _live("done \"unused\"\n", max_turns=3)
    brain_s.provider = FakeProvider(script=['task add "sub 1"\nclick 100 100\n', 'task done 2\ndone "ok"\n'])
    brain_s.decider = dec_sub
    brain_s.executor = _ChangingExecutor(brain_s.ring, change_screen=True)
    brain_s.gate = SafetyGate(LocalDecider(), live=True, confirmations=False)
    brain_s.cfg.early_done_threshold = 0.8
    res_s = asyncio.run(brain_s.run("finish task"))
    assert res_s.status == "done"
    assert brain_s._early_done_skipped is True
    assert dec_sub.step_done_calls == 1

    # Simple 1-step prompt still fires early_done after turn 1 mutation.
    dec_simple = _AlwaysDoneDecider()
    brain_1, _, _, _ = _live("done \"unused\"\n", max_turns=3)
    brain_1.provider = FakeProvider(script=["click 100 100\n", "click 200 200\n"])
    brain_1.decider = dec_simple
    brain_1.executor = _ChangingExecutor(brain_1.ring, change_screen=True)
    brain_1.gate = SafetyGate(LocalDecider(), live=True, confirmations=False)
    brain_1.cfg.early_done_threshold = 0.8
    res_1 = asyncio.run(brain_1.run("click the button"))
    assert res_1.status == "done"
    assert brain_1._early_done_skipped is False
    assert "without another planner turn" in res_1.summary
    assert res_1.turns == 1


def test_session_wires_progress_turns_and_zero_leak_numeric_diagnostics(tmp_path, monkeypatch):
    diag_file = tmp_path / "recent-runs.jsonl"
    monkeypatch.setenv("FREEFALL_DIAGNOSTICS_PATH", str(diag_file))

    async def run():
        async with server_session() as s:
            s.modes = {"dry-run", "drive", "background"}
            s.cfg.max_turns = 0
            s.mode = "drive"
            assert s.brain(model=FakeProvider([])).cfg.max_progress_turns == DRIVE_PROGRESS_TURNS
            s.mode = "background"
            assert s.brain(model=FakeProvider([])).cfg.max_progress_turns == BACKGROUND_PROGRESS_TURNS
            s.cfg.max_turns = 7
            s.mode = "drive"
            assert s.brain(model=FakeProvider([])).cfg.max_progress_turns == 0

            # Run a real Session.plan dry-run with a rejected line and a note to confirm counters & zero-leak.
            s.mode = "dry-run"
            s.cfg.max_turns = 0
            s.ring.push(_jpeg_frame((255, 255, 255), seq=1, t=1.0))
            b = s.brain(model=FakeProvider(script=["click 99999 99999\n", 'note "SECRET_FACT"\ndone "ok"\n']))
            b.cfg.verify_done = False
            b.cfg.early_done_threshold = None
            t = s.tasks.add("first check status then click ok")
            await s.plan(b, t)

    asyncio.run(run())
    raw = diag_file.read_text(encoding="utf-8")
    assert "SECRET_FACT" not in raw
    assert "99999" not in raw
    entry = json.loads(raw.strip().splitlines()[-1])
    assert entry["rejected_turns"] == 1
    assert entry["confirm_count"] == 0
    assert entry["progress_turns"] == 0
    assert isinstance(entry["max_dispatch_ms"], (int, float))
    assert entry["early_done_skipped"] is False
