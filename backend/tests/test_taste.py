"""Autoplay from the server's side (24 Dec 2026): it starts from the song the person put on and stays there, reads that
artist's songs and circle, and keeps what it gave and how each song was received. What it picks: test_autoplay.py.

Why not a recommender trained on everyone's listening: measured on this server's own history, what one person had
played before predicted their reaction to a song new to them no better than 0.585 (0.5 is a coin) and other friends'
plays covered 7% of the songs a person met for the first time (session co-plays: 1%): there are four active
listeners. No network: each source's functions are replaced."""
import asyncio
import time

import psycopg
import pytest
from psycopg.rows import dict_row
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import Listing
from music_backend.services import taste
from music_backend.sources import SourceUnavailable, jiosaavn, ytmusic
from conftest import TEST_URL, sign_up

pytestmark = pytest.mark.usefixtures("trust_client_listings")


def song(id, title=None, source="ytmusic"):
    return Listing(source=source, id=id, title=title or f"Song {id}", artists=["Alex"], album=None, duration=200,
                   popularity=None)


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    for module in (jiosaavn, ytmusic):
        monkeypatch.setattr(module, "radio", empty_radio)
    monkeypatch.setattr(ytmusic, "artist_page", no_artist)
    from music_backend.main import app
    with TestClient(app) as client:
        with psycopg.connect(TEST_URL) as conn:
            conn.execute("TRUNCATE autoplay_served, events, likes, listings, songs CASCADE")
        sign_up(client)
        yield client


async def empty_radio(source_id, limit=25):
    return []


async def no_artist(artist_id):
    return None


def stations(monkeypatch, by_video: dict):
    """YouTube Music's station for each video: a list, or an error to raise."""
    async def fake(source_id, limit=25):
        answer = by_video.get(source_id, [])
        if isinstance(answer, Exception):
            raise answer
        return answer
    monkeypatch.setattr(ytmusic, "radio", fake)


def heard(client, copy, type="finish", position=180):
    r = client.post("/events", json={"type": type, "position": position, "listings": [copy.model_dump()]})
    assert r.status_code == 200, r.text
    return r.json()["song_id"]


def like(client, copy):
    assert client.post("/liked", json={"listings": [copy.model_dump()]}).status_code == 200


def ask(client, seed="v-seed", **extra):
    body = {"seed": {"source": "ytmusic", "source_id": seed}, "limit": 25} | extra
    r = client.post("/radio", json=body)
    assert r.status_code == 200, r.text
    return [s["best"]["id"] for s in r.json()["songs"]]


def served(origin=None):
    with psycopg.connect(TEST_URL) as conn:
        rows = conn.execute("SELECT origin, keys FROM autoplay_served ORDER BY id").fetchall()
    return [r for r in rows if origin in (None, r[0])]


# ---------- the thread: a sitting stays where it was put ----------

def by(artist, n, artist_id=None):
    return Listing(source="ytmusic", id=f"{artist}{n}", title=f"{artist} song {n}", artists=[artist], album=None, duration=200,
                   popularity=None, artist_ids=[artist_id or f"UC{artist}"])


def artists(monkeypatch, songs: dict, related: dict | None = None) -> list[str]:
    """YouTube Music's artists: how many songs each has, and who is related to whom. Returns the ids asked for."""
    asked = []

    async def fake(artist_id):
        asked.append(artist_id)
        name = artist_id.removeprefix("UC")
        if isinstance(songs.get(name), Exception):
            raise songs[name]
        if name not in songs:
            return None
        return ytmusic.ArtistPage(name, name, [(f"UC{r}", r) for r in (related or {}).get(name, [])])

    async def its_list(list_id):
        return [by(list_id, n) for n in range(songs[list_id])]
    monkeypatch.setattr(ytmusic, "artist_page", fake)
    monkeypatch.setattr(ytmusic, "playlist_songs", its_list)
    return asked


def names(got):
    return {id.rstrip("0123456789") for id in got}


def test_it_plays_the_artist_and_their_circle(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0), *(by(f"Hit{'abcdefgh'[n]}", n) for n in range(8))]})
    artists(monkeypatch, {"Stan": 40, "Near": 30, "Close": 30}, {"Stan": ["Near", "Close"]})
    got = ask(client, "Stan0", limit=20)
    assert [r[0] for r in served()][:7] == ["artist", "circle", "artist", "circle", "station", "artist", "circle"], "and where each came from is kept"
    assert {n[:3] for n in names(got)} == {"Sta", "Nea", "Clo", "Hit"} and "Stan0" not in got


def test_a_refill_starts_from_the_song_you_put_on_not_from_the_last_one_it_gave(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0), by("Hit", 1)], "Near1": [by("Near", 1), by("Far", 1)]})
    artists(monkeypatch, {"Stan": 60, "Near": 30, "Far": 30}, {"Stan": ["Near"], "Near": ["Far"]})
    first = ask(client, "Stan0", limit=10)
    last = [id for id in first if id.startswith("Near")][-1]
    heard(client, by("Near", int(last.removeprefix("Near"))), "play", 0)
    more = ask(client, last, limit=10, exclude=[{"source": "ytmusic", "source_id": id} for id in first])
    assert sum(id.startswith("Stan") for id in more) >= 4 and "Far" not in names(more)
    assert not set(first) & set(more)


def test_a_song_you_put_on_yourself_starts_a_new_thread(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0)], "Far0": [by("Far", 0)]})
    artists(monkeypatch, {"Stan": 30, "Far": 30})
    ask(client, "Stan0", limit=10)
    assert names(ask(client, "Far0", limit=10)) == {"Far"}


def test_a_song_it_gave_that_you_then_put_on_yourself_starts_a_new_thread(client, monkeypatch):
    """Put on from a search, the queue holds none of the sitting's other songs; a refill's queue does."""
    stations(monkeypatch, {"Stan0": [by("Stan", 0)]} | {f"Near{n}": [by("Near", n)] for n in range(30)})
    artists(monkeypatch, {"Stan": 30, "Near": 30}, {"Stan": ["Near"]})
    given = next(id for id in ask(client, "Stan0", limit=10) if id.startswith("Near"))
    assert names(ask(client, given, limit=5, exclude=[{"source": "ytmusic", "source_id": given}])) == {"Near"}


def test_after_a_break_the_song_it_gave_is_where_you_are_now(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0)]} | {f"Near{n}": [by("Near", n)] for n in range(30)})
    artists(monkeypatch, {"Stan": 30, "Near": 30}, {"Stan": ["Near"]})
    first = ask(client, "Stan0", limit=10)
    given, queue = next(id for id in first if id.startswith("Near")), [{"source": "ytmusic", "source_id": id} for id in first]
    with psycopg.connect(TEST_URL) as conn:
        conn.execute("UPDATE autoplay_served SET served_at = now() - interval '2 hours'")
    assert names(ask(client, given, limit=5, exclude=queue)) == {"Near"}


def test_songs_it_gave_and_you_did_not_reach_are_not_given_again(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0)], "Stan1": [by("Stan", 1)]})
    artists(monkeypatch, {"Stan": 42})
    first, second = ask(client, "Stan0", limit=20), ask(client, "Stan0", limit=20)
    assert not set(first) & set(second)


# ---------- when something cannot be read ----------

def test_an_artist_that_cannot_be_read_leaves_the_station(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0), by("Hit", 1), by("Other", 2)]})
    artists(monkeypatch, {"Stan": SourceUnavailable("down")})
    assert ask(client, "Stan0") == ["Hit1", "Other2"]


def test_one_of_the_circle_that_cannot_be_read_does_not_spoil_the_rest(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0)]})
    artists(monkeypatch, {"Stan": 20, "Near": SourceUnavailable("down"), "Close": 20}, {"Stan": ["Near", "Close"]})
    assert names(ask(client, "Stan0", limit=10)) == {"Stan", "Close"}


def test_a_station_that_cannot_be_read_leaves_the_artist(client, monkeypatch):
    seed = by("Stan", 0)
    heard(client, seed)                                                  # stored, so its artist is known without the station
    stations(monkeypatch, {"Stan0": SourceUnavailable("down")})
    artists(monkeypatch, {"Stan": 20})
    assert names(ask(client, "Stan0", limit=10)) == {"Stan"}


def slowly(monkeypatch, name, seconds):
    """Make a YouTube Music read take this long."""
    quick = getattr(ytmusic, name)

    async def slow(*a, **k):
        await asyncio.sleep(seconds)
        return await quick(*a, **k)
    monkeypatch.setattr(ytmusic, name, slow)


def test_the_station_and_the_artists_are_read_at_once_and_kept(client, monkeypatch):
    heard(client, by("Stan", 0))
    stations(monkeypatch, {"Stan0": [by("Stan", 0), by("Hit", 1)]})
    asked = artists(monkeypatch, {"Stan": 60, "A": 20, "B": 20, "C": 20}, {"Stan": ["A", "B", "C"]})
    for name in ("radio", "artist_page", "playlist_songs"):
        slowly(monkeypatch, name, 0.25)
    began = time.perf_counter()
    first = ask(client, "Stan0", limit=10)
    took = time.perf_counter() - began
    assert took < 1.0, f"{took:.2f} s: page, then his songs with the circle's page and songs: 0.75; in a row 2.25"
    assert names(first) >= {"Stan", "A"} and len(first) == 10
    began = time.perf_counter()
    ask(client, "Stan0", limit=10)
    assert time.perf_counter() - began < 0.2 and sorted(asked) == ["UCA", "UCB", "UCC", "UCStan"]


def test_it_answers_in_time_with_what_there_is_and_the_late_artist_plays_next_time(client, monkeypatch):
    from music_backend.services import world
    monkeypatch.setattr(world, "WITHIN", 0.4)
    heard(client, by("Stan", 0))
    stations(monkeypatch, {"Stan0": [by("Stan", 0)]})
    artists(monkeypatch, {"Stan": 60, "Late": 20}, {"Stan": ["Late"]})
    quick = ytmusic.artist_page

    async def late(artist_id):
        await asyncio.sleep(0.8 if artist_id == "UCLate" else 0)
        return await quick(artist_id)
    monkeypatch.setattr(ytmusic, "artist_page", late)
    began = time.perf_counter()
    assert names(ask(client, "Stan0", limit=10)) == {"Stan"}
    assert time.perf_counter() - began < 0.7
    time.sleep(0.7)
    assert "Late" in names(ask(client, "Stan0", limit=10))


@pytest.mark.parametrize("page", ["none", "nobody related"])
def test_with_no_circle_known_it_answers_with_the_stations_first_page_and_reads_on(client, monkeypatch, page):
    """The rest of the station was waited for: 4.6 s (24 Dec)."""
    from music_backend.services import world
    monkeypatch.setattr(world, "WITHIN", 0.3)
    whole = [by("Stan", 0), *(by(f"Hit{chr(97 + n % 26)}{chr(97 + n // 26)}", n) for n in range(150))]

    async def radio(video_id, limit=100):
        await asyncio.sleep(0 if limit <= world.SHALLOW else 0.8)
        return whole[:limit]
    monkeypatch.setattr(ytmusic, "radio", radio)
    artists(monkeypatch, {} if page == "none" else {"Stan": 0})
    began = time.monotonic()
    first = ask(client, "Stan0", limit=25)
    assert time.monotonic() - began < 0.7 and len(first) == 25
    time.sleep(0.8)
    more = [id for _ in range(2) for id in ask(client, "Stan0", limit=50)]
    assert {whole[n].id for n in range(60, 100)} & set(more), "songs from past the first page"


def test_the_database_takes_every_kind_of_song_autoplay_gives(client):
    """A favourite was refused, and with it the whole answer's record: the sitting lost its thread (24 Dec)."""
    from typing import get_args

    from music_backend.services import autoplay
    kinds = get_args(autoplay.Kind)

    async def run():
        async with await psycopg.AsyncConnection.connect(TEST_URL, row_factory=dict_row, autocommit=True) as conn:
            user = (await (await conn.execute("SELECT id FROM users ORDER BY created_at DESC LIMIT 1")).fetchone())["id"]
            await taste.record_served(conn, user, [(kind, [f"ytmusic:{kind}"]) for kind in kinds], "ytmusic:seed")
    asyncio.run(run())
    assert [r[0] for r in served()] == list(kinds)


def test_the_record_that_cannot_be_written_does_not_stop_autoplay(client, monkeypatch):
    stations(monkeypatch, {"v-seed": [song("v-seed"), song("s1")]})

    async def broken(*a, **k):
        raise RuntimeError("disk full")
    monkeypatch.setattr(taste, "record_served", broken)
    assert ask(client) == ["s1"]


def test_a_song_it_gives_carries_the_copies_you_liked(client, monkeypatch):
    like(client, song("jio", "Stan song 7", source="jiosaavn").model_copy(update={"artists": ["Stan"]}))
    stations(monkeypatch, {"Stan0": [by("Stan", 0)]})
    artists(monkeypatch, {"Stan": 12})
    r = client.post("/radio", json={"seed": {"source": "ytmusic", "source_id": "Stan0"}, "limit": 25}).json()["songs"]
    assert "jio" in [l["id"] for s in r if s["title"] == "Stan song 7" for l in s["listings"]]


# ---------- how it was received ----------

def test_what_people_did_with_the_songs_it_gave_is_counted_by_where_each_came_from(client, monkeypatch):
    stations(monkeypatch, {"Stan0": [by("Stan", 0)]})
    artists(monkeypatch, {"Stan": 20, "Near": 20}, {"Stan": ["Near"]})
    got = ask(client, "Stan0", limit=10)
    a, b, *_ = [id for id in got if id.startswith("Stan")]
    c = next(id for id in got if id.startswith("Near"))
    copy = lambda id: by(id.rstrip("0123456789"), int(id.lstrip("StanNear")))
    heard(client, copy(a), "play", 0), heard(client, copy(a), "finish", 190)
    heard(client, copy(b), "play", 0), heard(client, copy(b), "skip", 6)
    heard(client, copy(c), "play", 0), heard(client, copy(c), "finish", 190), like(client, copy(c))

    async def run():
        async with await psycopg.AsyncConnection.connect(TEST_URL, row_factory=dict_row) as conn:
            return await taste.outcomes(conn, days=1), await taste.artists(conn, (await (await conn.execute(
                "SELECT user_id FROM events LIMIT 1")).fetchone())["user_id"])
    counts, taken = asyncio.run(run())
    assert counts["artist"] == {"served": 5, "played": 2, "finished": 1, "skipped": 1, "liked": 0}
    assert counts["circle"] == {"served": 5, "played": 1, "finished": 1, "skipped": 0, "liked": 1}
    assert taken == {"stan": (1, 1), "near": (3, 0)}, "a like counts as two finishes"
