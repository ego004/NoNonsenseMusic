"""What autoplay and Home read of YouTube Music: an artist's page and songs, their circle, and a song's station, kept a day.
What to play of it is services/autoplay.py's."""
import asyncio
import logging
import time
from collections.abc import Awaitable, Callable, Iterable
from dataclasses import dataclass
from typing import TypeVar

from music_backend.models import Listing
from music_backend.services import autoplay
from music_backend.services.cache import SearchCache
from music_backend.sources import ytmusic

logger = logging.getLogger(__name__)

WITHIN = 2.5                # seconds: autoplay answers with what it has by then; what is late is kept for the next refill
SHALLOW = 50                # songs of a station (one request) when the artist's own songs and circle are there too
STATION_DEPTH = 150         # and when no circle is known: its first 197 (4 requests, ~2 s) are where it starts to repeat itself
answers = SearchCache(seconds=86400, entries=60)        # an artist's page and songs change by the week; ~20 MB full

T = TypeVar("T")


async def read(kind: str, id: str, ask):
    """The kept reply, else what is asked now; None, with a line in the log, when it cannot be read."""
    try:
        return await answers((kind, id), ask)
    except Exception as e:
        logger.warning("%s %r unavailable: %s", kind, id, e)
        return None


async def page(artist_id: str) -> ytmusic.ArtistPage | None:
    return await read("artist", artist_id, lambda: ytmusic.artist_page(artist_id))


async def songs_of(artist_id: str) -> list[Listing] | None:
    """An artist's songs, most played first (at most 100)."""
    found = await page(artist_id)
    return await read("songs", found.list_id, lambda: ytmusic.playlist_songs(found.list_id)) if found and found.list_id else None


async def together(reads: Iterable[Awaitable[T | None]]) -> list[T]:
    """What came of reads done at once, without those that gave nothing."""
    return [found for found in await asyncio.gather(*reads) if found]


@dataclass(frozen=True)
class World:
    """What autoplay picks from: the artist put on, their songs, those of the other artists being played, their circle's, and
    the song's station."""
    artist: str | None
    songs: list[Listing]
    also: list[list[Listing]]
    circle: list[list[Listing]]
    station: list[Listing]


async def read_world(radio: Callable, source: str, seed_id: str, artist_id: str | None, taken: dict, also: Iterable[str] = ()) -> World | None:
    """Read the station (`radio`, the source's own), the artist's songs, those of `also` (the ids of the other artists being
    played) and a few of the circle's (autoplay.draw), all at once, and answer within WITHIN with what has come. The rest goes on being read, and is kept (answers) for the next
    refill. An artist that cannot be read is left out. None when neither the station nor the artist's songs could be read."""
    began, get = time.monotonic(), asyncio.get_running_loop().create_task

    def station(depth: int):
        return get(read(f"{source} station {depth}", seed_id, lambda: radio(seed_id, depth)))

    async def further() -> list[Listing] | None:
        songs = await near
        # a page of it is 50 rows, a few of them repeats; a shorter one is all there is
        return await station(STATION_DEPTH) if songs and len(songs) >= SHALLOW * 0.8 else songs

    near = station(SHALLOW)
    if artist_id is None:                                       # a song never stored: its station leads with it
        own = next((l for l in await near or [] if l.id == seed_id), None)
        artist_id = (own.artist_ids or [None])[0] if own else None
    found = await page(artist_id) if artist_id else None
    ids = {name: id for id, name in found.related} if found else {}
    mine = [get(songs_of(artist_id))] if found else []
    others = [get(songs_of(id)) for id in also if id != artist_id]
    circle = [get(songs_of(ids[name])) for name in autoplay.draw(list(ids), taken, autoplay.CIRCLE)]
    whole = [] if ids else [get(further())]                     # nobody around them is known: the station is read further
    waiting = {near, *mine, *others, *circle, *whole}
    late.update(waiting)
    for task in waiting:
        task.add_done_callback(late.discard)
    await asyncio.wait(waiting, timeout = max(0.0, WITHIN - (time.monotonic() - began)))
    come = lambda task: (task.result() if task.done() else None) or []
    enough = {near, *mine}                                      # one of these at least, however long it takes
    while enough and not any(come(task) for task in (near, *mine)):
        _, enough = await asyncio.wait(enough, return_when = asyncio.FIRST_COMPLETED)
    songs = [come(task) for task in mine]
    if not any(songs) and near.result() is None:                # both were waited for by now
        return None
    return World(found.name if found else None, songs[0] if songs else [], [songs for songs in map(come, others) if songs],
                 [songs for songs in map(come, circle) if songs],
                 (come(whole[0]) if whole else []) or come(near))


late: set[asyncio.Task] = set()     # reads still going when their answer went out: a task nobody holds may be dropped
