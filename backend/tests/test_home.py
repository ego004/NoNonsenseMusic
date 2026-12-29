"""Home and Search know the person (services/home.py): songs found by searching, what to pick up again, a song to start
with, and songs new to them. No network: YouTube Music's reads are replaced."""
import asyncio

from collections import Counter

import psycopg
import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import Listing
from music_backend.services import home, library
from music_backend.sources import SourceUnavailable, jiosaavn, ytmusic
from conftest import TEST_URL, sign_up

pytestmark = pytest.mark.usefixtures("trust_client_listings")


def by(artist, n, source="ytmusic"):
    return Listing(source=source, id=f"{artist}{n}", title=f"{artist} song {n}", artists=[artist], album=None, duration=200,
                   popularity=None, artist_ids=[f"UC{artist}"])


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)

    async def nothing(*a, **k):
        return None
    monkeypatch.setattr(ytmusic, "artist_page", nothing)
    from music_backend.main import app
    with TestClient(app) as client:
        with psycopg.connect(TEST_URL) as conn:
            conn.execute("TRUNCATE searched, autoplay_served, events, likes, listings, songs CASCADE")
        sign_up(client)
        yield client


def post(client, path, copy, **extra):
    r = client.post(path, json={"listings": [copy.model_dump()], **extra})
    assert r.status_code == 200, r.text
    return r.json()["song_id"]


def played(client, copy, days_ago=0, type="play", times=1):
    for _ in range(times):
        id = post(client, "/events", copy, type=type, position=0)
    with psycopg.connect(TEST_URL) as conn:
        conn.execute("UPDATE events SET at = now() - make_interval(days => %s) WHERE song_id = %s", [days_ago, id])
    return id


def titles(songs):
    return [s["title"] for s in songs]


# ---------- the songs you searched for ----------

def test_a_song_found_by_searching_is_kept_newest_first_and_once(client):
    for n in (1, 2, 1):
        post(client, "/searched", by("Stan", n))
    got = client.get("/searched").json()
    assert titles(got) == ["Stan song 1", "Stan song 2"] and got[0]["liked"] is False and got[0]["best"]["id"] == "Stan1"


def test_one_can_be_forgotten_and_so_can_all(client):
    one, _ = post(client, "/searched", by("Stan", 1)), post(client, "/searched", by("Stan", 2))
    assert client.delete(f"/searched/{one}").status_code == 204 and titles(client.get("/searched").json()) == ["Stan song 2"]
    assert client.delete("/searched").status_code == 204 and client.get("/searched").json() == []


def test_searches_are_yours_alone_and_not_what_friends_see(client):
    post(client, "/searched", by("Stan", 1))
    with psycopg.connect(TEST_URL) as conn:
        assert conn.execute("SELECT count(*) FROM events").fetchone()[0] == 0
    sign_up(client)
    assert client.get("/searched").json() == []


def test_a_searched_song_stored_twice_and_made_one_stays_in_the_history(client):
    first, second = post(client, "/searched", by("Stan", 1)), post(client, "/searched", by("Stan", 2))

    async def merge():
        async with await psycopg.AsyncConnection.connect(TEST_URL, row_factory=psycopg.rows.dict_row, autocommit=True) as conn:
            await library.merge_songs(conn, second, first, "a test")
    asyncio.run(merge())
    assert len(client.get("/searched").json()) == 1


# ---------- Home ----------

def test_jump_back_in_is_what_you_liked_or_searched_for_not_what_happened_to_play(client):
    played(client, by("Auto", 1))
    post(client, "/liked", by("Liked", 1))
    post(client, "/searched", by("Found", 1))
    assert titles(client.get("/home").json()["back"]) == ["Found song 1", "Liked song 1"]


def test_a_song_liked_and_searched_for_comes_once(client):
    post(client, "/liked", by("Both", 1)), post(client, "/searched", by("Both", 1))
    assert titles(client.get("/home").json()["back"]) == ["Both song 1"]


def test_songs_you_liked_and_have_not_heard_for_a_month_come_back(client):
    for n, days in ((1, 60), (2, 3)):
        post(client, "/liked", by("Old", n)), played(client, by("Old", n), days)
    post(client, "/liked", by("Never", 1))
    with psycopg.connect(TEST_URL) as conn:
        conn.execute("UPDATE likes SET liked_at = now() - interval '90 days'")
    missed = client.get("/home").json()["missed"]
    assert sorted(titles(missed)) == ["Never song 1", "Old song 1"] and all(s["liked"] for s in missed)
    assert titles(client.get("/home").json()["missed"]) == titles(missed), "the same all day"


def test_songs_you_heard_through_and_never_liked_come_back_too(client):
    for n, days in ((1, 60), (2, 3)):
        played(client, by("Through", n), days), played(client, by("Through", n), days, "finish")
    played(client, by("Left", 1), 60), played(client, by("Left", 1), 60, "skip")
    # finished once, and left at once more often than that
    played(client, by("Over", 1), 60), played(client, by("Over", 1), 60, "finish"), played(client, by("Over", 1), 60, "skip", times=2)
    missed = client.get("/home").json()["missed"]
    assert titles(missed) == ["Through song 1"] and not missed[0]["liked"]


# ---------- one tap ----------

def test_start_gives_a_song_you_love_that_you_have_not_just_heard(client):
    played(client, by("Loved", 1), 9, "finish", times=2), played(client, by("Loved", 1), 9)
    played(client, by("Loved", 2), 0, "finish", times=5), played(client, by("Loved", 2), 0)
    played(client, by("Tried", 1), 9)
    assert {client.get("/start").json()["title"] for _ in range(10)} == {"Loved song 1"}


def test_start_may_be_a_song_you_liked_and_never_played_here(client):
    post(client, "/liked", by("Loved", 3))
    assert client.get("/start").json()["title"] == "Loved song 3"


def test_start_has_nothing_to_go_on_at_first(client):
    assert client.get("/start").status_code == 404


# ---------- new to you ----------

def artists(monkeypatch, songs: dict, related: dict):
    asked = []

    async def page(id):
        asked.append(id)
        name = id.removeprefix("UC")
        if name == "Down":
            raise SourceUnavailable("down")
        return ytmusic.ArtistPage(name, name, [(f"UC{r}", r) for r in related.get(name, [])]) if name in songs else None

    async def its_list(list_id):
        return [by(list_id, n) for n in range(songs[list_id])]
    monkeypatch.setattr(ytmusic, "artist_page", page), monkeypatch.setattr(ytmusic, "playlist_songs", its_list)
    return asked


def test_new_songs_are_your_artists_famous_ones_you_have_not_heard_then_artists_around_them(client, monkeypatch):
    """Until 29 Dec it was songs by strangers alone, any of their hundred: the famous ones of the artists they play come first."""
    artists(monkeypatch, {"Stan": 100, "Near": 100, "Close": 100, "Known": 100}, {"Stan": ["Near", "Close", "Known", "Down"]})
    for n in range(5):
        played(client, by("Stan", n), 2, "finish", times=3), played(client, by("Stan", n), 2)
    played(client, by("Known", 1), 2, "finish", times=2), played(client, by("Known", 1), 2)
    post(client, "/liked", by("Known", 0))                                              # liked, and never played here
    got = client.get("/discover").json()
    count = Counter(s["artists"][0] for s in got)
    place = lambda s: int(s["title"].split()[-1])
    assert set(count) == {"Stan", "Known", "Near", "Close"} and count["Stan"] + count["Known"] > count["Near"] + count["Close"] > 0
    assert all(place(s) < home.FAMOUS for s in got), "none of their deep cuts"
    assert not {"Stan song 0", "Stan song 4", "Known song 1", "Known song 0"} & set(titles(got)), "nothing you know"
    assert all(a["artists"] != b["artists"] for a, b in zip(got, got[1:])), "not one artist's songs in a row"


def test_new_songs_are_the_same_all_day_and_read_once(client, monkeypatch):
    asked = artists(monkeypatch, {"Stan": 30, "Near": 20}, {"Stan": ["Near"]})
    played(client, by("Stan", 1), 2, "finish", times=3), played(client, by("Stan", 1), 2)
    first = titles(client.get("/discover").json())
    count = len(asked)
    assert titles(client.get("/discover").json()) == first and len(asked) == count


def test_with_nothing_played_there_is_nothing_new_to_show_and_no_error(client):
    assert client.get("/discover").json() == []
