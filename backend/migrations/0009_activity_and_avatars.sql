-- Friends' activity and display pictures (19 Dec 2026).
--
-- share_activity: whether friends can see what this person is playing. On, until they turn it off (Settings).
ALTER TABLE users ADD COLUMN share_activity boolean NOT NULL DEFAULT true;

-- A person's picture: a small JPEG or PNG the app shrank to a square (a few KB to 150 KB), checked and cleaned of what a
-- photo carries besides its pixels (services/avatar.py). Its own table so a users row stays small, and a person with
-- no picture has no row (the apps draw their initial on a colour from their id). `version` goes up with every change:
-- it is in the picture's address, so the apps and the server's replies can cache it for good.
CREATE TABLE avatars (
    user_id      uuid        PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
    image        bytea       NOT NULL,
    content_type text        NOT NULL CHECK (content_type IN ('image/jpeg', 'image/png')),
    version      integer     NOT NULL DEFAULT 1,
    updated_at   timestamptz NOT NULL DEFAULT now()
);
