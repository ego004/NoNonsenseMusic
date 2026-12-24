"""Lyrics into the reader's language (services/translate.py): the song's own language is JioSaavn's word for it, each line's
is Google's, and Hindi or Punjabi in Latin letters is put in its own script first. The lines here are made up."""
import asyncio

import httpx
import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.services import translate
from conftest import TEST_URL, sign_up


class Google:
    """What the two services answered these lines on 24 Dec 2026."""
    auto = {"This is my city": ("This is my city", "en"),
            "Raat bhar neend nahi aayi mujhe": ("The night does not come to me in need", "hi"),
            "Paise kam the par sapne bade the bhai": ("Paise kam de par sapne bade bhai", "hi"),
            "Scene on hai bhai log ka": ("Scene is on bhai log ka", "hi"),
            "Ve main tainu kinni vaari samjhaya si": ("I understood what I kept in mind", "hi"),
            "Mhara gaam sabte nyara se": ("Mhara gaam sabte nyara se", "gu"),
            "मेरा घर": ("my house", "hi")}
    scripts = {"Raat bhar neend nahi aayi mujhe": "रात भर नींद नहीं आई मुझे",
               "Paise kam the par sapne bade the bhai": "पैसे कम थे पर सपने बड़े थे भाई",
               "Ve main tainu kinni vaari samjhaya si": "ਵੇ ਮੈਂ ਤੈਨੂੰ ਕਿੰਨੀ ਵਾਰੀ ਸਮਝਾਇਆ ਸੀ",
               "Mhara gaam sabte nyara se": "म्हारा गाम सबते न्यारा से"}
    known = {"रात भर नींद नहीं आई मुझे": "I couldn't sleep the whole night",
             "पैसे कम थे पर सपने बड़े थे भाई": "Money was less but dreams were big brother.",
             "ਵੇ ਮੈਂ ਤੈਨੂੰ ਕਿੰਨੀ ਵਾਰੀ ਸਮਝਾਇਆ ਸੀ": "How many times did I explain to you?",
             "म्हारा गाम सबते न्यारा से": "म्हारा गाम सबते न्यारा से"}
    latin = {"This is my city": "yah mera shahar hai", "ਵੇ ਮੈਂ ਤੈਨੂੰ ਕਿੰਨੀ ਵਾਰੀ ਸਮਝਾਇਆ ਸੀ": "mainne tumhen kitanee baar samajhaaya"}

    def __init__(self, monkeypatch, language):
        self.asked = []

        async def lines(texts, source, target):
            self.asked.append((source, target, len(texts)))
            return [self.auto[t] if source == "auto" else (self.known[t], source) for t in texts]

        async def script(texts, language):
            self.asked.append(("script", language, len(texts)))
            return [self.scripts.get(t) for t in texts]

        async def romanized(texts):
            return [self.latin[t] for t in texts]

        async def of_song(title, artists):
            return language
        monkeypatch.setattr(translate, "google", lines), monkeypatch.setattr(translate, "own_script", script)
        monkeypatch.setattr(translate, "romanized", romanized), monkeypatch.setattr(translate, "song_language", of_song)


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend.main import app
    with TestClient(app) as client:
        translate.kept.clear()
        sign_up(client)
        yield client


def ask(client, *lines, target="en"):
    r = client.post("/translate", json={"title": "A Song", "artists": ["Alex"], "lines": list(lines), "target": target})
    assert r.status_code == 200, r.text
    return r.json()


def test_english_lines_in_a_hindi_song_are_left_and_the_hindi_ones_translated(client, monkeypatch):
    """Asked as one text it was "English", and not one line was translated."""
    Google(monkeypatch, "hi")
    got = ask(client, "This is my city", "Paise kam the par sapne bade the bhai", "", "This is my city")
    assert got == {"lines": ["", "Money was less but dreams were big brother.", "", ""], "same": False}


def test_hindi_in_latin_letters_is_put_in_its_own_script_first(client, monkeypatch):
    """Asked as it stood, the answer was good English and a wrong meaning: nothing in it shows that."""
    Google(monkeypatch, "hi")
    assert ask(client, "Raat bhar neend nahi aayi mujhe")["lines"] == ["I couldn't sleep the whole night"]


def test_a_song_jiosaavn_does_not_have_goes_by_each_lines_own_language(client, monkeypatch):
    Google(monkeypatch, None)
    assert ask(client, "Raat bhar neend nahi aayi mujhe", "This is my city")["lines"] == ["I couldn't sleep the whole night", ""]


def test_a_line_that_cannot_be_put_in_its_script_keeps_the_direct_answer(client, monkeypatch):
    Google(monkeypatch, "hi")
    monkeypatch.setitem(Google.auto, "Scene on hai bhai log ka", ("It is all happening, brothers", "hi"))
    assert ask(client, "Scene on hai bhai log ka")["lines"] == ["It is all happening, brothers"]


def test_punjabi_is_read_as_punjabi(client, monkeypatch):
    """Google hears Hindi in Punjabi written in Latin letters, and answers with something else entirely."""
    Google(monkeypatch, "pa")
    assert ask(client, "Ve main tainu kinni vaari samjhaya si")["lines"] == ["How many times did I explain to you?"]


def test_a_line_no_one_can_translate_shows_nothing_rather_than_itself(client, monkeypatch):
    Google(monkeypatch, "hi")
    assert ask(client, "Mhara gaam sabte nyara se", "मेरा घर")["lines"] == ["", "my house"]


def test_lyrics_already_in_the_readers_language_say_so(client, monkeypatch):
    Google(monkeypatch, "en")
    assert ask(client, "This is my city", "This is my city") == {"lines": [], "same": True}


def test_each_line_is_asked_once_and_the_answer_kept(client, monkeypatch):
    google = Google(monkeypatch, "en")
    ask(client, *["This is my city"] * 40), ask(client, *["This is my city"] * 40)
    assert google.asked == [("auto", "en", 1)]


def test_a_hindi_reader_gets_hindi_in_latin_letters_in_hindi(client, monkeypatch):
    Google(monkeypatch, "hi")
    assert ask(client, "Raat bhar neend nahi aayi mujhe", "मेरा घर", target="hi")["lines"] == ["रात भर नींद नहीं आई मुझे", ""]


def test_into_hinglish_only_what_is_not_hindi_already(client, monkeypatch):
    Google(monkeypatch, "pa")
    assert ask(client, "This is my city", "Ve main tainu kinni vaari samjhaya si", target="hi-Latn")["lines"] == [
        "yah mera shahar hai", "mainne tumhen kitanee baar samajhaaya"]
    Google(monkeypatch, "hi"), translate.kept.clear()
    assert ask(client, "Raat bhar neend nahi aayi mujhe", target="hi-Latn") == {"lines": [], "same": True}


# ---------- the services' own replies ----------

def answering(monkeypatch, reply):
    asked = []

    def handle(request):
        asked.append(request)
        return httpx.Response(200, json=reply(request))
    monkeypatch.setattr(translate.http, "_client", httpx.AsyncClient(transport=httpx.MockTransport(handle)))
    return asked


def test_a_whole_song_is_put_in_its_script_though_the_service_stops_at_36_words(monkeypatch):
    """Google Input Tools answers "SUCCESS" with the first 36 words and drops the rest."""
    def reply(request):
        text, out = request.url.params["text"], []
        for line in text.split("\n"):
            out.append(" ".join(w.upper() for w in line.split()))
        words = " ".join(out).split()
        if len(words) > 36:
            out = [" ".join(words[:36])]
        return ["SUCCESS", [[text, ["\n".join(out)], [], {}]]]
    asked = answering(monkeypatch, reply)
    song = [f"mera dil udaas hai aaj {n}" for n in range(40)] + ["ek " * 40]
    got = asyncio.run(translate.own_script(song, "hi"))
    assert got[:40] == [line.upper() for line in song[:40]] and got[40] is None, "a line too long for it is left"
    assert all(len(r.url.params["text"].split()) <= 36 for r in asked)


def test_hinglish_is_read_from_the_last_part_of_the_reply(monkeypatch):
    asked = answering(monkeypatch, lambda r: [[["यह मेरा शहर है\n", "This is my city\n", None, None, 3], ["मैं जाग गया", "I woke up", None, None, 3],
                                       [None, None, "yah mera shahar hai\nmain jaag gaya"]], None, "en"])
    assert asyncio.run(translate.romanized(["This is my city", "I woke up"])) == ["yah mera shahar hai", "main jaag gaya"]
    assert asked[0].url.params.get_list("dt") == ["t", "rm"], "asked for the letters alone, it sends none"
