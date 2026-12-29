"""A person's profile: their picture, whether friends see what they play, and the friends' activity feed (19 Dec 2026). Same pattern as friends.py: main.py opens the connection, this file runs the SQL."""
from datetime import datetime, timezone
from uuid import UUID

from psycopg import AsyncConnection

from music_backend.models import FriendActivity, Profile
from music_backend.services import friends, library

# "listening now" lasts as long as the song does, and this long after it: a play is reported when the song starts, and
# the app says nothing while it plays. A longer one is capped (a ten-hour mix is not ten hours of "now").
LIVE_MARGIN = 30
LIVE_MAX = 15 * 60


async def get_profile(conn: AsyncConnection, user_id: UUID) -> Profile:
    row = await (await conn.execute(
        """SELECT u.id, u.username, u.share_activity, a.version
             FROM users u LEFT JOIN avatars a ON a.user_id = u.id WHERE u.id = %s""", [user_id])).fetchone()
    return Profile(user_id=row["id"], username=row["username"], avatar_version=row["version"],
                   share_activity=row["share_activity"])


async def set_share_activity(conn: AsyncConnection, user_id: UUID, share: bool) -> None:
    await conn.execute("UPDATE users SET share_activity = %s WHERE id = %s", [share, user_id])


async def sharing(conn: AsyncConnection, user_ids: list[UUID]) -> list[UUID]:
    """Those of these people who let others see what they listen to, in the order given."""
    rows = await (await conn.execute("SELECT id FROM users WHERE id = ANY(%s) AND share_activity", [user_ids])).fetchall()
    share = {row["id"] for row in rows}
    return [user_id for user_id in user_ids if user_id in share]


async def set_avatar(conn: AsyncConnection, user_id: UUID, image: bytes, content_type: str) -> int:
    """Keep this picture as the person's: the version goes up by one, so it has a new address. Returns the version."""
    row = await (await conn.execute(
        """INSERT INTO avatars (user_id, image, content_type) VALUES (%s, %s, %s)
           ON CONFLICT (user_id) DO UPDATE
              SET image = EXCLUDED.image, content_type = EXCLUDED.content_type,
                  version = avatars.version + 1, updated_at = now()
           RETURNING version""", [user_id, image, content_type])).fetchone()
    return row["version"]


async def delete_avatar(conn: AsyncConnection, user_id: UUID) -> None:
    await conn.execute("DELETE FROM avatars WHERE user_id = %s", [user_id])


async def avatar_for(conn: AsyncConnection, viewer: UUID, owner: UUID) -> dict | None:
    """The picture of `owner` for `viewer`: their own, or a friend's. None when there is none, or it is not the viewer's
    to see (the same answer, so a stranger learns nothing, not even that the person exists)."""
    if viewer != owner and not await friends.are_friends(conn, viewer, owner):
        return None
    return await (await conn.execute(
        "SELECT image, content_type, version FROM avatars WHERE user_id = %s", [owner])).fetchone()


async def activity(conn: AsyncConnection, user_id: UUID) -> list[FriendActivity]:
    """What each friend who shares it played last: those playing now first, then the latest first. A friend who has played
    nothing, or who turned sharing off, is not in it. One index read per friend (events by user and time)."""
    rows = await (await conn.execute(
        """WITH mine AS (
                 SELECT user_b_id AS friend_id FROM friends WHERE user_a_id = %(me)s
                 UNION ALL
                 SELECT user_a_id FROM friends WHERE user_b_id = %(me)s
               )
           SELECT u.id AS user_id, u.username, a.version AS avatar_version,
                  last.song_id AS id, last.at, last.type, s.duration,
                  EXISTS (SELECT 1 FROM likes k WHERE k.user_id = %(me)s AND k.song_id = last.song_id) AS liked
             FROM mine m
             JOIN users u ON u.id = m.friend_id AND u.share_activity
             CROSS JOIN LATERAL (SELECT e.song_id, e.at, e.type FROM events e
                                  WHERE e.user_id = u.id ORDER BY e.at DESC LIMIT 1) last
             JOIN songs s ON s.id = last.song_id
             LEFT JOIN avatars a ON a.user_id = u.id""", {"me": user_id})).fetchall()
    if not rows:
        return []
    songs = {s.id: s for s in await library._with_listings(conn, [dict(r) for r in rows])}
    now = datetime.now(timezone.utc)
    feed = []
    for r in rows:
        age = (now - r["at"]).total_seconds()
        # the song last begun, not stopped, and not over: left (a skip) or finished (a finish) is not "now"
        live = r["type"] == "play" and age < min(r["duration"], LIVE_MAX) + LIVE_MARGIN
        feed.append(FriendActivity(user_id=r["user_id"], username=r["username"], avatar_version=r["avatar_version"],
                                   song=songs[r["id"]], at=r["at"], live=live))
    feed.sort(key=lambda f: (not f.live, -f.at.timestamp()))
    return feed
