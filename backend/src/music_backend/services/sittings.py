"""How listening goes, from what people played: run it before and after a change, and test an idea on it before building.

    uv run python -m music_backend.services.sittings [days]

It only reads. A song is kept when 60% of it, or two minutes, was heard. A sitting ends after half an hour with nothing
played. A hunt is four songs or more left in a row: 57% of the songs left in ten weeks were in one (24 Dec)."""
from collections import Counter
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import datetime, timedelta

from psycopg import AsyncConnection

from music_backend.services.matching import artist_key
from music_backend.services.taste import SITTING_GAP, outcomes

HUNT = 4
BY_ITSELF = timedelta(seconds=2)        # a song that starts this soon after the last one ended was not picked by hand


@dataclass
class Play:
    song: object
    artist: str
    at: datetime
    length: int
    heard: int | None = None        # seconds; None: the app never said how it ended
    finished: bool = False
    by_itself: bool = False

    @property
    def kept(self) -> bool:
        return self.heard is not None and (self.heard >= 120 or self.heard >= 0.6 * self.length)


def plays_of(events: Iterable[dict]) -> list[Play]:
    """One person's events (song_id, type, position, at, artist, length), the oldest first, as plays. A play with no end is
    taken as heard until the next one began."""
    plays: list[Play] = []
    playing: dict = {}
    ended: datetime | None = None
    for e in events:
        if e["type"] == "play":
            if plays and plays[-1].heard is None and e["song_id"] != plays[-1].song:
                waiting = playing.get(plays[-1].song)
                if waiting is not None:
                    waiting.heard = min(int((e["at"] - waiting.at).total_seconds()), waiting.length)
            play = Play(e["song_id"], artist_key(e["artist"] or ""), e["at"], e["length"] or 0,
                        by_itself=ended is not None and abs(e["at"] - ended) <= BY_ITSELF)
            plays.append(play)
            playing[e["song_id"]] = play
        elif (play := playing.pop(e["song_id"], None)) is not None:
            play.heard, play.finished = e["position"] or 0, e["type"] == "finish"
            ended = e["at"] if play.finished else None
    return plays


def sittings_of(plays: list[Play]) -> list[list[Play]]:
    out: list[list[Play]] = []
    for play in plays:
        last = out[-1][-1] if out else None
        if last is None or play.at - (last.at + timedelta(seconds=last.heard or 0)) > SITTING_GAP:
            out.append([])
        out[-1].append(play)
    return out


async def current(conn: AsyncConnection, user_id) -> list[Play]:
    """The plays of the sitting going on now, the oldest first; empty when nothing was played for SITTING_GAP."""
    rows = await (await conn.execute(
        """SELECT e.song_id, e.type, e.position, e.at, s.artists[1] AS artist, s.duration AS length, now() AS now
             FROM events e JOIN songs s ON s.id = e.song_id
            WHERE e.user_id = %s AND e.at > now() - interval '12 hours' ORDER BY e.at, e.id""", [user_id])).fetchall()
    if not rows or rows[-1]["now"] - rows[-1]["at"] > SITTING_GAP + timedelta(seconds=rows[-1]["length"] or 0):
        return []
    found = sittings_of(plays_of(rows))
    return found[-1] if found else []


async def artists_kept(conn: AsyncConnection, plays: list[Play], queue: list[str]) -> list[str]:
    """The artists of the songs in `queue` ("source:id" of each copy) that were kept in these plays: the most kept first, and of
    two kept as often the latest. What was played before this queue is not in it, so it has no say."""
    kept = {play.song for play in plays if play.kept}
    if not kept:
        return []
    rows = await (await conn.execute(
        "SELECT DISTINCT song_id FROM listings WHERE song_id = ANY(%s) AND source || ':' || source_id = ANY(%s)", [list(kept), queue])).fetchall()
    here = {r["song_id"] for r in rows}
    return [name for name, _ in Counter(play.artist for play in reversed(plays) if play.kept and play.song in here).most_common() if name]


def left_in_a_row(plays: list[Play]) -> int:
    """How many of the last songs were left, up to the one playing now."""
    count = 0
    for play in reversed(plays[:-1] if plays and plays[-1].heard is None else plays):
        if play.kept:
            break
        count += 1
    return count


def score(plays: list[Play]) -> dict[str, tuple[int, int]]:
    """Each number as (how many, of how many)."""
    seen: set = set()
    rows: Counter = Counter()

    def count(name: str, yes: bool) -> None:
        rows[name, "of"] += 1
        rows[name, "n"] += yes

    for sitting in sittings_of(plays):
        count("sittings whose first song was kept", sitting[0].kept)
        run = 0
        for n, play in enumerate(sitting):
            count("songs kept", play.kept)
            count("played songs never heard before", play.song not in seen)
            if play.by_itself and n:
                same = play.artist == sitting[n - 1].artist
                count("kept, by itself, after the same artist" if same else "kept, by itself, after another artist", play.kept)
                count("kept, by itself, new song" if play.song not in seen else "kept, by itself, known song", play.kept)
            seen.add(play.song)
            run = 0 if play.kept else run + 1
            rows["hunts (4+ left in a row) a play", "n"] += run == HUNT
            rows["hunts (4+ left in a row) a play", "of"] += 1
    return {name: (rows[name, "n"], rows[name, "of"]) for name in dict.fromkeys(name for name, _ in rows)}


async def events(conn: AsyncConnection, days: int) -> dict[object, list[dict]]:
    """The last `days` of events by person, the one who played most first."""
    rows = await (await conn.execute(
        """SELECT e.user_id, e.song_id, e.type, e.position, e.at, s.artists[1] AS artist, s.duration AS length
             FROM events e JOIN songs s ON s.id = e.song_id
            WHERE e.at > now() - make_interval(days => %s) ORDER BY e.at, e.id""", [days])).fetchall()
    by: dict[object, list[dict]] = {}
    for r in rows:
        by.setdefault(r["user_id"], []).append(r)
    return dict(sorted(by.items(), key=lambda item: -len(item[1])))


async def report(days: int) -> None:
    from psycopg.rows import dict_row

    from music_backend.core import db
    share = lambda n, of: f"{n / of:5.0%}  ({n} of {of})" if of else "    -"
    async with await AsyncConnection.connect(db.DATABASE_URL, row_factory=dict_row) as conn:
        await conn.set_read_only(True)
        for n, rows in enumerate((await events(conn, days)).values(), 1):
            plays = plays_of(rows)
            if len(plays) >= 100:                   # fewer say nothing
                print(f"\nListener {n}, the last {days} days")
                for name, (k, of) in score(plays).items():
                    print(f"  {name:42} {share(k, of)}")
        print("\nAutoplay's songs by where they came from: played, and of those finished, left within 20 s, liked")
        for origin, t in sorted((await outcomes(conn, days)).items()):
            print(f"  {origin:10} given {t['served']:5}  played {t['played']:5}  "
                  + "  ".join(f"{k} {share(t[k], t['played'])}" for k in ("finished", "skipped", "liked")))


if __name__ == "__main__":
    import asyncio
    import sys
    asyncio.run(report(int(sys.argv[1]) if len(sys.argv) > 1 else 30))
