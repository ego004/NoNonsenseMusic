"""What autoplay gives (services/autoplay.py): songs you know and keep by turns with new ones from the artist you put on,
their circle and the station.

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


def heard(listing: Listing, days_ago: float, kept: int = 1, ends: int | None = None, last: bool | None = None, liked: bool = False) -> dict:
    """A song played `ends` times and kept (60% of it heard, or two minutes) `kept` times; `last`: whether the last time."""
    ends = kept if ends is None else ends
    return {"last": NOW - timedelta(days=days_ago), "title": listing.title, "artists": listing.artists, "liked": liked, "loved": liked or kept > 1,
            "ends": ends, "kept": kept, "kept_last": kept > 0 if last is None else last, "sources": [listing.source], "ids": [listing.id]}


MINUTES = 1 / 1440


def world():
    """Someone playing Stan: 60 songs of his, four artists of his circle, and a station of hits with him in it."""
    station = [s for n in range(40) for s in (song("Hit", n), song("Star", n), song("Stan", n))]
    return {"artist": songs("Stan", 60), "circle": [songs(f"Near{i}", 40) for i in range(4)], "station": station}


def given(limit=20, known=None, rng=None, **changes):
    return pick(**{**world(), **changes}, known=known or Known([], set()), limit=limit, rng=rng or random.Random(1))


def test_the_artist_and_their_circle_lead_and_the_stations_hits_follow():
    kinds = Counter(kind for kind, _ in given(20))
    assert kinds == {"artist": 8, "circle": 8, "station": 4}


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
    counts = Counter(int(s.id.split("-")[1]) for seed in range(300) for kind, s in given(10, taken={"stan": (9, 0)}, rng=random.Random(seed)) if kind == "artist")
    assert sum(counts[n] for n in range(10)) > sum(counts[n] for n in range(50, 60)) > 0
    assert counts.most_common(1)[0][1] < 300 * 0.5


def test_an_artist_new_to_you_starts_with_their_famous_songs():
    """People go into music they do not know by its popular songs (Deezer's listeners, arXiv 2505.03568)."""
    def famous(taken):
        got = [int(s.id.split("-")[1]) for seed in range(200) for kind, s in given(10, taken=taken, rng=random.Random(seed)) if kind == "artist"]
        return sum(n < 10 for n in got) / len(got)
    assert famous({}) > 0.6 > famous({"stan": (9, 0)}) + 0.1


def test_a_song_they_only_guest_on_comes_half_as_often_and_is_not_left_out():
    """An artist's list has other people's songs with them in it, and film songs are listed under their composers."""
    mixed = [s.model_copy(update={"artists": ["Host", "Stan"]}) if n % 2 else s for n, s in enumerate(songs("Stan", 40))]
    count = Counter(s.artists[0] for r in range(300) for kind, s in given(8, artist=mixed, station=[], taken={"stan": (9, 0)}, rng=random.Random(r)) if kind == "artist")
    assert 1.5 < count["Stan"] / count["Host"] < 2.8


def test_a_list_is_by_the_artist_on_most_of_its_songs_not_by_the_first_songs_first_name():
    film = [Listing(source="ytmusic", id=f"f{n}", title=f"Film song {n}", artists=[f"Composer {n}", "Singer"] if n < 3 else ["Singer"], album=None,
                    duration=200, popularity=None) for n in range(40)]
    assert autoplay.whose(film) == "singer"
    deep = lambda taken: sum(int(s.id[1:]) >= 10 for r in range(200) for kind, s in given(8, circle=[film], taken=taken, rng=random.Random(r)) if kind == "circle")
    assert deep({"singer": (9, 0)}) > 1.5 * deep({}), "the famous ones lead only for a singer new to them"


# ---------- what may come again: on 13.8 million recommended plays of known songs in Yandex Music's public Yambda set, a
# 14-day ban told nothing (70.0% kept outside it, 69.0% inside); this rule did (78.6% against 37.8%, 29 Dec) ----------

def test_a_song_you_keep_may_come_again_after_half_an_hour_and_not_before():
    """Another song by the artist, heard 50 minutes ago: good. The same after 20 minutes: too soon."""
    mine = songs("Stan", 2)
    known = Known([heard(mine[0], 50 * MINUTES), heard(mine[1], 20 * MINUTES)], set())
    for r in range(20):
        got = [s.id for _, s in given(200, known=known, rng=random.Random(r))]
        assert "Stan-0" in got[:8] and "Stan-1" not in got


def test_a_song_you_left_last_time_comes_after_everything_else_unless_you_nearly_always_keep_it():
    left, once, usual = songs("Stan", 3)
    known = Known([heard(left, 40, kept=1, ends=2, last=False), heard(once, 40, kept=0, ends=1), heard(usual, 40, kept=4, ends=5, last=False)], set())
    order = [(kind, s.id) for kind, s in given(400, known=known)]
    assert {id for _, id in order[-2:]} == {left.id, once.id}
    assert ("favourite", usual.id) in order[:8]


def test_a_like_counts_as_keeping_it_twice():
    known = Known([heard(song("Stan", 0), 3, kept=0, ends=1, liked=True)], set())
    assert "Stan-0" in [s.id for _, s in given(8, known=known)]


def test_half_of_it_is_songs_you_know_and_the_rest_is_new():
    """Two thirds of what Yandex Music's own recommender played were songs the listener knew; half here, to find more."""
    known = Known([heard(s, 5) for s in [*songs("Stan", 20), *songs("Near1", 20)]], set())
    kinds = Counter(kind for kind, _ in given(8, known=known))
    assert kinds["favourite"] == 4 and kinds["artist"] and kinds["circle"]


def test_the_songs_you_know_are_not_all_by_one_artist_and_not_always_the_same():
    known = Known([heard(s, 5) for s in [*songs("Stan", 20), *songs("Near1", 20)]], set())
    answers = [[s for kind, s in given(8, known=known, rng=random.Random(r)) if kind == "favourite"] for r in range(20)]
    assert all({s.artists[0] for s in answer} == {"Stan", "Near1"} for answer in answers)
    assert len({s.id for answer in answers for s in answer}) > 30


def test_a_song_not_heard_today_is_likelier_than_one_heard_an_hour_ago():
    known = Known([heard(s, 5 if n % 2 else 1 / 24) for n, s in enumerate(songs("Stan", 40))], set())
    got = Counter(int(s.id.split("-")[1]) % 2 for r in range(100) for kind, s in given(8, known=known, rng=random.Random(r)) if kind == "favourite")
    assert got[1] > 1.4 * got[0] > 0


def test_after_two_songs_left_in_a_row_it_gives_what_you_know():
    """After two left in a row, a known song they usually keep was kept 43% of the time and a new one 29% (Yambda)."""
    known = Known([heard(s, 5) for s in [*songs("Stan", 20), *songs("Near1", 20)]], set())
    kinds = Counter(kind for kind, _ in given(8, known=known, lost=True))
    assert kinds["favourite"] >= 6


# ---------- a playlist, or a sitting of several artists: not only the last song's ----------

def test_the_other_artists_of_what_you_are_playing_get_every_other_turn():
    also = [songs("Second", 30), songs("Third", 30)]
    names = Counter(s.artists[0] for kind, s in given(40, also=also) if kind == "artist")
    assert abs(names["Stan"] - names["Second"] - names["Third"]) <= 1 and names["Second"] and names["Third"]


def test_an_artist_someone_there_cannot_stand_does_not_come_from_the_station_either():
    got = given(40, taken={"star": autoplay.OUT})
    assert got and "Star" not in {s.artists[0] for _, s in got}


# ---------- a jam: what everyone there likes, and nothing one of them can't stand ----------

def test_a_song_one_of_the_room_leaves_is_held_back_and_one_two_of_them_keep_comes_most():
    shared, hers, hated = songs("Stan", 3)
    me, her = [heard(shared, 5), heard(hated, 5)], [heard(shared, 9), heard(hers, 9), heard(hated, 9, kept=0, ends=2)]
    known = Known(me, set(), others=[her])
    first = Counter(next(s.id for kind, s in given(8, known=known, circle=[], station=[], artist=songs("Stan", 30), rng=random.Random(r))
                         if kind == "favourite") for r in range(300))
    assert first[shared.id] > first[hers.id] > 0 and hated.id not in first
    assert [s.id for _, s in given(400, known=known)][-1] == hated.id


def test_a_song_anyone_there_has_just_heard_waits():
    known = Known([], set(), others=[[heard(song("Stan", 0), 10 * MINUTES)]])
    assert "Stan-0" not in [s.id for _, s in given(400, known=known)]


def test_everyone_there_counts_the_same_and_an_artist_one_of_them_leaves_is_out():
    me, her = {"mine": (300, 0), "ours": (10, 0), "hated": (300, 0)}, {"hers": (12, 0), "ours": (10, 0), "hated": (0, 6)}
    taken = autoplay.together([me, her])
    count = Counter(name for r in range(1000) for name in draw(["mine", "hers", "ours", "hated"], taken, 2, random.Random(r)))
    assert count["ours"] > max(count["mine"], count["hers"]) and count["hated"] == 0
    assert count["mine"] < 2 * count["hers"], "300 plays of one do not drown the other's 12"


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
