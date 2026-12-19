"""Offline regression tests for Hong Kong Cantonese (yue) voice, prompt, instant, and region-403 support."""

import pytest

from freefall import instant
from freefall.audio.stt import (
    CANTONESE_STT_PROMPT,
    GeminiTranscription,
    OpenAITranscription,
    language_name,
    normalize_language,
)
from freefall.audio.utterance import is_stop
from freefall.audio.voice import _spoken_units
from freefall.brain.prompt import system_prompt
from freefall.live.agent import LIVE_PROMPT, live_prompt
from freefall.providers.base import ProviderError, next_step


@pytest.mark.parametrize("code", ["yue", "YUE", "yue-HK", "yue_Hant_HK", "zh-HK", "zh_hk", "zh-yue"])
def test_cantonese_language_tags_normalize_to_yue(code):
    assert normalize_language(code) == "yue"
    assert language_name(code) == "Cantonese"


def test_mandarin_tag_stays_zh():
    assert normalize_language("zh-Hans") == "zh"
    assert language_name("zh-Hans") == "Chinese"


def test_stt_prompts_and_form_for_cantonese():
    oai = OpenAITranscription("gpt-4o-mini-transcribe", "k", "https://api.openai.com/v1", language="zh-HK")
    form = oai.form()
    assert form["language"] == "zh"
    assert form["prompt"] == CANTONESE_STT_PROMPT

    gem = GeminiTranscription("gemini-3.5-flash-lite", "k", "https://example.invalid", language="yue")
    assert "Hong Kong Cantonese" in gem.prompt
    assert "Traditional Chinese" in gem.prompt


def test_planner_and_live_prompts_support_cantonese():
    yue_sys = system_prompt(language="yue")
    assert "Hong Kong Cantonese" in yue_sys
    assert "撳/㩒=click" in yue_sys
    assert "Command words stay in English" in yue_sys

    zh_sys = system_prompt(language="zh")
    assert "the user speaks Chinese" in zh_sys
    assert "Cantonese" in zh_sys

    assert live_prompt("") == LIVE_PROMPT
    assert live_prompt("auto") == LIVE_PROMPT
    yue_live = live_prompt("zh-HK")
    assert "Hong Kong Cantonese" in yue_live
    assert "Keep tool names and command verbs in English" in yue_live


@pytest.mark.parametrize("phrase", ["停呀", "停手", "停低", "唔好郁", "咪郁", "唔使做", "收手", "唔好做", "唔該停手"])
def test_cantonese_stop_words(phrase):
    assert is_stop(phrase)


@pytest.mark.parametrize("phrase", ["停低個計時器", "幫我搵返首歌", "唔該開 Safari"])
def test_cantonese_tasks_are_not_stop_words(phrase):
    assert not is_stop(phrase)


def test_spoken_units_count_cjk_characters_and_latin_words():
    assert _spoken_units("hello world now") == 3
    assert _spoken_units("開Safari") == 2
    assert _spoken_units("幫我撳個制") == 5
    assert _spoken_units("幫我開 Safari 搵資料") == 7


def test_cantonese_instant_commands_and_browser_guard():
    assert instant.match("唔該碌落去。").dy > 0
    assert instant.match("幫我拉上去！").dy < 0
    assert instant.match("撳兩下") == instant.Intent("click", count=2)
    assert instant.match("㩒右鍵") == instant.Intent("click", button="right")
    assert instant.match("點一下") == instant.Intent("click")
    assert instant.match("復原", platform="macos") == instant.Intent("press", keys=("cmd", "z"))

    # Browser-only shortcuts stay gated by is_browser(app).
    assert instant.match("返去", platform="macos", app="Safari") == instant.Intent("press", keys=("cmd", "["))
    assert instant.match("開新分頁", platform="macos", app="Google Chrome") == instant.Intent("press", keys=("cmd", "t"))
    assert instant.match("搵嘢", platform="macos", app="TextEdit") is None
    assert instant.match("返去", platform="macos", app="Finder") is None

    # Multi-clause Cantonese tasks still go to the model.
    assert instant.match("幫我開 Safari 同搵天氣") is None


def test_next_step_distinguishes_region_403_from_auth_failure():
    region = ProviderError("HTTP 403 from api.openai.com: Country, region, or territory not supported", status=403)
    msg = next_step(region)
    assert msg is not None and "VPN" in msg and "Re-enter the key" not in msg

    auth_403 = ProviderError("HTTP 403 from api.openai.com: invalid organization access", status=403)
    assert "Re-enter the key" in (next_step(auth_403) or "")

    auth_401 = ProviderError("HTTP 401 from api.openai.com: expired key", status=401)
    assert "Re-enter the key" in (next_step(auth_401) or "")
