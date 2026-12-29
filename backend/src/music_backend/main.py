import asyncio
import logging
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from typing import get_args, Annotated, Literal
from uuid import UUID

from fastapi import Depends, FastAPI, Header, HTTPException, Request, Response, Query, WebSocket, WebSocketDisconnect
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import HTMLResponse, JSONResponse, RedirectResponse
from psycopg import errors

from music_backend.core import db, ratelimit
from music_backend.services import auth, autoplay, library, cache, genius, lyrics, friends, notifications, jam, readings, releases, served, spotify_import, avatar, profile, taste, home, moods, sittings, translate, world
from music_backend.services.matching import (artist_key, rank_songs, merge_youtube, rank_albums, rank_artists, albums_by_name, artists_by_name, by_relevance,
                                             coverage, artists_match, library_first, to_song, VIDEO_KINDS, core_title, same_recording, same_video, DURATION_TOLERANCE)
from music_backend.models import (HomeShelves, Mood, TranslateRequest, TranslateResponse, SpotifyImportRequest, SpotifyImportStatus, EventRequest, LibrarySong, ListingsRequest, CopiesRequest, ListingsResponse, Listing, SearchResponse,
                                  SearchSourceInfo, SongRef, SourceName, PlaylistRequest, PlaylistMetadata,
                                  PlaylistsResponse, PlaylistItemRef, PlaylistRows, PlaylistItems, MoveRequest, PrefetchRequest,
                                  PrefetchListing, RadioRequest, RadioResponse,
                                  LyricsRequest, LyricsResponse, Session, SignInRequest, SignUpRequest, User,
                                  PlaylistUpdate, ShareRequest, DeviceNameRequest, Member, GeniusRequest,
                                  RecoverRequest, PasswordRequest, RecoveryCodes, RecoveryCodesLeft,
                                  GeniusResponse, FriendUser, FriendRequests, RespondRequest, FriendRequest, FriendActivity, Profile, ProfileChange,
                                  NotificationsResponse, WSTicket, MarkReadResponse,
                                  AlbumRef, ArtistRef, AlbumDetail, ArtistDetail, PinAlbumRequest,
                                  JamCreateRequest, JamJoinRequest, JamInviteRequest, JamHostRequest, JamCommand, JamState,
                                  Song)
from music_backend.core.settings import settings
from music_backend.sources import SongNotFound, SourceUnavailable, jiosaavn, ytmusic, youtube


@asynccontextmanager
async def lifespan(app: FastAPI):
    # runs once at startup (before yield) and once at shutdown (after yield)
    # asyncio.to_thread's pool. Its default is cpu_count + 4 threads: 5 on a 1 vCPU server, shared by ytmusicapi
    # searches (two per search), album and artist pages, radio, lyrics and imports, so one person typing could fill it
    # and queue everyone else's requests. The threads mostly wait on the network; passwords have their own pool
    # (auth.HASHING).
    asyncio.get_running_loop().set_default_executor(ThreadPoolExecutor(max_workers=16, thread_name_prefix="blocking"))
    pool = db.make_pool(db.DATABASE_URL)
    await pool.open()
    await db.migrate(pool)
    async with pool.connection() as conn:
        if filled := await library.load_words(conn):              # the words a search finds your songs by (#26)
            logger.info("search: words given to %d stored copies", filled)
        if filled := await library.fill_core_titles(conn):        # what songs are found by (migrations/0007)
            logger.info("songs: core titles given to %d stored songs", filled)
    app.state.pool = pool
    search_answers.clear()
    for kept in (world.answers, home.new_songs, moods.kept, translate.kept):
        kept.clear()
    app.state.limits = ratelimit.Limiter()                        # rate limits (core/ratelimit.py): counts in memory
    app.state.served = served.ServedListings()                    # what search etc. returned: the only copies stored
    app.state.url_cache = cache.ListingURLCache(SOURCES, pool)   # one cache for every request; it borrows connections from the pool
    app.state.lyrics_cache = cache.LyricsCache(pool)
    app.state.genius_cache = cache.GeniusCache(pool)
    app.state.hub = notifications.NotificationHub()               # WebSocket connections + one-time WS tickets
    app.state.jams = jam.JamHub()                                 # jam rooms: in memory, saved across a restart
    async with pool.connection() as conn:
        if restored := await jam.load_rooms(conn, app.state.jams):
            logger.info("jam: %d rooms reopened", restored)
    app.state.imports = spotify_import.ImportHub()                # Spotify imports: in memory, lost on restart
    # the prefetch workers: N separate tasks, running by themselves; the list keeps them alive
    # (a list comprehension: `[create_task(...)] * N` would be ONE task listed N times)
    app.state.prefetch_workers = [asyncio.create_task(app.state.url_cache.prefetch_worker())
                                  for _ in range(settings.num_prefetch_workers)]
    # expired sessions: once now, before any request, then every 6 h
    async with pool.connection() as conn:
        await auth.delete_expired_sessions(conn)
    app.state.session_cleanup = asyncio.create_task(auth.clean_sessions_forever(pool))
    app.state.notification_cleanup = asyncio.create_task(notifications.clean_forever(pool))

    yield

    # shutdown, in this order: the workers, then lookups still running, then the pool they write to
    stopping = ([app.state.session_cleanup, app.state.notification_cleanup] + app.state.prefetch_workers
                + list(app.state.imports.tasks)
                + list(app.state.url_cache.running.values())
                + list(app.state.lyrics_cache.running.values()) + list(app.state.genius_cache.running.values()))
    for task in stopping:
        task.cancel()
    await asyncio.gather(*stopping, return_exceptions=True)       # wait until they have really stopped
    await asyncio.gather(*(source.http.close() for source in SOURCES.values()))   # the sources' kept connections
    await lyrics.http.close()                                                     # and LRCLIB's
    await genius.http.close()                                                     # and Genius's
    await translate.http.close()                                                  # and Google's
    # the open jams, for the next start: a deploy restarts the server and used to end every jam (#31)
    try:
        async with pool.connection() as conn:
            if saved := await jam.save_rooms(conn, app.state.jams):
                logger.info("jam: %d rooms saved", saved)
    except Exception:
        logger.exception("jam: the open rooms could not be saved")
    await pool.close()


app = FastAPI(title="music", lifespan=lifespan)
# The library's replies are the large ones: 598 liked songs were 907 KB, 174 KB compressed, for 42 ms of the hosted
# server's one slow core (16 Dec). Level 1: level 5 saved 22 KB more for three times the time
app.add_middleware(GZipMiddleware, minimum_size=1000, compresslevel=1)
# INFO for everything. httpx logs every request it sends at INFO ("HTTP Request: …", with the search text in the URL):
# WARNING for it, so the log keeps what matters (it was 80 of 2,178 lines, 7 Oct). Nothing logged here carries a
# search text, song name, username, address or token: lengths and ids say enough to debug with.
logging.basicConfig(level=logging.INFO)
logging.getLogger("httpx").setLevel(logging.WARNING)


class _NoHealthChecks(logging.Filter):
    """Leaves /health out of the access log: the app asks it while waiting for the server to start, and the lines
    say nothing (/health was 1,141 of 2,178 log lines, 7 Oct)."""
    def filter(self, record: logging.LogRecord) -> bool:
        return "/health" not in record.getMessage()


# Production must start Uvicorn with --no-access-log, so no address, URL or song identifier is
# retained. This filter only keeps local development health checks quiet.
logging.getLogger("uvicorn.access").addFilter(_NoHealthChecks())


class _NoAddresses(logging.Filter):
    """Uvicorn logs every WebSocket opened or refused with the person's address and the whole URL, its ticket too, and
    --no-access-log does not stop it. The line stays, without them: that a jam connected is worth knowing, who did is not."""
    def filter(self, record: logging.LogRecord) -> bool:
        if '"WebSocket ' in str(record.msg) and isinstance(record.args, tuple) and len(record.args) >= 2:
            _, path, *rest = record.args
            record.args = ("-", str(path).split("?", 1)[0], *rest)
        return True


logging.getLogger("uvicorn.error").addFilter(_NoAddresses())
logger = logging.getLogger(__name__)
logger.setLevel(logging.INFO)

SOURCES = {"jiosaavn" : jiosaavn, "ytmusic" : ytmusic, "youtube" : youtube}
# Sources whose audio links the apps look up on the user's own device: a YouTube link only plays for the address that
# asked for it, so a hosted server's link would be useless to the listener and its lookups would only get the server's
# address blocked. Only a server running on the user's own machine (loopback) still answers them.
DEVICE_LOOKUP_SOURCES = {"ytmusic", "youtube"}
# fail at startup, not at the first request, if this table and SourceName ever drift apart
assert set(SOURCES) == set(get_args(SourceName)), f"SOURCES {set(SOURCES)} != SourceName {get_args(SourceName)}"


# ---------- signed in, and the playlist errors (AUTH-3) ----------
# `user: Signed` on a route = only for a signed-in request (else 401), and here is the user. Every route needs it but
# /health, /auth/signup and /auth/signin.
Signed = Annotated[User, Depends(auth.current_user)]


def per_account(action: str):
    """`user: Annotated[User, Depends(per_account("search"))]`: signed in, and within that account's limit (429)."""
    async def check(request: Request, user: Signed) -> User:
        request.app.state.limits.check(action, str(user.id))
        return user
    return check

def remember_served(request: Request, songs: list[Song]) -> None:
    """Record the listings of songs this server is about to return: library.trusted_listings stores only these."""
    request.app.state.served.remember(listing for song in songs for listing in song.listings)


async def with_stored_copies(request: Request, songs: list[Song]) -> None:
    """remember_served for a page's songs, each first given the copies stored of it (library.add_stored_copies)."""
    async with request.app.state.pool.connection() as conn:
        await library.add_stored_copies(conn, songs)
    remember_served(request, songs)


# the playlist errors, answered the same way everywhere: no try/except per route
@app.exception_handler(library.NoSuchPlaylist)
async def _no_such_playlist(request: Request, e: library.NoSuchPlaylist) -> JSONResponse:
    return JSONResponse(status_code=404, content={"detail": "Playlist not found"})

@app.exception_handler(library.NotAllowed)
async def _not_allowed(request: Request, e: library.NotAllowed) -> JSONResponse:
    return JSONResponse(status_code=403, content={"detail": "Your role on this playlist does not allow that"})

@app.exception_handler(library.NoSuchUser)
async def _no_such_user(request: Request, e: library.NoSuchUser) -> JSONResponse:
    return JSONResponse(status_code=404, content={"detail": "No account with that username"})

@app.exception_handler(library.UnknownListing)
async def _unknown_listing(request: Request, e: library.UnknownListing) -> JSONResponse:
    return JSONResponse(status_code=422, content={"detail": "Unknown listing; search for it again"})

@app.exception_handler(library.IsAlbum)
async def _is_album(request: Request, e: library.IsAlbum) -> JSONResponse:
    return JSONResponse(status_code=400, content={"detail": "This is a pinned album; delete it to unpin"})


# the friends errors, answered the same way everywhere
@app.exception_handler(friends.NoSuchUser)
async def _friends_no_such_user(request: Request, e: friends.NoSuchUser) -> JSONResponse:
    return JSONResponse(status_code=404, content={"detail": "No account with that username"})

@app.exception_handler(friends.AlreadyFriends)
async def _already_friends(request: Request, e: friends.AlreadyFriends) -> JSONResponse:
    return JSONResponse(status_code=409, content={"detail": "Already friends"})

@app.exception_handler(friends.RequestPending)
async def _request_pending(request: Request, e: friends.RequestPending) -> JSONResponse:
    return JSONResponse(status_code=409, content={"detail": "Request already pending"})

@app.exception_handler(friends.NoRequest)
async def _no_request(request: Request, e: friends.NoRequest) -> JSONResponse:
    return JSONResponse(status_code=404, content={"detail": "No pending request from that user"})

@app.exception_handler(friends.NotFriends)
async def _not_friends(request: Request, e: friends.NotFriends) -> JSONResponse:
    return JSONResponse(status_code=404, content={"detail": "Not friends with that user"})


@app.get("/health")
async def health(request: Request):
    """Answer 200 while the database answers, else 503, so a host's health check restarts a server cut off from it."""
    try:
        async with request.app.state.pool.connection() as conn:
            await conn.execute("SELECT 1")
    except Exception:
        raise HTTPException(status_code=503, detail="Database unavailable")
    return {"status": "ok"}


search_answers = cache.SearchCache()          # what the sources answered lately; emptied when the server starts


async def search_one(name: SourceName, source, q: str, *, songs: bool = True, albums: bool = True,
                     artists: bool = True
                     ) -> tuple[list[Listing], list[AlbumRef], list[ArtistRef], SearchSourceInfo]:
    """Run one source's searches (whichever kinds the filter asked for) at once: time them, count the
    results, and never raise.

    Any failure (timeout, a changed reply shape, bad data) becomes an error message in its
    SearchSourceInfo, so one broken source cannot take down the other. A source without albums
    (plain YouTube has none) simply has no search_albums and is never asked for one.
    """
    start = time.perf_counter()
    found: dict[str, list] = {"songs" : [], "albums" : [], "artists" : []}
    errors: dict[str, str] = {}

    async def run(kind: str, fn) -> None:
        try:
            found[kind] = await search_answers((name, kind, q.strip().casefold()), lambda: fn(q))
        except Exception as e:
            logger.warning("%s %s search failed (query of %d characters): %s", name, kind, len(q), type(e).__name__)
            errors[kind] = type(e).__name__

    jobs = []
    if songs:
        jobs.append(("songs", source.search))
    if albums and (album_search := getattr(source, "search_albums", None)) is not None:
        jobs.append(("albums", album_search))
    if artists and (artist_search := getattr(source, "search_artists", None)) is not None:
        jobs.append(("artists", artist_search))
    await asyncio.gather(*(run(kind, fn) for kind, fn in jobs))
    ms = round((time.perf_counter() - start) * 1000)
    error = next(iter(errors.values()), None)
    # the apps name an unhealthy source above the results: only when what was asked first is missing, its songs (or,
    # filtered to albums or artists, those). JioSaavn's artist search alone timing out named all of it "unavailable"
    # above its songs (14 Oct)
    main_kind = jobs[0][0] if jobs else None
    info = SearchSourceInfo(source = name, healthy = main_kind not in errors, num_results = len(found["songs"]),
                            ms = ms, num_albums = len(found["albums"]),
                            num_artists = len(found["artists"]), error = error)
    return found["songs"], found["albums"], found["artists"], info


# ---------- a shared playlist's link (8 Oct) ----------
# What people share is this web address: chat apps make it clickable, and the page hands over to the app's own link
# (nononsense://playlist/<id>, which the app registers). Open (no sign-in): it names no playlist and shows nothing of
# one, so it reveals nothing; the app then opens it only for someone allowed to see it (public, or shared with them).
PLAYLIST_LINK_PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Open in NoNonsense</title>
<style>
  :root { color-scheme: light dark; --fg: #1d1d1f; --muted: #6e6e73; --bg: #f5f5f7; --accent: #0a84ff }
  @media (prefers-color-scheme: dark) { :root { --fg: #f5f5f7; --muted: #a1a1a6; --bg: #1c1c1e } }
  body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: var(--bg); color: var(--fg);
         font: 16px/1.5 -apple-system, "Segoe UI", system-ui, sans-serif; padding: 0 16px }
  main { text-align: center; max-width: 360px }
  a.open { display: inline-block; margin: 16px 0; padding: 10px 22px; border-radius: 999px; background: var(--accent);
           color: white; text-decoration: none; font-weight: 600 }
  p { color: var(--muted) }
</style></head>
<body><main>
  <h1>A playlist on NoNonsense</h1>
  <a class="open" href="nononsense://playlist/{id}">Open in NoNonsense</a>
  <p>Nothing opened? The app is at <a href="https://github.com/ego004/NoNonsenseMusic">github.com/ego004/NoNonsenseMusic</a>.</p>
</main>
<script>location.href = "nononsense://playlist/{id}"</script>
</body></html>"""

@app.get("/p/{playlist_id}", response_class=HTMLResponse)
async def playlist_link(playlist_id: UUID) -> HTMLResponse:
    # a UUID only (FastAPI checks it): nothing typed into the address reaches the page
    return HTMLResponse(PLAYLIST_LINK_PAGE.replace("{id}", str(playlist_id)))


@app.get("/search")
async def search(q: str, request: Request, user: Annotated[User, Depends(per_account("search"))],
                 youtube: bool = False,
                 filter: Literal["all", "songs", "albums", "artists"] = "all") -> SearchResponse:
    """Songs, albums and artists from every source at once — or only what `filter` asks for.

    youtube: also search plain YouTube (MUS-13). Off by default, so a normal search never asks it;
    when on, its videos rank below every music-source song (merge_youtube) and its channels join
    the artists. albums come from the music sources only: plain YouTube has no albums.

    The songs of your own library that match come first, marked in_library (#26): each song once, a source's copy of
    one of them joining its row (library_first).
    """
    songs, albums, artists, sources, mix = await ranked_search(q, youtube, filter)
    async with request.app.state.pool.connection() as conn:
        mine = await library.matching_songs(conn, user.id, q, songs) if filter in ("all", "songs") else []
        # a song already stored keeps the cover it has in the library (one indexed query)
        covers = await library.stored_covers(conn, [l for song in songs for l in song.listings])
    for song in songs:
        song.image = next((covers[(l.source, l.id)] for l in song.listings if (l.source, l.id) in covers), song.image)
    songs = library_first(songs, mine, q)
    remember_served(request, songs)
    return SearchResponse(query = q, sources = sources, songs = songs, albums = albums, artists = artists, mix = mix)


async def top_result(q: str) -> Listing | ArtistRef | None:
    """YouTube Music's top result for a search (ytmusic.top_result), or None: it never fails a search."""
    try:
        return await search_answers(("ytmusic", "top", q.strip().casefold()), lambda: ytmusic.top_result(q))
    except Exception as e:
        logger.warning("ytmusic top result failed (query of %d characters): %s", len(q), type(e).__name__)
        return None


async def ranked_search(q: str, youtube: bool = False, filter: str = "all"
                        ) -> tuple[list[Song], list, list, list[SearchSourceInfo], bool]:
    """A search's songs, albums and artists, ranked, how each source answered, and whether the words may describe a mood:
    /search without the library."""
    active = dict(SOURCES)
    if not youtube:
        active.pop("youtube", None)
    want = {"songs" : filter in ("all", "songs"),
            "albums" : filter in ("all", "albums"),
            "artists" : filter in ("all", "artists")}
    # every source runs at the same time, YouTube Music's top result too (asyncio.sleep(0): None, for a search without
    # songs or albums); each one's failures stay inside its own call
    top, *results = await asyncio.gather(top_result(q) if want["songs"] or want["albums"] else asyncio.sleep(0),
                                         *(search_one(name, source, q, **want) for name, source in active.items()))
    songs_by_source, videos = [], []
    albums_by_source, artists_by_source = [], []
    sources = []
    for song_listings, album_refs, artist_refs, info in results:
        sources.append(info)
        if info.source == "youtube":
            videos = song_listings
            artists_by_source.append(artist_refs)      # kept last: the channels are the least preferred copy
        else:
            songs_by_source.append(song_listings)
            albums_by_source.append(album_refs)
            artists_by_source.append(artist_refs)
    artist = top.name if isinstance(top, ArtistRef) else None
    first = top if isinstance(top, Listing) and want["songs"] else None
    songs = rank_songs(songs_by_source, plays = True, top = first)
    # nothing from the music sources has most of what was typed: plain YouTube too, where uploads like a fan's remix
    # live ("who cares if you exist eisu remix": only YouTube had it, 13 Oct). A search the music sources answer well
    # never waits for it
    if not videos and want["songs"] and "youtube" not in active and max((coverage(q, s, typing=True) for s in songs), default=0) < 0.8:
        song_listings, _, _, info = await search_one("youtube", SOURCES["youtube"], q, albums=False, artists=False)
        sources.append(info)
        videos = song_listings
    if videos:
        songs = merge_youtube(songs, videos)
    return (by_relevance(songs, q, artist = artist), albums_by_name(rank_albums(albums_by_source), q, artist),
            artists_by_name(rank_artists(artists_by_source), artist or q), sources,
            not artist and not (first and coverage(q, to_song([first])) == 1))

@app.post("/copies")
async def other_copies(body: CopiesRequest, request: Request, user: Annotated[User, Depends(per_account("copies"))]) -> ListingsResponse:
    """Copies of a song besides the ones given, asked when none of those plays: the same recording found by searching every
    source for it, a song before a video. [] when there is none. An upload on YouTube counts only at the song's own length: a
    remix is not the song, and playing it is worse than saying the song will not play.

    With `jiosaavn`, the ids the app found by searching JioSaavn from where it is: the ones that are the song, which a
    stored song keeps. JioSaavn shows each country its own songs (one that found 1 of 40 from abroad found 20 of
    the same 40 from inside the country they are sold in) and gives any of them by id."""
    given, asked = {(l.source, l.id) for l in body.listings}, body.listings[0]
    if body.jiosaavn:                 # the app has searched, where it is: only what it found is looked at, and kept
        try:
            found = await jiosaavn.get_songs(body.jiosaavn)
        except SourceUnavailable:
            return ListingsResponse(listings=[])
        copies = [l for l in found if (l.source, l.id) not in given and any(same_recording(mine, l) for mine in body.listings)]
        copies.sort(key=lambda l: (abs(l.duration - asked.duration), -(l.popularity or 0), l.id))
        remember_served(request, [to_song([l]) for l in copies])
        async with request.app.state.pool.connection() as conn:
            await library.add_copies(conn, body.listings, copies)
        return ListingsResponse(listings=copies)
    query = f"{core_title(asked.title) or asked.title} {(asked.artists or [''])[0]}".strip()
    found = await asyncio.gather(*(search_one(name, source, query, albums=False, artists=False) for name, source in SOURCES.items()))
    copies = [l for source_listings, *_ in found for l in source_listings if (l.source, l.id) not in given
              and any(same_recording(mine, l) or l.source == "youtube" and abs(mine.duration - l.duration) <= DURATION_TOLERANCE
                      and same_video(to_song([mine]), to_song([l])) for mine in body.listings)]
    order = ("ytmusic", "jiosaavn", "youtube")
    copies = sorted(copies, key=lambda l: (l.kind in VIDEO_KINDS, abs(l.duration - asked.duration), order.index(l.source)))[:6]
    remember_served(request, [to_song([l]) for l in copies])
    return ListingsResponse(listings=copies)


# ---------- Spotify import ----------
# The app reads Spotify's file on the device and sends only titles, artists and lengths; the server searches each one
# in the background (services/spotify_import.py) and the app asks how far it has got.

async def songs_for_import(q: str) -> list[Song]:
    """The music sources' songs for one query, ranked as search ranks them (no plain YouTube: no stray uploads)."""
    results = await asyncio.gather(*(search_one(name, source, q, albums=False, artists=False)
                                     for name, source in SOURCES.items() if name != "youtube"))
    return rank_songs([song_listings for song_listings, _, _, _ in results])


YOUTUBE_FOR_IMPORT = spotify_import.YouTube(track=ytmusic.import_track, playlist=ytmusic.import_playlist)


@app.post("/import", status_code=202)
@app.post("/import/spotify", status_code=202)          # the path 0.2.0 and 0.2.1 apps call
async def import_library(body: SpotifyImportRequest, request: Request,
                         user: Annotated[User, Depends(per_account("import"))]) -> SpotifyImportStatus:
    """Start an import: 202 at once, with the job to ask about. 409 while this account has one running; 404/403 for a
    playlist to import into that you cannot see or edit."""
    hub = request.app.state.imports
    if hub.running_for(user.id):
        raise HTTPException(status_code=409, detail="An import is already running")
    async with request.app.state.pool.connection() as conn:
        for group in body.groups:
            if group.playlist_id is not None:
                try:
                    await library._require(conn, user.id, group.playlist_id, "editor")
                except library.NoSuchPlaylist:
                    raise HTTPException(status_code=404, detail="No such playlist")
                except library.NotAllowed:
                    raise HTTPException(status_code=403, detail="Only the owner and editors can add to this playlist")
    return hub.start(request.app.state.pool, songs_for_import, YOUTUBE_FOR_IMPORT, user.id, body.groups).status()


@app.get("/import/{job_id}")
@app.get("/import/spotify/{job_id}")
async def import_spotify_status(job_id: UUID, request: Request, user: Signed) -> SpotifyImportStatus:
    job = request.app.state.imports.jobs.get(job_id)
    if job is None or job.user_id != user.id:          # someone else's job is as unknown as none
        raise HTTPException(status_code=404, detail="No such import")
    return job.status()


# ---------- one album, one artist (MUS-20) ----------
# Read-only pages: tracks come back as ordinary songs (score 0, one listing each) in the source's
# own order, so the app plays them exactly like search results. Nothing is written to the database.

@app.get("/album/{source}/{source_id}")
async def album_detail(request: Request, user: Annotated[User, Depends(per_account("album"))],
                       source: SourceName, source_id: str) -> AlbumDetail:
    """One album's tracks, in track order.

    Plain YouTube has no album entity at all (measured 10 Oct), so its module has no get_album
    and this answers "This source has no albums" (404) rather than asking it.
    """
    get = getattr(SOURCES[source], "get_album", None)
    if get is None:
        raise HTTPException(status_code=404, detail="This source has no albums")
    try:
        album = await get(source_id)
    except SourceUnavailable as e:      # also SourceBlocked: still 502, same as /play
        logger.warning("%s unavailable while opening album %r: %s", source, source_id, e)
        raise HTTPException(status_code=502, detail=f"{source} is unavailable right now")
    if album is None:
        raise HTTPException(status_code=404, detail="Album not found")
    await with_stored_copies(request, album.songs)
    return album


@app.get("/artist/{source}/{source_id}")
async def artist_detail(request: Request, user: Annotated[User, Depends(per_account("artist"))],
                        source: SourceName, source_id: str) -> ArtistDetail:
    """One artist's info, top songs and albums — every source has artist pages (a channel counts)."""
    try:
        artist = await SOURCES[source].get_artist(source_id)
    except SourceUnavailable as e:
        logger.warning("%s unavailable while opening artist %r: %s", source, source_id, e)
        raise HTTPException(status_code=502, detail=f"{source} is unavailable right now")
    if artist is None:
        raise HTTPException(status_code=404, detail="Artist not found")
    await with_stored_copies(request, artist.songs)
    return artist


@app.post("/albums/pin", status_code = 201)
async def pin_album(body: PinAlbumRequest, request: Request,
                    user: Annotated[User, Depends(per_account("album"))]) -> PlaylistMetadata:
    """Copy a source's album into your playlists as a pinned album: its tracks, in order, stored now.

    Same fetch as GET /album (404 no albums / unknown, 502 source down), then one transaction that writes the
    row and every item, so a pin is never half there. Pinning the same album twice is 409.
    """
    get = getattr(SOURCES[body.source], "get_album", None)
    if get is None:
        raise HTTPException(status_code=404, detail="This source has no albums")
    try:
        album = await get(body.source_id)
    except SourceUnavailable as e:
        logger.warning("%s unavailable while pinning album %r: %s", body.source, body.source_id, e)
        raise HTTPException(status_code=502, detail=f"{body.source} is unavailable right now")
    if album is None or not album.songs:
        raise HTTPException(status_code=404, detail="Album not found")
    async with request.app.state.pool.connection() as conn:
        async with conn.transaction():
            try:
                playlist_id = await library.pin_album(conn, user.id, body.source, body.source_id,
                                                      album.title, album.songs)
            except errors.UniqueViolation:      # the (user_id, source, source_id) pin index
                raise HTTPException(status_code=409, detail="You already pinned this album")
        return await library.get_playlist_metadata(conn, user.id, playlist_id)


@app.get("/play/{source}/{source_id}")
async def play(request: Request, user: Annotated[User, Depends(per_account("play"))], source: SourceName,
               source_id: str, serve_fresh: bool = False) -> RedirectResponse:
    # source is checked by FastAPI against SourceName: an unknown source gets a 422 before we run
    if source in DEVICE_LOOKUP_SOURCES and not ratelimit.is_local(request):
        raise HTTPException(status_code=409, detail="This song's link is looked up by your device")
    if serve_fresh:
        # a fresh lookup always asks the source, so it has a tighter limit than a play that the cache may answer
        request.app.state.limits.check("play_fresh", str(user.id))
        # the app asks for this only when the cached URL failed to play: this log is the failure count
        logger.info("serve_fresh for %s %r", source, source_id)
    try:
        song_url = await request.app.state.url_cache(source, source_id, serve_fresh)
    except SongNotFound:
        logger.warning("%s has no playable song %r", source, source_id)
        raise HTTPException(status_code=404, detail="Song not found")
    except SourceUnavailable as e:
        logger.warning("%s unavailable while resolving %r: %s", source, source_id, e)
        raise HTTPException(status_code=502, detail=f"{source} is unavailable right now")
    # redirect, not proxy: the browser fetches the audio straight from the CDN, so it never passes
    # through this server. Fine while browser and server share an IP (YouTube URLs are tied to it).
    return RedirectResponse(song_url)

# ---------- prefetch ----------

@app.post("/prefetch", status_code = 202)
async def prefetch_urls(body: PrefetchRequest, request: Request, user: Annotated[User, Depends(per_account("prefetch"))]) -> Response:
    """The listings coming next, in order: looked up in the background so they start at once when played.
    Answers 202 straight away; a newer list replaces what is still waiting. async def: it runs on the event loop,
    where the queue lives (asyncio.Queue is not thread-safe, and a plain def would run on another thread)."""
    listings = body.listings
    if not ratelimit.is_local(request):
        listings = [l for l in listings if l.source not in DEVICE_LOOKUP_SOURCES]    # the device looks these up itself
    request.app.state.url_cache.prefetch(user.id, listings)         # replaces YOUR waiting list only
    return Response(status_code = 202)


# ---------- radio (MUS-3) ----------

async def station_video(seed: PrefetchListing, copies: list[dict]) -> str | None:
    """A video of the seed song, to start YouTube Music's station from: the seed itself when it is a video (YouTube and
    YouTube Music share ids), else a stored copy's, else a YouTube Music result with the song's title and artist. A
    song not stored yet (the app asks before the song's first "play" is recorded) is looked up on JioSaavn by its id.
    None when no video is the same song. Titles are compared without labels like (From "Film"), which often only one
    source writes. Compared whole, 36 of 82 JioSaavn songs found no video, 21 of them turned down for that label alone,
    and got JioSaavn's station, a new random draw on every call; now 13 do, mostly covers YouTube Music lacks (17 Oct)."""
    if seed.source != "jiosaavn":
        return seed.source_id
    own = next((c["source_id"] for c in copies if c["source"] in ("youtube", "ytmusic")), None)
    if own is not None:
        return own
    try:
        if copies:
            title, artists = copies[0]["title"], copies[0]["artists"] or []
        else:
            song = await jiosaavn.get_song(seed.source_id)
            title, artists = song.title, song.artists or []
        found = await ytmusic.search(f"{title} {(artists or [''])[0]}")
    except (SongNotFound, SourceUnavailable):
        return None
    core = spotify_import.core_title(title)
    return next((l.id for l in found if spotify_import.core_title(l.title) == core and artists_match(l.artists, artists)), None)




@app.post("/radio")
async def radio(body: RadioRequest, request: Request,
                user: Annotated[User, Depends(per_account("radio"))]) -> RadioResponse:
    """More songs to keep playing (MUS-3, services/autoplay.py): songs the person knows and keeps, by turns with new ones by
    the artist they put on, the other artists of what they are playing, their circle, and the song's station.

    The seed is the last song of the queue. When autoplay gave it in this sitting, the songs start from the one the person
    chose instead (taste.thread), so a long sitting stays where it was put. `exclude` is the queue: the artists of the songs
    in it that they kept share the turns, so a playlist goes on as itself and not as its last song.
    For the host of a jam the room decides: what people put on, the latest first, and what everyone in it likes (docs/jam.md),
    less those who hide what they listen to.
    YouTube Music's station is read from a video of the song (station_video); JioSaavn's own only for a song with none.

    Dropped: the seed, the exclude list, a jam's played songs, and what was heard in the last half hour.
    200 with fewer songs (possibly none: the app stops asking) is a normal answer; 502 only when nothing could be read.
    """
    asked, jams = f"{body.seed.source}:{body.seed.source_id}", request.app.state.jams
    queue = [f"{ref.source}:{ref.source_id}" for ref in body.exclude]
    room = jams.hosting(user.id, {asked, *queue})
    chosen = jams.chosen(room) if room else []
    async with request.app.state.pool.connection() as conn:
        if chosen:
            seed = PrefetchListing(source=chosen[0].listing.source, source_id=chosen[0].listing.id)
            others, lost = [(jam.artist_id(entry), *entry.listing.artists[:1]) for entry in chosen], False
            queue += [f"{e.listing.source}:{e.listing.id}" for e in [*room.played, *room.queue]]
        else:
            thread = await taste.thread(conn, user.id, asked, queue)
            seed = PrefetchListing(source=thread[0], source_id=thread[1]) if thread else body.seed
            sitting = await sittings.current(conn, user.id)
            others = [(None, name) for name in await sittings.artists_kept(conn, sitting, [asked, *queue])]
            lost = max(body.left, sittings.left_in_a_row(sitting)) >= autoplay.LOST
        everyone = [user.id, *(member for member in room.members if member != user.id)] if room else [user.id]
        # a song that comes up in a jam because someone knows it tells the others: only people who share what they listen to
        people = (await profile.sharing(conn, everyone) if len(everyone) > 1 else everyone)[:autoplay.PEOPLE]
        copies = await library.copies_of(conn, seed.source, seed.source_id)
        last = copies if seed == body.seed else await library.copies_of(conn, body.seed.source, body.seed.source_id)
        heard = [await library.heard_songs(conn, person) for person in people]
        known = autoplay.Known(heard[0] if heard else [], await taste.given_lately(conn, user.id), heard[1:])
        taken = autoplay.together([await taste.artists(conn, person) for person in people])
        their_ids = {artist_key(name): id for person in everyone[:autoplay.PEOPLE] for name, id in (await taste.artist_ids(conn, person)).items()}
    video = await station_video(seed, copies)
    source, seed_id = ("ytmusic", video) if video else (seed.source, seed.source_id)
    exclude = {tuple(key.split(":", 1)) for key in [asked, *queue]} | {(seed.source, seed.source_id), (source, seed_id)}
    artist_id = next((c["artist_ids"][0] for c in copies if c["source"] == "ytmusic" and c["artist_ids"]), None)
    ids = [id or their_ids.get(artist_key(*name)) for id, *name in others if id or name]
    also = [id for id in dict.fromkeys(ids) if id and id != artist_id][:autoplay.ALSO]
    read = await world.read_world(SOURCES[source].radio, source, seed_id, artist_id, taken, also)
    if read is None:
        raise HTTPException(status_code=502, detail=f"{source} is unavailable right now")
    # a video's id is the same on YouTube and YouTube Music: a song played as either is excluded
    allowed = lambda songs: [l for l in songs if (l.source, l.id) not in exclude and ("youtube", l.id) not in exclude]
    names = [read.artist] if read.artist else copies[0]["artists"] if copies else []
    picked = autoplay.pick(allowed(read.songs), [allowed(songs) for songs in read.circle], allowed(read.station), known,
                           min(body.limit, autoplay.AT_ONCE), seed_artist = (names or [None])[0],
                           playing = last[0]["artists"][0] if last and last[0]["artists"] else None,
                           also = [allowed(songs) for songs in read.also], taken = taken, lost = lost)
    songs = [to_song([listing]) for _, listing in picked]
    await with_stored_copies(request, songs)
    await note_served(request, user, songs, [kind for kind, _ in picked], f"{seed.source}:{seed.source_id}")
    if room:
        jams.offered(user.id, room, [f"{l.source}:{l.id}" for song in songs for l in song.listings])
    return RadioResponse(songs = songs)


async def note_served(request: Request, user: User, songs: list[Song], kinds: list[str], thread: str) -> None:
    """Keep what autoplay gave and where each song came from, to judge it by (taste.outcomes). Never fails autoplay."""
    try:
        async with request.app.state.pool.connection() as conn:
            await taste.record_served(conn, user.id, [(kind, [f"{l.source}:{l.id}" for l in song.listings])
                                                      for kind, song in zip(kinds, songs)], thread)
    except Exception as e:
        logger.warning("autoplay: could not record what was given: %s", e)


# ---------- Home and Search: what the server knows of the person (services/home.py) ----------

@app.get("/home")
async def home_shelves(request: Request, user: Annotated[User, Depends(per_account("home"))]) -> HomeShelves:
    async with request.app.state.pool.connection() as conn:
        return await home.shelves(conn, user.id)


@app.get("/start")
async def start_song(request: Request, user: Annotated[User, Depends(per_account("home"))]) -> LibrarySong:
    """One song to press play on; the app plays it and autoplay goes on from it. 404 until there is one they love."""
    async with request.app.state.pool.connection() as conn:
        song = await home.start(conn, user.id)
    if song is None:
        raise HTTPException(status_code=404, detail="Nothing to start with yet")
    return song


@app.get("/discover")
async def discover_songs(request: Request, user: Annotated[User, Depends(per_account("mood"))]) -> list[Song]:
    """Songs by artists new to them, the same all day."""
    songs = [to_song([listing]) for listing in await home.discover(request.app.state.pool, user.id)]
    remember_served(request, songs)
    return songs


@app.post("/searched")
async def add_searched(body: ListingsRequest, request: Request, user: Annotated[User, Depends(per_account("searched"))]) -> SongRef:
    """A song found by searching: played, liked or queued from the results."""
    async with request.app.state.pool.connection() as conn:
        listings = await library.trusted_listings(conn, request.app.state.served, body.listings)
        song_id = await library.resolve_song(conn, listings)
        await home.add_searched(conn, user.id, song_id)
    return SongRef(song_id = song_id)


@app.get("/searched")
async def get_searched(request: Request, user: Annotated[User, Depends(per_account("home"))],
                       limit: Annotated[int, Query(ge=1, le=200)] = 50) -> list[LibrarySong]:
    async with request.app.state.pool.connection() as conn:
        return await home.searched_songs(conn, user.id, limit)


@app.delete("/searched", status_code = 204)
@app.delete("/searched/{song_id}", status_code = 204)
async def forget_searched(request: Request, user: Annotated[User, Depends(per_account("searched"))], song_id: UUID | None = None) -> Response:
    async with request.app.state.pool.connection() as conn:
        await home.forget_searched(conn, user.id, song_id)
    return Response(status_code = 204)


@app.get("/mood")
async def songs_for_a_mood(words: Annotated[str, Query(min_length=1, max_length=120)], request: Request,
                           user: Annotated[User, Depends(per_account("mood"))]) -> list[Song]:
    """Songs for a mood, or for any words about one (services/moods.py)."""
    try:
        songs = await moods.songs_for(words)
    except SourceUnavailable as e:
        logger.warning("moods: %s", e)
        raise HTTPException(status_code=502, detail="Playlists are unavailable right now")
    async with request.app.state.pool.connection() as conn:
        known, taken = autoplay.Known(await library.heard_songs(conn, user.id), set()), await taste.artists(conn, user.id)
    songs = [to_song([listing]) for listing in moods.choose(songs, known, taken, 40)]
    await with_stored_copies(request, songs)
    return songs


@app.post("/translate")
async def translate_lyrics(body: TranslateRequest, user: Annotated[User, Depends(per_account("translate"))]) -> TranslateResponse:
    try:
        lines, same = await translate.translate(body.title, body.artists, body.lines, body.target)
    except SourceUnavailable as e:
        logger.warning("translate: %s", e)
        raise HTTPException(status_code=502, detail="Google Translate is unavailable right now")
    return TranslateResponse(lines=lines, same=same)


# ---------- library ----------

@app.post("/liked")
async def like_song(body: ListingsRequest, request: Request, user: Signed) -> SongRef:
    """Like a song. The app sends the song's listings; the server finds or creates the stored song."""
    async with request.app.state.pool.connection() as conn:
        listings = await library.trusted_listings(conn, request.app.state.served, body.listings)
        song_id = await library.resolve_song(conn, listings)
        await library.like(conn, user.id, song_id)
    readings.confirm_later(request.app.state.pool, listings)
    releases.learn_later(request.app.state.pool, song_id)   # its canonical release's cover
    return SongRef(song_id = song_id)


@app.delete("/liked/{song_id}", status_code = 204)
async def unlike_song(song_id: UUID, request: Request, user: Signed) -> Response:
    async with request.app.state.pool.connection() as conn:
        if not await library.unlike(conn, user.id, song_id):
            raise HTTPException(status_code = 404, detail = "Song is not liked")
    return Response(status_code = 204)


@app.get("/liked")
async def get_liked(request: Request, user: Signed) -> list[LibrarySong]:
    async with request.app.state.pool.connection() as conn:
        return await library.liked_songs(conn, user.id)


@app.get("/recent")
async def get_recent(request: Request, user: Signed, limit: Annotated[int, Query(ge=1, le=200)] = 50) -> list[LibrarySong]:
    async with request.app.state.pool.connection() as conn:
        return await library.recent_songs(conn, user.id, limit)


@app.post("/events")
async def add_event(body: EventRequest, request: Request, user: Signed) -> SongRef:
    """Record a play, a skip (and at which second), or a finish."""
    async with request.app.state.pool.connection() as conn:
        listings = await library.trusted_listings(conn, request.app.state.served, body.listings)
        song_id = await library.resolve_song(conn, listings)
        await library.record_event(conn, user.id, song_id, body.type, body.position)
    readings.confirm_later(request.app.state.pool, listings)
    releases.learn_later(request.app.state.pool, song_id)   # its canonical release's cover
    return SongRef(song_id = song_id)

#----- playlists -----
# who may do what is decided in library (_require): NoSuchPlaylist -> 404, NotAllowed -> 403, by the handlers above

@app.post("/playlists", status_code = 201)
async def create_playlist(body: PlaylistRequest, request: Request,
                          user: Annotated[User, Depends(per_account("playlist_create"))]) -> PlaylistMetadata:
    async with request.app.state.pool.connection() as conn:
        try:
            playlist_id = await library.create_playlist(conn, user.id, body.name)
        except errors.UniqueViolation:
            raise HTTPException(status_code = 409, detail = "You already have a playlist with this name")
    return PlaylistMetadata(id = playlist_id, name = body.name, duration = 0, song_count = 0)

@app.get("/playlists")
async def get_playlists(request: Request, user: Signed) -> PlaylistsResponse:
    """Yours, then those shared with you, each with your role."""
    async with request.app.state.pool.connection() as conn:
        return PlaylistsResponse(playlists = await library.get_playlists(conn, user.id))

@app.post("/playlists/{playlist_id}/items", status_code = 201)
async def add_to_playlist(playlist_id: UUID, body: ListingsRequest, request: Request, user: Signed) -> PlaylistItemRef:
    async with request.app.state.pool.connection() as conn:
        # one transaction: a refused add (404, 403) also undoes the song resolve_song just stored
        async with conn.transaction():
            listings = await library.trusted_listings(conn, request.app.state.served, body.listings)
            song_id = await library.resolve_song(conn, listings)
            item_id = await library.add_to_playlist(conn, user.id, playlist_id, song_id)
    readings.confirm_later(request.app.state.pool, listings)
    releases.learn_later(request.app.state.pool, song_id)   # its canonical release's cover
    return PlaylistItemRef(item_id = item_id, song_id = song_id)

@app.post("/playlists/containing")
async def playlists_containing(body: ListingsRequest, request: Request, user: Signed) -> list[PlaylistRows]:
    """Which of the playlists you can add to have this song. The app sends the song's listings."""
    async with request.app.state.pool.connection() as conn:
        return await library.playlists_containing(conn, user.id, body.listings)


@app.get("/playlists/{playlist_id}")
async def get_playlist_items(playlist_id: UUID, request: Request, user: Signed) -> PlaylistItems:
    async with request.app.state.pool.connection() as conn:
        metadata = await library.get_playlist_metadata(conn, user.id, playlist_id)
        items_list = await library.get_playlist_items(conn, user.id, playlist_id)
    return PlaylistItems(**metadata.model_dump(), items = items_list)

@app.patch("/playlists/{playlist_id}")
async def update_playlist(playlist_id: UUID, body: PlaylistUpdate, request: Request, user: Signed) -> PlaylistMetadata:
    """Rename, make public or private, or both: the owner only."""
    async with request.app.state.pool.connection() as conn:
        try:
            if body.name is not None:
                await library.rename_playlist(conn, user.id, playlist_id, body.name)
        except errors.UniqueViolation:
            raise HTTPException(status_code = 409, detail = "You already have a playlist with this name")
        if body.public is not None:
            await library.set_public(conn, user.id, playlist_id, body.public)
        return await library.get_playlist_metadata(conn, user.id, playlist_id)

@app.delete("/playlists/{playlist_id}", status_code = 204)
async def delete_playlist(playlist_id: UUID, request: Request, user: Signed) -> Response:
    async with request.app.state.pool.connection() as conn:
        await library.delete_playlist(conn, user.id, playlist_id)
    return Response(status_code = 204)

@app.delete("/playlists/{playlist_id}/items/{item_id}", status_code = 204)
async def remove_from_playlist(playlist_id: UUID, item_id: UUID, request: Request, user: Signed) -> Response:
    async with request.app.state.pool.connection() as conn:
        if not await library.remove_from_playlist(conn, user.id, playlist_id, item_id):
            raise HTTPException(status_code = 404, detail = "Song not in this playlist")
    return Response(status_code = 204)

@app.post("/playlists/{playlist_id}/items/{item_id}/move", status_code = 204)
async def move_in_playlist(playlist_id: UUID, item_id: UUID, body: MoveRequest, request: Request, user: Signed) -> Response:
    async with request.app.state.pool.connection() as conn:
        try:
            await library.move_item(conn, user.id, playlist_id, item_id, body.top_neighbour_id, body.bottom_neighbour_id)
        except library.NotInList:
            raise HTTPException(status_code = 404, detail = "Song not in this playlist")
        except library.BadMove as e:
            raise HTTPException(status_code = 422, detail = str(e))
    return Response(status_code = 204)

@app.post("/playlists/{playlist_id}/move", status_code = 204)
async def move_playlist(playlist_id: UUID, body: MoveRequest, request: Request, user: Signed) -> Response:
    """Reorders YOUR list; shared playlists keep their owner's order."""
    async with request.app.state.pool.connection() as conn:
        try:
            await library.move_playlist(conn, user.id, playlist_id, body.top_neighbour_id, body.bottom_neighbour_id)
        except library.NotInList:
            raise HTTPException(status_code = 404, detail = "Playlist not found")
        except library.BadMove as e:
            raise HTTPException(status_code = 422, detail = str(e))
    return Response(status_code = 204)

@app.put("/playlists/{playlist_id}/members", status_code = 204)
async def share_playlist(playlist_id: UUID, body: ShareRequest, request: Request,
                         user: Annotated[User, Depends(per_account("share"))]) -> Response:
    """The owner invites someone (or changes their role): viewer or editor. A new membership pushes a
    playlist_invite notification to the invitee over their WebSocket."""
    async with request.app.state.pool.connection() as conn:
        notification = await library.share_playlist(conn, user.id, playlist_id, body.username, body.role)
    if notification is not None:
        await request.app.state.hub.push(notification.user_id, {
            "type": "notification",
            "data": notification.model_dump(mode="json"),
        })
    return Response(status_code = 204)

@app.get("/playlists/{playlist_id}/members")
async def playlist_members(playlist_id: UUID, request: Request, user: Signed) -> list[Member]:
    """Its owner first, then who it is shared with: for the owner and the members (403 for a public viewer)."""
    async with request.app.state.pool.connection() as conn:
        return await library.playlist_members(conn, user.id, playlist_id)

@app.delete("/playlists/{playlist_id}/members/{member_id}", status_code = 204)
async def unshare_playlist(playlist_id: UUID, member_id: UUID, request: Request, user: Signed) -> Response:
    """The owner removes someone; anyone may remove themselves (leave)."""
    async with request.app.state.pool.connection() as conn:
        if not await library.unshare_playlist(conn, user.id, playlist_id, member_id):
            raise HTTPException(status_code = 404, detail = "Not a member of this playlist")
    return Response(status_code = 204)

# ---- lyrics -----

@app.post("/lyrics")
async def get_lyrics(body: LyricsRequest, request: Request, user: Annotated[User, Depends(per_account("lyrics"))]) -> LyricsResponse:
    """Always 200: no lyrics is an empty `lines`, not an error. From the lyrics table when it has them."""
    return await request.app.state.lyrics_cache(body)


@app.post("/genius")
async def get_genius(body: GeniusRequest, request: Request, user: Signed) -> GeniusResponse:
    """Genius notes (experimental; the apps ask only when Settings › Lyrics › Genius notes is on). 200 with no notes
    when Genius has no such song; 502 when Genius cannot be asked (nothing is kept then, so the next ask tries again)."""
    try:
        return await request.app.state.genius_cache(body)
    except genius.GeniusUnavailable as e:
        logger.warning("genius: %s", e)
        raise HTTPException(status_code = 502, detail = "Genius is unavailable right now")


# ---- accounts (AUTH-1): sign up, sign in, who am I, sign out ----

@app.post("/auth/signup", status_code=201)
async def signup(body: SignUpRequest, request: Request) -> Session:
    """A new account, signed in at once: the user and their first session on one connection, so both happen or
    neither does. 409 when the name is taken, whatever its capitals."""
    request.app.state.limits.check_address(request, "signup_address")
    async with request.app.state.pool.connection() as conn:
        try:
            user = await auth.create_user(conn, body.username, body.password)
        except auth.UsernameTaken:
            raise HTTPException(status_code=409, detail="That username is taken")
        token = await auth.create_session_token(conn, user.id, body.device_name)
        codes = await auth.replace_recovery_codes(conn, user.id)    # the way back in: shown this once
    return Session(token=token, user=user, recovery_codes=codes)


@app.post("/auth/recover")
async def recover(body: RecoverRequest, request: Request) -> Session:
    """A forgotten password: a recovery code (used up), a new password, every other device signed out, and this one
    signed in. One answer for an unknown name and a wrong code."""
    request.app.state.limits.check_address(request, "recover_address")
    request.app.state.limits.check_address_and_username(request, "recover_identity", body.username)
    async with request.app.state.pool.connection() as conn:
        try:
            user = await auth.recover(conn, body.username, body.code, body.new_password)
        except auth.WrongRecovery:
            raise HTTPException(status_code=401, detail="Wrong username or recovery code")
        token = await auth.create_session_token(conn, user.id, body.device_name)
    # Recovery removes every stored session. Live channels have no request left to authenticate,
    # so close them too and invalidate their short-lived tickets.
    await request.app.state.hub.close_user(user.id, reason="password reset")
    await request.app.state.jams.close_user(user.id, reason="password reset")
    return Session(token=token, user=user)


@app.get("/auth/recovery-codes")
async def recovery_codes_left(request: Request, user: Signed) -> RecoveryCodesLeft:
    """How many unused codes you have (Settings warns when few are left)."""
    async with request.app.state.pool.connection() as conn:
        return RecoveryCodesLeft(left=await auth.recovery_codes_left(conn, user.id))


@app.post("/auth/recovery-codes")
async def new_recovery_codes(body: PasswordRequest, request: Request,
                             user: Annotated[User, Depends(per_account("recovery_codes"))]) -> RecoveryCodes:
    """A new set of ten, replacing the old: your password again, so a session left open somewhere cannot do it."""
    async with request.app.state.pool.connection() as conn:
        try:
            await auth.check_password(conn, user.username, body.password)
        except auth.WrongCredentials:
            raise HTTPException(status_code=401, detail="Wrong password")
        return RecoveryCodes(codes=await auth.replace_recovery_codes(conn, user.id))


@app.post("/auth/signin")
async def signin(body: SignInRequest, request: Request) -> Session:
    """A new session for this device. One answer for a wrong password and for a name that does not exist."""
    request.app.state.limits.check_address(request, "signin_address")
    request.app.state.limits.check_address_and_username(request, "signin_identity", body.username)
    async with request.app.state.pool.connection() as conn:
        try:
            user = await auth.check_password(conn, body.username, body.password)
        except auth.WrongCredentials:
            raise HTTPException(status_code=401, detail="Wrong username or password")
        token = await auth.create_session_token(conn, user.id, body.device_name)
    return Session(token=token, user=user)


@app.get("/auth/me")
async def me(user: Signed) -> User:
    """Who this token belongs to: the app's "am I still signed in?"."""
    return user


@app.patch("/auth/me/device", status_code=204)
async def rename_device(body: DeviceNameRequest, request: Request, user: Signed,
                        authorization: str | None = Header(default=None)) -> None:
    """Renames THIS device (the session the token belongs to). current_user has already checked the token."""
    token = (authorization or "").partition(" ")[2]
    async with request.app.state.pool.connection() as conn:
        await auth.rename_session(conn, token, body.device_name.strip() or "Unknown Device")


@app.post("/auth/signout", status_code=204)
async def signout(request: Request, user: Signed, authorization: str | None = Header(default=None)) -> None:
    """Ends this device's session only. current_user has already checked the token is valid (else 401)."""
    token = (authorization or "").partition(" ")[2]
    async with request.app.state.pool.connection() as conn:
        await auth.delete_session(conn, token)
    await request.app.state.hub.close_user(user.id)
    await request.app.state.jams.close_user(user.id)


# ---------- friends (FRIENDS-1) ----------

@app.post("/friends/request", status_code=201)
async def send_friend_request(body: FriendRequest, request: Request,
                              user: Annotated[User, Depends(per_account("friend_request"))]) -> None:
    """Send a friend request. 201 on success; 404 no such user; 400 yourself; 409 already friends or request pending."""
    async with request.app.state.pool.connection() as conn:
        try:
            notification = await friends.send_request(conn, user.id, body.username)
        except ValueError as e:
            raise HTTPException(status_code=400, detail=str(e))
    if notification is not None:
        await request.app.state.hub.push(notification.user_id, {
            "type": "notification",
            "data": notification.model_dump(mode="json"),
        })


@app.get("/friends/requests")
async def get_friend_requests(request: Request,
                             user: Annotated[User, Depends(per_account("friends"))]) -> FriendRequests:
    """Incoming and outgoing friend requests, each oldest first."""
    async with request.app.state.pool.connection() as conn:
        incoming, outgoing = await friends.list_requests(conn, user.id)
    return FriendRequests(incoming=incoming, outgoing=outgoing)


@app.post("/friends/respond", status_code=204)
async def respond_to_request(body: RespondRequest, request: Request,
                            user: Annotated[User, Depends(per_account("friends"))]) -> None:
    """Accept or decline a friend request. 404 if no pending request from that user."""
    async with request.app.state.pool.connection() as conn:
        notification = await friends.respond(conn, user.id, body.username, body.action)
    if notification is not None:
        await request.app.state.hub.push(notification.user_id, {
            "type": "notification",
            "data": notification.model_dump(mode="json"),
        })


@app.get("/friends")
async def get_friends(request: Request,
                      user: Annotated[User, Depends(per_account("friends"))]) -> list[FriendUser]:
    """Your friends, alphabetical by username."""
    async with request.app.state.pool.connection() as conn:
        return await friends.list_friends(conn, user.id)


@app.get("/friends/activity")
async def get_friends_activity(request: Request,
                               user: Annotated[User, Depends(per_account("activity"))]) -> list[FriendActivity]:
    """What your friends last played, those playing now first (services/profile.py). Friends who turned sharing off, or
    who have played nothing, are not in it."""
    async with request.app.state.pool.connection() as conn:
        return await profile.activity(conn, user.id)


@app.delete("/friends/{friend_id}", status_code=204)
async def remove_friend(friend_id: UUID, request: Request,
                        user: Annotated[User, Depends(per_account("friends"))]) -> None:
    """Remove a friend. 404 if you are not friends."""
    async with request.app.state.pool.connection() as conn:
        await friends.remove_friend(conn, user.id, friend_id)


# ---------- profile: colour, picture, sharing (19 Dec 2026) ----------

@app.get("/profile")
async def get_my_profile(request: Request, user: Annotated[User, Depends(per_account("profile"))]) -> Profile:
    """You, as your friends see you: your picture's version, and whether friends see what you play."""
    async with request.app.state.pool.connection() as conn:
        return await profile.get_profile(conn, user.id)


@app.patch("/profile")
async def change_my_profile(body: ProfileChange, request: Request,
                            user: Annotated[User, Depends(per_account("profile"))]) -> Profile:
    """Turn sharing what you play on or off. Off hides you from friends' activity at once; friends stay friends."""
    async with request.app.state.pool.connection() as conn:
        await profile.set_share_activity(conn, user.id, body.share_activity)
        return await profile.get_profile(conn, user.id)


@app.put("/profile/avatar")
async def set_my_avatar(request: Request, user: Annotated[User, Depends(per_account("avatar"))]) -> Profile:
    """Your picture: the body is a JPEG or a PNG, 32 to 512 pixels on a side, up to 150 KB (the app shrinks it first).
    Kept without what a photo carries besides its pixels (where it was taken, the camera): services/avatar.py. 400 with
    the reason when it is not a picture, 413 too big, 415 not a JPEG or a PNG."""
    if int(request.headers.get("content-length") or 0) > avatar.MAX_BYTES:
        raise HTTPException(status_code=413, detail="The picture is too big: the app should shrink it first.")
    data = bytearray()
    async for chunk in request.stream():                         # never more in memory than the limit allows
        data += chunk
        if len(data) > avatar.MAX_BYTES:
            raise HTTPException(status_code=413, detail="The picture is too big: the app should shrink it first.")
    try:
        if not data:
            raise avatar.BadImage("No picture was sent.")
        image, content_type = avatar.clean(bytes(data))
    except avatar.UnknownKind as e:
        raise HTTPException(status_code=415, detail=str(e))
    except avatar.BadImage as e:
        raise HTTPException(status_code=400, detail=str(e))
    async with request.app.state.pool.connection() as conn:
        await profile.set_avatar(conn, user.id, image, content_type)
        return await profile.get_profile(conn, user.id)


@app.delete("/profile/avatar", status_code=204)
async def delete_my_avatar(request: Request, user: Annotated[User, Depends(per_account("avatar"))]) -> None:
    """Take your picture down: friends see your initial again. 204 even when there was none."""
    async with request.app.state.pool.connection() as conn:
        await profile.delete_avatar(conn, user.id)


@app.get("/avatars/{user_id}")
async def get_avatar(user_id: UUID, request: Request, user: Annotated[User, Depends(per_account("avatar_view"))]) -> Response:
    """A picture: yours or a friend's. 404 for anyone else's and for a person with none: the same answer, so it tells a
    stranger nothing. The address carries the picture's version (?v=), which changes with the picture, so it is cached
    for good by whoever asks (private: not by anything between)."""
    async with request.app.state.pool.connection() as conn:
        found = await profile.avatar_for(conn, user.id, user_id)
    if found is None:
        raise HTTPException(status_code=404, detail="No picture")
    headers = {"ETag": f'"{found["version"]}"', "Cache-Control": "private, max-age=31536000, immutable",
               "X-Content-Type-Options": "nosniff"}
    if request.headers.get("if-none-match") == headers["ETag"]:
        return Response(status_code=304, headers=headers)
    return Response(content=bytes(found["image"]), media_type=found["content_type"], headers=headers)


# ---------- notifications (FRIENDS-1 Phase 2) ----------

@app.post("/ws-ticket")
async def ws_ticket(request: Request,
                    user: Annotated[User, Depends(per_account("notifications"))]) -> WSTicket:
    """Trade your JWT for a single-use 30-second ticket for the WebSocket handshake.

    The JWT never appears in a URL (access logs, proxies, browser history).
    """
    ticket = request.app.state.hub.issue_ticket(user.id, ttl_seconds=30)
    return WSTicket(ticket=ticket, expires_in=30)


@app.websocket("/ws/notifications")
async def ws_notifications(websocket: WebSocket, ticket: str = Query(...)) -> None:
    """Real-time notification push. Authenticated by a single-use ticket from POST /ws-ticket.

    On connect: sends {"type":"connected","unread":N} so the client knows it is live and can
    fetch its catch-up page. Then stays open until the client disconnects or the 30s heartbeat
    window passes with no message (a dead mobile connection).
    """
    hub = websocket.app.state.hub
    user_id = hub.redeem_ticket(ticket)
    if user_id is None:
        await websocket.close(code=4401, reason="invalid or expired ticket")
        return
    await websocket.accept()
    if not hub.register(user_id, websocket):
        await websocket.close(code=4429, reason="too many open connections")
        return
    try:
        async with websocket.app.state.pool.connection() as conn:
            unread = await notifications.unread_count(conn, user_id)
        await websocket.send_json({"type": "connected", "unread": unread})
        while True:
            # heartbeat: a message from the client every ~25s keeps this from timing out;
            # if the socket dies silently (mobile network change), receive_text raises or times out
            msg = await asyncio.wait_for(websocket.receive_text(), timeout=30)
            # the only client message we care about is a ping; anything else is ignored
            if msg == "ping":
                await websocket.send_json({"type": "pong"})
    except (asyncio.TimeoutError, WebSocketDisconnect):
        pass
    except Exception:
        logger.debug("ws/notifications for %s closed with an error", user_id, exc_info=True)
    finally:
        hub.unregister(user_id, websocket)
        try:
            await websocket.close()
        except Exception:
            pass  # already closed by the peer


@app.get("/notifications")
async def get_notifications(request: Request, user: Signed,
                            unread_only: bool = False,
                            after_seq: Annotated[int, Query(ge=0)] = 0,
                            before_seq: Annotated[int | None, Query(ge=0)] = None,
                            limit: Annotated[int, Query(ge=1, le=100)] = 50) -> NotificationsResponse:
    """Your notifications (newest first) plus the unread count.

    after_seq: catch-up cursor — send the last seq you saw (0 = from the start).
    before_seq: older than this seq (scrolling backwards).
    """
    async with request.app.state.pool.connection() as conn:
        return await notifications.list_notifications(
            conn, user.id,
            unread_only=unread_only, after_seq=after_seq,
            before_seq=before_seq, limit=limit,
        )


@app.post("/notifications/{notification_id}/read", status_code=200)
async def mark_notification_read(notification_id: UUID, request: Request, user: Signed) -> MarkReadResponse:
    """Mark one notification read. 404 only if it does not exist or is not yours; marking an
    already-read one again is a harmless 200 (idempotent — retries and double devices)."""
    async with request.app.state.pool.connection() as conn:
        result = await notifications.mark_read(conn, user.id, notification_id)
        if result == "not_found":
            raise HTTPException(status_code=404, detail="Notification not found")
        count = await notifications.unread_count(conn, user.id)
    if result == "read":
        # other devices on the same account need to hear about it too (flaw #5);
        # already_read changed nothing, so there is nothing to sync
        await request.app.state.hub.push(user.id, {
            "type": "notification_read",
            "data": {"id": str(notification_id), "unread": count},
        })
    return MarkReadResponse(unread_count=count)


@app.post("/notifications/read-all", status_code=200)
async def mark_all_notifications_read(request: Request, user: Signed) -> MarkReadResponse:
    """Mark every unread notification read. Returns the (now zero) unread count."""
    async with request.app.state.pool.connection() as conn:
        await notifications.mark_all_read(conn, user.id)
        count = await notifications.unread_count(conn, user.id)
    await request.app.state.hub.push(user.id, {
        "type": "notifications_cleared",
        "data": {"unread": count},
    })
    return MarkReadResponse(unread_count=count)


@app.get("/notifications/unread-count")
async def notification_unread_count(request: Request, user: Signed) -> MarkReadResponse:
    """Just the badge count (cheap: one indexed count)."""
    async with request.app.state.pool.connection() as conn:
        return MarkReadResponse(unread_count=await notifications.unread_count(conn, user.id))


# ---------- jam (JAM-1): one host plays, everyone else holds the remote ----------

@app.post("/jam", status_code=201)
async def create_jam(body: JamCreateRequest, request: Request,
                     user: Annotated[User, Depends(per_account("jam"))]) -> JamState:
    """Open a jam room. You are its host (the speakers) and its first member. The 8-character
    code is what you give to other people. The song on your screen, when sent, is the room's first, where it was
    (docs/jam.md)."""
    try:
        room = request.app.state.jams.create(user.id, user.username, body.name, body.song)
    except jam.RoomLimit:
        raise HTTPException(status_code=429, detail="You already have too many open jams")
    return request.app.state.jams.state(room)


@app.post("/jam/join")
async def join_jam(body: JamJoinRequest, request: Request,
                   user: Annotated[User, Depends(per_account("jam"))]) -> JamState:
    """Join a room by its code. A room with no song takes the one on your screen, when sent (docs/jam.md). Joining a
    room you are already in changes nothing else (the same state back)."""
    try:
        room, changed = request.app.state.jams.join(user.id, user.username, body.code, body.song)
    except jam.RoomNotFound:
        raise HTTPException(status_code=404, detail="No room with that code")
    state = request.app.state.jams.state(room)
    if changed:
        await request.app.state.jams.broadcast(room, {"type": "state", "data": state.model_dump(mode="json")})
    return state


@app.post("/jam/{room_id}/invites", status_code=204)
async def invite_to_jam(room_id: UUID, body: JamInviteRequest, request: Request,
                        user: Annotated[User, Depends(per_account("jam"))]) -> None:
    """Invite another account to a live room with a notification containing its join code.

    The host controls invitations, matching the controls for speakers and membership. The
    notification is deliberately informational: a recipient joins with its normal code flow,
    and a closed room naturally answers 404 instead of retaining stale membership in the DB.
    """
    try:
        room = request.app.state.jams.require(room_id, user.id)
    except jam.RoomNotFound:
        raise HTTPException(status_code=404, detail="No such room")
    if room.host_id != user.id:
        raise HTTPException(status_code=403, detail="Only the host can invite people")
    async with request.app.state.pool.connection() as conn:
        row = await (await conn.execute(
            "SELECT id FROM users WHERE lower(username) = lower(%s)", [body.username])).fetchone()
        if row is None:
            raise HTTPException(status_code=404, detail="No account with that username")
        if row["id"] == user.id:
            raise HTTPException(status_code=400, detail="You are already in this room")
        if not await friends.are_friends(conn, user.id, row["id"]):
            raise HTTPException(status_code=403, detail="You can only invite friends")
        notification = await notifications.create(conn, row["id"], "jam_invite", {
            "room_id": str(room.id), "code": room.code, "room_name": room.name,
            "from_user_id": str(user.id), "from_username": user.username,
        })
    if notification is not None:
        await request.app.state.hub.push(notification.user_id, {
            "type": "notification", "data": notification.model_dump(mode="json"),
        })


@app.get("/jam/{room_id}")
async def get_jam(room_id: UUID, request: Request, user: Signed) -> JamState:
    """The room's current state. 404 for a missing room or when you are not a member."""
    try:
        room = request.app.state.jams.require(room_id, user.id)
    except jam.RoomNotFound:
        raise HTTPException(status_code=404, detail="No such room")
    return request.app.state.jams.state(room)


@app.post("/jam/{room_id}/host", status_code=204)
async def set_jam_host(room_id: UUID, body: JamHostRequest, request: Request,
                        user: Annotated[User, Depends(per_account("jam"))]) -> Response:
    """The host gives the speakers to another member, then every client receives the new state."""
    try:
        room = request.app.state.jams.set_host(user.id, room_id, body.member_id)
    except jam.RoomNotFound:
        raise HTTPException(status_code=404, detail="No such room")
    except jam.NotAMember:
        raise HTTPException(status_code=404, detail="You are not in this room")
    except jam.NotHost:
        raise HTTPException(status_code=403, detail="Only the host can choose the speakers")
    await request.app.state.jams.broadcast(room, {"type": "state", "data": request.app.state.jams.state(room).model_dump(mode="json")})
    return Response(status_code=204)


@app.delete("/jam/{room_id}/members/{member_id}", status_code=204)
async def remove_jam_member(room_id: UUID, member_id: UUID, request: Request,
                            user: Annotated[User, Depends(per_account("jam"))]) -> Response:
    """The host may remove another member; members use /leave to remove themselves. The removed member's sockets are
    told ("out", "removed") and closed, so their app leaves the jam and says why."""
    jams = request.app.state.jams
    room_before = jams.get(room_id)
    theirs = [ws for ws, uid in room_before.sockets.items() if uid == member_id] if room_before else []
    try:
        room = jams.remove_member(user.id, room_id, member_id)
    except jam.RoomNotFound:
        raise HTTPException(status_code=404, detail="No such room")
    except jam.NotAMember:
        raise HTTPException(status_code=404, detail="You are not in this room")
    except jam.NotHost:
        raise HTTPException(status_code=403, detail="Only the host can remove members")
    await jams.put_out(theirs, "removed")
    if room is not None:
        await jams.broadcast(room, {"type": "state", "data": jams.state(room).model_dump(mode="json")})
    return Response(status_code=204)


@app.post("/jam/{room_id}/leave", status_code=204)
async def leave_jam(room_id: UUID, request: Request,
                    user: Annotated[User, Depends(per_account("jam"))]) -> Response:
    """Leave the room. If you were the host, the next member by join order inherits the speakers;
    if you were the last member, the room closes. Any WebSocket you still hold for this room is
    told ("out", "left") and closed with 4404 — leaving everywhere means leaving on every device."""
    jams = request.app.state.jams
    room_before = jams.get(room_id)
    mine = [ws for ws, uid in room_before.sockets.items() if uid == user.id] if room_before else []
    try:
        room = jams.leave(user.id, room_id)
    except jam.RoomNotFound:
        raise HTTPException(status_code=404, detail="No such room")
    except jam.NotAMember:
        raise HTTPException(status_code=404, detail="You are not in this room")
    await jams.put_out(mine, "left")                 # the sockets are already off the room; now end them
    if room is not None:
        await jams.broadcast(room, {"type": "state", "data": jams.state(room).model_dump(mode="json")})
    return Response(status_code=204)


@app.websocket("/ws/jam")
async def ws_jam(websocket: WebSocket, ticket: str = Query(...), room_id: UUID = Query(...)) -> None:
    """The room's live channel: connect with a single-use ticket from POST /ws-ticket plus the room
    id. On connect you get the full state; after that, send JamCommand JSON ("ping" for the
    heartbeat) and you will receive {"type":"state"} after every mutation, or {"type":"position"}
    pushes while the host plays. A dropped socket is not a leave — reconnect, or POST leave."""
    hub = websocket.app.state.hub
    jams = websocket.app.state.jams
    user_id = hub.redeem_ticket(ticket)
    if user_id is None:
        await websocket.close(code=4401, reason="invalid or expired ticket")
        return
    try:
        room = jams.require(room_id, user_id)
    except jam.RoomNotFound:
        await websocket.close(code=4403, reason="not a member of this room")
        return
    await websocket.accept()
    try:
        # register must be inside this guarded section: accept() yields, so another task can
        # close the room before membership is checked a second time.
        try:
            room = jams.register(websocket, user_id, room_id)
        except jam.RoomNotFound:
            await websocket.close(code=4404, reason="room closed")
            return
        except jam.SocketLimit:
            await websocket.close(code=4429, reason="too many open connections")
            return
        await websocket.send_json({"type": "state", "data": jams.state(room).model_dump(mode="json")})
        while True:
            raw = await asyncio.wait_for(websocket.receive_text(), timeout=30)
            if len(raw.encode()) > jam.MAX_FRAME_BYTES:
                await websocket.close(code=1009, reason="message too large")
                return
            # every message counts, before it is parsed: unparseable ones used to cost the sender nothing
            if not jams.command_allowed(room, user_id):
                await websocket.send_json({"type": "error", "detail": "Too many commands. Slow down."})
                continue
            if raw == "ping":
                jams.touch(room)
                await websocket.send_json({"type": "pong"})
                continue
            try:
                cmd = JamCommand.model_validate_json(raw)
            except Exception:
                await websocket.send_json({"type": "error", "detail": "Unknown command."})
                continue
            # the room may have closed (last member left) or membership may have changed mid-session
            if jams.get(room_id) is None:
                await websocket.close(code=4404, reason="room closed")
                return
            await jams.handle_command(room, user_id, cmd, websocket)
    except (asyncio.TimeoutError, WebSocketDisconnect):
        pass
    except Exception:
        logger.debug("ws/jam for %s closed with an error", user_id, exc_info=True)
    finally:
        jams.unregister(websocket)
        try:
            await websocket.close()
        except Exception:
            pass
