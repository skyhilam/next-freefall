"""Small shared HTTP helpers for adapters (httpx only, no vendor SDKs)."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator, Mapping
from typing import Any

import httpx

from ..config import _is_loopback
from ..redact import redact_provider_text
from .base import ProviderError, StreamTiming, parse_retry_after

DEFAULT_TIMEOUT = httpx.Timeout(connect=10.0, read=60.0, write=30.0, pool=10.0)
# A model server on this computer (Ollama, LM Studio, vLLM...) may need well
# over a minute before its first token on a modest GPU or the CPU, most of it
# reading a large screenshot (public #1225). Nothing is billed and nothing
# leaves the machine, so it gets longer; the task's own time limit
# (max_seconds) still ends a run that takes too long.
LOCAL_TIMEOUT = httpx.Timeout(connect=10.0, read=300.0, write=30.0, pool=10.0)


def timeout_for(url: str) -> httpx.Timeout:
    """LOCAL_TIMEOUT for a loopback server, DEFAULT_TIMEOUT for anything else."""
    try:
        host = httpx.URL(url).host
    except Exception:
        return DEFAULT_TIMEOUT
    return LOCAL_TIMEOUT if host and _is_loopback(host) else DEFAULT_TIMEOUT


USER_AGENT = "freefall/0.1"
SENSITIVE_HEADER_NAMES = frozenset({"authorization", "x-api-key", "x-goog-api-key", "proxy-authorization"})
_HEADER_ENCODE_ERROR = (
    "HTTP request header or configuration contains non-ASCII characters; check your API key and proxy settings"
)


def ascii_api_key(key: str | None, label: str, env_hint: str = "") -> str:
    """Return a trimmed printable ASCII API key token, or raise ProviderError without echoing it."""
    clean = (key or "").strip()
    if not clean:
        raise ProviderError(f"no {label} API key" + (f" (set {env_hint})" if env_hint else ""))
    if not clean.isascii():
        raise ProviderError(
            f"{label} API key contains non-ASCII characters (for example masked dots or smart quotes); "
            "paste the plain key again in Settings > Models",
            status=401,
        )
    if any(ord(ch) <= 32 or ord(ch) == 127 for ch in clean):
        raise ProviderError(
            f"{label} API key contains spaces or control characters; "
            "paste the plain key token only in Settings > Models",
            status=401,
        )
    return clean


def ensure_ascii_headers(headers: Mapping[str, str]) -> dict[str, str]:
    """Check outgoing HTTP header names and values are ASCII before httpx encodes them."""
    for name, value in headers.items():
        if not isinstance(name, str) or not isinstance(value, str):
            continue
        if not name.isascii() or not value.isascii():
            if name.isascii() and name.strip().lower() in SENSITIVE_HEADER_NAMES:
                raise ProviderError(
                    "API key header contains non-ASCII characters (for example masked dots or smart quotes); "
                    "paste the plain key again in Settings > Models",
                    status=401,
                )
            safe_name = name if name.isascii() else "<non-ascii>"
            raise ProviderError(f"HTTP header {safe_name!r} contains non-ASCII characters and cannot be sent")
    return dict(headers)

# base URL -> (event loop, pooled client). An httpx.AsyncClient belongs to
# the loop that first used it (its pool holds loop-owned sockets and locks),
# so a client from a finished loop must never be handed to the next one: the
# CLI runs several asyncio.run() blocks in one process.
_clients: dict[str, tuple[asyncio.AbstractEventLoop, httpx.AsyncClient]] = {}


def _origin(url: str) -> str:
    """Keep local and remote pools separate without caching paths or query strings."""
    target = httpx.URL(url)
    return f"{target.scheme}://{target.netloc.decode('ascii')}"


def client(base_url: str = "") -> httpx.AsyncClient:
    """One pooled client per base URL and event loop so TLS sessions are reused."""
    loop = asyncio.get_running_loop()
    entry = _clients.get(base_url)
    if entry is None or entry[0] is not loop or entry[1].is_closed:
        # Match doctor: a local model should not require NO_PROXY to be reachable.
        c = httpx.AsyncClient(
            timeout=timeout_for(base_url),
            headers={"user-agent": USER_AGENT},
            trust_env=not _is_loopback(httpx.URL(base_url).host),
        )
        _clients[base_url] = (loop, c)
    else:
        c = entry[1]
    return c


async def aclose_all() -> None:
    """Close this loop's pooled clients. Clients from another loop cannot be
    closed safely from here; they are dropped and reclaimed by the GC."""
    loop = asyncio.get_running_loop()
    for key in [k for k, (owner, _) in _clients.items() if owner is loop]:
        await _clients.pop(key)[1].aclose()


def _safe_error_text(body: bytes, limit: int = 400) -> str:
    """Error message only, with credentials scrubbed. Drops account ids and
    other echoed fields; keeps the error code when the body has one."""
    text = body.decode("utf-8", "replace")
    try:
        data = json.loads(text)
        err = data.get("error", data) if isinstance(data, dict) else data
        if isinstance(err, list) and err and isinstance(err[0], dict):
            err = err[0].get("error", err[0])
        if isinstance(err, dict):
            text = str(err.get("message") or err.get("type") or err.get("status") or err)
            code = err.get("code") or err.get("status")
            if isinstance(code, (str, int)) and str(code) not in text:
                # After the message, not before: "invalid_api_key: Incorrect..."
                # reads to redact() as "api_key: <value>" and loses a word.
                text = f"{text} ({code})"
        else:
            text = str(err)
    except (ValueError, AttributeError):
        pass
    # Scrub before cutting, so a key is never left half-visible at the limit.
    return redact_provider_text(text)[:limit]


async def _sse_data(resp: httpx.Response) -> AsyncIterator[str | None]:
    """Mark event boundaries with None, including a missing final blank line."""
    saw_data = False
    async for line in resp.aiter_lines():
        if not line:
            yield None
        elif line.startswith("data:"):
            data = line[5:].strip()
            if not data:
                continue
            saw_data = True
            if data == "[DONE]":
                break
            yield data
    if not saw_data:
        kind = resp.headers.get("content-type", "").split(";")[0] or "no content type"
        raise ProviderError(f"{resp.url.host} sent no stream events (reply type {kind})")
    yield None


def model_not_found_hint(model_spec: str) -> str:
    """After a 404: which model Freefall asked for, and where that name is
    set (public #1276: a config model that was not the one used)."""
    vendor = model_spec.partition(":")[0]
    return (
        f' Freefall asked this server for the model "{model_spec}", from the `provider` setting.'
        " Pick a model the server has: in the app, Settings > Models; in ~/.config/freefall/config.toml,"
        f' provider = "{vendor}:<model name>".'
    )


async def sse_json(
    url: str,
    *,
    headers: dict[str, str],
    payload: dict[str, Any],
    timing: StreamTiming | None = None,
    base_url: str = "",
    model_spec: str = "",
) -> AsyncIterator[dict[str, Any]]:
    """POST `payload` and yield each SSE `data:` JSON object as it arrives.
    `model_spec` ("ollama:qwen2.5vl:7b") is named when the server answers 404."""
    c = client(base_url or _origin(url))
    checked_headers = ensure_ascii_headers(headers)
    try:
        async with c.stream("POST", url, headers=checked_headers, json=payload) as resp:
            if timing:
                timing.mark_headers()
            if resp.status_code >= 400:
                body = await resp.aread()
                text = f"HTTP {resp.status_code} from {httpx.URL(url).host}: {_safe_error_text(body)}"
                if resp.status_code == 404 and model_spec:
                    text += model_not_found_hint(model_spec)
                raise ProviderError(
                    text,
                    status=resp.status_code,
                    retry_after=parse_retry_after(resp.headers.get("retry-after")),
                )
            pending: list[str] = []
            async for data in _sse_data(resp):
                if data is None:
                    if not pending:
                        continue
                    raw = "\n".join(pending)
                    pending.clear()
                elif pending:
                    pending.append(data)
                    continue
                else:
                    # Some compatible servers omit separators between complete objects.
                    raw = data
                try:
                    event = json.loads(raw)
                except json.JSONDecodeError as exc:
                    # Only an incomplete first line can continue after a newline.
                    if data is not None and exc.pos == len(raw):
                        pending.append(data)
                    continue
                if isinstance(event, dict):
                    yield event
    except UnicodeEncodeError:
        raise ProviderError(_HEADER_ENCODE_ERROR) from None


async def post_json(
    url: str, *, headers: dict[str, str], payload: dict[str, Any], base_url: str = "", timeout: float | None = None
) -> dict[str, Any]:
    c = client(base_url or _origin(url))
    checked_headers = ensure_ascii_headers(headers)
    try:
        resp = await c.post(url, headers=checked_headers, json=payload, timeout=timeout or timeout_for(url))
    except UnicodeEncodeError:
        raise ProviderError(_HEADER_ENCODE_ERROR) from None
    if resp.status_code >= 400:
        raise ProviderError(
            f"HTTP {resp.status_code} from {httpx.URL(url).host}: {_safe_error_text(resp.content)}",
            status=resp.status_code,
            retry_after=parse_retry_after(resp.headers.get("retry-after")),
        )
    return resp.json()
