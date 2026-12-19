-- What autoplay gave, and where each song came from (19 Dec 2026): so the mix of stations can be judged on what people
-- do with it (services/taste.py, `outcomes`). One row per song given: `origin` is the station of the song the person
-- chose ('seed') or of a song they had lately finished or liked ('anchor'); `keys` are every copy of the song
-- it came with, as "source:id", which is how a later play of it, from any copy, is matched. Kept 90 days.
CREATE TABLE autoplay_served (
    id        bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id   uuid        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    origin    text        NOT NULL CHECK (origin IN ('seed', 'anchor')),
    keys      text[]      NOT NULL,
    served_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX autoplay_served_user_at_idx ON autoplay_served (user_id, served_at);
