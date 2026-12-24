-- The songs a person found by searching: played, liked or queued from the results (24 Dec 2026, services/home.py). Shown under
-- the empty search field and on Home, on every device. One row a song, its last time. A table of its own, not a kind of
-- event: what friends see of someone is their last event.
CREATE TABLE searched (
    user_id     uuid        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    song_id     uuid        NOT NULL REFERENCES songs (id) ON DELETE CASCADE,
    searched_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, song_id)
);
CREATE INDEX searched_user_at_idx ON searched (user_id, searched_at DESC);
