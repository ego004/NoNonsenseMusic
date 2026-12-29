"""What autoplay plays next (24 and 29 Dec 2026): songs you know and keep, by turns with new ones from what you put on.

Four places, taking turns (TURNS):

  favourite  a song you know and usually keep, from the three places below
  artist     new to you, by the artist you put on (and the others of the playlist or sitting: `also`)
  circle     new to you, by the artists YouTube Music calls related, a few at a time (`draw`)
  station    new to you, from YouTube Music's list of songs that go with the one you put on

A station was all of it until 24 Dec; for an artist it is the same popular songs whichever of theirs starts it.

What may come again is decided by what you did with the song, not by a ban (`Known`). Checked on 13.8 million plays of known
songs that Yandex Music's recommender chose (Yambda, a public set of 8,473 listeners, 29 Dec): a 14-day ban, used until then,
told nothing (70.0% kept outside it, 69.0% inside). Kept last time, or two times of three, and half an hour's rest did:
78.6% against 37.8%. Time since the last play costs 11 points under 10 minutes, 2 after half an hour, and nothing after 3 hours.
Two thirds of what that recommender played were songs the listener knew; here it is half, to find more."""
import random
from collections import Counter, deque
from collections.abc import Callable, Mapping, Sequence
from datetime import datetime, timedelta, timezone
from dataclasses import dataclass
from typing import Literal

from music_backend.models import Listing
from music_backend.services.matching import artist_key, artists_match
from music_backend.services.spotify_import import core_title

AT_ONCE = 8                             # songs in one answer, whatever the app asks: the next then follows what was done with these
PEOPLE = 8                              # of a jam, whose taste is read for one answer
ALSO = 2                                # the other artists of a playlist, sitting or jam in one answer
RESTED = timedelta(minutes=30)          # a song heard since is not given
TODAY = timedelta(hours=24)             # heard since: half as likely, so the same few do not come all day
LONG_AGO = datetime.min.replace(tzinfo=timezone.utc)
CIRCLE = 4                              # artists of the circle in one answer
PER_ARTIST = 3                          # songs of one artist from the station in one answer, the seed's own apart
SHARE = 20                              # in a jam, one person's plays of an artist count for at most this many

OUT = (0.0, float("inf"))               # `together`: an artist someone in the jam keeps leaving

Kind = Literal["artist", "circle", "station", "favourite"]
# whose turn it is, over and over
TURNS: list[Kind] = ["favourite", "artist", "favourite", "circle", "station", "favourite", "artist", "favourite", "circle"]
# after LOST songs left in a row: a known song was then kept 43% of the time, a new one 29% (Yambda)
LOST = 2
TURNS_LOST: list[Kind] = ["favourite", "favourite", "artist", "favourite", "favourite", "circle"]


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
    """What a person has heard (library.heard_songs) and been given and not reached (taste.given_lately, by copy). In a jam,
    `others`: what the other people there have heard.

    A song is known by any of its copies' ids, or by its title and an artist: another upload of it is it (by id alone,
    autoplay gave the same songs under new ids)."""

    def __init__(self, heard: list[dict], given: set[tuple[str, str]], others: Sequence[list[dict]] = ()):
        self.given = given
        self.people = [self._index(songs) for songs in (heard, *others)]
        self.now = datetime.now(timezone.utc)

    @staticmethod
    def _index(heard: list[dict]) -> tuple[dict, dict]:
        by_id: dict[tuple[str, str], dict] = {}
        by_title: dict[str, list[dict]] = {}
        for song in heard:
            for key in zip(song["sources"], song["ids"]):
                by_id.setdefault(key, song)
            by_title.setdefault(core_title(song["title"], song["artists"]), []).append(song)
        return by_id, by_title

    def of(self, listing: Listing) -> list[dict | None]:
        """What each person knows of the song; None for one who never heard it."""
        title = core_title(listing.title, listing.artists)

        def one(by_id: dict, by_title: dict) -> dict | None:
            # a video's id is the same on YouTube and YouTube Music
            return (by_id.get((listing.source, listing.id)) or by_id.get(("youtube", listing.id))
                    or next((song for song in by_title.get(title, []) if artists_match(listing.artists, song["artists"])), None))
        return [one(*person) for person in self.people]

    def sort(self, songs: Sequence[Listing]) -> "Sorted":
        """The songs by what the person, or everyone in the jam, knows of them; the ones just heard are in none."""
        found = Sorted([], [], [], [])
        for listing in songs:
            each = self.of(listing)
            heard = [song for song in each if song]
            if not heard:
                (found.old if (listing.source, listing.id) in self.given else found.new).append(listing)
                continue
            last = max((song["last"] for song in heard if song["last"]), default=LONG_AGO)      # liked, and never heard here
            if self.now - last < RESTED:
                continue
            if all(map(welcome, heard)):                # nobody there usually leaves it
                chance = sum(kept(song) if song else 0.5 for song in each) / len(each)
                found.known.append((chance / 2 if self.now - last < TODAY else chance, listing))
            else:
                found.left.append((last, listing))
        return found


def times(song: dict) -> tuple[int, int]:
    """How often they kept it, of how often; a like is keeping it twice."""
    return song["kept"] + 2 * song["liked"], song["ends"] + 2 * song["liked"]


def welcome(song: dict) -> bool:
    good, of = times(song)
    return of == 0 or bool(song["kept_last"]) or 3 * good >= 2 * of


def kept(song: dict) -> float:
    """How likely they are to keep it, from the times they did."""
    good, of = times(song)
    return (good + 1) / (of + 2)


@dataclass(frozen=True)
class Sorted:
    new: list[Listing]                          # never heard
    old: list[Listing]                          # given lately and not reached
    known: list[tuple[float, Listing]]          # heard, and usually kept: how likely it is to be again
    left: list[tuple[datetime, Listing]]        # heard and left, and when


def together(takens: Sequence[Mapping[str, tuple[float, float]]]) -> dict[str, tuple[float, float]]:
    """One `taken` (see `draw`) for the people of a jam: each counts the same, however much they play, and an artist that one
    of them keeps leaving is out ("average without misery", the usual way to choose for a group)."""
    if len(takens) == 1:
        return dict(takens[0])
    out: dict[str, tuple[float, float]] = {}
    for name in {name for taken in takens for name in taken}:
        each = [taken[name] for taken in takens if name in taken]
        if any(bad >= 3 and bad > 2 * good for good, bad in each):
            out[name] = OUT
            continue
        scale = [min(1.0, SHARE / max(1, good + bad)) for good, bad in each]
        out[name] = (sum(good * by for (good, _), by in zip(each, scale)), sum(bad * by for (_, bad), by in zip(each, scale)))
    return out


def draw(names: Sequence[str], taken: Mapping[str, tuple[float, float]], n: int, rng=random) -> list[str]:
    """n of the circle's artists for this answer. `taken`: how often the person finished or liked an artist's songs, and
    how often they left one at once, by artist_key.

    Each artist's chance of pleasing is drawn from what is known of it, and the highest draws play (Thompson sampling): an
    artist finished 20 times of 22 nearly always draws high, one left 12 times of 12 low, and one never tried anywhere,
    so new artists keep getting turns, and lose them by being skipped."""
    def chance(name: str) -> float:
        good, bad = taken.get(artist_key(name), (0, 0))
        return rng.betavariate(1 + good, 1 + bad)
    return sorted((name for name in names if taken.get(artist_key(name)) != OUT), key=chance, reverse=True)[:n]


def deal(songs: Sequence[Listing], famous: bool = False, rng=random) -> list[Listing]:
    """An artist's songs (most played first) shuffled so that the first are likelier early and the last still come: song
    n is drawn with weight 1/sqrt(n), and 1/n^1.5 when their famous ones should lead. One they are not named first on is half
    as likely: often someone else's song with them as a guest, but in film music their own under its composer's name."""
    power, name = 1.5 if famous else 0.5, whose(songs)
    first = lambda s: bool(s.artists) and artist_key(s.artists[0]) == name
    return shuffled([((place + 1) ** -power * (1 if first(s) else 0.5), s) for place, s in enumerate(songs)], rng)


def whose(songs: Sequence[Listing]) -> str:
    """The artist (artist_key) a list of songs is by: the one named on most of them."""
    named = Counter(artist_key(a) for s in songs for a in s.artists)
    return named.most_common(1)[0][0] if named else ""


def shuffled(weighted: Sequence[tuple[float, Listing]], rng=random) -> list[Listing]:
    """In an order drawn by weight: one twice as heavy is twice as likely to come first."""
    return [s for _, s in sorted(((rng.random() ** (1 / weight), s) for weight, s in weighted), key=lambda item: item[0], reverse=True)]


def pick(artist: Sequence[Listing], circle: Sequence[Sequence[Listing]], station: Sequence[Listing], known: Known, limit: int,
         seed_artist: str | None = None, playing: str | None = None, also: Sequence[Sequence[Listing]] = (),
         taken: Mapping[str, tuple[float, float]] | None = None, lost: bool = False, rng=random) -> list[tuple[Kind, Listing]]:
    """At most `limit` songs with the place each came from, taking turns (TURNS). A place that has run out loses its
    turns. Songs the person left come only once every place has run out of others, the longest ago first.

    `artist`: the songs of the artist put on; `also`: those of the other artists of the same playlist or sitting, who share
    their turns half and half. `playing`: the artist of the song these follow. `taken`: see `draw`; an artist they never
    kept a song of starts with the famous ones. `lost`: they left the last few songs.

    The station's songs by the seed's artist count as the artist's own, and it keeps its order: it is already what goes
    best with the song."""
    own = {artist_key(seed_artist) if seed_artist else whose(artist)}
    theirs = lambda s: any(artist_key(a) in own for a in s.artists)
    left: list[tuple[datetime, Listing]] = []

    def ready(songs: Sequence[Listing], keep: list[tuple[float, Listing]], shuffle: bool = True) -> deque[Listing]:
        """The new ones, to be given in this order; the ones they know go to `keep`."""
        found = known.sort(songs)
        left.extend(found.left)
        keep.extend(found.known)
        if not shuffle:
            return deque([*found.new, *found.old])
        famous = not (taken or {}).get(whose(songs), (0, 0))[0]
        return deque([*deal(found.new, famous, rng), *deal(found.old, famous, rng)])

    mine: list[tuple[float, Listing]] = []              # what they know by the artists they put on, and by others
    around: list[tuple[float, Listing]] = []
    first = ready([*artist, *(s for s in station if theirs(s))], mine, bool(artist))
    second = [ready(songs, mine) for songs in also]
    places: dict[Kind, list[deque[Listing]]] = {
        "artist": [queue for other in second for queue in (first, other)] or [first],
        "circle": [ready(songs, around) for songs in circle],
        "station": [ready([s for s in station if not theirs(s)], around, shuffle=False)],
    }
    places["favourite"] = [deque(shuffled(mine, rng)), deque(shuffled(around, rng))]
    out: list[tuple[Kind, Listing]] = []
    ids: set[tuple[str, str]] = set()
    titles: dict[str, list[list[str]]] = {}
    from_station: dict[str, int] = {}

    def take(kind: Kind, listing: Listing) -> bool:
        """Give the song, unless this answer has it already (from any upload), has enough of its artist, or the artist is OUT."""
        title, name = core_title(listing.title, listing.artists), artist_key((listing.artists or [""])[0])
        if (taken or {}).get(name) == OUT and name not in own:
            return False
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
            queues.append(queue)                    # the artists of one place take turns among themselves
            while queue:
                if take(kind, queue.popleft()):
                    return True
        return False

    turns = TURNS_LOST if lost and (mine or around) else TURNS
    while len(out) < limit and any([turn(kind) for kind in turns if len(out) < limit]):
        pass
    for _, listing in sorted(left, key=lambda item: item[0]):
        if len(out) >= limit:
            break
        take("artist" if theirs(listing) else "station", listing)
    return apart(out, lambda given: (given[1].artists or [""])[0], playing)
