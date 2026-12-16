"""What autoplay keeps of a station: not what you just played, and what you heard lately only after everything else."""
from datetime import datetime, timedelta, timezone

from music_backend.models import Listing
from music_backend.services.matching import artists_match
from music_backend.services.spotify_import import core_title

# the last JUST_PLAYED songs you played are never given; ones heard within HEARD_LATELY go after all the others
JUST_PLAYED = 50
HEARD_LATELY = timedelta(days=14)


def fresh_first(station: list[Listing], heard: list[dict]) -> list[Listing]:
    """The station's songs without the ones just played, those heard lately moved to the end, the longest ago first.
    Nothing else is lost, so a station you know all of still plays. `heard` is library.heard_songs: the latest first.

    A song is known by any of its copies' ids, or by its title and an artist: another upload of it is it (by id alone,
    autoplay gave the same songs under new ids)."""
    by_id, by_title = {}, {}
    for place, song in enumerate(heard):                        # place 0 was played last
        was = (place, song["last"], song["artists"])
        for key in zip(song["sources"], song["ids"]):
            by_id.setdefault(key, was)
        by_title.setdefault(core_title(song["title"], song["artists"]), []).append(was)

    def last_heard(listing: Listing):
        # a video's id is the same on YouTube and YouTube Music
        found = by_id.get((listing.source, listing.id)) or by_id.get(("youtube", listing.id))
        if found:
            return found
        same = by_title.get(core_title(listing.title, listing.artists), [])
        return next((was for was in same if artists_match(listing.artists, was[2])), None)

    lately = datetime.now(timezone.utc) - HEARD_LATELY
    new, again = [], []
    for listing in station:
        was = last_heard(listing)
        if was is None:
            new.append(listing)
            continue
        place, when, _ = was
        if place < JUST_PLAYED:
            continue
        if when > lately:
            again.append((when, listing))
        else:
            new.append(listing)                                 # long enough ago to be new again
    return new + [listing for _, listing in sorted(again, key=lambda item: item[0])]
