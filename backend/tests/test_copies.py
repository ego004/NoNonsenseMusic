"""POST /copies: other copies of a song whose own will not play (24 Dec: 3 of 130 songs autoplay gave were a video YouTube
had taken down, with no other copy known, and the app went on to the next song)."""
import psycopg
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
        with psycopg.connect(TEST_URL) as conn:
            conn.execute("TRUNCATE events, likes, playlist_items, listings, songs CASCADE")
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


# ---------- found by the app on JioSaavn ----------
# JioSaavn shows each country its own songs: asked from abroad it had 1 of 40 songs, from inside the country 20, and it
# plays them to anyone. So the app searches it, and the server reads what it found, by id, and keeps what is the song.

def details(monkeypatch, *songs):
    asked = []

    async def get_songs(ids):
        asked.append(list(ids))
        return [s for s in songs if s.id in ids]
    monkeypatch.setattr(jiosaavn, "get_songs", get_songs)
    return asked


def offer(client, ids, *known):
    return client.post("/copies", json={"listings": [l.model_dump() for l in known], "jiosaavn": ids})


def test_what_the_app_found_is_read_by_id_and_only_the_song_itself_counts(client, monkeypatch):
    searched = finding(monkeypatch, ytmusic=[copy("ytmusic", "y")])
    asked = details(monkeypatch, copy("jiosaavn", "j1"), copy("jiosaavn", "cover", artists=["Sam"]), copy("jiosaavn", "long", duration=260))
    r = offer(client, ["cover", "j1", "long"], copy("ytmusic", "gone"))
    assert [(l["source"], l["id"]) for l in r.json()["listings"]] == [("jiosaavn", "j1")]
    assert asked == [["cover", "j1", "long"]] and searched == []       # the app has searched: no second search


def test_a_stored_song_keeps_the_copy_and_plays_it_from_then_on(client, monkeypatch):
    finding(monkeypatch, ytmusic=[copy("ytmusic", "y")])
    details(monkeypatch, copy("jiosaavn", "j1"))
    known = client.get("/search", params={"q": "song alex"}).json()["songs"][0]
    assert known["best"]["source"] == "ytmusic"
    assert client.post("/liked", json={"listings": known["listings"]}).status_code == 200
    offer(client, ["j1"], copy("ytmusic", "y"))
    songs = client.get("/liked").json()
    assert [s["best"]["source"] for s in songs] == ["jiosaavn"]
    assert {l["id"] for l in songs[0]["listings"]} == {"y", "j1"}


def test_a_song_nobody_kept_is_not_stored(client, monkeypatch):
    finding(monkeypatch)
    details(monkeypatch, copy("jiosaavn", "j1"))
    assert offer(client, ["j1"], copy("ytmusic", "passing")).json()["listings"]
    with psycopg.connect(TEST_URL) as conn:
        assert conn.execute("SELECT count(*) FROM listings WHERE source_id IN ('j1', 'passing')").fetchone()[0] == 0


@pytest.mark.parametrize("ids", [["a b"], ["../x"], ["x" * 40], [str(i) for i in range(11)]])
def test_only_ids_and_a_few_of_them(client, monkeypatch, ids):
    asked = details(monkeypatch)
    assert offer(client, ids, copy("ytmusic", "y")).status_code == 422 and asked == []


def test_jiosaavn_being_down_is_no_copy_not_an_error(client, monkeypatch):
    async def get_songs(ids):
        raise SourceUnavailable("down")
    monkeypatch.setattr(jiosaavn, "get_songs", get_songs)
    r = offer(client, ["j1"], copy("ytmusic", "y"))
    assert r.status_code == 200 and r.json()["listings"] == []
