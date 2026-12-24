"""What Home and Search know of a person (24 Dec 2026): the songs they searched for, what to pick up again, one to start with,
and artists new to them."""
import random
from collections import Counter
from datetime import date, datetime, timedelta, timezone
from uuid import UUID

from psycopg import AsyncConnection

from music_backend.models import HomeShelves, LibrarySong, Listing
from music_backend.services import autoplay, library, moods, taste, world
from music_backend.services.cache import SearchCache
from music_backend.services.matching import artist_key

SHELF = 20                              # songs on a shelf
MISSED_DAYS = 30                        # a song they enjoyed and have not heard for this long is missed
RESTED = timedelta(days=2)              # `start` leaves out what was heard since
FROM, AROUND, NEW = 5, 10, 30           # `discover`: artists of theirs, artists around those, songs

new_songs = SearchCache(seconds=86400, entries=50)      # each person's new songs of the day


async def add_searched(conn: AsyncConnection, user_id: UUID, song_id: UUID) -> None:
    await conn.execute("""INSERT INTO searched (user_id, song_id) VALUES (%s, %s)
                          ON CONFLICT (user_id, song_id) DO UPDATE SET searched_at = now()""", [user_id, song_id])


async def forget_searched(conn: AsyncConnection, user_id: UUID, song_id: UUID | None = None) -> None:
    """Forget one song of the search history, or all of it."""
    await conn.execute("DELETE FROM searched WHERE user_id = %s AND (%s::uuid IS NULL OR song_id = %s)", [user_id, song_id, song_id])


async def searched_songs(conn: AsyncConnection, user_id: UUID, limit: int) -> list[LibrarySong]:
    return await library._with_listings(conn, await (await conn.execute(
        """SELECT s.song_id AS id, s.searched_at AS at, k.song_id IS NOT NULL AS liked
             FROM searched s LEFT JOIN likes k ON k.user_id = s.user_id AND k.song_id = s.song_id
            WHERE s.user_id = %s ORDER BY s.searched_at DESC LIMIT %s""", [user_id, limit])).fetchall())


async def shelves(conn: AsyncConnection, user_id: UUID) -> HomeShelves:
    """`back`: the songs lately liked or searched for, the newest first; what merely played is under Recently Played.
    `missed`: songs not heard for MISSED_DAYS, drawn anew each day: the liked, and the ones heard through and never liked (not
    left at once more often than finished)."""
    back = await (await conn.execute(
        """SELECT song_id AS id, max(at) AS at, bool_or(liked) AS liked
             FROM (SELECT song_id, liked_at AS at, true AS liked FROM likes WHERE user_id = %(user)s
                   UNION ALL SELECT song_id, searched_at, false FROM searched WHERE user_id = %(user)s) both_
            GROUP BY song_id ORDER BY at DESC LIMIT %(shelf)s""", {"user": user_id, "shelf": SHELF})).fetchall()
    missed = await (await conn.execute(
        """WITH heard AS (SELECT song_id, max(at) FILTER (WHERE type = 'play') AS last, count(*) FILTER (WHERE type = 'finish') AS finishes,
                                count(*) FILTER (WHERE type = 'skip' AND position < 20) AS left_at_once
                           FROM events WHERE user_id = %(user)s GROUP BY song_id)
           SELECT coalesce(k.song_id, h.song_id) AS id, coalesce(h.last, k.liked_at) AS at, k.song_id IS NOT NULL AS liked
             FROM heard h FULL JOIN (SELECT song_id, liked_at FROM likes WHERE user_id = %(user)s) k USING (song_id)
            WHERE greatest(h.last, k.liked_at) < now() - make_interval(days => %(days)s)
              AND (k.song_id IS NOT NULL OR h.finishes > 0 AND h.finishes >= h.left_at_once)
            ORDER BY md5(coalesce(k.song_id, h.song_id)::text || current_date::text) LIMIT %(shelf)s""",
        {"user": user_id, "days": MISSED_DAYS, "shelf": SHELF})).fetchall()
    return HomeShelves(back=await library._with_listings(conn, back), missed=await library._with_listings(conn, missed),
                       moods=moods.MOODS)


async def start(conn: AsyncConnection, user_id: UUID) -> LibrarySong | None:
    """A song to press play on: one they love, by an artist drawn as autoplay draws (autoplay.draw), not heard for RESTED;
    when all were, the one heard longest ago. Autoplay goes on from it. None for someone with nothing loved yet."""
    loved = [s for s in await library.heard_songs(conn, user_id) if s["loved"] and s["artists"]]
    if not loved:
        return None
    rested = [s for s in loved if s["last"] < datetime.now(timezone.utc) - RESTED] or loved[-1:]
    by_artist: dict[str, list[dict]] = {}
    for s in rested:
        by_artist.setdefault(artist_key(s["artists"][0]), []).append(s)
    artist, = autoplay.draw(list(by_artist), await taste.artists(conn, user_id), 1)
    song = random.choice(by_artist[artist])
    return (await library._with_listings(conn, [{"id": song["id"], "at": song["last"], "liked": song["liked"]}]))[0]


async def discover(pool, user_id: UUID) -> list[Listing]:
    """Songs by artists they have never played, from the circles of artists they take to: those in most of the circles first.
    Read once a day a person (2-3 s), and the same all day."""
    async def read() -> list[Listing]:
        async with pool.connection() as conn:
            taken = await taste.artists(conn, user_id)
            mine = await taste.artist_ids(conn, user_id)
            known = autoplay.Known(await library.heard_songs(conn, user_id), set())
        rng = random.Random(f"{user_id}{date.today()}")
        pages = await world.together(world.page(mine[name]) for name in autoplay.draw(list(mine), taken, FROM, rng))
        around = Counter((id, name) for page in pages for id, name in page.related if artist_key(name) not in taken)
        near = sorted(around, key=lambda artist: (-around[artist], rng.random()))[:AROUND]
        lists = await world.together(world.songs_of(id) for id, _ in near)
        return [s for _, s in autoplay.pick([], lists, [], known, NEW, rng=rng) if known.last(s) is None]
    return await new_songs((user_id, date.today()), read)
