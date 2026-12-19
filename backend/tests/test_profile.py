"""Friends' activity and display pictures (19 Dec 2026): what a friend is playing, who may see it, and the picture a
person chooses (a JPEG or PNG the apps shrink to a small square; the server checks it, drops what a photo carries besides
its pixels, and shows it to friends only). A person with no picture is drawn by the apps as their initial on a colour
from their name (avatarHue), as before."""
import struct
import zlib
from pathlib import Path

import psycopg
import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import Listing
from conftest import TEST_URL, sign_up

DATA = Path(__file__).parent / "data"
JPEG = (DATA / "avatar-64.jpg").read_bytes()      # a real one, from macOS's sips: EXIF and Photoshop blocks included
PNG = (DATA / "avatar-64.png").read_bytes()


@pytest.fixture
def client(monkeypatch, trust_client_listings):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend.main import app
    with TestClient(app) as client:
        with psycopg.connect(TEST_URL) as conn:
            conn.execute("TRUNCATE avatars, events, likes, friend_requests, friends CASCADE")
        yield client


class Person:
    def __init__(self, client):
        self.client = client
        session = sign_up(client)
        del client.headers["Authorization"]
        self.token, self.id, self.username = session["token"], session["user"]["id"], session["user"]["username"]

    def __call__(self, method, path, **kw):
        headers = {"Authorization": f"Bearer {self.token}"} | kw.pop("headers", {})
        return self.client.request(method, path, headers=headers, **kw)

    def befriend(self, other):
        assert self("POST", "/friends/request", json={"username": other.username}).status_code == 201
        assert other("POST", "/friends/respond", json={"username": self.username, "action": "accept"}).status_code == 204

    def plays(self, title="Blinding Lights", id="act-1", duration=200, type="play", position=0):
        song = Listing(source="jiosaavn", id=id, title=title, artists=["The Weeknd"], album=None, duration=duration, popularity=None)
        r = self("POST", "/events", json={"listings": [song.model_dump()], "type": type, "position": position})
        assert r.status_code == 200, r.text


def minutes_ago(person, minutes):
    """Move everything this person did back in time."""
    with psycopg.connect(TEST_URL) as conn:
        conn.execute("UPDATE events SET at = at - make_interval(mins => %s) WHERE user_id = %s", [minutes, person.id])


# ---------- friends ----------

def test_a_new_friend_has_no_picture_yet(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    assert alice("GET", "/friends").json()[0]["avatar_version"] is None
    assert bob("GET", "/profile").json()["avatar_version"] is None


# ---------- activity ----------

def test_a_friend_playing_a_song_shows_as_listening_now(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    bob.plays()
    feed = alice("GET", "/friends/activity").json()
    assert [(f["username"], f["song"]["title"], f["live"]) for f in feed] == [(bob.username, "Blinding Lights", True)]
    assert feed[0]["song"]["listings"][0]["id"] == "act-1", "the song comes whole, so a tap can play it"


def test_a_song_that_has_ended_or_been_left_is_last_played_not_now(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    bob.plays()
    bob.plays(type="skip", position=12)                          # stopped it
    assert alice("GET", "/friends/activity").json()[0]["live"] is False
    bob.plays()
    assert alice("GET", "/friends/activity").json()[0]["live"] is True
    minutes_ago(bob, 10)                                         # 10 min is longer than the song (3:20 and a margin)
    feed = alice("GET", "/friends/activity").json()
    assert feed[0]["live"] is False and feed[0]["song"]["title"] == "Blinding Lights"


def test_the_feed_is_those_listening_now_first_then_the_latest(client):
    alice, bob, carol, dave = Person(client), Person(client), Person(client), Person(client)
    for friend in (bob, carol, dave):
        alice.befriend(friend)
    bob.plays(id="b")
    minutes_ago(bob, 60)
    carol.plays(id="c")
    minutes_ago(carol, 30)
    dave.plays(id="d")                                           # now
    assert [f["username"] for f in alice("GET", "/friends/activity").json()] == [dave.username, carol.username, bob.username]


def test_only_friends_who_share_and_have_played_are_in_it(client):
    alice, bob, carol, stranger, quiet = (Person(client) for _ in range(5))
    alice.befriend(bob)
    alice.befriend(carol)
    alice.befriend(quiet)                                        # a friend who has played nothing
    bob.plays(id="b")
    carol.plays(id="c")
    stranger.plays(id="s")
    alice.plays(id="a")
    assert {f["username"] for f in alice("GET", "/friends/activity").json()} == {bob.username, carol.username}
    assert carol("PATCH", "/profile", json={"share_activity": False}).json()["share_activity"] is False
    assert [f["username"] for f in alice("GET", "/friends/activity").json()] == [bob.username], "private listening is not shown"
    assert alice("GET", "/friends").json()  # still friends: the switch hides what they play, not who they are
    assert carol("PATCH", "/profile", json={"share_activity": True}).status_code == 200
    assert carol.username in {f["username"] for f in alice("GET", "/friends/activity").json()}


def test_sharing_is_on_until_someone_turns_it_off(client):
    alice = Person(client)
    assert alice("GET", "/profile").json()["share_activity"] is True
    assert alice("PATCH", "/profile", json={}).status_code == 422, "a change has to say what it changes"
    assert alice("GET", "/friends/activity").json() == []


def test_activity_needs_a_session(client):
    assert client.get("/friends/activity").status_code == 401
    assert client.get("/profile").status_code == 401


# ---------- pictures ----------

def put(person, data, content_type="image/jpeg"):
    return person("PUT", "/profile/avatar", content=data, headers={"Content-Type": content_type})


def test_a_jpeg_is_kept_without_what_a_photo_carries_besides_its_pixels(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    assert b"Exif" in JPEG, "the fixture has a camera's EXIF block, as a phone photo does"
    r = put(bob, JPEG)
    assert r.status_code == 200 and r.json()["avatar_version"] == 1
    shown = alice("GET", f"/avatars/{bob.id}")
    assert shown.status_code == 200 and shown.headers["content-type"] == "image/jpeg"
    assert shown.content[:2] == b"\xff\xd8" and shown.content[-2:] == b"\xff\xd9"
    assert b"Exif" not in shown.content and len(shown.content) < len(JPEG)
    assert b"\xff\xc0" in shown.content, "the picture itself is still there"
    assert shown.headers["x-content-type-options"] == "nosniff"
    assert alice("GET", "/friends").json()[0]["avatar_version"] == 1


def test_a_png_keeps_its_picture_and_loses_its_notes(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    noted = PNG[:33] + chunk(b"tEXt", b"Comment\x00where I live") + chunk(b"eXIf", b"Exif-GPS") + PNG[33:]
    assert b"where I live" in noted
    assert put(bob, noted, "image/png").status_code == 200
    shown = alice("GET", f"/avatars/{bob.id}")
    assert shown.headers["content-type"] == "image/png" and shown.content.startswith(b"\x89PNG\r\n\x1a\n")
    assert b"where I live" not in shown.content and b"Exif-GPS" not in shown.content and b"IDAT" in shown.content


def chunk(kind: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)


def test_what_is_not_a_small_picture_is_refused_with_a_reason(client):
    bob = Person(client)
    assert put(bob, b"GIF89a....").status_code == 415, "only a JPEG or a PNG"
    assert put(bob, b"").status_code == 400
    assert put(bob, JPEG[:300]).status_code == 400, "cut short: no picture in it"
    assert put(bob, JPEG + b"\0" * 200_000).status_code == 413, "a picture is small: the app shrinks it first"
    big = PNG[:16] + struct.pack(">II", 4000, 4000) + PNG[24:]
    assert put(bob, big, "image/png").status_code == 400, "4000 px is not a face"
    tiny = PNG[:16] + struct.pack(">II", 8, 8) + PNG[24:]
    assert put(bob, tiny, "image/png").status_code == 400
    assert bob("GET", "/profile").json()["avatar_version"] is None, "nothing was kept"


def test_only_friends_and_the_owner_see_a_picture(client):
    alice, bob, stranger = Person(client), Person(client), Person(client)
    alice.befriend(bob)
    put(bob, JPEG)
    assert alice("GET", f"/avatars/{bob.id}").status_code == 200
    assert bob("GET", f"/avatars/{bob.id}").status_code == 200, "your own"
    assert stranger("GET", f"/avatars/{bob.id}").status_code == 404, "not found rather than forbidden: it is not theirs to know"
    assert client.get(f"/avatars/{bob.id}").status_code == 401
    assert alice("GET", f"/avatars/{alice.id}").status_code == 404, "no picture yet"


def test_a_new_picture_has_a_new_version_and_a_picture_can_be_taken_down(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    assert put(bob, JPEG).json()["avatar_version"] == 1
    assert put(bob, PNG, "image/png").json()["avatar_version"] == 2, "a new address, so no app keeps showing the old one"
    assert alice("GET", f"/avatars/{bob.id}").headers["content-type"] == "image/png"
    assert bob("DELETE", "/profile/avatar").status_code == 204
    assert alice("GET", f"/avatars/{bob.id}").status_code == 404
    assert alice("GET", "/friends").json()[0]["avatar_version"] is None
    assert bob("DELETE", "/profile/avatar").status_code == 204, "nothing to take down is not an error"


def test_an_unchanged_picture_is_answered_with_not_modified(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    put(bob, JPEG)
    first = alice("GET", f"/avatars/{bob.id}")
    assert "immutable" in first.headers["cache-control"] and first.headers["cache-control"].startswith("private")
    again = alice("GET", f"/avatars/{bob.id}", headers={"If-None-Match": first.headers["etag"]})
    assert again.status_code == 304 and again.content == b""


def test_removing_a_friend_hides_their_picture_and_their_activity(client):
    alice, bob = Person(client), Person(client)
    alice.befriend(bob)
    put(bob, JPEG)
    bob.plays()
    assert alice("DELETE", f"/friends/{bob.id}").status_code == 204
    assert alice("GET", f"/avatars/{bob.id}").status_code == 404
    assert alice("GET", "/friends/activity").json() == []


def test_uploads_are_rate_limited(client):
    bob = Person(client)
    codes = [put(bob, JPEG).status_code for _ in range(8)]
    assert codes[:6] == [200] * 6 and 429 in codes
