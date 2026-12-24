-- Autoplay holds its thread (24 Dec 2026, services/autoplay.py). A refill starts from the last song in the queue, which
-- autoplay itself had given, so each one moved a step from the artist put on towards the hits. `thread` is the song the
-- person chose, as "source:id": a refill from a song given in this sitting starts from it again.
-- `origin` now says where a song came from: the artist's own songs, their circle (related artists), the station, a
-- favourite not heard for a while, or a song heard through once and never liked (services/autoplay.py, Kind).
ALTER TABLE autoplay_served ADD COLUMN thread text;
ALTER TABLE autoplay_served DROP CONSTRAINT autoplay_served_origin_check;
ALTER TABLE autoplay_served ADD CONSTRAINT autoplay_served_origin_check
    CHECK (origin IN ('artist', 'circle', 'station', 'favourite', 'forgotten', 'seed', 'anchor'));    -- the last two: given until 24 Dec
