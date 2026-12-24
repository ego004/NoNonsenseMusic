"""The scoreboard (services/sittings.py): what counts as kept, a sitting, a hunt, and a song that came by itself."""
from datetime import datetime, timedelta, timezone

from music_backend.services.sittings import plays_of, score, sittings_of

START = datetime(2026, 12, 1, 20, tzinfo=timezone.utc)


def listen(*songs, start=START):
    """Events for (song, artist, seconds heard of 200) in a row, each starting as the last one ends."""
    out, at = [], start
    for song, artist, heard in songs:
        e = {"song_id": song, "artist": artist, "length": 200}
        out.append({**e, "type": "play", "position": 0, "at": at})
        at += timedelta(seconds=heard)
        out.append({**e, "type": "finish" if heard >= 195 else "skip", "position": heard, "at": at})
    return out


def test_a_song_is_kept_when_most_of_it_was_heard():
    assert [p.kept for p in plays_of(listen(("a", "A", 200), ("b", "B", 121), ("c", "C", 119), ("d", "D", 5)))] == [True, True, False, False]


def test_half_an_hour_of_nothing_ends_a_sitting():
    later = listen(("c", "C", 200), start=START + timedelta(minutes=45))
    assert [len(s) for s in sittings_of(plays_of(listen(("a", "A", 200), ("b", "B", 200)) + later))] == [2, 1]


def test_a_play_with_no_end_was_heard_until_the_next():
    a, _ = listen(("a", "A", 200))
    assert [p.heard for p in plays_of([a, *listen(("b", "B", 200), start=START + timedelta(seconds=30))])] == [30, 200]


def test_a_hunt_is_four_left_in_a_row_and_counts_once():
    s = score(plays_of(listen(("a", "A", 200), *((f"x{n}", f"X{n}", 3) for n in range(6)), ("b", "B", 200), *((f"y{n}", f"Y{n}", 3) for n in range(3)))))
    assert s["hunts (4+ left in a row) a play"] == (1, 11)


def test_a_song_after_one_left_was_picked_by_hand_and_one_after_the_end_came_by_itself():
    s = score(plays_of(listen(("a", "MC STAN", 200), ("b", "MC Stan", 5), ("c", "C", 200), ("d", "D", 200))))
    assert s["kept, by itself, after the same artist"] == (0, 1), "one artist under two spellings"
    assert s["kept, by itself, after another artist"] == (1, 1), "c was picked: b had been left"


def test_a_song_heard_before_is_a_known_one():
    s = score(plays_of(listen(("a", "A", 200), ("b", "B", 200), ("a", "A", 200))))
    assert s["kept, by itself, known song"] == (1, 1) and s["played songs never heard before"] == (2, 3)
