"""Offline regression tests for dry-run preview semantics and safe stop reasons.

No network, no real models, no OS input: exercises Brain, Session and
WebSocket protocol frames against FakeProvider / FakeDecider / LocalDecider.
"""

import asyncio

import pytest

from brain_host import as_brain_host
from freefall.decide.fake import FakeDecider
from freefall.decide.local import LocalDecider
from freefall.providers.fake import FakeProvider
from freefall.server.session import DRY_RUN_PREVIEW_NOTE
from test_brain import make
from test_server import ack, client, send, until


def _install_planner(monkeypatch, lines):
    class Planner(FakeProvider):
        async def stream(self, *a, **kw):
            for line in lines:
                yield line + "\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Planner())
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")


async def _run_until_finished(ws, *, client_error=None):
    events = []
    async with asyncio.timeout(5):
        while True:
            import json

            ev = json.loads(await ws.recv())
            events.append(ev)
            kind, data = ev["type"], ev["data"]
            if kind == "computer.commands":
                for c in data["cmds"]:
                    if client_error is not None and c["line"].startswith("type "):
                        await send(
                            ws,
                            "computer.command.results",
                            results=[dict(cmd_id=c["cmd_id"], at=1, ok=False, error=client_error)],
                        )
                    else:
                        await ack(ws, c)
            elif kind == "confirm.request":
                await send(ws, "confirm.reply", confirm_id=data["confirm_id"], approved=False)
            elif kind == "task.updated" and data["state"] in ("done", "stopped"):
                return events, data


@pytest.mark.parametrize("decider_factory", [lambda: FakeDecider({"risk": 0, "step_done": 0.0}), LocalDecider])
def test_dry_run_low_step_done_and_local_decider_both_report_preview_without_error(monkeypatch, decider_factory):
    as_brain_host(monkeypatch, "macos")
    # Brain.run() itself still reports unverified when step_done is low (no bypass).
    brain, _, _, _ = make(['done "planned change"\n'], decider=FakeDecider({"risk": 0, "step_done": 0.0}))
    direct = asyncio.run(brain.run("preview task"))
    assert direct.status == "unverified" and direct.verified_p == 0.0

    _install_planner(monkeypatch, ['done "planned change"'])
    monkeypatch.setattr("freefall.server.session.get_decider", lambda *_: decider_factory())

    async def run():
        async with client(
            "dry-run", platform="macos", target_app="FixtureApp", capture="app", capabilities=["routines"]
        ) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "memory.set", text="context")
            await send(ws, "input.text.append", text="preview task")
            events, final = await _run_until_finished(ws)
            status = await s.call("task_status", id=final["task_id"])
            return events, final, status, list(s.history)

    events, final, status, history = asyncio.run(run())
    assert [e for e in events if e["type"] == "error"] == []
    assert final["state"] == "done"
    assert "routine" not in final
    assert final["notes"] == [f"{DRY_RUN_PREVIEW_NOTE}: planned change"]
    assert status["outcome"] == "preview"
    assert len(history) == 1
    assert history[0][1].startswith("dry-run preview only (nothing executed or verified); planned: planned change")


def test_non_dry_run_unverified_still_stops_with_error(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    _install_planner(monkeypatch, ['done "claimed done"'])
    monkeypatch.setattr("freefall.server.session.get_decider", lambda *_: FakeDecider({"risk": 0, "step_done": 0.0}))

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="live task")
            events, final = await _run_until_finished(ws)
            status = await s.call("task_status", id=final["task_id"])
            return events, final, status

    events, final, status = asyncio.run(run())
    errors = [e["data"] for e in events if e["type"] == "error"]
    assert len(errors) == 1 and errors[0]["code"] == "unverified"
    assert final["state"] == "stopped"
    assert final["notes"] == ["Not verified: claimed done"]
    assert status["outcome"] == "stopped"


def test_dry_run_safety_denial_and_errors_still_fail(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    _install_planner(monkeypatch, ['type "sudo rm -rf /"', 'done "should not run"'])
    monkeypatch.setattr("freefall.server.session.get_decider", lambda *_: FakeDecider({"risk": 0, "step_done": 0.0}))

    async def run():
        async with client("dry-run", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="dry run denied")
            events, final = await _run_until_finished(ws)
            status = await s.call("task_status", id=final["task_id"])
            return events, final, status

    events, final, status = asyncio.run(run())
    errors = [e["data"] for e in events if e["type"] == "error"]
    assert len(errors) == 1 and errors[0]["code"] == "stopped"
    assert errors[0]["message"] == "Task stopped: type denied by safety gate (dangerous shell text)"
    assert final["state"] == "stopped"
    assert status["outcome"] == "stopped"


SYNTHETIC_DOC = "PRIVATE_DOC_MARKER_9481"


@pytest.mark.parametrize(
    "line, client_error, expected_message",
    [
        (
            f'type "line1\\n{SYNTHETIC_DOC}"',
            None,
            "Task stopped: type was not confirmed (multiline text presses Return)",
        ),
        (
            f'type "sudo rm -rf / # {SYNTHETIC_DOC}"',
            None,
            "Task stopped: type denied by safety gate (dangerous shell text)",
        ),
        (
            f'type "{SYNTHETIC_DOC}"',
            "replacement_unverified",
            "Task stopped: type failed (replacement_unverified)",
        ),
    ],
)
def test_background_stop_reasons_distinguish_unconfirmed_denied_and_client_failure_without_leaking_text(
    monkeypatch, capsys, line, client_error, expected_message
):
    as_brain_host(monkeypatch, "macos")
    _install_planner(monkeypatch, [line])
    monkeypatch.setattr("freefall.server.session.get_decider", lambda *_: FakeDecider({"risk": 0, "step_done": 0.9}))

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="append note")
            return await _run_until_finished(ws, client_error=client_error)

    events, final = asyncio.run(run())
    errors = [e["data"] for e in events if e["type"] == "error"]
    stderr = capsys.readouterr().err
    assert len(errors) == 1 and errors[0]["code"] == "stopped"
    assert errors[0]["message"] == expected_message
    assert final["state"] == "stopped"
    assert final["notes"] == [expected_message]
    assert SYNTHETIC_DOC not in errors[0]["message"]
    assert SYNTHETIC_DOC not in " ".join(final["notes"])
    assert SYNTHETIC_DOC not in stderr


def test_openai_non_ascii_key_reports_clean_model_error_in_session(monkeypatch, capsys):
    as_brain_host(monkeypatch, "macos")
    masked = "sk-" + "pro" + ("\u2022" * 20) + "tail42"
    monkeypatch.setenv("OPENAI_API_KEY", masked)
    monkeypatch.setattr("freefall.server.session.get_decider", lambda *_: FakeDecider({"risk": 0, "step_done": 0.0}))

    def forbid_http(*args, **kwargs):
        raise AssertionError("network touched")

    monkeypatch.setattr("httpx.AsyncClient", forbid_http)

    async def run():
        async with client("dry-run", platform="macos") as (ws, s):
            s.cfg.provider = "openai:gpt-6.3-astra"
            await send(ws, "input.text.append", text="請預覽視窗")
            return await _run_until_finished(ws)

    events, final = asyncio.run(run())
    errors = [e["data"] for e in events if e["type"] == "error"]
    stderr = capsys.readouterr().err
    assert final["state"] == "stopped"
    assert len(errors) == 1
    message = errors[0]["message"]
    assert message.startswith("Model call failed (openai:gpt-6.3-astra): Re-enter the key in Settings > Models")
    assert "OpenAI API key contains non-ASCII characters" in message
    assert "UnicodeEncodeError" not in message
    for fragment in ("sk-pro", "\u2022", "tail42"):
        assert fragment not in message
        assert fragment not in " ".join(final["notes"])
        assert fragment not in stderr


def test_input_nack_records_takeover_and_escape_stop_notes(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    _install_planner(monkeypatch, ["click 10 10"])
    monkeypatch.setattr("freefall.server.session.get_decider", lambda *_: FakeDecider({"risk": 0, "step_done": 0.0}))

    async def run(scope):
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="open file")
            await until(ws, "computer.commands")
            await send(ws, "computer.input.nack", scope=scope, cmd_ids=[], released=[])
            return await until(ws, "task.updated", state="stopped")

    takeover = asyncio.run(run("user-input"))
    assert takeover["state"] == "stopped"
    assert any("Drive takeover" in n for n in takeover["notes"])

    escaped = asyncio.run(run("escape"))
    assert escaped["state"] == "stopped"
    assert any("Esc / Stop" in n for n in escaped["notes"])


def test_open_accepts_macos_narrow_space_and_same_app_matches_preview():
    from freefall.brain.loop import same_app
    from freefall.commands import Command, parse_line

    path = "~/Downloads/Screenshot 2026-12-20 at 2.38.52\u202fAM.png"
    parsed = parse_line(f'open "{path}"')
    assert isinstance(parsed, Command)
    assert parsed.verb == "open"
    assert parsed.args["text"] == path

    assert not isinstance(parse_line('open "bad\nline"'), Command)
    assert not isinstance(parse_line('open "bad\x00file"'), Command)

    assert same_app("~/Downloads/shot.png", "Preview")
    assert same_app("~/Desktop/doc.pdf", "預覽程式")
    assert not same_app("Safari", "Preview")
