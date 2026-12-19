"""Autoplay that listens to you (19 Dec 2026): next to the station of the song you chose, stations of two songs you have
lately finished or liked, mixed in turns; and a record of which songs autoplay gave and how each was received, so the
mix is judged on what people do with it.

Why not a recommender trained on everyone's listening: measured on this server's own history, what one person had
played before predicted their reaction to a song new to them no better than 0.585 (0.5 is a coin) and other friends'
plays covered 7% of the songs a person met for the first time (session co-plays: 1%): there are four active
listeners. YouTube Music's station is already such a recommender, trained on billions of listens, so the station is
kept and what changes is what it starts from. No network: each source's `radio` is replaced."""
import asyncio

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
    monkeypatch.setattr(taste, "choose", lambda pool, n: pool[:n])            # the best first, not a draw
    from music_backend.main import app
    with TestClient(app) as client:
        with psycopg.connect(TEST_URL) as conn:
            conn.execute("TRUNCATE autoplay_served, events, likes, listings, songs CASCADE")
        sign_up(client)
        yield client


async def empty_radio(source_id, limit=25):
    return []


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


# ---------- the mix ----------

def test_in_turns_a_list_gives_what_the_others_have_not_used_and_gives_way_when_it_runs_out():
    seed, a, b = ["s1", "s2", "s3"], ["a1", "x"], ["b1"]
    assert taste.interleave([seed, a, b], pattern=[0, 1, 0, 2]) == [
        (0, "s1"), (1, "a1"), (0, "s2"), (2, "b1"), (0, "s3"), (1, "x")]
    assert taste.interleave([["x", "y"], ["y", "z"]], pattern=[0, 1]) == [(0, "x"), (1, "y"), (1, "z")], \
        "a song another list already gave is not given twice"
    assert taste.interleave([["p", "q"]], pattern=[0, 1, 0, 2]) == [(0, "p"), (0, "q")]
    assert taste.interleave([], pattern=[0]) == []


def test_songs_you_took_to_lately_start_stations_next_to_the_one_you_chose(client, monkeypatch):
    a, b = song("anchor-a"), song("anchor-b")
    heard(client, a)
    heard(client, b)
    like(client, b)                                                      # b: finished and liked, the best liked
    stations(monkeypatch, {
        "v-seed": [song("v-seed")] + [song(f"s{i}") for i in range(1, 7)],
        "anchor-a": [a] + [song(f"a{i}") for i in range(1, 4)],
        "anchor-b": [b] + [song(f"b{i}") for i in range(1, 4)],
    })
    assert ask(client) == ["s1", "b1", "s2", "a1", "s3", "b2", "s4", "a2", "s5", "b3", "s6", "a3"], \
        "half from the song you chose, a quarter from each of the two you took to"
    assert [r[0] for r in served()] == ["seed", "anchor"] * 6, "and each song's origin is kept, in the order given"
    assert ["ytmusic:b1"] == [k for r in served("anchor") for k in r[1] if k == "ytmusic:b1"]


def test_a_person_with_no_taste_to_go_on_gets_the_station_as_before(client, monkeypatch):
    stations(monkeypatch, {"v-seed": [song("v-seed"), song("s1"), song("s2")]})
    heard(client, song("skipped-a-lot"), "skip", 5)
    assert ask(client) == ["s1", "s2"]
    assert {r[0] for r in served()} == {"seed"}


def test_songs_only_jiosaavn_has_cannot_start_a_youtube_station_and_skipped_ones_do_not_count(client, monkeypatch):
    heard(client, song("jio-only", source="jiosaavn"))                   # no video to start a station from
    for _ in range(3):
        heard(client, song("not-for-me"), "skip", 4)
    heard(client, song("not-for-me"))                                    # finished once, skipped three times: below 1
    stations(monkeypatch, {"v-seed": [song("v-seed"), song("s1")], "not-for-me": [song("n1")]})
    assert ask(client) == ["s1"]


def test_a_station_that_cannot_be_read_does_not_spoil_the_rest(client, monkeypatch):
    a, b = song("anchor-a"), song("anchor-b")
    heard(client, a)
    heard(client, b)
    like(client, b)
    stations(monkeypatch, {"v-seed": [song("v-seed"), song("s1"), song("s2")], "anchor-b": SourceUnavailable("down"),
                           "anchor-a": [a, song("a1"), song("a2")]})
    assert ask(client) == ["s1", "s2", "a1", "a2"], "the one that failed loses its turns; the other keeps its own"

def test_the_anchors_stations_are_read_while_the_seeds_is_so_the_mix_costs_no_extra_time(client, monkeypatch):
    import time
    a, b = song("anchor-a"), song("anchor-b")
    heard(client, a)
    heard(client, b)

    async def slow(source_id, limit=25):
        await asyncio.sleep(0.4)                                          # each station takes 0.4 s to read
        return [song(source_id), song(f"{source_id}-1"), song(f"{source_id}-2")]
    monkeypatch.setattr(ytmusic, "radio", slow)
    began = time.perf_counter()
    got = ask(client)
    took = time.perf_counter() - began
    assert len(got) == 6 and took < 0.7, f"{took:.2f} s: one after another would be 1.2 s"


def test_the_seed_itself_is_never_an_anchor_and_a_song_in_two_stations_comes_once(client, monkeypatch):
    seed_song, other = song("v-seed"), song("anchor-o")
    heard(client, seed_song)
    heard(client, other)
    stations(monkeypatch, {"v-seed": [seed_song, song("s1"), song("both")], "anchor-o": [other, song("both"), song("o1")]})
    assert ask(client) == ["s1", "both", "o1"]


def test_with_skip_recent_off_there_is_no_mix(client, monkeypatch):
    heard(client, song("anchor-a"))
    stations(monkeypatch, {"v-seed": [song("v-seed"), song("s1")], "anchor-a": [song("anchor-a"), song("a1")]})
    assert ask(client, skip_recent=False) == ["s1"]


def test_the_record_that_cannot_be_written_does_not_stop_autoplay(client, monkeypatch):
    stations(monkeypatch, {"v-seed": [song("v-seed"), song("s1")]})

    async def broken(*a, **k):
        raise RuntimeError("disk full")
    monkeypatch.setattr(taste, "record_served", broken)
    assert ask(client) == ["s1"]


# ---------- how it was received ----------

def test_what_people_did_with_the_songs_it_gave_is_counted_by_where_each_came_from(client, monkeypatch):
    a, b = song("anchor-a"), song("anchor-b")
    heard(client, a)
    heard(client, b)
    like(client, b)
    stations(monkeypatch, {"v-seed": [song("v-seed")] + [song(f"s{i}") for i in range(1, 5)],
                           "anchor-a": [a] + [song(f"a{i}") for i in range(1, 3)],
                           "anchor-b": [b] + [song(f"b{i}") for i in range(1, 3)]})
    ask(client)                                                          # s1 b1 s2 a1 s3 b2 s4 a2
    heard(client, song("s1"), "play", 0)
    heard(client, song("s1"), "finish", 190)                             # a seed song, heard through
    heard(client, song("s2"), "play", 0)
    heard(client, song("s2"), "skip", 6)                                 # a seed song, dropped at once
    heard(client, song("b1"), "play", 0)
    heard(client, song("b1"), "finish", 190)
    like(client, song("b1"))                                             # an anchor song, heard through and liked
    heard(client, song("a1"), "play", 0)                                 # an anchor song, started and not decided

    async def run():
        async with await psycopg.AsyncConnection.connect(TEST_URL, row_factory=dict_row) as conn:
            return await taste.outcomes(conn, days=1)
    counts = asyncio.run(run())
    assert counts["seed"] == {"served": 4, "played": 2, "finished": 1, "skipped": 1, "liked": 0}
    assert counts["anchor"] == {"served": 4, "played": 2, "finished": 1, "skipped": 0, "liked": 1}
