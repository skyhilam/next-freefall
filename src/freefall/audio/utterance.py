"""What a push-to-talk recording asks for, before anything is planned.

  heard_speech(pcm, rate)   False for silence: nothing is transcribed (or sent
                            to a cloud speech service) for a recording without
                            a single loud enough moment
  clean_transcript(text)    drops the non-speech tags speech-to-text writes for
                            noise ("[BLANK_AUDIO]", "(coughing)", "[gunshot]", "♪")
  is_stop(text)             True when the whole utterance is a stop word
                            ("stop", "arrête", "توقف" ...): the session stops
                            the running task instead of starting a new one

Stop words are whole utterances only, so "stop the timer" stays a task.
"""

from __future__ import annotations

import re
import unicodedata

from .vad import rms_dbfs

# Quieter than this in every 30 ms window: digital or near silence. Far below
# speech from any microphone (about -40 to -15 dBFS), so a quiet speaker
# still gets through; a noisy room does too and is left to the transcript check.
SILENCE_DBFS = -55.0
_WINDOW_S = 0.03


def heard_speech(pcm: bytes, rate: int) -> bool:
    step = max(2, int(rate * _WINDOW_S) * 2)
    return any(rms_dbfs(pcm[i : i + step]) > SILENCE_DBFS for i in range(0, len(pcm), step))


# [BLANK_AUDIO], [ Silence ], (coughs), (music), *laughs*, ♪ ... ♪
_TAGS = re.compile(r"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]+")
# Common Whisper/STT silence-outro hallucinations dropped only when they make up
# the entire utterance (never strips real requests like "click subscribe").
_STT_HALLUCINATIONS = frozenset(
    {
        "thank you for watching",
        "thanks for watching",
        "please subscribe",
        "subscribe",
        "like and subscribe",
        "謝謝觀看",
        "谢谢观看",
        "感謝收看",
        "感谢收看",
        "請訂閱",
        "请订阅",
        "請點讚",
        "多謝收睇",
        "記得訂閱",
        "ご視聴ありがとうございました",
        "시청해주셔서 감사합니다",
    }
)
_HALLUCINATION_PREFIXES = ("subtitles by", "transcribed by", "amara.org", "字幕由", "字幕提供")
_CJK_CHAR = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")
_FILLER_UTTERANCES = frozenset(
    {
        "嗯",
        "呃",
        "啊",
        "哦",
        "喂",
        "誒",
        "即係",
        "uh",
        "um",
        "erm",
        "hmm",
        "hey",
        "ok",
        "okay",
        "唔該",
        "幫我",
        "麻煩",
        "請",
        "freefall",
        "hey freefall",
    }
)
_BARE_VERBS = frozenset(
    {
        "open",
        "open the",
        "click",
        "click on",
        "click the",
        "search",
        "search for",
        "find",
        "find the",
        "type",
        "go to",
        "show",
        "show me",
        "開",
        "打開",
        "開啟",
        "開返",
        "撳",
        "㩒",
        "點",
        "點擊",
        "搵",
        "睇吓",
        "睇下",
        "輸入",
        "打",
        "去",
        "切去",
    }
)
_EN_DANGLING_TAIL = frozenset(
    {
        "and",
        "or",
        "but",
        "then",
        "also",
        "because",
        "to",
        "for",
        "the",
        "a",
        "an",
        "in",
        "on",
        "at",
        "from",
        "with",
        "into",
        "onto",
        "about",
    }
)
_CJK_DANGLING_TAIL = (
    "然後",
    "跟住",
    "同埋",
    "或者",
    "定係",
    "因為",
    "所以",
    "如果",
    "即係",
    "不過",
    "但係",
    "唔該",
    "幫我",
    "麻煩",
    "嘅",
    "喺",
    "俾",
)


def clean_transcript(text: str) -> str:
    """The spoken words only; "" for noise tags or known silence hallucinations."""
    words = _TAGS.sub(" ", text or "")
    if not any(unicodedata.category(ch)[0] in "LN" for ch in words):
        return ""
    cleaned = " ".join(words.split())
    norm = _norm(cleaned)
    if norm in _STT_HALLUCINATIONS:
        return ""
    if len(cleaned) <= 40 and norm.startswith(_HALLUCINATION_PREFIXES):
        return ""
    return cleaned


def normalize_for_dedupe(text: str) -> str:
    """Conservative normalized form for duplicate/revision comparisons."""
    return _norm(clean_transcript(text))


def join_fragments(first: str, second: str) -> str:
    """Join two utterance fragments cleanly across CJK and English boundaries."""
    a = (first or "").strip()
    b = (second or "").strip()
    if not a:
        return b
    if not b:
        return a
    if normalize_for_dedupe(b) == normalize_for_dedupe(a):
        return b
    if b.startswith(a):
        return b
    if _CJK_CHAR.match(a[-1]) and _CJK_CHAR.match(b[0]):
        return a + b
    return f"{a} {b}"


def _norm(text: str) -> str:
    """Lower case, no punctuation except ' and -, no combining marks (Arabic
    short vowels, decomposed accents), single spaces."""
    s = unicodedata.normalize("NFD", text.replace("’", "'").lower())
    s = "".join(
        " " if unicodedata.category(ch)[0] == "P" and ch not in "'-" else ch
        for ch in s
        if unicodedata.category(ch) != "Mn"
    )
    return " ".join(s.split()).strip(" '-")


_STOP_WORDS = {
    # English
    "stop",
    "stop it",
    "stop now",
    "stop that",
    "stop stop",
    "cancel",
    "cancel that",
    "cancel it",
    "abort",
    "halt",
    "never mind",
    "nevermind",
    "freeze",
    # French
    "arrête",
    "arrete",
    "arrêtez",
    "arretez",
    "arrête-toi",
    "arrête toi",
    "arrête ça",
    "stoppe",
    "annule",
    "annuler",
    # Spanish, Portuguese
    "para",
    "pare",
    "detente",
    "alto",
    "cancela",
    "basta",
    "parar",
    # German
    "stopp",
    "abbrechen",
    "aufhören",
    "hör auf",
    # Arabic (with and without the article and hamza forms)
    "توقف",
    "وقف",
    "قف",
    "أوقف",
    "اوقف",
    "كفى",
    "إلغاء",
    "الغاء",
    "ألغ",
    "الغ",
    # Hindi, Chinese, Japanese, Korean, Russian
    "रुको",
    "बंद करो",
    "रुक जाओ",
    "停",
    "停止",
    "停下",
    "别动",
    "取消",
    # Cantonese
    "停呀",
    "停手",
    "停低",
    "停一停",
    "唔好",
    "唔好郁",
    "咪郁",
    "咪住",
    "別動",
    "唔使",
    "唔使啦",
    "唔使做",
    "唔做住",
    "唔做",
    "收手",
    "收工",
    "算啦",
    "算喇",
    "唔好做",
    "停止呀",
    "止めて",
    "やめて",
    "ストップ",
    "止まれ",
    "멈춰",
    "그만",
    "정지",
    "стоп",
    "остановись",
    "хватит",
    "отмена",
}
_STOP_WORDS = {_norm(w) for w in _STOP_WORDS}
_POLITE = r"hey|ok|okay|please|freefall|s'il te plait|por favor|bitte|من فضلك"
_LEAD = re.compile(rf"^(?:(?:{_POLITE})\s+)+")
_CJK_LEAD = re.compile(r"^(?:(?:喂|呀|啊|誒|嗯|唔好意思|唔該|幫我|麻煩|請)[，,\s]*)+")
_CJK_POLITE_TRAIL = re.compile(r"(?:[，,\s]*(?:唔該|好唔好|先))+$")
_CJK_PARTICLE_TRAIL = re.compile(r"(?:[，,\s]*(?:啦|喇|呀|吖|嘛|囉))+$")
_EN_POLITE_LEAD = re.compile(r"^(?:(?:hey|ok|okay|please|can you|could you|help me|freefall)\s+)+")
_TRAIL = re.compile(rf"(?:\s+(?:{_POLITE}))+$")


def _stop_candidates(text: str) -> list[str]:
    base = _TRAIL.sub("", _CJK_LEAD.sub("", _LEAD.sub("", text))).strip()
    c1 = _CJK_POLITE_TRAIL.sub("", base).strip()
    c2 = _CJK_PARTICLE_TRAIL.sub("", c1).strip()
    return [c for c in dict.fromkeys((base, c1, c2)) if c]


def is_stop(text: str) -> bool:
    s = _norm(clean_transcript(text))
    cands = _stop_candidates(s)
    for cand in cands:
        if cand in _STOP_WORDS:
            return True
        # "stop, stop" / "arrête arrête"
        parts = cand.split()
        if len(parts) in (2, 3) and len(set(parts)) == 1 and parts[0] in _STOP_WORDS:
            return True
    # Compound CJK stop phrases such as "算啦唔使做" or "停低唔好做".
    for cand in cands:
        if all(ch.isascii() for ch in cand):
            continue
        for w1 in _STOP_WORDS:
            if len(w1) >= 2 and not w1.isascii() and cand.startswith(w1):
                rest = cand[len(w1) :].strip()
                if rest and any(rc in _STOP_WORDS for rc in _stop_candidates(rest)):
                    return True
    return False


def is_incomplete_utterance(text: str) -> bool:
    """True when an utterance trails off, is only filler, or lacks a target."""
    cleaned = clean_transcript(text)
    if not cleaned:
        return True
    if is_stop(cleaned):
        return False
    if cleaned.endswith(("...", "…")):
        return True
    norm = _norm(cleaned)
    if not norm or norm in _FILLER_UTTERANCES:
        return True
    stripped = _CJK_LEAD.sub("", _EN_POLITE_LEAD.sub("", norm)).strip()
    if not stripped or stripped in _FILLER_UTTERANCES or stripped in _BARE_VERBS:
        return True
    words = stripped.split()
    if words and words[-1] in _EN_DANGLING_TAIL:
        return True
    return stripped.endswith(_CJK_DANGLING_TAIL)
