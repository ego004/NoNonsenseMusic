"""POST /copies: other copies of a song whose own will not play (24 Dec: 3 of 130 songs autoplay gave were a video YouTube
had taken down, with no other copy known, and the app went on to the next song)."""
import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import Listing
from music_backend.sources import SourceUnavailable, jiosaavn, youtube, ytmusic
from conftest import TEST_URL, sign_up


def copy(source, id, title="Song", artists=("Alex",), duration=200, kind="audio"):
    return Listing(source=source, id=id, title=title, artists=list(artists), album=None, duration=duration, popularity=None, kind=kind)


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend import main
    with TestClient(main.app) as client:
        main.search_answers.clear()
        sign_up(client)
        yield client


def finding(monkeypatch, **found):
    asked = []
    for name, module in (("jiosaavn", jiosaavn), ("ytmusic", ytmusic), ("youtube", youtube)):
        async def search(query, name=name):
            asked.append((name, query))
            if isinstance(found.get(name), Exception):
                raise found[name]
            return found.get(name, [])
        monkeypatch.setattr(module, "search", search)
    return asked


def ask(client, *gone):
    r = client.post("/copies", json={"listings": [l.model_dump() for l in gone]})
    assert r.status_code == 200, r.text
    return [(l["source"], l["id"]) for l in r.json()["listings"]]


def test_the_same_recording_from_every_source_and_nothing_else(client, monkeypatch):
    finding(monkeypatch, jiosaavn=[copy("jiosaavn", "j", "Song"), copy("jiosaavn", "other", "Another Song"), copy("jiosaavn", "cover", "Song", ["Sam"])],
            ytmusic=[copy("ytmusic", "gone"), copy("ytmusic", "y", "Song"), copy("ytmusic", "long", "Song", duration=420)], youtube=[copy("youtube", "u", "Alex - Song (Official Video)", duration=203, kind="upload"), copy("youtube", "remix", "Song Remix", duration=230, kind="upload")])
    assert ask(client, copy("ytmusic", "gone")) == [("ytmusic", "y"), ("jiosaavn", "j"), ("youtube", "u")]


def test_a_source_that_is_down_does_not_hide_the_others(client, monkeypatch):
    finding(monkeypatch, jiosaavn=SourceUnavailable("down"), ytmusic=[copy("ytmusic", "y", "Song")])
    assert ask(client, copy("ytmusic", "gone")) == [("ytmusic", "y")]


def test_no_other_copy_is_an_answer(client, monkeypatch):
    finding(monkeypatch)
    assert ask(client, copy("ytmusic", "gone")) == []
