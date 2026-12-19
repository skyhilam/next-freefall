"""Password managers and Keychain Access stay excluded from SCK capture by default."""

import sys
import types

from freefall.capture.backends import SENSITIVE_BUNDLE_IDS, SCKBackend


def _stub_sck(monkeypatch):
    monkeypatch.setitem(sys.modules, "ScreenCaptureKit", types.SimpleNamespace())


def test_sensitive_bundle_ids_excluded_by_default(monkeypatch):
    _stub_sck(monkeypatch)
    monkeypatch.delenv("FREEFALL_CAPTURE_PASSWORD_APPS", raising=False)
    backend = SCKBackend(["com.example.custom"])
    assert SENSITIVE_BUNDLE_IDS <= backend.exclude
    assert "com.example.custom" in backend.exclude


def test_sensitive_bundle_ids_can_be_opted_out(monkeypatch):
    _stub_sck(monkeypatch)
    monkeypatch.delenv("FREEFALL_CAPTURE_PASSWORD_APPS", raising=False)
    backend = SCKBackend(["com.example.custom"], exclude_sensitive=False)
    assert backend.exclude == {"com.example.custom"}


def test_env_flag_allows_capturing_password_apps(monkeypatch):
    _stub_sck(monkeypatch)
    monkeypatch.setenv("FREEFALL_CAPTURE_PASSWORD_APPS", "1")
    backend = SCKBackend(["com.example.custom"])
    assert backend.exclude == {"com.example.custom"}
