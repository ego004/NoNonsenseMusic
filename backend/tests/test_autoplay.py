"""What autoplay gives (services/autoplay.py): the artist you put on, their circle, and the station, new songs first.

`pick` is plain code over lists, so each promise is checked here without a server or a database."""
import random
from collections import Counter
from datetime import datetime, timedelta, timezone

from music_backend.models import Listing
from music_backend.services import autoplay
from music_backend.services.autoplay import Known, draw, pick

NOW = datetime.now(timezone.utc)


def song(artist: str, n: int, source: str = "ytmusic") -> Listing:
    return Listing(source=source, id=f"{artist}-{n}", title=f"{artist} song {n}", artists=[artist], album=None, duration=180, popularity=None)


def songs(artist: str, count: int) -> list[Listing]:
    return [song(artist, n) for n in range(count)]


def heard(listing: Listing, days_ago: float, loved: bool = False, finished: bool = False) -> dict:
    return {"loved": loved, "finished": finished or loved, "last": NOW - timedelta(days=days_ago), "title": listing.title, "artists": listing.artists,
            "sources": [listing.source], "ids": [listing.id]}


def world():
    """Someone playing Stan: 60 songs of his, four artists of his circle, and a station of hits with him in it."""
    station = [s for n in range(40) for s in (song("Hit", n), song("Star", n), song("Stan", n))]
    return {"artist": songs("Stan", 60), "circle": [songs(f"Near{i}", 40) for i in range(4)], "station": station}


def given(limit=20, known=None, rng=None, **changes):
    return pick(**{**world(), **changes}, known=known or Known([], set()), limit=limit, rng=rng or random.Random(1))


def test_the_artist_and_their_circle_lead_and_the_stations_hits_follow():
    kinds = Counter(kind for kind, _ in given(20))
    assert kinds == {"artist": 9, "circle": 8, "station": 3}


def test_no_two_songs_of_one_artist_in_a_row():
    names = [s.artists[0] for _, s in given(25)]
    assert all(a != b for a, b in zip(names, names[1:]))


def test_the_first_song_is_not_by_the_artist_already_playing():
    """The song after one by the same artist is kept 74% of the time, any other 85% (2,502 songs, 24 Dec); from two
    songs apart on it makes no difference."""
    for r in range(50):
        names = ["Stan"] + [s.artists[0] for _, s in given(20, playing="STAN", rng=random.Random(r))]
        assert all(a.casefold() != b.casefold() for a, b in zip(names, names[1:])), names
        assert names[2] == "Stan", "and the one after it is"


def test_with_nobody_else_to_play_the_artist_goes_on():
    names = [s.artists[0] for _, s in given(10, circle=[], station=songs("Stan", 30), playing="Stan")]
    assert names == ["Stan"] * 10


def test_two_songs_of_one_artist_do_not_give_the_same_list():
    """The stations of five MC STAN songs shared 39-57% of their songs."""
    first = [s.id for _, s in given(20, rng=random.Random(1))]
    after = [s.id for _, s in given(20, known=Known([], {("ytmusic", id) for id in first}), rng=random.Random(2))]
    assert not set(first) & set(after)


def test_deep_songs_come_up_and_the_known_ones_more_often():
    """An artist's songs are listed most played first: the first of them are likelier, and not always the same three."""
    counts = Counter(int(s.id.split("-")[1]) for seed in range(300) for kind, s in given(10, rng=random.Random(seed)) if kind == "artist")
    assert sum(counts[n] for n in range(10)) > sum(counts[n] for n in range(50, 60)) > 0
    assert counts.most_common(1)[0][1] < 300 * 0.5


def test_what_you_just_played_never_comes_and_what_you_heard_lately_comes_last():
    mine = songs("Stan", 60)
    known = Known([heard(s, 0.01) for s in mine[:50]] + [heard(s, 5) for s in mine[50:58]], set())
    order = [s.id for _, s in given(200, known=known)]
    assert not {s.id for s in mine[:50]} & set(order)
    assert min(order.index(s.id) for s in mine[50:58]) > order.index("Stan-58")
    assert set(order[-8:]) == {s.id for s in mine[50:58]}


def test_another_upload_of_a_song_you_know_is_that_song():
    known = Known([heard(song("Stan", 3), 0.01)], set())
    again = Listing(source="ytmusic", id="other-upload", title="Stan song 3", artists=["Stan"], album=None, duration=181, popularity=None)
    assert "other-upload" not in [s.id for _, s in given(50, known=known, artist=[again, *songs("Stan", 5)])]


def test_a_song_comes_once_however_many_uploads_it_has():
    twice = [song("Stan", 1), Listing(source="ytmusic", id="upload-2", title="Stan song 1", artists=["Stan"], album=None, duration=180, popularity=None)]
    got = [s.title for _, s in given(50, artist=twice, circle=[], station=[])]
    assert got == ["Stan song 1"]


def test_an_artist_with_no_song_list_still_gets_their_songs_from_the_station():
    kinds = Counter(kind for kind, _ in given(20, artist=[], circle=[], seed_artist="Stan"))
    assert kinds["artist"] >= 8 and sum(kinds.values()) == 20


def test_with_no_circle_known_the_station_takes_its_turns():
    """Some artists have no page there, or nobody related: 13 of 25 songs came right after another of theirs (24 Dec)."""
    station = [s for n in range(40) for s in (song("Stan", n), song("Stan", n + 100), song(f"Other{n % 9}", n))]
    for r in range(30):
        names = ["Stan"] + [s.artists[0] for _, s in given(24, artist=[], circle=[], station=station, seed_artist="Stan", playing="Stan", rng=random.Random(r))]
        assert all(a != b for a, b in zip(names, names[1:])) and 8 <= names.count("Stan") <= 12, names


def test_only_a_station_keeps_the_stations_order():
    only = [song(f"Artist{n}", 1) for n in range(12)]
    assert [s.id for _, s in given(12, artist=[], circle=[], station=only)] == [s.id for s in only]


def test_now_and_then_a_song_you_loved_and_have_not_heard_for_a_while():
    """Only new songs is tiring: known ones are finished more often (64% against 50%)."""
    loved = [heard(song("Stan", n), 30, loved=True) for n in range(20)] + [heard(song("Near1", n), 40, loved=True) for n in range(9)]
    recent = [heard(song("Else", n), 1) for n in range(50)]             # the last 50 played are others
    kinds = Counter(kind for kind, _ in given(24, known=Known(recent + loved, set())))
    assert kinds["favourite"] == 3


def test_a_favourite_heard_this_week_and_a_song_you_only_tried_are_not_favourites():
    recent = [heard(song("Else", n), 1) for n in range(50)]
    lately = [heard(song("Stan", n), 3, loved=True) for n in range(60)]
    tried = [heard(song("Near1", n), 40) for n in range(40)]
    assert "favourite" not in Counter(kind for kind, _ in given(24, known=Known(recent + lately, set()))), "heard this week"
    assert "favourite" not in Counter(kind for kind, _ in given(24, known=Known(recent + tried, set()))), "not finished twice, nor liked"


def test_a_song_heard_through_and_never_liked_comes_back_apart_from_the_favourites():
    """They were kept as often as new songs (82%), and 307 of them had not been heard again (24 Dec)."""
    recent = [heard(song("Else", n), 1) for n in range(50)]
    through = [heard(song("Near1", n), 40, finished=True) for n in range(9)]
    loved = [heard(song("Stan", n), 40, loved=True) for n in range(9)]
    kinds = Counter(kind for kind, _ in given(27, known=Known(recent + through + loved, set())))
    assert kinds["forgotten"] == kinds["favourite"] == 3
    assert "forgotten" not in Counter(kind for kind, _ in given(27, known=Known(recent + [heard(song("Near1", n), 40) for n in range(9)], set()))), "left"


# ---------- which artists of the circle get a turn: the ones you take to, and the ones not tried yet ----------

def turns(taken: dict, rounds=2000) -> Counter:
    rng = random.Random(3)
    return Counter(name for _ in range(rounds) for name in draw(["loved", "disliked", "unknown", "unknown2"], taken, 2, rng))


def test_the_artists_you_finish_come_up_most_and_the_ones_you_leave_least():
    count = turns({"loved": (20, 2), "disliked": (0, 12)})
    assert count["loved"] > count["unknown"] > count["disliked"]


def test_an_artist_never_tried_still_gets_turns():
    assert turns({"loved": (200, 5), "disliked": (0, 12)})["unknown"] > 2000 * 0.3


def test_names_are_the_same_artist_however_they_are_written():
    assert autoplay.artist_key("MC STAN") == autoplay.artist_key("MC Stan") == autoplay.artist_key("mcstan")
