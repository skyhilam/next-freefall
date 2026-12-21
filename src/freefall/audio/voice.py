"""Voice pipeline: audio chunks -> VAD -> partial + final STT ->
`addressed_to_agent` decision -> utterance callbacks.

Acting before the utterance ends: while speech is ongoing we transcribe the
audio so far every `partial_every_s`. As soon as a partial is judged
addressed to the agent with p >= `act_threshold`, `on_intent(partial)` fires
and the brain can start. The final transcript is delivered later through
`on_final` so the brain can correct course.
"""

from __future__ import annotations

import asyncio
import inspect
import re
import time
from dataclasses import dataclass, field
from typing import AsyncIterator, Awaitable, Callable

from ..decide import base as dq
from ..decide.base import Decider
from .early import EarlyTranscriber
from .stt import STT
from .utterance import (
    clean_transcript,
    is_incomplete_utterance,
    is_stop,
    join_fragments,
    normalize_for_dedupe,
)
from .vad import EnergyVAD

INTENT_COMPLETE = dq.Question(
    name="intent_complete",
    kind="predicate",
    instructions=(
        "This is a partial live transcript; the speaker may still be talking. Does it "
        "already contain a clear, complete, actionable request (both what to do and on "
        "what target), so an assistant could start acting now without guessing? Answer "
        "no if the clause trails off, pauses mid-sentence, or leaves the target unclear "
        "(including Cantonese/English mixed speech)."
    ),
)


@dataclass
class VoiceEvent:
    kind: str  # partial | intent | final | ignored | stt_error
    text: str
    t: float  # seconds since pipeline start
    probability: float | None = None
    stt_ms: float = 0.0
    decide_ms: float = 0.0


_CJK = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")


def _spoken_units(text: str) -> int:
    """Count spoken words; CJK ideographs count individually since they lack spaces."""
    cjk = len(_CJK.findall(text))
    non_cjk = _CJK.sub(" ", text).split()
    return cjk + len(non_cjk)


class TranscriptionFailed(RuntimeError):
    """Speech was heard but could not be transcribed: not the same as silence
    or speech meant for someone else (public issue #166)."""


class VoiceDecisionFailed(RuntimeError):
    """The decider could not judge a final transcript and no request was accepted."""


def stt_failure_reason(exc: BaseException) -> str:
    """A short reason for a failed transcription: a status code or the kind of
    failure, never the provider's response text."""
    import httpx

    if isinstance(exc, httpx.TimeoutException):
        return "timed out"
    if isinstance(exc, httpx.ConnectError):
        return "no server answered"
    if isinstance(exc, httpx.TransportError):
        return "network error"
    text = str(exc)
    if m := re.search(r"\bHTTP (\d{3})\b", text):
        return f"HTTP {m.group(1)}"
    if "no API key" in text:
        return "no API key"
    return type(exc).__name__


def _accepts_kwarg(fn: Callable, name: str) -> bool:
    """True when `fn` accepts keyword argument `name` or **kwargs."""
    try:
        params = inspect.signature(fn).parameters.values()
    except (TypeError, ValueError):
        return False
    return any(
        p.kind == inspect.Parameter.VAR_KEYWORD
        or (p.name == name and p.kind in (inspect.Parameter.POSITIONAL_OR_KEYWORD, inspect.Parameter.KEYWORD_ONLY))
        for p in params
    )


@dataclass
class VoicePipeline:
    stt: STT
    decider: Decider | None
    partial_every_s: float = 1.0
    act_threshold: float = 0.7
    final_threshold: float = 0.5
    min_words_for_intent: int = 4
    continuation_window_s: float = 1.5
    # Transcribe the final in the VAD's hangover pause (audio/early.py).
    early: bool = False
    events: list[VoiceEvent] = field(default_factory=list)
    # Reasons of the final transcriptions that failed (stt_failure_reason).
    stt_failures: list[str] = field(default_factory=list)
    had_final_decision_failure: bool = field(default=False, init=False)
    on_intent: Callable[[str], Awaitable[None] | None] | None = None
    on_final: Callable[[str], Awaitable[None] | None] | None = None
    on_cancel: Callable[[str], Awaitable[None] | None] | None = None
    on_stop: Callable[[str], Awaitable[None] | None] | None = None
    context_provider: Callable[[], dict | None] | None = None

    async def _addressed(
        self, text: str, partial: bool = False, state: dict | None = None
    ) -> tuple[float | None, float]:
        """P(addressed to agent). For partials, batch `intent_complete` in the
        same call and return the smaller of the two probabilities, so we only
        act early once the request itself is already clear."""
        if self.decider is None:
            return 1.0, 0.0
        questions = [dq.addressed_to_agent()]
        if partial:
            questions.append(INTENT_COMPLETE)
        kwargs: dict = {"text": text}
        if state:
            clean_state = dict(state)
            frame = clean_state.pop("_frame", None)
            if frame is not None and _accepts_kwarg(self.decider.decide, "images"):
                kwargs["images"] = [frame]
            if clean_state and _accepts_kwarg(self.decider.decide, "state"):
                kwargs["state"] = clean_state
        t0 = time.perf_counter()
        try:
            async with asyncio.timeout(5.0):
                answers = await self.decider.decide(questions, **kwargs)
            probs = [a.probability for a in answers if a.probability is not None]
            return (min(probs) if probs else None), (time.perf_counter() - t0) * 1000
        except Exception:
            return None, (time.perf_counter() - t0) * 1000

    async def _emit(self, cb, text: str) -> None:
        if cb is None:
            return
        r = cb(text)
        if asyncio.iscoroutine(r):
            await r

    async def run(self, chunks: AsyncIterator[tuple[bytes, int]]) -> list[VoiceEvent]:
        start = time.monotonic()
        vad: EnergyVAD | None = None
        last_partial = 0.0
        self.had_final_decision_failure = False
        self._fired = False
        self._fired_text = ""
        pending: asyncio.Task | None = None
        pending_fired = False
        accept_partials = False
        early: EarlyTranscriber | None = None
        recent_utterances: list[str] = []
        pending_fragment: tuple[str, float] | None = None
        utterance_start_t = 0.0

        def remember(text: str) -> None:
            recent_utterances.append(text)
            del recent_utterances[:-4]

        def build_state() -> dict | None:
            extra = self.context_provider() if self.context_provider is not None else None
            state: dict = dict(extra) if isinstance(extra, dict) else {}
            if recent_utterances:
                state["recent_utterances"] = list(recent_utterances)
            return state or None

        def active_pending(now_t: float) -> str | None:
            nonlocal pending_fragment
            if pending_fragment is None:
                return None
            frag, end_t = pending_fragment
            if self.continuation_window_s > 0 and now_t - end_t <= self.continuation_window_s:
                return frag
            self.events.append(VoiceEvent("ignored", frag, time.monotonic() - start, 0.0))
            pending_fragment = None
            return None

        async def partial(pcm: bytes, rate: int) -> None:
            nonlocal pending_fired
            t0 = time.perf_counter()
            try:
                text = clean_transcript(await self.stt.transcribe(pcm, rate))
            except Exception:
                return
            if not accept_partials or not text:
                return
            stt_ms = (time.perf_counter() - t0) * 1000
            frag = active_pending(utterance_start_t)
            candidate = join_fragments(frag, text) if frag and not is_stop(text) else text
            ev = VoiceEvent("partial", candidate, time.monotonic() - start, stt_ms=stt_ms)
            self.events.append(ev)
            if (
                self._fired
                or is_stop(text)
                or is_incomplete_utterance(candidate)
                or _spoken_units(candidate) < self.min_words_for_intent
            ):
                return
            p, dms = await self._addressed(candidate, partial=True, state=build_state())
            if accept_partials and p is not None and p >= self.act_threshold and not self._fired:
                self._fired = True
                self._fired_text = candidate
                pending_fired = True
                self.events.append(VoiceEvent("intent", candidate, time.monotonic() - start, p, stt_ms, dms))
                await self._emit(self.on_intent, candidate)

        async def finish_utterance(pcm: bytes, rate: int, end_t: float) -> None:
            nonlocal pending, accept_partials, early
            # A recognizer or decider may still return a result when cancelled.
            accept_partials = False
            # Stop unpublished partials. An intent callback that already
            # started may need the final transcript before it can return.
            if pending is not None and not pending_fired:
                if pending.done():
                    await pending
                else:
                    pending.cancel()
                    await asyncio.gather(pending, return_exceptions=True)
                pending = None
            current, early = early, None
            pending_fragment_ref = await self._final(
                pcm,
                rate,
                start,
                end_t,
                utterance_start_t,
                current,
                pending_fragment,
                build_state(),
                remember,
            )
            _set_pending(pending_fragment_ref)
            self._fired = False
            self._fired_text = ""

        def _set_pending(value: tuple[str, float] | None) -> None:
            nonlocal pending_fragment
            pending_fragment = value

        try:
            async for pcm, rate in chunks:
                if vad is None:
                    vad = EnergyVAD(rate=rate)
                # Copy the utterance so far only when we can submit it.
                partial_due = (
                    accept_partials
                    and (pending is None or pending.done())
                    and time.monotonic() - last_partial >= self.partial_every_s
                )
                fed = False
                for ev in vad.feed(pcm, emit_speech=partial_due):
                    if ev.kind == "start":
                        utterance_start_t = ev.t
                        active_pending(ev.t)
                        if self.early:
                            # Starts from the floor the VAD has learned, so a
                            # fan heard before the request is not taken for voice.
                            early = EarlyTranscriber(self.stt, rate, noise_db=vad.noise_db)
                        fed = True  # this chunk is the VAD's pre-roll, not the pause
                        accept_partials = True
                        last_partial = time.monotonic()
                        self._fired = False
                        self._fired_text = ""
                    elif ev.kind == "speech":
                        if early is not None and not fed:
                            early.feed(pcm, ev.pcm)
                            fed = True
                        last_partial = time.monotonic()
                        pending_fired = False
                        pending = asyncio.create_task(partial(ev.pcm, rate))
                    elif ev.kind == "end":
                        if early is not None and not fed:
                            early.feed(pcm, ev.pcm)
                            fed = True
                        await finish_utterance(ev.pcm, rate, ev.t)
                if early is not None and not fed:
                    # No speech snapshot this chunk (none is copied between
                    # partials): the early run copies the utterance only when
                    # it starts.
                    early.feed(pcm, vad.utterance)
            if vad is not None:
                for ev in vad.flush():
                    await finish_utterance(ev.pcm, rate, ev.t)
            if pending is not None:
                await pending
            if pending_fragment is not None:
                self.events.append(VoiceEvent("ignored", pending_fragment[0], time.monotonic() - start, 0.0))
                pending_fragment = None
            return self.events
        finally:
            accept_partials = False
            if pending is not None:
                pending.cancel()
                await asyncio.gather(pending, return_exceptions=True)
            if early is not None:
                early.cancel()

    async def _final(
        self,
        pcm: bytes,
        rate: int,
        start: float,
        end_t: float = 0.0,
        utterance_start_t: float = 0.0,
        early: EarlyTranscriber | None = None,
        pending_fragment: tuple[str, float] | None = None,
        state: dict | None = None,
        remember: Callable[[str], None] | None = None,
    ) -> tuple[str, float] | None:
        t0 = time.perf_counter()
        try:
            text = await early.take() if early is not None else None
            if text is None:
                text = await self.stt.transcribe(pcm, rate)
            text = clean_transcript(text)
        except Exception as exc:
            reason = stt_failure_reason(exc)
            self.stt_failures.append(reason)
            self.events.append(VoiceEvent("stt_error", reason, time.monotonic() - start))
            return pending_fragment
        stt_ms = (time.perf_counter() - t0) * 1000
        if not text:
            return pending_fragment
        if is_stop(text):
            self.events.append(VoiceEvent("stop", text, time.monotonic() - start, 1.0, stt_ms, 0.0))
            if self.on_stop is not None:
                await self._emit(self.on_stop, text)
            elif self._fired and self.on_cancel is not None:
                await self._emit(self.on_cancel, text)
            if remember is not None:
                remember(text)
            return None
        if pending_fragment is not None:
            frag, prev_end_t = pending_fragment
            if self.continuation_window_s > 0 and utterance_start_t - prev_end_t <= self.continuation_window_s:
                text = join_fragments(frag, text)
            pending_fragment = None
        if not self._fired and self.continuation_window_s > 0 and is_incomplete_utterance(text):
            return (text, end_t)
        fired = self._fired
        revised = fired and normalize_for_dedupe(text) != normalize_for_dedupe(self._fired_text)
        if fired and not revised:
            p, dms = (1.0, 0.0)
        else:
            p, dms = await self._addressed(text, partial=False, state=state)
        # p is None only when a configured decider failed or gave no answer:
        # fail closed, so speech nobody judged as addressed never starts a task.
        if p is None and not fired:
            self.had_final_decision_failure = True
        if fired and revised and p is not None and p < self.final_threshold:
            self.events.append(VoiceEvent("cancelled", text, time.monotonic() - start, p, stt_ms, dms))
            await self._emit(self.on_cancel, text)
            if remember is not None:
                remember(text)
            return None
        kind = "final" if (p is not None and p >= self.final_threshold) else "ignored"
        self.events.append(VoiceEvent(kind, text, time.monotonic() - start, p, stt_ms, dms))
        if remember is not None:
            remember(text)
        if kind == "final":
            if not fired:
                self._fired = True
                self._fired_text = text
                await self._emit(self.on_intent, text)
            await self._emit(self.on_final, text)
        return None
