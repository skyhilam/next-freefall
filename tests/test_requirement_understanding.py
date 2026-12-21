"""Offline regressions for requirement understanding, context preservation, and failure honesty.

All tests run offline with fake providers and in-memory WebSockets; no live replies are sent.
"""

from __future__ import annotations

import asyncio
from types import SimpleNamespace

import pytest

from brain_host import as_brain_host
from freefall import instant
from freefall.brain import Brain, BrainConfig
from freefall.brain.prompt import system_prompt
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.providers.fake import FakeProvider
from freefall.safety import SafetyGate
from freefall.server.session import history_hint
from freefall.tasks.routing import classify_busy_input, is_revision_or_continuation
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


@pytest.mark.parametrize(
    "text",
    [
        "你幫我回覆一下 terminal agy 既問題",
        "open Terminal 睇吓上邊",
        "open Safari 搵 GitHub",
        "open TextEdit 寫一行字",
        "open Terminal 不要改檔",
        "open Terminal don't edit",
        "type 你好，唔好按發送",
        "type hello don't send",
        "type hello 然後不要按送出",
    ],
)
def test_instant_match_does_not_swallow_cantonese_mixed_or_negated_requests(text):
    assert instant.match(text, platform="macos", app="Safari") is None


def test_instant_match_preserves_valid_apps_shortcuts_and_quoted_text():
    assert instant.match("open Notes.", platform="macos", app="Finder") == instant.Intent("open", text="Notes")
    assert instant.match("open Visual Studio Code", platform="macos", app="Finder") == instant.Intent(
        "open", text="Visual Studio Code"
    )
    assert instant.match("open 微信", platform="macos", app="Finder") == instant.Intent("open", text="微信")
    assert instant.match("碌落", platform="macos", app="Safari") == instant.Intent("scroll", dy=3 * instant.NOTCH_PX)
    assert instant.match("開新分頁", platform="macos", app="Safari") == instant.Intent("press", keys=("cmd", "t"))
    assert instant.match('type "你好，唔好按發送"', platform="macos", app="TextEdit") == instant.Intent(
        "type", text="你好，唔好按發送"
    )


def test_prompts_and_history_hint_cover_cantonese_constraints_and_anaphora():
    prompt = system_prompt(language="yue", app_client=True)
    norm_prompt = " ".join(prompt.split())
    for phrase in (
        "Distinguish read-only checks/questions",
        "Strictly obey every explicit constraint and negation",
        "stale_target",
        "Never auto-send/submit a reply without clear authorization",
        "唔好/唔使/唔洗=do not or no need",
        "淨係/剩係=only",
        "呢個/嗰個/佢=this/that/it",
        "分頁=tab",
        "回覆/答=reply",
        "試多次/再試=try again",
    ):
        assert phrase in norm_prompt
    hint = history_hint([("開呢個檔案", "已開啟", True)])
    for word in ("呢個", "嗰個", "佢", "剛才嗰個"):
        assert word in hint


def test_classify_busy_input_keeps_negated_corrections_as_updates():
    assert classify_busy_input("之後幫我唔使改檔，淨係睇狀態", "檢查 Terminal 狀態") == "update"
    assert classify_busy_input("之後改用第二個分頁", "回覆 agy") == "update"
    assert classify_busy_input("之後幫我開 Calendar", "檢查 Terminal 狀態") == "queue"


@pytest.mark.parametrize(
    "text",
    [
        "唔好撳發送，淨係打字",
        "唔使改檔，淨係睇狀態",
        "改返 TextEdit",
        "don't send it, only draft",
        "淨係睇唔好改",
    ],
)
def test_revision_or_continuation_matches_corrections_and_retries(text):
    assert is_revision_or_continuation(text) is True


@pytest.mark.parametrize(
    "text",
    [
        "Open Safari",
        "HANDOFF ONLY",
        "在 TextEdit 輸入 ABC",
        "算啦，開 TextEdit",
        "不要繼續，開 Safari",
    ],
)
def test_revision_or_continuation_rejects_unrelated_or_pivot_tasks(text):
    assert is_revision_or_continuation(text) is False


def test_mid_task_user_update_persists_across_multiple_turns():
    seen: list[str] = []

    class UpdatingProvider(FakeProvider):
        name = "updating"

        async def stream(self, messages, *a, **kw):
            seen.append(messages[-1].content)
            if len(seen) == 1:
                yield "wait 10\n"
            elif len(seen) == 2:
                yield "wait 10\n"
            else:
                yield 'done "kept constraint"\n'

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
            provider=UpdatingProvider(),
            decider=None,
            ring=ring,
            executor=NoopExecutor(),
            gate=SafetyGate(decider=None, live=False),
            clock=clock,
            config=BrainConfig(max_turns=5, dry_run=True, verify_done=False),
        )
        # Apply mid-task update right after turn 1 starts context build.
        orig_execute = brain.executor.execute

        async def execute_with_update(cmd, frame):
            if len(seen) == 1:
                brain.apply_user_update("唔好撳發送，淨係打草稿", source="typed")
            return await orig_execute(cmd, frame)

        brain.executor.execute = execute_with_update
        return await brain.run("回覆 agy 既問題")

    res = asyncio.run(run())
    assert res.status == "done"
    assert len(seen) == 3
    for ctx in (seen[1], seen[2]):
        assert "Latest user updates/corrections" in ctx
        assert "唔好撳發送，淨係打草稿" in ctx


def test_session_clarification_preserves_goal_question_and_override_precedence(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(
        monkeypatch,
        [
            ['say "你指邊個分頁或者邊條問題？"'],
            ['done "prepared draft only"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="你幫我回覆一下 terminal agy 既問題")
            c1 = (await until(ws, "computer.commands"))["cmds"][0]
            assert c1["line"].startswith("say ")
            await ack(ws, c1)
            await until(ws, "task.updated", state="done")
            await send(ws, "input.text.append", text="第二個分頁，淨係寫草稿唔好發送")
            c2 = (await until(ws, "computer.commands"))["cmds"][0]
            assert c2["line"] == 'done "prepared draft only"'
            await ack(ws, c2)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    ctx = seen[1][1]
    assert "overriding conflicting earlier details" in ctx
    assert "Original goal: 你幫我回覆一下 terminal agy 既問題" in ctx
    assert "Question asked: 你指邊個分頁或者邊條問題？" in ctx
    assert "User follow-up: 第二個分頁，淨係寫草稿唔好發送" in ctx


def test_read_only_request_completes_without_mutating_commands(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    sent_lines: list[str] = []
    planner(
        monkeypatch,
        [["inspect 10 10 80 40", 'done "分支係 main"']],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="只睇 Terminal 顯示邊個分支，唔好改任何嘢")
            c1 = (await until(ws, "computer.commands"))["cmds"][0]
            sent_lines.append(c1["line"])
            await ack(ws, c1)
            c2 = (await until(ws, "computer.commands"))["cmds"][0]
            sent_lines.append(c2["line"])
            await ack(ws, c2)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert sent_lines == ["inspect 10 10 80 40", 'done "分支係 main"']


def test_direct_execution_retries_after_stale_target_and_finishes(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(
        monkeypatch,
        [
            ["click 40 30"],
            ["click 40 30", 'type "pwd"', 'done "typed pwd"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="幫我切去 Terminal 並輸入 pwd")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, first, "stale_target")
            await ws.send(frame(18))
            await send(ws, "media.frame.meta", seq=18, display=7)
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == "click 40 30"
            await ack(ws, second)
            third = (await until(ws, "computer.commands"))["cmds"][0]
            assert third["line"] == 'type "pwd"'
            await ack(ws, third)
            await ws.send(frame(19, color="black"))
            await send(ws, "media.frame.meta", seq=19, display=7)
            fourth = (await until(ws, "computer.commands"))["cmds"][0]
            assert fourth["line"] == 'done "typed pwd"'
            await ack(ws, fourth)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert "stale_target" in seen[1][1]


def test_genuine_ambiguity_asks_without_mutating_or_sending(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    sent_lines: list[str] = []
    planner(
        monkeypatch,
        [
            ["inspect 10 10 80 40"],
            ['say "未見到佢有提問。你指邊個分頁或者邊條問題？"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="你幫我回覆一下 terminal agy 既問題")
            c1 = (await until(ws, "computer.commands"))["cmds"][0]
            sent_lines.append(c1["line"])
            await ack(ws, c1)
            c2 = (await until(ws, "computer.commands"))["cmds"][0]
            sent_lines.append(c2["line"])
            await ack(ws, c2)
            t = await until(ws, "task.updated", state="done")
            assert t["id"] if "id" in t else True
            assert s._awaiting_clarification is not None

    asyncio.run(run())
    assert sent_lines == ["inspect 10 10 80 40", 'say "未見到佢有提問。你指邊個分頁或者邊條問題？"']


def test_done_after_unrecovered_failure_is_refused_then_unverified(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(
        monkeypatch,
        [
            ["click 40 30"],
            ['done "已回覆完畢"'],
            ['done "已回覆完畢"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="回覆 agy")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, first, "stale_target")
            await ws.send(frame(18))
            await send(ws, "media.frame.meta", seq=18, display=7)
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == 'done "已回覆完畢"'
            await ack(ws, second)
            third = (await until(ws, "computer.commands"))["cmds"][0]
            assert third["line"] == 'done "已回覆完畢"'
            await ack(ws, third)
            err = await until(ws, "error", code="unverified")
            assert "failed action" in err["message"]
            await until(ws, "task.updated", state="stopped")

    asyncio.run(run())
    assert "stale_target" in seen[2][1]
    assert "Do NOT claim completion" in seen[2][1]


def test_failure_cleared_by_subsequent_success_allows_done(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(
        monkeypatch,
        [
            ["focus #7"],
            ["click 40 30", 'done "recovered"'],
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
            await send(ws, "input.text.append", text="focus editor")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, first, "ax_focus_failed")
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == "click 40 30"
            await ack(ws, second)
            await ws.send(frame(18, color="black"))
            await send(ws, "media.frame.meta", seq=18, display=7)
            third = (await until(ws, "computer.commands"))["cmds"][0]
            assert third["line"] == 'done "recovered"'
            await ack(ws, third)
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert len(seen) == 2


def test_failure_followed_by_honest_blocker_say_ends_as_asked(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(
        monkeypatch,
        [
            ["click 40 30"],
            ['say "點唔到目標，請確認視窗"'],
        ],
        seen,
    )

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="回覆 agy")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, first, "stale_target")
            await ws.send(frame(18))
            await send(ws, "media.frame.meta", seq=18, display=7)
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"] == 'say "點唔到目標，請確認視窗"'
            await ack(ws, second)
            await until(ws, "task.updated", state="done")
            assert s._awaiting_clarification is not None
            assert s._awaiting_clarification[2] == "點唔到目標，請確認視窗"

    asyncio.run(run())
    assert len(seen) == 2
