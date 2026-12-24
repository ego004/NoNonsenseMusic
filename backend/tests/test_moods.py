"""A mood, or any words, answered from what people put in playlists under those words (services/moods.py)."""
import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import Listing
from music_backend.services import moods
from music_backend.services.autoplay import Known
from music_backend.sources import SourceUnavailable, ytmusic
from conftest import TEST_URL, sign_up


def song(n, artist=None):
    return Listing(source="ytmusic", id=f"v{n}", title=f"Song number {n}", artists=[artist or f"Artist {n}"], album=None, duration=200, popularity=None)


def order(playlists, known=None, taken=None, limit=40):
    return [s.id for s in moods.choose(moods.agree(playlists), known or Known([], set()), taken or {}, limit)]


def test_songs_in_more_of_the_playlists_come_first():
    a, b, c = [song(1), song(2), song(3)], [song(4), song(2)], [song(5), song(2), song(3)]
    assert order([a, b, c])[:2] == ["v2", "v3"]


def test_a_huge_playlist_says_less_about_each_of_its_songs():
    """A list of 100 songs called the same thing is anyone's; one of 10 was chosen."""
    huge, small = [song(n) for n in range(100, 200)], [song(n) for n in range(10)]
    assert set(order([huge, small])[:8]) <= {s.id for s in small}


def test_one_upload_of_a_song_is_enough_and_an_artist_does_not_fill_the_list():
    twin = song(1).model_copy(update={"id": "other-upload"})
    assert len(order([[song(1)], [twin]])) == 1
    many = [[song(n, "One Artist") for n in range(30)] + [song(n) for n in range(40, 60)]]
    assert sum(1 for id in order(many, limit=20) if int(id[1:]) < 30) <= 4


def test_no_artist_comes_twice_in_a_row():
    pairs = [[song(n, f"Artist {n // 2}") for n in range(20)]]
    names = [int(id[1:]) // 2 for id in order(pairs)]
    assert len(names) == 20 and all(a != b for a, b in zip(names, names[1:]))


def test_artists_you_take_to_come_earlier():
    lists = [[song(n) for n in range(20)]]
    assert order(lists, taken={"artist19": (20, 0)}).index("v19") < order(lists).index("v19")


def test_every_fourth_song_is_one_you_love():
    """All new is tiring: a mood is put on to be enjoyed, not studied."""
    from datetime import datetime, timedelta, timezone
    long_ago = datetime.now(timezone.utc) - timedelta(days=60)
    def heard(n, title, artists, loved):
        return {"id": n, "last": long_ago, "title": title, "artists": artists, "sources": ["ytmusic"], "ids": [f"v{n}"], "liked": loved, "finished": loved, "loved": loved}
    since = [heard(n, "something else", ["Someone"], False) for n in range(100, 160)]       # what was played last is held back
    loved = [*since, *(heard(n, song(n).title, song(n).artists, True) for n in (30, 31))]
    got = order([[song(n) for n in range(40)]], known=Known(loved, set()), limit=12)
    assert [got.index("v30"), got.index("v31")] == [3, 7]


def test_a_song_comes_before_what_someone_uploaded_and_streams_of_hours_are_left_out():
    fan, stream = song(1).model_copy(update={"kind": "upload"}), song(2).model_copy(update={"duration": 43000})
    assert order([[fan, stream, song(3)], [fan, stream]]) == ["v3", "v1"]


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend.main import app
    with TestClient(app) as client:
        moods.kept.clear()
        sign_up(client)
        yield client


def playlists(monkeypatch, by_id: dict):
    async def find(words):
        return list(by_id)

    async def read(id):
        if isinstance(by_id[id], Exception):
            raise by_id[id]
        return by_id[id]
    monkeypatch.setattr(ytmusic, "playlists_called", find), monkeypatch.setattr(ytmusic, "playlist_songs", read)


def test_any_words_give_songs(client, monkeypatch):
    playlists(monkeypatch, {"a": [song(1), song(2)], "b": [song(2)], "gone": SourceUnavailable("private")})
    got = client.get("/mood", params={"words": "late night drive"}).json()
    assert [s["best"]["id"] for s in got] == ["v2", "v1"]


def test_one_mood_is_read_once_and_only_its_best_songs_are_kept(client, monkeypatch):
    playlists(monkeypatch, {str(n): [song(n * 100 + i) for i in range(100)] for n in range(12)})
    client.get("/mood", params={"words": "Rain"})
    playlists(monkeypatch, {})
    assert len(client.get("/mood", params={"words": " rain "}).json()) == 40
    assert len(moods.agree([[song(n * 100 + i) for i in range(100)] for n in range(12)])) == moods.KEEP


def test_when_nothing_can_be_read_it_says_so(client, monkeypatch):
    playlists(monkeypatch, {"a": SourceUnavailable("down")})
    assert client.get("/mood", params={"words": "snow"}).status_code == 502
    playlists(monkeypatch, {})
    assert client.get("/mood", params={"words": "zzzz"}).json() == []


def test_the_moods_are_words_to_ask_with(client):
    got = client.get("/home").json()["moods"]
    assert len(got) >= 10 and all(m["name"] and m["words"] for m in got)
