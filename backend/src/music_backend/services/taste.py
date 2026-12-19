"""Autoplay that listens to you (19 Dec 2026): what a person has lately taken to, and how autoplay's songs were received.

The station is YouTube Music's own, a recommender trained on billions of listens. It starts from one song: the last the
person chose, which may be a one-off (a song for a friend) and then colours everything after. So next to it, stations
start from two songs the person has finished or liked in the last 45 days (the anchors), mixed in turns: half from the
song they chose, a quarter from each anchor.

Learning from our own users' plays instead was measured first, and does not work at this size: see tests/test_taste.py.
What is kept for later is the record of what was given and what became of it (`record_served`, `outcomes`), so the
share of the mix can be set from evidence: a song from each side is given to the same person in the same sitting."""
import logging
import random
from collections.abc import Callable, Sequence
from typing import TypeVar
from uuid import UUID

from psycopg import AsyncConnection

logger = logging.getLogger(__name__)

ANCHORS = 2               # stations started from songs the person has taken to
ANCHOR_DEPTH = 40         # songs read from an anchor's station (the seed's is read in full)
POOL = 6                  # the best-liked few songs, of which ANCHORS are drawn: not the same two at every refill
WINDOW_DAYS = 45
PATTERN = [0, 1, 0, 2]    # whose turn it is: the seed's station, the first anchor's, the seed's, the second's
KEEP_DAYS = 90            # how long the record of what was given is kept
RESULT_HOURS = 12         # a song given is judged by what the person did with it in the 12 hours after

T = TypeVar("T")


def choose(pool: list[T], n: int) -> list[T]:
    """n of the pool, at random (a function so a test can pick the first)."""
    return random.sample(pool, min(n, len(pool)))


def interleave(lists: Sequence[Sequence[T]], pattern: Sequence[int], key: Callable[[T], object] = lambda x: x) -> list[tuple[int, T]]:
    """The lists' songs in the order the pattern gives their turns, as (index of its list, song). A song a list's turn
    would give that another already gave is passed over; a list that has run out loses its turns, and the others go on."""
    given: set = set()
    cursors = [0] * len(lists)
    out: list[tuple[int, T]] = []
    while True:
        gave = False
        for index in pattern:
            if index >= len(lists):
                continue
            items = lists[index]
            while cursors[index] < len(items) and key(items[cursors[index]]) in given:
                cursors[index] += 1
            if cursors[index] < len(items):
                item = items[cursors[index]]
                cursors[index] += 1
                given.add(key(item))
                out.append((index, item))
                gave = True
        if not gave:
            return out


async def anchors(conn: AsyncConnection, user_id: UUID, skip: set[str]) -> list[str]:
    """Video ids of the songs this person has taken to lately, the best first, at most POOL: a song counts for each time they
    finished it (1), liked it (3), less 0.5 for each time they left it in its first 20 s, and must score at least 1.
    Only a song with a YouTube video can start a station. `skip`: video ids that never do (the seed's)."""
    rows = await (await conn.execute(
        """WITH mine AS (
                 SELECT e.song_id,
                        count(*) FILTER (WHERE e.type = 'finish') AS finishes,
                        count(*) FILTER (WHERE e.type = 'skip' AND e.position < 20) AS early_skips
                   FROM events e
                  WHERE e.user_id = %(user)s AND e.at > now() - make_interval(days => %(days)s)
                  GROUP BY e.song_id),
              scored AS (
                 SELECT m.song_id, m.finishes - 0.5 * m.early_skips + CASE WHEN k.song_id IS NULL THEN 0 ELSE 3 END AS score
                   FROM mine m LEFT JOIN likes k ON k.user_id = %(user)s AND k.song_id = m.song_id)
           SELECT v.source_id
             FROM scored sc
             JOIN LATERAL (SELECT l.source_id FROM listings l
                            WHERE l.song_id = sc.song_id AND l.source IN ('ytmusic', 'youtube') AND l.source_id <> ALL(%(skip)s)
                            ORDER BY (l.source = 'ytmusic') DESC, l.created_at LIMIT 1) v ON true
            WHERE sc.score >= 1
            ORDER BY sc.score DESC, sc.song_id
            LIMIT %(pool)s""",
        {"user": user_id, "days": WINDOW_DAYS, "skip": list(skip), "pool": POOL})).fetchall()
    return [r["source_id"] for r in rows]


async def record_served(conn: AsyncConnection, user_id: UUID, given: list[tuple[str, list[str]]]) -> None:
    """Keep what was given: for each song its origin ('seed' or 'anchor') and every copy's "source:id". Anything older
    than KEEP_DAYS goes."""
    if given:
        async with conn.cursor() as cur:
            await cur.executemany("INSERT INTO autoplay_served (user_id, origin, keys) VALUES (%s, %s, %s)",
                                  [(user_id, origin, keys) for origin, keys in given])
    await conn.execute("DELETE FROM autoplay_served WHERE user_id = %s AND served_at < now() - make_interval(days => %s)",
                       [user_id, KEEP_DAYS])


async def outcomes(conn: AsyncConnection, days: int = 30) -> dict[str, dict[str, int]]:
    """For songs autoplay gave in the last `days`, by origin: how many were given, played, finished, dropped within their
    first 20 s (and not finished) and liked, judged by what the same person did with any copy of the song in the
    RESULT_HOURS after it was given."""
    rows = await (await conn.execute(
        """SELECT s.origin,
                  coalesce(bool_or(e.type = 'play'), false) AS played,
                  coalesce(bool_or(e.type = 'finish'), false) AS finished,
                  coalesce(bool_or(e.type = 'skip' AND e.position < 20), false) AS skipped,
                  EXISTS (SELECT 1 FROM likes k JOIN listings kl ON kl.song_id = k.song_id
                           WHERE k.user_id = s.user_id AND k.liked_at >= s.served_at
                             AND (kl.source || ':' || kl.source_id) = ANY(s.keys)) AS liked
             FROM autoplay_served s
             LEFT JOIN LATERAL (SELECT ev.type, ev.position FROM events ev JOIN listings el ON el.song_id = ev.song_id
                                 WHERE ev.user_id = s.user_id AND ev.at >= s.served_at
                                   AND ev.at < s.served_at + make_interval(hours => %(hours)s)
                                   AND (el.source || ':' || el.source_id) = ANY(s.keys)) e ON true
            WHERE s.served_at > now() - make_interval(days => %(days)s)
            GROUP BY s.id, s.origin, s.user_id, s.served_at, s.keys""",
        {"days": days, "hours": RESULT_HOURS})).fetchall()
    totals: dict[str, dict[str, int]] = {}
    for r in rows:
        t = totals.setdefault(r["origin"], {"served": 0, "played": 0, "finished": 0, "skipped": 0, "liked": 0})
        t["served"] += 1
        t["played"] += r["played"]
        t["finished"] += r["finished"]
        t["skipped"] += r["skipped"] and not r["finished"]
        t["liked"] += r["liked"]
    return totals


if __name__ == "__main__":      # uv run python -m music_backend.services.taste [days]: how the mix has been received
    import asyncio
    import sys

    from psycopg.rows import dict_row

    from music_backend.core import db

    async def report(days: int) -> None:
        async with await AsyncConnection.connect(db.DATABASE_URL, row_factory=dict_row) as conn:
            totals = await outcomes(conn, days)
        print(f"Autoplay's songs of the last {days} days, by where they came from (judged in the {RESULT_HOURS} h after):")
        print(f"{'origin':8} {'given':>6} {'played':>7} {'finished':>9} {'left <20s':>10} {'liked':>6}   finished/played   left/played")
        for origin in ("seed", "anchor"):
            t = totals.get(origin)
            if t is None:
                print(f"{origin:8} {'-':>6}")
                continue
            ratio = lambda a, b: f"{a / b:5.0%}" if b else "    -"
            print(f"{origin:8} {t['served']:6} {t['played']:7} {t['finished']:9} {t['skipped']:10} {t['liked']:6}"
                  f"   {ratio(t['finished'], t['played']):>15}   {ratio(t['skipped'], t['played']):>11}")

    asyncio.run(report(int(sys.argv[1]) if len(sys.argv) > 1 else 30))
