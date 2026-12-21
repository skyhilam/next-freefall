"""Deterministic task routing, follow-up classification, and completion checks."""

from __future__ import annotations

import re
from collections.abc import Sequence

from ..audio.utterance import is_stop, normalize_for_dedupe

_FENCE_MARKERS = ("<<<", ">>>")
_SUCCESS_SUFFIXES = (" (ok)", " (ok, simulated)", " (ok, would ask user)")
_TYPED_CMD = re.compile(r'^(type(?:\s+#\d+)?)\s+"(?:\\.|[^"\\])*"(?=\s+\()')

_QUESTION_OR_NEED_USER = re.compile(
    r"(?:\b(?:should i|which|do you want|would you like|could you|can you|please confirm|"
    r"please log in|please sign in|please share|please enter|need your|need you to|"
    r"let me know|what would you|where should|confirm)\b|"
    r"請問|邊個|邊張|邊份|係咪|要唔要|定係|還是|哪個|哪張|確認|請你|麻煩你|"
    r"幫我先|登入先|需要你|想問|揀邊|選哪)",
    re.I,
)

_ACTION_VERB_EN = (
    r"(?:open|check|look|search|find|click|switch|navigate|load|start|run|inspect|"
    r"read|review|verify|wait|continue|try|go|close|scroll|type|press|fetch|download|upload)"
)
_PROGRESS_ANNOUNCE = re.compile(
    rf"(?:^\s*(?:opening|checking|loading|searching|working on|navigating to|switching to|"
    rf"looking at|waiting for|starting|running|in progress|still loading)\b|"
    rf"\b(?:i['’]?ll|i will|i['’]?m going to|let me)\s+(?:first\s+|now\s+)?{_ACTION_VERB_EN}\b|"
    r"我會先|"
    r"我會(?:再|繼續|開啟|打開|檢查|查看|睇|搵|開|搜尋|載入|處理|執行|切換|點擊|撳|等)|"
    r"(?:而家|依家|現在)(?:幫你|會)?(?:開啟|打開|檢查|查看|睇|搵|開|搜尋|載入|處理|執行|切換|點擊|撳)|"
    r"先(?:開啟|打開|睇吓|睇下|查看|檢查)|"
    r"正在|"
    r"(?:載入|加載|處理|檢查|執行|打開|開啟|搜尋|運行)中|"
    r"(?:開|搵|睇|跑|載入|處理)緊)",
    re.I,
)

_COMPLETION_WORDS_EN = re.compile(
    r"\b(?:finished|completed|complete|done|ready|loaded|opened|succeeded)\b",
    re.I,
)
_IN_PROGRESS_STRONG = re.compile(
    r"(?:\bstill\s+(?:loading|running|opening|downloading|uploading|building|processing|"
    r"working|waiting|in progress|pending)\b|"
    r"\bin progress\b|"
    r"\bnot\s+(?:done|finished|complete|completed|ready)\s+yet\b|"
    r"\bwaiting\s+for\b[^.]{0,60}\bto\s+(?:load|finish|complete|open)\b|"
    rf"\b(?:will|i['’]?ll|going to)\s+(?:first\s+|now\s+|then\s+)?{_ACTION_VERB_EN}\b|"
    r"正在|仍在|還在|仲在|仲未|尚未|未完成|"
    r"(?:處理|載入|加載|下載|上傳|執行|運行|檢查|開啟|打開|進行)中|"
    r"等待.*完成|我會先|"
    r"我會(?:再|繼續|開啟|打開|檢查|查看)|"
    r"準備(?:開啟|打開|檢查|執行)|"
    r"(?:開|載入|處理|跑|等)緊)",
    re.I,
)
_LEADING_PARTICIPLE_EN = re.compile(
    r"^\s*(?:loading|opening|starting|checking|working on|waiting for|"
    r"downloading|uploading|processing|building|running)\b",
    re.I,
)

_QUEUE_PREFIX = re.compile(
    r"^\s*(?:after\s+(?:this|that)\b[,:\s]*|"
    r"(?:once|when)\s+(?:this|that)\s+is\s+done\b[,:\s]*|"
    r"then\s+later\b[,:\s]*|"
    r"later,\s*|"
    r"next\s+task\s*:\s*|"
    r"queue(?:\s+task)?\s*:\s*|"
    r"add\s+task\s*:\s*|"
    r"做完(?:呢個|這個|之後)[,，:\s]*|"
    r"完成(?:呢個|這個)之後[,，:\s]*|"
    r"之後(?:幫我|再|仲要|還要)[,，:\s]*|"
    r"陣間(?:幫我|再)[,，:\s]*|"
    r"遲啲(?:幫我|再)[,，:\s]*|"
    r"下一個任務[,，:：\s]*|"
    r"排隊[,，:：\s]*|"
    r"另外之後[,，:\s]*)",
    re.I,
)
_QUEUE_META_PREFIX = re.compile(
    r"^\s*(?:next\s+task|queue\s+task|queue|add\s+task|下一個任務|排隊)\s*[:：]\s*",
    re.I,
)
_CORRECTION_CUE = re.compile(
    r"(?:改(?:用|開|做|去|返|成|為)|換(?:用|開|做|成|第)|唔好|唔係|唔使|唔洗|唔要|不是|不要|別|其實|錯咗|"
    r"只(?:要|睇|讀|查)|淨係|剩係|\b(?:instead|actually|not that|don['’]?t|do not|only)\b)",
    re.I,
)

_NEW_TASK_PIVOT = re.compile(
    r"(?:^\s*(?:never\s*mind\b|forget\s+(?:it|that)\b|ignore\s+that\b|skip\s+that\b|"
    r"new\s+task\b|different\s+task\b|"
    r"算啦|唔使理|不用理|唔好理|唔洗理|新任務|換個任務|唔做嗰個)|"
    r"(?:不要|別|勿|不再|唔好|不用|無需)\s*繼續|"
    r"新任務\s*[:：]|"
    r"\b(?:do\s+not|don['’]?t)\s+(?:continue|resume)\b|"
    r"\b(?:ignore|drop|abandon|forget)\s+(?:the\s+)?(?:previous|last|old)\s+task\b)",
    re.I,
)

_REVISION_OR_CONT = re.compile(
    r"(?:^\s*(?:continue|resume|keep\s+going|go\s+on|carry\s+on|"
    r"actually|instead|no[,，]|not\s+that|"
    r"don['’]?t|do\s+not|only\s+|just\s+)\b|"
    r"\binstead\s*[.!]?\s*$|"
    r"(?<!不要)(?<!唔好)(?<!別)(?<!勿)(?<!不再)(?<!不用)(?<!無需)(?<!不)繼續|接住|承接|其實|唔係|不是|"
    r"重新[用試]|"
    r"唔好.{0,12}[改換撳開用發送提按寫]|"
    r"(?:唔使|唔洗|唔要|不要|別).{0,12}[改換撳開用發送提按寫]|"
    r"(?:淨係|剩係|只)(?:睇|讀|查|打|寫|輸入|保留)|"
    r"改(?:用|開|做|去|搵|撳|返|成|為)|"
    r"換(?:用|開|做|成|第)|"
    r"用.{1,20}代替)",
    re.I,
)


def sanitize_fence(text: str) -> str:
    """Collapse whitespace and strip fence delimiters from untrusted text."""
    out = str(text)
    for marker in _FENCE_MARKERS:
        out = out.replace(marker, "")
    return " ".join(out.split())


def summarize_completed_actions(confirmed: Sequence[str], *, limit: int = 8) -> list[str]:
    """Return recent successful confirmed commands with typed text redacted."""
    out: list[str] = []
    for raw in confirmed:
        entry = str(raw).strip()
        if not entry.endswith(_SUCCESS_SUFFIXES):
            continue
        out.append(_TYPED_CMD.sub(r"\1 [text]", entry))
    return out[-limit:] if limit > 0 else []


def is_progress_announcement(text: str) -> bool:
    """True when `say` text announces intent or ongoing work instead of asking."""
    s = " ".join(str(text or "").split())
    if not s or "?" in s or "？" in s:
        return False
    if _QUESTION_OR_NEED_USER.search(s):
        return False
    return bool(_PROGRESS_ANNOUNCE.search(s))


def is_in_progress_claim(summary: str) -> bool:
    """True when a `done` summary describes still-running or planned work."""
    s = " ".join(str(summary or "").split())
    if not s:
        return False
    if _IN_PROGRESS_STRONG.search(s):
        return True
    if _LEADING_PARTICIPLE_EN.search(s) and not _COMPLETION_WORDS_EN.search(s):
        return True
    return False


def classify_busy_input(text: str, active_task: str, *, last_update: str = "") -> str:
    """Classify user input arriving while a planner task is active."""
    if is_stop(text):
        return "stop"
    norm = normalize_for_dedupe(text)
    if not norm or norm == normalize_for_dedupe(active_task):
        return "duplicate"
    if last_update and norm == normalize_for_dedupe(last_update):
        return "duplicate"
    m = _QUEUE_PREFIX.match(text)
    if m and text[m.end() :].strip() and not _CORRECTION_CUE.search(text):
        return "queue"
    return "update"


def strip_queue_prefix(text: str) -> str:
    """Strip explicit queue meta-prefixes, falling back to the trimmed text."""
    trimmed = text.strip()
    stripped = _QUEUE_META_PREFIX.sub("", trimmed, count=1).strip()
    return stripped or trimmed


def is_new_task_pivot(text: str) -> bool:
    """True when the user abandons a pending question to start a new task."""
    return bool(_NEW_TASK_PIVOT.search(text or ""))


_CLARIFICATION_LEAD = re.compile(
    r"^\s*(?:是|係|對|啱|好|唔係|不是|可以|授權|確認|開左|開咗|準備好|得咗|呢個|嗰個|第[一二三四五六七八九十\d]|"
    r"上面|下面|左邊|右邊|佢|改|換|其實|"
    r"(?:yes|no|ok|okay|sure|done|ready|go\s+ahead|proceed|the\s+(?:first|second|third|last|one)|that|this|it|actually|instead)\b)",
    re.I,
)
_FRESH_DAILY_REQUEST = re.compile(
    r"(?:幫我|請幫我|看看|睇吓|睇下|處理|跟進|檢查|查吓|查下|回覆|打開|開啟|切去|搜尋|搵吓|搵下|"
    r"\b(?:help\s+me|check|look\s+at|fix|handle|reply\s+to|switch\s+to|search\s+for|find)\b)",
    re.I,
)
_TASK_CLOSURE = re.compile(
    r"(?:完成後停(?:止)?|做完停(?:止)?|\b(?:stop\s+when\s+(?:done|finished)|when\s+done[,]?\s+stop)\b)",
    re.I,
)
_STANDALONE_ACTION = re.compile(
    r"(?:輸入|打開|開啟|執行|等待|點擊|撳|㩒|只睇|檢查|查吓|查下|"
    r"\b(?:type|open|click|press|wait|run|check|inspect)\b)",
    re.I,
)
_MULTI_STEP_SEQ = re.compile(
    r"(?:然後|跟住|再空一行|再輸入|再打|再撳|再執行|\band\s+then\b|\bthen\s+)",
    re.I,
)
_MULTI_STEP_COMPLEX = re.compile(
    r"(?:逐一|逐個|每組|每個|一開四|1\s*開\s*4|分別|然後|跟住|之後|同埋|以及|並且|"
    r"先.{1,24}再|如果.{1,20}就|再.{1,16}(?:開|放|搬|恢復|查|覆|改|做)|"
    r"\band\s+then\b|\bone\s+by\s+one\b|\bstep\s+by\s+step\b|\bfirst\b.{1,30}\bthen\b|"
    r"\b(?:each|every)\s+(?:pane|tab|window|terminal|file|item|app)\b|"
    r"\ball\s+(?:the\s+)?(?:old\s+)?(?:panes|tabs|windows|terminals|files)\b)",
    re.I,
)


def is_multistep_task(text: str) -> bool:
    """True when a task explicitly asks for multiple sequential or batched steps."""
    s = " ".join(str(text or "").split())
    if not s:
        return False
    return bool(_MULTI_STEP_COMPLEX.search(s))


def is_revision_or_continuation(text: str) -> bool:
    """True for explicit continuations or corrections of a stopped task."""
    if is_new_task_pivot(text):
        return False
    return bool(_REVISION_OR_CONT.search(text or ""))


def is_standalone_new_task(text: str) -> bool:
    """True when text is clearly a self-contained new task rather than a short clarification reply."""
    s = (text or "").strip()
    if not s:
        return False
    if is_new_task_pivot(s):
        return True
    if _CLARIFICATION_LEAD.match(s):
        return False
    if _TASK_CLOSURE.search(s):
        return True
    if len(s) >= 8 and _FRESH_DAILY_REQUEST.search(s):
        return True
    if len(s) >= 25 and _STANDALONE_ACTION.search(s) and _MULTI_STEP_SEQ.search(s):
        return True
    sentences = [seg.strip() for seg in re.split(r"[。！？.!?]", s) if seg.strip()]
    if len(sentences) >= 2 and len(s) >= 40 and _STANDALONE_ACTION.search(s):
        return True
    return False
