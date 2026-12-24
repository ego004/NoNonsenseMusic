"""What autoplay knows of a person (services/autoplay.py): the artists they take to, what it gave them lately, which song a
sitting started from, and how its songs were received.

A recommender trained on our own users' plays was measured first and does not work at this size (tests/test_taste.py).
Their plays are used for what they do say: which artists this person finishes and which they leave."""
import logging
from datetime import timedelta
from uuid import UUID

from psycopg import AsyncConnection

from music_backend.services.matching import artist_key

logger = logging.getLogger(__name__)

WINDOW_DAYS = 90          # plays that say what a person takes to
GIVEN_DAYS = 14           # a song given is held back this long, whether or not it was reached
SITTING_GAP = timedelta(minutes=30)     # nothing played for this long: a new sitting
KEEP_DAYS = 90            # how long the record of what was given is kept
RESULT_HOURS = 12         # a song given is judged by what the person did with it in the 12 hours after


async def artists(conn: AsyncConnection, user_id: UUID) -> dict[str, tuple[float, float]]:
    """For each artist this person played in WINDOW_DAYS, by artist_key: how often they finished a song of theirs (a like
    counts as two), and how often they left one within 20 s."""
    rows = await (await conn.execute(
        """WITH mine AS (SELECT song_id, count(*) FILTER (WHERE type = 'finish') AS good,
                                count(*) FILTER (WHERE type = 'skip' AND position < 20) AS bad
                           FROM events WHERE user_id = %(user)s AND at > now() - make_interval(days => %(days)s)
                          GROUP BY song_id)
           SELECT s.artists[1] AS name, sum(m.good) + 2 * count(k.song_id) AS good, sum(m.bad) AS bad
             FROM mine m JOIN songs s ON s.id = m.song_id
             LEFT JOIN likes k ON k.user_id = %(user)s AND k.song_id = m.song_id
            WHERE s.artists[1] IS NOT NULL
            GROUP BY s.artists[1]""", {"user": user_id, "days": WINDOW_DAYS})).fetchall()
    taken: dict[str, tuple[float, float]] = {}
    for r in rows:                                  # one artist under two spellings: "MC STAN" and "MC Stan"
        good, bad = taken.get(artist_key(r["name"]), (0, 0))
        taken[artist_key(r["name"])] = (good + float(r["good"]), bad + float(r["bad"]))
    return taken


async def artist_ids(conn: AsyncConnection, user_id: UUID) -> dict[str, str]:
    """YouTube Music's id for each artist they finished or liked a song of in WINDOW_DAYS, by name."""
    rows = await (await conn.execute(
        """SELECT DISTINCT ON (s.artists[1]) s.artists[1] AS name, l.artist_ids[1] AS id
             FROM (SELECT song_id FROM events WHERE user_id = %(user)s AND type = 'finish' AND at > now() - make_interval(days => %(days)s)
                   UNION SELECT song_id FROM likes WHERE user_id = %(user)s) m
             JOIN songs s ON s.id = m.song_id JOIN listings l ON l.song_id = s.id AND l.source = 'ytmusic'
            WHERE l.artist_ids[1] IS NOT NULL AND s.artists[1] IS NOT NULL
            ORDER BY s.artists[1], l.created_at DESC""", {"user": user_id, "days": WINDOW_DAYS})).fetchall()
    return {r["name"]: r["id"] for r in rows}


async def given_lately(conn: AsyncConnection, user_id: UUID) -> set[tuple[str, str]]:
    """Every copy of the songs autoplay gave this person in GIVEN_DAYS. A song given and not reached was given again at
    the next refill: 980 songs given in four days were 551 (24 Dec)."""
    rows = await (await conn.execute(
        """SELECT DISTINCT unnest(keys) AS key FROM autoplay_served
            WHERE user_id = %s AND served_at > now() - make_interval(days => %s)""", [user_id, GIVEN_DAYS])).fetchall()
    return {tuple(r["key"].split(":", 1)) for r in rows}


async def thread(conn: AsyncConnection, user_id: UUID, seed: str, queue: list[str]) -> tuple[str, str] | None:
    """The song this sitting started from, when the seed ("source:id") is one autoplay gave in it; None when the person
    chose the seed. A refill's `queue` holds other songs of the sitting; a song put on from a search starts a new one.

    A refill's seed is the last song of the queue, given by autoplay itself, so every refill moved one step from what the
    person put on. The sitting is over once SITTING_GAP passed without anything played."""
    row = await (await conn.execute(
        """SELECT g.thread, g.served_at FROM autoplay_served g
            WHERE g.user_id = %(user)s AND %(seed)s = ANY(g.keys) AND g.thread IS NOT NULL AND g.served_at > now() - interval '12 hours'
              AND EXISTS (SELECT 1 FROM autoplay_served o WHERE o.user_id = g.user_id AND o.thread = g.thread AND o.id <> g.id
                             AND o.served_at > now() - interval '12 hours' AND o.keys && %(queue)s::text[])
            ORDER BY g.served_at DESC, g.id DESC LIMIT 1""", {"user": user_id, "seed": seed, "queue": queue})).fetchone()
    if row is None:
        return None
    times = [r["at"] for r in await (await conn.execute(
        "SELECT at FROM events WHERE user_id = %s AND at > %s ORDER BY at", [user_id, row["served_at"]])).fetchall()]
    now = (await (await conn.execute("SELECT now() AS now")).fetchone())["now"]
    if any(b - a > SITTING_GAP for a, b in zip([row["served_at"], *times], [*times, now])):
        return None
    return tuple(row["thread"].split(":", 1))


async def record_served(conn: AsyncConnection, user_id: UUID, given: list[tuple[str, list[str]]], thread: str) -> None:
    """Keep what was given: for each song where it came from (autoplay.Kind) and every copy's "source:id", and the song
    the sitting started from. Anything older than KEEP_DAYS goes."""
    if given:
        async with conn.cursor() as cur:
            await cur.executemany("INSERT INTO autoplay_served (user_id, origin, keys, thread) VALUES (%s, %s, %s, %s)",
                                  [(user_id, origin, keys, thread) for origin, keys in given])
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
