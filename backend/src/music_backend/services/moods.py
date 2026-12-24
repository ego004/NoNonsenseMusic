"""A mood, or anything typed about one, answered with songs (24 Dec 2026).

People name playlists for moods: "late night drive punjabi", "haryanvi gym". YouTube Music finds those for any words, and a
song several of them hold is what those words mean to people. No model and no key: a dozen playlists are read in about 2 s."""
import asyncio
import logging
from collections import Counter
from collections.abc import Mapping, Sequence
from itertools import chain, islice, zip_longest

from music_backend.models import Listing, Mood
from music_backend.services.autoplay import Known, apart
from music_backend.services.cache import SearchCache
from music_backend.services.matching import artist_key
from music_backend.services.spotify_import import core_title
from music_backend.sources import SourceUnavailable, ytmusic

logger = logging.getLogger(__name__)

PER_ARTIST = 4              # songs of one artist in an answer
LONGEST = 600               # seconds of a song; playlists for sleep and focus hold streams of 12 hours
UPLOAD = 0.1                # a vote for what someone uploaded, beside a song its artist released
KEEP = 200                  # songs kept of a mood: all twelve playlists would be ~5 MB
kept = SearchCache(seconds=86400, entries=20)           # ~16 MB full

# what Home offers; any other words do as well. Each was chosen by reading what its playlists agree on (24 Dec): "rage rap
# underground" gave SICKO MODE, "rage rap opium" Ken Carson and Yeat
MOODS = [Mood(name=name, words=words) for name, words in (
    ("Late night", "late night drive"), ("Chill", "chill vibes indie"), ("Gym", "gym rap hard"), ("Sad", "sad songs hindi english"),
    ("Party", "party songs punjabi hindi"), ("Focus", "deep focus no lyrics"), ("Haryanvi", "haryanvi songs"),
    ("Punjabi", "punjabi songs"), ("Desi hip-hop", "desi hip hop"), ("Rage", "rage rap opium"), ("Phonk", "gym phonk"),
    ("Hip-hop", "hip hop hits"), ("R&B", "r&b vibes"), ("Hindi", "hindi songs bollywood"), ("Indie", "indian indie songs"),
    ("Lo-fi", "lofi hindi"), ("Old gold", "old hindi songs classics"))]


def agree(playlists: Sequence[Sequence[Listing]]) -> list[tuple[float, Listing]]:
    """The songs most of the playlists hold, best first, with their votes: one from each playlist, worth less the longer it
    is (a list of 100 was hardly chosen). Equal votes keep the playlists' own order. Uploads come where songs run out."""
    playlists = [[s for s in songs_of if s.artists and s.duration <= LONGEST] for songs_of in playlists]
    votes: Counter = Counter()
    songs: dict[tuple[str, str], Listing] = {}
    for row in zip_longest(*playlists):
        for s in row:
            if s is not None:
                songs.setdefault(one(s), s)
    for songs_of in playlists:
        for key, kind in {one(s): s.kind for s in songs_of}.items():
            votes[key] += (UPLOAD if kind == "upload" else 1) / len(songs_of) ** 0.5
    return [(votes[key], songs[key]) for key in sorted(songs, key=votes.__getitem__, reverse=True)[:KEEP]]


def one(song: Listing) -> tuple[str, str]:
    """What is the same for every upload of a song."""
    return core_title(song.title, song.artists), artist_key(song.artists[0])


def choose(songs: Sequence[tuple[float, Listing]], known: Known, taken: Mapping[str, tuple[float, float]], limit: int) -> list[Listing]:
    """`agree`'s songs for one person: an artist they take to counts for up to half as much again, every fourth song is one
    they love and have not heard for a while, songs heard lately come last, and no artist comes twice in a row."""
    def worth(vote: tuple[float, Listing]) -> float:
        good, bad = taken.get(artist_key(vote[1].artists[0]), (0, 0))
        return vote[0] * (1 + 0.5 * good / (good + bad + 2))
    found = known.sort([s for _, s in sorted(songs, key=worth, reverse=True)])
    out, count = [], Counter()
    new, loved = iter([*found.new, *found.through, *found.old]), iter(found.loved)
    turns = chain.from_iterable([*islice(new, 3), *islice(loved, 1)] for _ in songs)
    for s in [*turns, *(s for _, s in found.again)]:
        if count[artist_key(s.artists[0])] < PER_ARTIST:
            count[artist_key(s.artists[0])] += 1
            out.append(s)
    return apart(out[:limit], lambda s: s.artists[0])


async def songs_for(words: str) -> list[tuple[float, Listing]]:
    """What the playlists people named with these words agree on, kept a day. Raises SourceUnavailable when none could be read."""
    async def read(id: str) -> list[Listing] | None:
        try:
            return await ytmusic.playlist_songs(id)
        except Exception as e:                      # made private, or gone: the others do
            logger.info("moods: a playlist could not be read: %s", type(e).__name__)
            return None

    async def ask() -> list[tuple[float, Listing]]:
        found = await asyncio.gather(*(read(id) for id in await ytmusic.playlists_called(words)))
        if found and all(songs is None for songs in found):
            raise SourceUnavailable("YouTube Music: no playlist could be read")
        return agree([songs for songs in found if songs])
    return await kept(words.strip().casefold(), ask)
