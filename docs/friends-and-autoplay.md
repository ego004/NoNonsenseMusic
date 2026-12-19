# Friends' activity, pictures, and Autoplay that learns your taste (19 Dec 2026)

## Friends' activity and your profile

| Endpoint | What |
|---|---|
| `GET /friends/activity` | The latest thing each friend played, live ones first. Only friends with `share_activity` on. Each entry: `user_id`, `username`, `avatar_version`, `song` (whole, so a tap plays it), `at`, `live`. |
| `GET /profile` | You: `avatar_version` (null: none) and `share_activity`. |
| `PATCH /profile` | `{"share_activity": bool}`. On by default; off hides you from every friend's feed. |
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

The station is YouTube Music's radio, started from one song: the last the person chose. That song may be a one-off (a song
for a friend) and then colours everything after. So `POST /radio` (when `skip_recent` is on, as it is by default) also reads
the stations of up to two **taste anchors**, songs the person finished or liked in the last 45 days, and mixes them in turns
(`services/taste.py`): half from the song they chose, a quarter from each anchor. A person with no history, a song with no
YouTube video, or an anchor station that cannot be read gets exactly what they got before.

A song scores 1 for each finish, 3 if liked, less 0.5 for each time it was left in its first 20 s; at least 1 counts, the best
six are the pool, two are drawn at random (so a refill is not the same two every time).

**Why not a recommender trained on everyone's listening** (measured on this server's own history, read-only, 19 Dec): there
are four active listeners. Of 178 songs a person met for the first time, friends' plays covered 7% and session co-plays 1%;
the artist they had played before predicted their reaction no better than 0.585 (0.5 is a coin). Libraries such as `implicit`
or Gorse are fine, but the data, not the algorithm, is the limit. YouTube Music's station already is a recommender trained
on billions of listens, so it is kept.

**Judging the mix.** Each song autoplay gives is recorded in `autoplay_served` with its origin (`seed` or `anchor`), so the
two can be compared for the same person in the same sitting. After some weeks:

```
cd backend && uv run python -m music_backend.services.taste 30
```

prints, per origin, how many songs were given, played, finished, left within 20 s and liked (judged in the 12 hours after).
Raise the anchors' share only if their finish rate is higher; a few hundred songs per side are needed to say anything.

## Tables added (migrations 0009 and 0010)

| Table / column | Holds |
|---|---|
| `users.share_activity` | boolean, default true: friends see what this person plays |
| `avatars` | one row per person with a picture: `image` (cleaned bytes), `content_type`, `version` (counts up with every change; it is in the picture's address) |
| `autoplay_served` | one row per song autoplay gave: `user_id`, `origin` (`seed`/`anchor`), `keys` (every copy as `source:id`), `served_at`. Kept 90 days. |
