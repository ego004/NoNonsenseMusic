# Friends' activity, pictures, and Autoplay that learns your taste (19 Dec 2026)

## Friends' activity and your profile

| Endpoint | What |
|---|---|
| `GET /friends/activity` | The latest thing each friend played, live ones first. Only friends with `share_activity` on. Each entry: `user_id`, `username`, `avatar_version`, `song` (whole, so a tap plays it), `at`, `live`. |
| `GET /profile` | You: `avatar_version` (null: none) and `share_activity`. |
| `PATCH /profile` | `{"share_activity": bool}`. On by default; off hides you from every friend's feed, and jams do not draw on what you know (docs/jam.md). |
| `PUT /profile/avatar` | Your picture: the raw bytes of a JPEG or PNG, 32 to 512 px on a side, up to 150 KB. 400 not a picture, 413 too big, 415 another kind. |
| `DELETE /profile/avatar` | Take it down. 204 even when there was none. |
| `GET /avatars/{id}?v=` | A picture: yours or a friend's, else 404 (the same answer as no picture, so it tells a stranger nothing). `Cache-Control: private, max-age=31536000, immutable` and an `ETag`; the version in the address changes with the picture. |

`live` is true while the song is still playing: the friend's latest event is a `play`, younger than the song's length
(at most 15 min) plus 30 s. Friends in `GET /friends` carry `avatar_version` too, so a list redraws when a picture changes.

**The picture.** The apps cut a chosen photo to its middle square and shrink it first (192 px; a PNG of that size is
under 125 KB even as pure noise, a JPEG 10 to 25 KB), because a phone's photo is megabytes. The server then checks it
(`services/avatar.py`, no image library: it walks the JPEG's segments and the PNG's chunks) and keeps only the pixels:
EXIF (where it was taken, the camera), XMP, colour profiles and comments are dropped. Without a picture the apps draw the
initial on a colour from the name (the same function on every device).

**Rate limits** (per account, per minute): `profile` 30, `avatar` 6, `avatar_view` 120, `activity` 60. The Friends screens ask for
the feed every 30 s while they are open and not at all otherwise.

## Autoplay that listens to you

What to play next is picked from three places (`services/world.py` reads them, `services/autoplay.py` picks): the artist you
put on, all their songs; their circle, the artists YouTube Music calls related; and the song's station. They take turns,
with two more kinds: a favourite (liked, or finished twice) and a forgotten song (heard through once, never liked), neither
heard for two weeks.

- **New songs first.** What you played in the last 14 days comes only when nothing else is left, your last 50 songs never.
- **Never the same artist twice in a row**, the playing song counted. Right after a song by the same artist, a song was
  kept 74% of the time, any other 85%; from the second song on it made no difference (2,502 songs that played by
  themselves, 24 Dec). The apps' shuffle and the moods do the same.
- **The circle is drawn, not fixed** (Thompson sampling): artists you finish come up more, ones you leave less, and ones
  you never tried still get turns.
- **A sitting stays where you put it.** A refill starts from the song you chose, not from the last one autoplay gave.
- Some artists have no page on YouTube Music, or nobody related: the station then has the circle's turns.

**Why not a recommender trained on everyone's listening** (measured on this server's own history, read-only, 19 Dec): there
are four active listeners. Of 178 songs a person met for the first time, friends' plays covered 7% and session co-plays 1%;
the artist they had played before predicted their reaction no better than 0.585 (0.5 is a coin). Libraries such as `implicit`
or Gorse are fine, but the data, not the algorithm, is the limit. YouTube Music's station already is a recommender trained
on billions of listens, so it is kept.

**Judging it.** Each song autoplay gives is recorded in `autoplay_served` with where it came from. One command, which only
reads, prints how listening goes for each person and how autoplay's songs were received:

```
cd backend && uv run python -m music_backend.services.sittings 30
```

Run it before and after a change. Before building an idea, test it on the history first: "offer four songs after three skips"
had the right song 12% of the time and was dropped.

## Tables added (migrations 0009 and 0010)

| Table / column | Holds |
|---|---|
| `users.share_activity` | boolean, default true: friends see what this person plays |
| `avatars` | one row per person with a picture: `image` (cleaned bytes), `content_type`, `version` (counts up with every change; it is in the picture's address) |
| `autoplay_served` | one row per song autoplay gave: `user_id`, `origin` (where it came from), `keys` (every copy as `source:id`), `served_at`. Kept 90 days. |
