"""Privacy-redacted structured run diagnostics (recent-runs.jsonl)."""

from __future__ import annotations

import json
import os
import tempfile
import time
from pathlib import Path
from typing import Any

DEFAULT_DIAGNOSTICS_PATH = Path.home() / "Library/Logs/Freefall/recent-runs.jsonl"
MAX_DIAGNOSTIC_RUNS = 50

_ALLOWED_KEYS = frozenset(
    {
        "ts",
        "session",
        "task_id",
        "mode",
        "provider",
        "status",
        "turns",
        "user_turns",
        "delegates",
        "wait_turns",
        "progress_turns",
        "rejected_turns",
        "confirm_count",
        "max_dispatch_ms",
        "early_done_skipped",
        "duration_s",
        "frontmost_start",
        "frontmost_end",
        "stale_count",
        "recovery_count",
        "empty_turns",
        "had_answer",
        "outcome_class",
        "audio_s",
        "error_code",
        "speech_detected",
        "voice_decision",
        "voice_dims",
        "steps",
    }
)


def _clean_step(raw: Any) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    verb = str(raw.get("verb", "")).strip()[:40]
    if not verb:
        return None
    ok = bool(raw.get("ok", False))
    err_raw = raw.get("error_code")
    err_code = str(err_raw).split(":", 1)[0].strip()[:48] if err_raw else None
    item: dict[str, Any] = {"verb": verb, "ok": ok}
    if err_code:
        item["error_code"] = err_code
    return item


def _sanitize_entry(entry: dict[str, Any]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for k in _ALLOWED_KEYS:
        if k not in entry:
            continue
        v = entry[k]
        if k == "steps":
            if isinstance(v, list):
                cleaned = [c for c in (_clean_step(item) for item in v[-32:]) if c is not None]
                out[k] = cleaned
        elif k in (
            "turns",
            "user_turns",
            "delegates",
            "wait_turns",
            "progress_turns",
            "rejected_turns",
            "confirm_count",
            "stale_count",
            "recovery_count",
            "empty_turns",
        ):
            out[k] = int(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else 0
        elif k in ("duration_s", "ts", "audio_s", "max_dispatch_ms"):
            out[k] = round(float(v), 3) if isinstance(v, (int, float)) and not isinstance(v, bool) else 0.0
        elif k in ("had_answer", "speech_detected", "early_done_skipped"):
            out[k] = bool(v)
        elif k == "voice_decision":
            out[k] = str(v).strip()[:40] if v is not None else None
        elif k == "voice_dims":
            if isinstance(v, (list, tuple)):
                out[k] = [str(item).strip()[:32] for item in list(v)[:8] if str(item).strip()]
        elif k == "error_code":
            out[k] = str(v).split(":", 1)[0].strip()[:48] if v is not None else None
        elif v is None:
            out[k] = None
        else:
            out[k] = str(v)[:120]
    out.setdefault("ts", round(time.time(), 3))
    return out


def diagnostics_path(path: Path | None = None) -> Path | None:
    """Resolve the target JSONL path, or None when diagnostics are disabled."""
    if os.environ.get("FREEFALL_DIAGNOSTICS") == "0":
        return None
    if path is not None:
        return Path(path)
    override = os.environ.get("FREEFALL_DIAGNOSTICS_PATH", "").strip()
    if override:
        return Path(override)
    return DEFAULT_DIAGNOSTICS_PATH


def record_run_diagnostic(entry: dict[str, Any], path: Path | None = None) -> Path | None:
    """Append one strictly whitelisted structural run record, keeping the latest N lines."""
    target = diagnostics_path(path)
    if target is None:
        return None
    clean = _sanitize_entry(entry)
    line = json.dumps(clean, ensure_ascii=True, separators=(",", ":"))
    tmp_name: str | None = None
    try:
        target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        existing: list[str] = []
        if target.exists():
            with suppress_os_error():
                existing = [ln for ln in target.read_text(encoding="utf-8", errors="ignore").splitlines() if ln.strip()]
        lines = (existing + [line])[-MAX_DIAGNOSTIC_RUNS:]
        fd, tmp_name = tempfile.mkstemp(prefix=".diag-", suffix=".tmp", dir=str(target.parent))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write("\n".join(lines) + "\n")
            os.chmod(tmp_name, 0o600)
            os.replace(tmp_name, target)
            tmp_name = None
        finally:
            if tmp_name is not None:
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
        return target
    except OSError:
        return None


class suppress_os_error:
    def __enter__(self) -> None:
        return None

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> bool:
        return isinstance(exc, OSError)
