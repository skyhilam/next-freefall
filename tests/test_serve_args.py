"""A listening address the user typed wrong is reported, not a traceback.

`serve --port -1` and `--port 99999` reached bind() as an OverflowError, and a
host that cannot be resolved reached it as socket.gaierror: both ended the
command in a Python stack instead of naming the value that was wrong.
"""

import pytest

from freefall.cli import main


@pytest.mark.parametrize("port", ["-1", "99999", "65536"])
def test_a_port_outside_the_range_is_refused(port, capsys, tmp_path, monkeypatch):
    monkeypatch.setenv("FREEFALL_DATA_DIR", str(tmp_path / "data"))
    rc = main(["serve", "--port", port])
    err = capsys.readouterr().err
    assert rc == 2
    assert f"port must be 0-65535, got {port}" in err
    assert "Traceback" not in err


def test_a_host_that_cannot_be_resolved_is_refused(capsys, tmp_path, monkeypatch):
    monkeypatch.setenv("FREEFALL_DATA_DIR", str(tmp_path / "data"))
    rc = main(["serve", "--host", "not a host", "--port", "8765"])
    err = capsys.readouterr().err
    assert rc == 2
    assert "cannot listen on not a host:8765" in err
    assert "Traceback" not in err


def test_non_loopback_host_without_owner_token_is_refused(capsys, tmp_path, monkeypatch):
    monkeypatch.setenv("FREEFALL_DATA_DIR", str(tmp_path / "data"))
    monkeypatch.delenv("FREEFALL_OWNER_TOKEN", raising=False)
    monkeypatch.delenv("FREEFALL_ALLOW_UNAUTHENTICATED_REMOTE", raising=False)
    rc = main(["serve", "--host", "0.0.0.0", "--port", "8765"])
    err = capsys.readouterr().err
    assert rc == 2
    assert "refusing to listen on non-loopback host" in err


@pytest.mark.parametrize("token", [None, "short-token"])
def test_require_owner_token_rejects_missing_or_short_token(token, capsys, tmp_path, monkeypatch):
    monkeypatch.setenv("FREEFALL_DATA_DIR", str(tmp_path / "data"))
    if token is None:
        monkeypatch.delenv("FREEFALL_OWNER_TOKEN", raising=False)
    else:
        monkeypatch.setenv("FREEFALL_OWNER_TOKEN", token)
    rc = main(["serve", "--require-owner-token"])
    err = capsys.readouterr().err
    assert rc == 2
    assert "--require-owner-token" in err


def test_non_loopback_host_with_owner_token_is_allowed(tmp_path, monkeypatch):
    from freefall import server as server_mod

    seen = {}

    async def fake_serve(host, port, cfg):
        seen["host"] = host
        seen["port"] = port

    monkeypatch.setenv("FREEFALL_DATA_DIR", str(tmp_path / "data"))
    monkeypatch.setenv("FREEFALL_OWNER_TOKEN", "a" * 64)
    monkeypatch.setattr(server_mod, "serve", fake_serve)
    rc = main(["serve", "--host", "0.0.0.0", "--require-owner-token"])
    assert rc in (0, None)
    assert seen == {"host": "0.0.0.0", "port": 8765}
