"""What autoplay plays next (24 Dec 2026): more of the artist you put on, their circle, and the station, new songs first.

A station (YouTube Music's list of songs that go with one) was all of it before. For an artist it is the same popular
songs whichever of theirs starts it: the stations of five MC STAN songs shared 39-57% of their songs, with 4-7 of his in
the first 25. So three places are read instead:

  artist   the artist's own songs, all of them (44 of MC STAN's, 150 of KANKAN's)
  circle   the songs of the artists YouTube Music calls related, a few artists at a time (`draw`)
  station  the song's station, for what the two others miss

and about one song in nine is a favourite: one of these the person liked or finished twice, not heard for two weeks; and
one is a forgotten one, heard through once and never liked.

`pick` takes turns between them, and never two songs of one artist in a row (`apart`). What a person played or was given
lately is held back (`Known`)."""
import random
from collections import deque
from collections.abc import Callable, Mapping, Sequence
from datetime import datetime, timedelta, timezone
from dataclasses import dataclass
from typing import Literal

from music_backend.models import Listing
from music_backend.services.matching import artist_key, artists_match
from music_backend.services.spotify_import import core_title

JUST_PLAYED = 50                        # the last songs you played: never given
HEARD_LATELY = timedelta(days=14)       # given only when everything else has been
CIRCLE = 4                              # artists of the circle in one answer
PER_ARTIST = 3                          # songs of one artist from the station in one answer, the seed's own apart

Kind = Literal["artist", "circle", "station", "favourite", "forgotten"]
# whose turn it is, over and over
TURNS: list[Kind] = ["artist", "circle", "artist", "circle", "station", "artist", "circle", "favourite", "forgotten"]


def apart(songs: Sequence, artist: Callable[[object], str], playing: str | None = None) -> list:
    """The songs with no artist twice in a row, `playing` (the one heard now) counted: the next song by someone else moves
    up. In place where only that artist's are left.

    A song right after one by the same artist was kept 74% of the time, any other 85%; from the second song on it made no
    difference (2,502 songs, 24 Dec)."""
    left, out, last = list(songs), [], artist_key(playing or "")
    while left:
        out.append(left.pop(next((n for n, s in enumerate(left) if artist_key(artist(s)) != last), 0)))
        last = artist_key(artist(out[-1]))
    return out


class Known:
    """What a person has heard (library.heard_songs, the latest first) and been given (taste.given_lately, by copy).

    A song is known by any of its copies' ids, or by its title and an artist: another upload of it is it (by id alone,
    autoplay gave the same songs under new ids)."""

    def __init__(self, heard: list[dict], given: set[tuple[str, str]]):
        self.given = given
        self.by_id: dict[tuple[str, str], tuple] = {}
        self.by_title: dict[str, list[tuple]] = {}
        for place, song in enumerate(heard):                    # place 0 was played last
            was = (place, song["last"], song["artists"], "loved" if song["loved"] else "through" if song["finished"] else "old")
            for key in zip(song["sources"], song["ids"]):
                self.by_id.setdefault(key, was)
            self.by_title.setdefault(core_title(song["title"], song["artists"]), []).append(was)
        self.lately = datetime.now(timezone.utc) - HEARD_LATELY

    def last(self, listing: Listing) -> tuple | None:
        # a video's id is the same on YouTube and YouTube Music
        found = self.by_id.get((listing.source, listing.id)) or self.by_id.get(("youtube", listing.id))
        if found:
            return found
        same = self.by_title.get(core_title(listing.title, listing.artists), [])
        return next((was for was in same if artists_match(listing.artists, was[2])), None)

    def sort(self, songs: Sequence[Listing]) -> "Sorted":
        """The songs by what the person knows of them; the ones just played are in none."""
        found = Sorted([], [], [], [], [])
        for listing in songs:
            was = self.last(listing)
            if was is None:
                (found.old if (listing.source, listing.id) in self.given else found.new).append(listing)
            elif was[0] >= JUST_PLAYED:
                _, when, _, how = was
                if when > self.lately:
                    found.again.append((when, listing))
                else:
                    getattr(found, how).append(listing)
        return found


@dataclass(frozen=True)
class Sorted:
    new: list[Listing]                          # never heard
    old: list[Listing]                          # heard long ago, or given lately and not reached
    loved: list[Listing]                        # heard long ago, and liked or finished twice
    through: list[Listing]                      # heard long ago, finished once and not liked
    again: list[tuple[datetime, Listing]]       # heard lately, and when


def draw(names: Sequence[str], taken: Mapping[str, tuple[float, float]], n: int, rng=random) -> list[str]:
    """n of the circle's artists for this answer. `taken`: how often the person finished or liked an artist's songs, and
    how often they left one at once, by artist_key.

    Each artist's chance of pleasing is drawn from what is known of it, and the highest draws play (Thompson sampling): an
    artist finished 20 times of 22 nearly always draws high, one left 12 times of 12 low, and one never tried anywhere,
    so new artists keep getting turns, and lose them by being skipped."""
    def chance(name: str) -> float:
        good, bad = taken.get(artist_key(name), (0, 0))
        return rng.betavariate(1 + good, 1 + bad)
    return sorted(names, key=chance, reverse=True)[:n]


def deal(songs: Sequence[Listing], rng=random) -> list[Listing]:
    """An artist's songs (most played first) shuffled so that the first are likelier early and the last still come: song
    n is drawn with weight 1/sqrt(n)."""
    return [s for _, s in sorted(((rng.random() ** ((place + 1) ** 0.5), s) for place, s in enumerate(songs)),
                                 key=lambda item: item[0], reverse=True)]


def pick(artist: Sequence[Listing], circle: Sequence[Sequence[Listing]], station: Sequence[Listing], known: Known, limit: int,
         seed_artist: str | None = None, playing: str | None = None, rng=random) -> list[tuple[Kind, Listing]]:
    """At most `limit` songs with the place each came from, taking turns (TURNS). A place that has run out loses its
    turns. Songs heard lately come only once every place has run out of others, the longest ago first. `playing`: the artist
    of the song these follow.

    The station's songs by the seed's artist count as the artist's own, and it keeps its order: it is already what goes
    best with the song."""
    own = {artist_key(seed_artist)} if seed_artist else {artist_key(a) for s in artist[:1] for a in s.artists[:1]}
    theirs = lambda s: any(artist_key(a) in own for a in s.artists)
    again: list[tuple[datetime, Listing]] = []
    loved: list[Listing] = []
    through: list[Listing] = []

    def ready(songs: Sequence[Listing], shuffle: bool) -> deque[Listing]:
        found = known.sort(songs)
        again.extend(found.again)
        loved.extend(found.loved)
        through.extend(found.through)
        return deque([*deal(found.new, rng), *deal(found.old, rng)] if shuffle else [*found.new, *found.old])

    places: dict[Kind, list[deque[Listing]]] = {
        "artist": [ready([*artist, *(s for s in station if theirs(s))], bool(artist))],
        "circle": [ready(songs, True) for songs in circle],
        "station": [ready([s for s in station if not theirs(s)], False)],
    }
    places["favourite"] = [deque(rng.sample(loved, len(loved)))]
    places["forgotten"] = [deque(rng.sample(through, len(through)))]
    out: list[tuple[Kind, Listing]] = []
    ids: set[tuple[str, str]] = set()
    titles: dict[str, list[list[str]]] = {}
    from_station: dict[str, int] = {}

    def take(kind: Kind, listing: Listing) -> bool:
        """Give the song, unless this answer has it already (from any upload) or has enough of its artist."""
        title, name = core_title(listing.title, listing.artists), artist_key((listing.artists or [""])[0])
        if (listing.source, listing.id) in ids or any(artists_match(listing.artists, a) for a in titles.get(title, [])):
            return False
        if kind == "station" and circle:            # with nothing else to play, the station is given as it is
            if from_station.get(name, 0) >= PER_ARTIST:
                return False
            from_station[name] = from_station.get(name, 0) + 1
        ids.add((listing.source, listing.id))
        titles.setdefault(title, []).append(listing.artists)
        out.append((kind, listing))
        return True

    def turn(kind: Kind) -> bool:
        if kind == "circle" and not circle:         # nobody around the artist is known: the station has their turns
            kind = "station"
        queues = places[kind]
        for _ in range(len(queues)):
            queue = queues.pop(0)
            queues.append(queue)                    # the circle's artists take turns among themselves
            while queue:
                if take(kind, queue.popleft()):
                    return True
        return False

    while len(out) < limit and any([turn(kind) for kind in TURNS if len(out) < limit]):
        pass
    for _, listing in sorted(again, key=lambda item: item[0]):
        if len(out) >= limit:
            break
        take("artist" if theirs(listing) else "station", listing)
    return apart(out, lambda given: (given[1].artists or [""])[0], playing)
