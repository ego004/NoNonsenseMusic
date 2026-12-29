"""Test the jam room: one host plays, everyone else holds the remote. Rooms are in memory, written to the
database only when the server stops (and read back when it starts). Tests drive the hub directly for command
semantics and the real WebSocket for the socket path."""
import time
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient

from music_backend.core import db
from music_backend.models import JamCommand, JamSong, ListingIn
from music_backend.services import jam
from conftest import TEST_URL, sign_up


@pytest.fixture
def client(monkeypatch):
    """Yield a TestClient for the app pointed at the test database."""
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend.main import app
    with TestClient(app) as client:
        yield client


class Person:
    """Represent a signed-in account whose requests carry that account's token."""

    def __init__(self, client):
        self.client = client
        session = sign_up(client)
        del client.headers["Authorization"]
        self.token, self.id, self.username = session["token"], session["user"]["id"], session["user"]["username"]

    def __call__(self, method, path, **kw):
        return self.client.request(method, path, headers={"Authorization": f"Bearer {self.token}"}, **kw)


def listing(i: int, duration: int = 200) -> dict:
    """Return a raw listing dict for song i, in the shape the API returns it."""
    return {"source": "jiosaavn", "id": f"jam-{i}", "title": f"Song {i}", "artists": ["Artist"],
            "album": None, "duration": duration, "popularity": None}


def make_listing(i: int, duration: int = 200) -> ListingIn:
    """Return the same listing as a validated model, in the form a client sends."""
    return ListingIn.model_validate(listing(i, duration))


class FakeWS:
    """Record everything the hub sends, in place of a real socket."""

    def __init__(self):
        self.sent = []

    async def send_json(self, message):
        self.sent.append(message)

    def last(self):
        return self.sent[-1]


# ---------- REST lifecycle ----------

def test_create_makes_you_host_and_first_member(client):
    alice = Person(client)
    r = alice("POST", "/jam", json={"name": "Friday"})
    assert r.status_code == 201
    body = r.json()
    assert body["host_id"] == alice.id
    assert [(m["user_id"], m["username"]) for m in body["members"]] == [(alice.id, alice.username)]
    assert body["name"] == "Friday" and len(body["code"]) == 8
    assert body["current"] is None and body["queue"] == [] and body["is_playing"] is False


def test_create_with_no_name(client):
    alice = Person(client)
    assert alice("POST", "/jam", json={}).json()["name"] is None


def test_join_by_code_and_idempotent_rejoin(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    r = bob("POST", "/jam/join", json={"code": room["code"]})
    assert r.status_code == 200 and len(r.json()["members"]) == 2
    again = bob("POST", "/jam/join", json={"code": room["code"]})
    assert again.status_code == 200 and len(again.json()["members"]) == 2     # rejoin is idempotent


def test_join_bad_code_is_404(client):
    bob = Person(client)
    assert bob("POST", "/jam/join", json={"code": "zzzzzzzz"}).status_code == 404
    assert bob("POST", "/jam/join", json={"code": ""}).status_code == 422


def test_get_state_member_ok_outsider_404(client):
    alice, mallory = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    assert alice("GET", f"/jam/{room['room_id']}").status_code == 200
    assert mallory("GET", f"/jam/{room['room_id']}").status_code == 404
    assert alice("GET", "/jam/01930000-0000-7000-8000-000000000001").status_code == 404


def test_only_host_can_choose_a_new_host_and_keeps_old_host_as_member(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    assert bob("POST", f"/jam/{room['room_id']}/host", json={"member_id": bob.id}).status_code == 403
    assert alice("POST", f"/jam/{room['room_id']}/host", json={"member_id": bob.id}).status_code == 204
    state = alice("GET", f"/jam/{room['room_id']}").json()
    assert state["host_id"] == bob.id
    assert {m["user_id"] for m in state["members"]} == {alice.id, bob.id}


def test_host_leaving_passes_hostship_by_join_order(client):
    alice, bob, kai = Person(client), Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    kai("POST", "/jam/join", json={"code": room["code"]})
    assert alice("POST", f"/jam/{room['room_id']}/leave").status_code == 204
    state = kai("GET", f"/jam/{room['room_id']}").json()
    assert state["host_id"] == bob.id                                    # next member in join order
    assert {m["user_id"] for m in state["members"]} == {bob.id, kai.id}


def test_last_member_leaving_closes_the_room(client):
    alice = Person(client)
    room = alice("POST", "/jam", json={}).json()
    assert alice("POST", f"/jam/{room['room_id']}/leave").status_code == 204
    assert alice("GET", f"/jam/{room['room_id']}").status_code == 404
    assert alice("POST", f"/jam/{room['room_id']}/leave").status_code == 404


def test_leave_when_not_a_member_is_404(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    assert bob("POST", f"/jam/{room['room_id']}/leave").status_code == 404


def test_jam_routes_need_a_session(client):
    alice = Person(client)
    room = alice("POST", "/jam", json={}).json()
    for method, path in [("POST", "/jam"), ("POST", "/jam/join"), ("GET", f"/jam/{room['room_id']}"),
                         ("POST", f"/jam/{room['room_id']}/host"), ("POST", f"/jam/{room['room_id']}/leave")]:
        client.headers.pop("Authorization", None)
        assert client.request(method, path, json={"code": "xxxxxxxx", "name": None}).status_code == 401, path


def test_create_rate_limited(client):
    alice = Person(client)
    for _ in range(20):
        assert alice("POST", "/jam", json={}).status_code == 201
    r = alice("POST", "/jam", json={})
    assert r.status_code == 429 and "Retry-After" in r.headers


# ---------- WebSocket path ----------

def test_ws_connect_sends_state_and_ping_pongs(client):
    alice = Person(client)
    room = alice("POST", "/jam", json={}).json()
    ticket = alice("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket}&room_id={room['room_id']}") as ws:
        first = ws.receive_json()
        assert first["type"] == "state" and first["data"]["host_id"] == alice.id
        ws.send_text("ping")
        assert ws.receive_json() == {"type": "pong"}


def test_ws_bad_ticket_is_4401(client):
    alice = Person(client)
    room = alice("POST", "/jam", json={}).json()
    with pytest.raises(Exception) as excinfo:
        with client.websocket_connect(f"/ws/jam?ticket=garbage&room_id={room['room_id']}"):
            pass
    assert getattr(excinfo.value, "code", None) == 4401


def test_ws_non_member_is_4403(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    ticket = bob("POST", "/ws-ticket").json()["ticket"]
    with pytest.raises(Exception) as excinfo:
        with client.websocket_connect(f"/ws/jam?ticket={ticket}&room_id={room['room_id']}"):
            pass
    assert getattr(excinfo.value, "code", None) == 4403


def test_ws_two_members_both_receive_the_broadcast(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    ticket_a = alice("POST", "/ws-ticket").json()["ticket"]
    ticket_b = bob("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket_a}&room_id={room['room_id']}") as ws_a:
        ws_a.receive_json()
        with client.websocket_connect(f"/ws/jam?ticket={ticket_b}&room_id={room['room_id']}") as ws_b:
            ws_b.receive_json()
            ws_a.send_json({"type": "add", "listings": [listing(1)]})
            for ws in (ws_a, ws_b):
                msg = ws.receive_json()
                assert msg["type"] == "state"
                assert msg["data"]["current"]["listing"]["title"] == "Song 1"
                assert msg["data"]["is_playing"] is True


@pytest.mark.anyio
async def test_stale_position_heartbeat_cannot_unpause():
    """A heartbeat that was in flight when someone paused must not flip the room back to playing."""
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1, duration=300)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="pause"), sender)
    frozen = room.position_seconds
    await hub.handle_command(room, room.host_id, JamCommand(type="position", seconds=frozen + 50), sender)
    assert room.is_playing is False
    assert room.position_seconds == pytest.approx(frozen, abs=1)


def test_nan_and_infinity_seconds_rejected_at_the_model():
    for bad in (float("nan"), float("inf"), float("-inf")):
        with pytest.raises(ValueError):
            JamCommand(type="seek", seconds=bad)
    assert JamCommand(type="seek", seconds=42).seconds == 42
    assert JamCommand(type="seek").seconds is None


@pytest.mark.anyio
async def test_nan_seconds_over_the_wire_answer_error():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    # the WS endpoint validates with model_validate_json; NaN is what the poison looks like on the wire
    with pytest.raises(Exception):
        JamCommand.model_validate_json('{"type":"seek","seconds":NaN}')
    assert room.position_seconds == 0


def test_take_host_and_leave_are_rate_limited(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()                           # alice: 1 of the jam budget
    bob("POST", "/jam/join", json={"code": room["code"]})                  # bob: 1 of his own
    for _ in range(19):                                                    # alice: 2..20
        assert alice("POST", f"/jam/{room['room_id']}/host", json={"member_id": alice.id}).status_code == 204
    assert alice("POST", f"/jam/{room['room_id']}/host", json={"member_id": alice.id}).status_code == 429
    assert bob("POST", f"/jam/{room['room_id']}/leave").status_code == 204    # Bob still has budget left


def test_leave_closes_that_users_socket(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    ticket = alice("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket}&room_id={room['room_id']}") as ws:
        ws.receive_json()
        assert alice("POST", f"/jam/{room['room_id']}/leave").status_code == 204
        assert ws.receive_json() == {"type": "out", "reason": "left"}      # her other device is told why (11)
        with pytest.raises(Exception):
            ws.receive_json()                                              # server closed with 4404
    state = bob("GET", f"/jam/{room['room_id']}").json()
    assert state["host_id"] == bob.id                                      # hostship still passed on


# ---------- command semantics (hub directly, no socket plumbing) ----------

def fresh_room():
    """A hub, a room, and the host's FakeWS registered as a live socket (so broadcasts reach it)."""
    hub = jam.JamHub()
    room = hub.create(uuid4(), "alice", None)
    sender = FakeWS()
    room.sockets[sender] = room.host_id
    return hub, room, sender


@pytest.mark.anyio
async def test_add_to_idle_room_starts_it():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), sender)
    assert room.current.listing.title == "Song 1" and room.is_playing
    assert [e.listing.title for e in room.queue] == ["Song 2"]
    assert sender.last()["type"] == "state"


@pytest.mark.anyio
async def test_add_while_playing_appends():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(2), make_listing(3)]), sender)
    assert room.current.listing.title == "Song 1"
    assert [e.listing.title for e in room.queue] == ["Song 2", "Song 3"]


@pytest.mark.anyio
async def test_add_now_plays_at_once_and_add_next_goes_first():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(3)], placement="next"), sender)
    assert [e.listing.title for e in room.queue] == ["Song 3", "Song 2"]
    room.position_seconds = 50.0
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(4), make_listing(5)], placement="now"), sender)
    assert room.current.listing.title == "Song 4" and room.is_playing and room.position_seconds == 0.0
    assert [e.listing.title for e in room.queue] == ["Song 5", "Song 3", "Song 2"]


@pytest.mark.anyio
async def test_pause_freezes_playhead_and_play_resumes():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1, duration=300)]), sender)
    room.position_seconds = 90.0
    room.position_at = time.time()
    await hub.handle_command(room, room.host_id, JamCommand(type="pause"), sender)
    assert room.is_playing is False and room.position_seconds == pytest.approx(90.0, abs=1)
    before = room.position_seconds
    await hub.handle_command(room, room.host_id, JamCommand(type="play"), sender)
    assert room.is_playing is True and room.position_seconds == pytest.approx(before, abs=1)


@pytest.mark.anyio
async def test_seek_sets_position_and_needs_a_current():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="seek", seconds=42), sender)
    assert sender.last()["type"] == "error"                       # nothing playing
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="seek", seconds=42), sender)
    assert room.position_seconds == 42 and sender.last()["type"] == "state"


@pytest.mark.anyio
async def test_skip_advances_then_empties():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="skip"), sender)
    assert room.current.listing.title == "Song 2" and room.is_playing
    await hub.handle_command(room, room.host_id, JamCommand(type="skip"), sender)
    assert room.current is None and not room.is_playing


@pytest.mark.anyio
async def test_remove_current_promotes_next_remove_other_shrinks():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1), make_listing(2), make_listing(3)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="remove", entry_id=room.queue[0].entry_id), sender)
    assert [e.listing.title for e in room.queue] == ["Song 3"]
    await hub.handle_command(room, room.host_id, JamCommand(type="remove", entry_id=room.current.entry_id), sender)
    assert room.current.listing.title == "Song 3"


@pytest.mark.anyio
async def test_move_reorders_and_jump_plays_now():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add",
        listings=[make_listing(1), make_listing(2), make_listing(3), make_listing(4)]), sender)
    last = room.queue[-1]
    await hub.handle_command(room, room.host_id, JamCommand(type="move", entry_id=last.entry_id, to_index=0), sender)
    assert [e.listing.title for e in room.queue] == ["Song 4", "Song 2", "Song 3"]
    target = room.queue[1]
    await hub.handle_command(room, room.host_id, JamCommand(type="jump", entry_id=target.entry_id), sender)
    assert room.current.listing.title == "Song 2" and room.position_seconds == 0
    assert [e.listing.title for e in room.queue] == ["Song 4", "Song 3"]     # jumped-from song dropped, not requeued


@pytest.mark.anyio
async def test_position_heartbeat_only_from_host():
    hub = jam.JamHub()
    room = hub.create(u := uuid4(), "alice", None)
    other = uuid4()
    room.members[other] = "bob"
    room.join_order.append(other)
    sender, bystander = FakeWS(), FakeWS()
    room.sockets[sender] = u
    room.sockets[bystander] = other
    await hub.handle_command(room, u, JamCommand(type="add", listings=[make_listing(1, duration=300)]), sender)
    room.moved_at -= 10                                      # the song has been playing a while: a report is taken as it is
    await hub.handle_command(room, u, JamCommand(type="position", seconds=100), sender)
    assert room.position_seconds == 100
    assert bystander.last() == {"type": "position", "seconds": pytest.approx(100, abs=2), "is_playing": True}
    await hub.handle_command(room, other, JamCommand(type="position", seconds=50), sender)
    assert room.position_seconds == pytest.approx(100, abs=2)                # rejected, unchanged
    assert sender.sent[-1]["type"] == "error"


@pytest.mark.anyio
async def test_every_member_controls_not_just_host():
    hub = jam.JamHub()
    room = hub.create(uuid4(), "alice", None)
    bob = uuid4()
    room.members[bob] = "bob"
    room.join_order.append(bob)
    sender = FakeWS()
    room.sockets[sender] = bob
    await hub.handle_command(room, bob, JamCommand(type="add", listings=[make_listing(1)]), sender)
    assert room.current.listing.title == "Song 1"                            # non-host started the music
    await hub.handle_command(room, bob, JamCommand(type="pause"), sender)
    assert not room.is_playing


@pytest.mark.anyio
async def test_command_after_leaving_is_rejected():
    hub = jam.JamHub()
    room = hub.create(uuid4(), "alice", None)
    bob = uuid4()
    room.members[bob] = "bob"
    room.join_order.append(bob)
    sender = FakeWS()
    hub.leave(bob, room.id)
    await hub.handle_command(room, bob, JamCommand(type="add", listings=[make_listing(1)]), sender)
    assert sender.last()["type"] == "error" and room.current is None


@pytest.mark.anyio
async def test_queue_full_is_an_error_to_sender_only():
    hub, room, sender = fresh_room()
    numbers = iter(range(10_000))

    async def add(count):
        batch = [make_listing(next(numbers)) for _ in range(count)]
        await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=batch), sender)

    await add(1)                                    # becomes the current song
    for _ in range(jam.MAX_QUEUE // 50):            # a command carries at most 50 listings
        await add(50)
    assert len(room.queue) == jam.MAX_QUEUE
    await add(1)                                    # one past the cap
    assert sender.last()["type"] == "error" and "full" in sender.last()["detail"]
    assert len(room.queue) == jam.MAX_QUEUE


@pytest.mark.anyio
async def test_malformed_and_unknown_commands_answer_the_sender():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="play"), sender)
    assert sender.last() == {"type": "error", "detail": "Nothing to play."}


def test_command_rate_limit_per_member():
    hub = jam.JamHub()
    room = hub.create(uuid4(), "alice", None)
    for _ in range(jam.MAX_COMMANDS):
        assert hub.command_allowed(room, room.host_id)
    assert not hub.command_allowed(room, room.host_id)
    other = uuid4()
    assert hub.command_allowed(room, other)                                 # per member, not per room


def test_playhead_advances_while_playing_and_clamps():
    hub = jam.JamHub()
    room = hub.create(uuid4(), "alice", None)
    room.current = jam.JamQueueEntry(entry_id=uuid4(), listing=make_listing(1, duration=100))
    room.is_playing = True
    room.position_seconds = 90.0
    room.position_at = time.time() - 5
    assert hub.playhead(room) == pytest.approx(95.0, abs=1)
    room.position_at = time.time() - 50
    assert hub.playhead(room) == 100                                        # clamped to duration
    room.is_playing = False
    assert hub.playhead(room) == 90.0                                       # paused: frozen


def test_leave_cleans_code_lookup_and_command_counters():
    hub = jam.JamHub()
    room = hub.create(uuid4(), "alice", None)
    hub.command_allowed(room, room.host_id)
    assert hub.leave(room.host_id, room.id) is None
    assert room.code not in hub._by_code
    assert not any(k[0] == room.id for k in hub._command_hits)


# ---------- every member plays: copies to fall back on, and the host's "only my device" ----------

@pytest.mark.anyio
async def test_add_keeps_each_songs_other_copies_for_the_members():
    hub, room, sender = fresh_room()
    cmd = JamCommand(type="add", listings=[make_listing(1), make_listing(2)],
                     copies=[[make_listing(11), make_listing(12)], []])
    await hub.handle_command(room, room.host_id, cmd, sender)
    assert [c.title for c in room.current.copies] == ["Song 11", "Song 12"]
    assert room.queue[0].copies == []
    state = sender.last()["data"]
    assert [c["title"] for c in state["current"]["copies"]] == ["Song 11", "Song 12"]


@pytest.mark.anyio
async def test_an_app_that_sends_no_copies_still_adds():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    assert room.current.copies == [] and sender.last()["data"]["current"]["copies"] == []


@pytest.mark.anyio
async def test_copies_that_do_not_match_the_songs_are_refused():
    hub, room, sender = fresh_room()
    cmd = JamCommand(type="add", listings=[make_listing(1), make_listing(2)], copies=[[make_listing(11)]])
    await hub.handle_command(room, room.host_id, cmd, sender)
    assert sender.last()["type"] == "error" and room.current is None


def test_a_song_brings_at_most_four_other_copies():
    with pytest.raises(ValueError):
        JamCommand(type="add", listings=[make_listing(1)], copies=[[make_listing(i) for i in range(10, 15)]])


@pytest.mark.anyio
async def test_every_member_plays_until_the_host_chooses_only_their_device():
    hub, room, sender = fresh_room()
    assert hub.state(room).only_host_plays is False
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_plays", on=True), sender)
    assert room.only_host_plays and sender.last()["data"]["only_host_plays"] is True
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_plays", on=False), sender)
    assert not room.only_host_plays and sender.last()["data"]["only_host_plays"] is False


@pytest.mark.anyio
async def test_only_the_host_chooses_where_the_jam_plays():
    hub, room, sender = fresh_room()
    member = uuid4()
    room.members[member] = "bob"
    room.join_order.append(member)
    await hub.handle_command(room, member, JamCommand(type="only_host_plays", on=True), sender)
    assert sender.last()["type"] == "error" and not room.only_host_plays
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_plays"), sender)
    assert sender.last()["type"] == "error" and not room.only_host_plays, "on or off must be said"


@pytest.mark.anyio
async def test_only_host_plays_stays_with_the_room_when_the_host_changes():
    hub, room, sender = fresh_room()
    member = uuid4()
    room.members[member] = "bob"
    room.join_order.append(member)
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_plays", on=True), sender)
    hub.set_host(room.host_id, room.id, member)
    assert room.host_id == member and hub.state(room).only_host_plays


def test_ws_the_apps_messages_for_copies_and_settings_reach_every_member(client):
    """The JSON the Mac and Windows apps send, through the real socket: copies travel with the song to the other member,
    the host's settings reach everyone, and a member's own setting is refused to that member alone."""
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    ticket_a = alice("POST", "/ws-ticket").json()["ticket"]
    ticket_b = bob("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket_a}&room_id={room['room_id']}") as ws_a:
        assert ws_a.receive_json()["data"]["only_host_plays"] is False, "every device plays by default"
        with client.websocket_connect(f"/ws/jam?ticket={ticket_b}&room_id={room['room_id']}") as ws_b:
            ws_b.receive_json()
            ws_a.send_json({"type": "add", "listings": [listing(1)], "copies": [[listing(11), listing(12)]], "placement": "end"})
            for ws in (ws_a, ws_b):
                current = ws.receive_json()["data"]["current"]
                assert [c["title"] for c in current["copies"]] == ["Song 11", "Song 12"]
            ws_b.send_json({"type": "only_host_plays", "on": True})
            assert ws_b.receive_json()["type"] == "error"
            ws_a.send_json({"type": "only_host_plays", "on": True})
            for ws in (ws_a, ws_b):
                assert ws.receive_json()["data"]["only_host_plays"] is True


# ---------- only_host_controls: members add songs; playback and the queue are the host's ----------

def room_with_a_member():
    hub, room, sender = fresh_room()
    member = uuid4()
    room.members[member] = "bob"
    room.join_order.append(member)
    return hub, room, sender, member


@pytest.mark.anyio
async def test_every_member_controls_the_jam_by_default():
    hub, room, sender, member = room_with_a_member()
    assert hub.state(room).only_host_controls is False
    await hub.handle_command(room, member, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), sender)
    await hub.handle_command(room, member, JamCommand(type="skip"), sender)
    assert room.current.listing.title == "Song 2" and sender.last()["type"] == "state"


@pytest.mark.anyio
async def test_with_only_host_controls_a_member_can_add_to_the_queue_and_nothing_else():
    hub, room, sender, member = room_with_a_member()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_controls", on=True), sender)
    assert sender.last()["data"]["only_host_controls"] is True
    entry = room.queue[0].entry_id
    for cmd in [JamCommand(type="play"), JamCommand(type="pause"), JamCommand(type="seek", seconds=30), JamCommand(type="skip"),
                JamCommand(type="jump", entry_id=entry), JamCommand(type="remove", entry_id=entry),
                JamCommand(type="move", entry_id=entry, to_index=0),
                JamCommand(type="add", listings=[make_listing(3)], placement="now"),
                JamCommand(type="add", listings=[make_listing(3)], placement="next")]:
        await hub.handle_command(room, member, cmd, sender)
        assert sender.last()["type"] == "error", cmd.type
    assert room.current.listing.title == "Song 1" and room.is_playing and [e.listing.title for e in room.queue] == ["Song 2"]
    await hub.handle_command(room, member, JamCommand(type="add", listings=[make_listing(3)]), sender)
    assert [e.listing.title for e in room.queue] == ["Song 2", "Song 3"], "adding to the end stays open to everyone"


@pytest.mark.anyio
async def test_the_host_keeps_control_and_only_the_host_changes_the_settings():
    hub, room, sender, member = room_with_a_member()
    await hub.handle_command(room, member, JamCommand(type="only_host_controls", on=True), sender)
    assert sender.last()["type"] == "error" and not room.only_host_controls
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_controls", on=True), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="skip"), sender)
    assert room.current.listing.title == "Song 2", "the host is not locked out"
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_controls", on=False), sender)
    await hub.handle_command(room, member, JamCommand(type="pause"), sender)
    assert not room.is_playing, "turned off: the member controls again"


def test_ws_a_locked_member_is_told_and_the_room_is_unchanged(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    ticket_a = alice("POST", "/ws-ticket").json()["ticket"]
    ticket_b = bob("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket_a}&room_id={room['room_id']}") as ws_a:
        assert ws_a.receive_json()["data"]["only_host_controls"] is False
        with client.websocket_connect(f"/ws/jam?ticket={ticket_b}&room_id={room['room_id']}") as ws_b:
            ws_b.receive_json()
            ws_a.send_json({"type": "only_host_controls", "on": True})
            for ws in (ws_a, ws_b):
                assert ws.receive_json()["data"]["only_host_controls"] is True
            ws_b.send_json({"type": "skip"})
            assert ws_b.receive_json() == {"type": "error", "detail": "The host controls this jam. You can add songs to the queue."}


# ---------- across a restart (#31) ----------

def snapshot_after(hub: jam.JamHub, seconds_away: float) -> list:
    """The hub's rooms as saved, with the server away for this long before they are read back."""
    return [(room_id, {**state, "saved_at": state["saved_at"] - seconds_away}) for room_id, state in hub.snapshot()]


@pytest.mark.anyio
async def test_a_room_comes_back_as_it_was_after_a_restart():
    hub = jam.JamHub()
    room = hub.create(alice := uuid4(), "alice", "Friday")
    room.members[bob := uuid4()] = "bob"
    room.join_order.append(bob)
    room.only_host_controls = True
    await hub.handle_command(room, alice, JamCommand(type="add", listings=[make_listing(1, 300), make_listing(2)]), FakeWS())
    await hub.handle_command(room, alice, JamCommand(type="seek", seconds=100), FakeWS())

    restarted = jam.JamHub()
    restarted.restore(snapshot_after(hub, 4))                                # a deploy: about 4 s away
    back = restarted.require(room.id, bob)
    assert (back.code, back.name, back.host_id, back.members, back.join_order) == (room.code, "Friday", alice, room.members, [alice, bob])
    assert restarted.state(back).model_dump(include={"current", "queue", "only_host_controls"}) == \
           hub.state(room).model_dump(include={"current", "queue", "only_host_controls"})        # as the apps see it
    assert back.is_playing and restarted.playhead(back) == pytest.approx(104, abs=1)   # the players never stopped
    assert restarted.join(uuid4(), "carol", room.code)[0] is back           # its code still works


@pytest.mark.anyio
async def test_a_room_away_for_long_waits_paused_where_it_was():
    hub = jam.JamHub()
    room = hub.create(alice := uuid4(), "alice", None)
    await hub.handle_command(room, alice, JamCommand(type="add", listings=[make_listing(1, 300)]), FakeWS())
    await hub.handle_command(room, alice, JamCommand(type="seek", seconds=100), FakeWS())
    restarted = jam.JamHub()
    restarted.restore(snapshot_after(hub, jam.RESUME_WITHIN + 1))
    back = restarted.require(room.id, alice)
    assert not back.is_playing and restarted.playhead(back) == pytest.approx(100, abs=1)


def test_a_room_idle_too_long_is_not_reopened():
    hub = jam.JamHub()
    room = hub.create(alice := uuid4(), "alice", None)
    room.touched_at -= jam.ROOM_IDLE_SECONDS - 30                         # 30 s of its idle time left
    restarted = jam.JamHub()
    restarted.restore(snapshot_after(hub, 60))                               # the time away counts as idle
    assert restarted.get(room.id) is None


def test_open_jams_survive_the_server_restarting(monkeypatch):
    monkeypatch.setattr(db, "DATABASE_URL", TEST_URL)
    from music_backend.main import app
    with TestClient(app) as first:
        alice, bob = Person(first), Person(first)
        room = alice("POST", "/jam", json={"name": "Friday"}).json()
        bob("POST", "/jam/join", json={"code": room["code"]})
    # the server stopped, saving its rooms; it starts again and reads them back
    with TestClient(app) as again:
        r = again.get(f"/jam/{room['room_id']}", headers={"Authorization": f"Bearer {bob.token}"})
        assert r.status_code == 200
        assert {m["username"] for m in r.json()["members"]} == {alice.username, bob.username}
        assert r.json()["host_id"] == alice.id and r.json()["name"] == "Friday"


# ---------- the scenarios of docs/jam.md (the same list runs in jam_test.dart and the Mac's NN_SELFTEST_JAM) ----------

def song(i: int, seconds: float = 0, playing: bool = True, duration: int = 200, copies: tuple[int, ...] = ()) -> dict:
    """The song on screen as an app sends it with a start or a join."""
    return {"listing": listing(i, duration), "copies": [listing(c) for c in copies], "seconds": seconds, "playing": playing}


def two_people_in_a_room(hub: jam.JamHub) -> tuple[jam.Room, UUID, UUID, FakeWS, FakeWS]:
    """A room with a host and a member, each with a live socket."""
    room = hub.create(host := uuid4(), "alice", None)
    room.members[member := uuid4()] = "bob"
    room.join_order.append(member)
    host_ws, member_ws = FakeWS(), FakeWS()
    room.sockets[host_ws] = host
    room.sockets[member_ws] = member
    return room, host, member, host_ws, member_ws


def test_1_a_jam_started_with_a_song_playing_starts_with_it_where_it_was(client):
    alice = Person(client)
    room = alice("POST", "/jam", json={"song": song(1, seconds=61, copies=(2,))}).json()
    assert room["current"]["listing"]["id"] == "jam-1" and [c["id"] for c in room["current"]["copies"]] == ["jam-2"]
    assert room["is_playing"] is True and room["position_seconds"] == pytest.approx(61, abs=1)
    paused = alice("POST", "/jam", json={"song": song(3, seconds=30, playing=False)}).json()
    assert paused["is_playing"] is False and paused["position_seconds"] == 30, "a paused song comes in paused"
    assert alice("POST", "/jam", json={}).json()["current"] is None, "nothing on screen: an empty room"


def test_2_joining_an_empty_room_brings_your_song_and_a_room_with_one_keeps_its_own(client):
    alice, bob, carol = Person(client), Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    ticket = alice("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket}&room_id={room['room_id']}") as ws:
        ws.receive_json()
        joined = bob("POST", "/jam/join", json={"code": room["code"], "song": song(5, seconds=40)}).json()
        assert joined["current"]["listing"]["id"] == "jam-5" and joined["position_seconds"] == pytest.approx(40, abs=1)
        assert ws.receive_json()["data"]["current"]["listing"]["id"] == "jam-5", "the host hears it at once"
        again = carol("POST", "/jam/join", json={"code": room["code"], "song": song(6)}).json()
        assert again["current"]["listing"]["id"] == "jam-5", "a room with a song keeps it"
        assert again["position_seconds"] == pytest.approx(40, abs=2)


def test_a_song_at_no_place_is_refused():
    for bad in (float("nan"), float("inf"), -1):
        with pytest.raises(ValueError):
            JamSong.model_validate(song(1, seconds=bad))


@pytest.mark.anyio
async def test_3_4_5_play_pause_seek_and_next_by_a_member_reach_everyone():
    hub = jam.JamHub()
    room, host, member, host_ws, member_ws = two_people_in_a_room(hub)
    await hub.handle_command(room, host, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), host_ws)
    for cmd, check in [(JamCommand(type="pause"), lambda: not room.is_playing),
                       (JamCommand(type="play"), lambda: room.is_playing),
                       (JamCommand(type="seek", seconds=90), lambda: hub.playhead(room) == pytest.approx(90, abs=1)),
                       (JamCommand(type="skip"), lambda: room.current.listing.title == "Song 2")]:
        await hub.handle_command(room, member, cmd, member_ws)
        assert check(), cmd.type
        assert host_ws.last()["type"] == member_ws.last()["type"] == "state"


@pytest.mark.anyio
async def test_5_previous_early_in_a_song_plays_the_last_one_again_and_later_restarts():
    hub = jam.JamHub()
    room, host, member, host_ws, member_ws = two_people_in_a_room(hub)
    await hub.handle_command(room, host, JamCommand(type="add", listings=[make_listing(i) for i in (1, 2, 3)]), host_ws)
    await hub.handle_command(room, member, JamCommand(type="skip"), member_ws)             # Song 2; Song 1 played
    room.position_seconds = 40.0                                                           # well into Song 2
    await hub.handle_command(room, member, JamCommand(type="previous"), member_ws)
    assert room.current.listing.title == "Song 2" and hub.playhead(room) < 1                # restarted
    await hub.handle_command(room, member, JamCommand(type="previous"), member_ws)         # within 3 s: back one
    assert room.current.listing.title == "Song 1" and room.is_playing and hub.playhead(room) < 1
    assert [e.listing.title for e in room.queue] == ["Song 2", "Song 3"]                    # Next comes back to it
    assert host_ws.last()["type"] == member_ws.last()["type"] == "state"
    await hub.handle_command(room, member, JamCommand(type="previous"), member_ws)         # nothing before: restarts
    assert room.current.listing.title == "Song 1"


@pytest.mark.anyio
async def test_a_removed_song_is_not_gone_back_to_and_jump_and_play_now_are():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(i) for i in (1, 2, 3, 4)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="remove", entry_id=room.current.entry_id), sender)
    assert room.played == []
    await hub.handle_command(room, room.host_id, JamCommand(type="jump", entry_id=room.queue[-1].entry_id), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(5)], placement="now"), sender)
    assert [e.listing.title for e in room.played] == ["Song 2", "Song 4"]


def test_a_room_keeps_its_last_fifty_songs_and_takes_them_across_a_restart():
    hub, room, _ = fresh_room()
    room.current = jam.JamQueueEntry(entry_id=uuid4(), listing=make_listing(0))
    room.queue = [jam.JamQueueEntry(entry_id=uuid4(), listing=make_listing(i)) for i in range(1, 61)]
    for _ in range(60):
        hub._advance(room)
    assert len(room.played) == jam.MAX_PLAYED and room.played[-1].listing.title == "Song 59"
    restarted = jam.JamHub()
    restarted.restore(snapshot_after(hub, 4))
    assert [e.entry_id for e in restarted.get(room.id).played] == [e.entry_id for e in room.played]


@pytest.mark.anyio
async def test_the_hosts_report_reaches_the_members_and_not_the_host():
    hub = jam.JamHub()
    room, host, member, host_ws, member_ws = two_people_in_a_room(hub)
    await hub.handle_command(room, host, JamCommand(type="add", listings=[make_listing(1)]), host_ws)
    sent_to_host = len(host_ws.sent)
    room.moved_at -= 10                                      # the song has been playing a while
    await hub.handle_command(room, host, JamCommand(type="position", seconds=30), host_ws)
    assert member_ws.last() == {"type": "position", "seconds": pytest.approx(30, abs=1), "is_playing": True}
    assert len(host_ws.sent) == sent_to_host, "its own place is the one thing the host never needs"


@pytest.mark.anyio
async def test_6_the_first_ended_near_the_end_moves_the_room_on_and_the_rest_do_nothing():
    hub = jam.JamHub()
    room, host, member, host_ws, member_ws = two_people_in_a_room(hub)
    await hub.handle_command(room, host, JamCommand(type="add", listings=[make_listing(1, 200), make_listing(2)]), host_ws)
    first = room.current.entry_id
    sent = len(member_ws.sent)
    await hub.handle_command(room, member, JamCommand(type="ended", entry_id=first), member_ws)
    assert room.current.entry_id == first, "far from the end (a copy that failed on one device): the room plays on"
    assert len(member_ws.sent) == sent, "and nothing is answered"
    room.position_seconds, room.position_at = 198.5, time.time()             # the room's clock: 1.5 s left
    await hub.handle_command(room, member, JamCommand(type="ended", entry_id=first), member_ws)
    assert room.current.listing.title == "Song 2" and room.is_playing and hub.playhead(room) < 1, \
        "the member's song ended first: the host's app is not waited for"
    sent = len(host_ws.sent)
    await hub.handle_command(room, host, JamCommand(type="ended", entry_id=first), host_ws)
    assert room.current.listing.title == "Song 2" and len(host_ws.sent) == sent, "a late one changes nothing"


@pytest.mark.anyio
async def test_6_the_hosts_early_ended_moves_the_room_and_a_members_does_not():
    """Every copy shorter than the listing says (a radio edit, YouTube Music copies of a JioSaavn listing): every end
    comes early. The host's player is the room's clock, so its end moves the room; a member's alone would not."""
    hub = jam.JamHub()
    room, host, member, host_ws, member_ws = two_people_in_a_room(hub)
    await hub.handle_command(room, host, JamCommand(type="add", listings=[make_listing(1, 200), make_listing(2)]), host_ws)
    first = room.current.entry_id
    room.position_seconds, room.position_at = 190.0, time.time()             # 10 s before the listed end
    await hub.handle_command(room, member, JamCommand(type="ended", entry_id=first), member_ws)
    assert room.current.entry_id == first, "a member's shorter copy cannot cut the song for the others"
    await hub.handle_command(room, host, JamCommand(type="ended", entry_id=first), host_ws)
    assert room.current.listing.title == "Song 2" and room.is_playing, "the host's end moves the room: it does not stick"
    await hub.handle_command(room, host, JamCommand(type="ended", entry_id=first), host_ws)
    assert room.current.listing.title == "Song 2", "an end reported twice moves the room once"


@pytest.mark.anyio
async def test_ended_with_no_known_length_moves_on_and_is_open_to_a_member_the_host_controls():
    hub = jam.JamHub()
    room, host, member, host_ws, member_ws = two_people_in_a_room(hub)
    room.only_host_controls = True
    await hub.handle_command(room, host, JamCommand(type="add", listings=[make_listing(1), make_listing(2)]), host_ws)
    room.current.listing.duration = 0                                        # a listing that gave no length
    await hub.handle_command(room, member, JamCommand(type="ended", entry_id=room.current.entry_id), member_ws)
    assert room.current.listing.title == "Song 2"


def test_7_the_host_leaving_makes_the_next_member_host_and_tells_everyone(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    ticket = bob("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket}&room_id={room['room_id']}") as ws:
        ws.receive_json()
        assert alice("POST", f"/jam/{room['room_id']}/leave").status_code == 204
        data = ws.receive_json()["data"]
        assert data["host_id"] == bob.id and [m["username"] for m in data["members"]] == [bob.username]


def test_11_a_removed_member_is_told_and_their_socket_closes(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={}).json()
    bob("POST", "/jam/join", json={"code": room["code"]})
    ticket = bob("POST", "/ws-ticket").json()["ticket"]
    with client.websocket_connect(f"/ws/jam?ticket={ticket}&room_id={room['room_id']}") as ws:
        ws.receive_json()
        assert alice("DELETE", f"/jam/{room['room_id']}/members/{bob.id}").status_code == 204
        assert ws.receive_json() == {"type": "out", "reason": "removed"}
        with pytest.raises(Exception):
            ws.receive_json()                                                # closed: it used to stay open, silent
    assert bob("GET", f"/jam/{room['room_id']}").status_code == 404


# ---------- the start beat (19 Dec 2026) ----------
# The room's clock used to start the moment the server took the command, while every device then spent 1 to 3 s loading
# the song: each started where the clock had got to, so everyone missed the first seconds, each a different amount.
# Now a song that starts from its beginning starts a beat later (`starts_in` says how long), and a device that has
# loaded it by then plays it from 0:00 on the beat.

def state_of(sender) -> dict:
    return sender.last()["data"]


@pytest.mark.anyio
async def test_a_song_that_starts_from_its_beginning_waits_a_beat_for_every_device_to_load():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    state = state_of(sender)
    assert state["is_playing"] is True and state["position_seconds"] == 0
    assert state["starts_in"] == pytest.approx(jam.START_LEAD, abs=0.3)


@pytest.mark.anyio
async def test_the_playhead_holds_at_zero_through_the_beat_and_runs_after_it():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    room.position_at -= 1.0                                                  # a second later: half the beat is left
    assert hub.playhead(room) == 0
    assert hub.state(room).starts_in == pytest.approx(jam.START_LEAD - 1.0, abs=0.3)
    room.position_at -= jam.START_LEAD                                       # the beat is over, and one second more
    assert hub.playhead(room) == pytest.approx(1.0, abs=0.3)
    assert hub.state(room).starts_in == 0


@pytest.mark.anyio
@pytest.mark.parametrize("how", ["skip", "previous", "jump", "now", "ended", "remove"])
async def test_every_way_a_new_song_begins_has_the_beat(how):
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1), make_listing(2), make_listing(3)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="skip"), sender)   # 2 plays, 1 is history
    room.position_at -= 100                                                  # well into song 2, the beat long over
    assert hub.state(room).starts_in == 0
    command = {
        "skip": JamCommand(type="skip"),
        "jump": JamCommand(type="jump", entry_id=room.queue[0].entry_id),
        "now": JamCommand(type="add", listings=[make_listing(9)], placement="now"),
        "ended": JamCommand(type="ended", entry_id=room.current.entry_id),
        "remove": JamCommand(type="remove", entry_id=room.current.entry_id),
        "previous": JamCommand(type="previous"),
    }[how]
    if how == "previous":
        room.position_at = time.time()                                       # within the first 3 s: the last song again
        room.position_seconds = 1.0
    title_before = room.current.listing.title
    await hub.handle_command(room, room.host_id, command, sender)
    assert room.current.listing.title != title_before, how
    assert state_of(sender)["starts_in"] == pytest.approx(jam.START_LEAD, abs=0.3), how
    assert state_of(sender)["position_seconds"] == 0, how


@pytest.mark.anyio
async def test_the_same_song_again_seek_pause_and_play_need_no_beat_because_every_device_has_the_song():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    room.position_at -= 100
    await hub.handle_command(room, room.host_id, JamCommand(type="previous"), sender)   # nothing before it: restarts
    assert state_of(sender)["starts_in"] == 0 and state_of(sender)["position_seconds"] == pytest.approx(0, abs=0.3)
    await hub.handle_command(room, room.host_id, JamCommand(type="seek", seconds=42), sender)
    assert state_of(sender)["starts_in"] == 0 and state_of(sender)["position_seconds"] == pytest.approx(42, abs=0.3)
    await hub.handle_command(room, room.host_id, JamCommand(type="pause"), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="play"), sender)
    assert state_of(sender)["starts_in"] == 0 and state_of(sender)["position_seconds"] == pytest.approx(42, abs=0.3)


@pytest.mark.anyio
async def test_pausing_in_the_beat_holds_the_song_at_its_start_and_playing_goes_at_once():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="pause"), sender)
    assert state_of(sender)["is_playing"] is False and state_of(sender)["position_seconds"] == 0
    assert state_of(sender)["starts_in"] == 0, "a paused room is not about to start"
    await hub.handle_command(room, room.host_id, JamCommand(type="play"), sender)
    assert state_of(sender)["is_playing"] is True and state_of(sender)["starts_in"] == 0


def test_a_jam_started_or_joined_with_a_song_on_screen_has_no_beat_the_song_is_already_playing(client):
    alice, bob = Person(client), Person(client)
    room = alice("POST", "/jam", json={"song": song(1, seconds=61)}).json()
    assert room["starts_in"] == 0 and room["position_seconds"] == pytest.approx(61, abs=1)
    empty = alice("POST", "/jam", json={}).json()
    joined = bob("POST", "/jam/join", json={"code": empty["code"], "song": song(5, seconds=40)}).json()
    assert joined["starts_in"] == 0 and joined["position_seconds"] == pytest.approx(40, abs=1)


# ---------- a report that crossed a control on the way (19 Dec 2026) ----------
# The host's app reports its place every 15 s. One sent just before the room moved (someone's seek, a skip) reaches the
# server just after, carrying the place from before it: taken at its word it put the room back where it had been, and the
# seek was undone for everyone ("controls fight"). The server knows when the room last moved, so it drops a report that
# arrives within STALE_REPORT of it: a report is only a correction, and the next one comes in 15 s.

@pytest.mark.anyio
@pytest.mark.parametrize("move", [
    JamCommand(type="seek", seconds=200),
    JamCommand(type="pause"),
    JamCommand(type="skip"),
    JamCommand(type="previous"),
])
async def test_a_report_that_crossed_a_control_is_dropped(move):
    hub, room, sender = fresh_room()
    other = uuid4()
    room.members[other] = "bob"
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(i, duration=300) for i in (1, 2)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="seek", seconds=50), sender)
    room.moved_at -= 10                                      # long enough ago: that seek is not what is being tested
    await hub.handle_command(room, other, move, sender)      # a member moves the room
    if move.type == "pause":
        await hub.handle_command(room, other, JamCommand(type="play"), sender)
    before = (room.position_seconds, room.position_at, room.current.entry_id)
    await hub.handle_command(room, room.host_id, JamCommand(type="position", seconds=50), sender)   # the host's, from before
    assert (room.position_seconds, room.position_at, room.current.entry_id) == before


@pytest.mark.anyio
async def test_a_report_after_the_window_is_taken_as_before(monkeypatch):
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1, duration=300)]), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="seek", seconds=200), sender)
    room.moved_at -= jam.STALE_REPORT + 0.5
    await hub.handle_command(room, room.host_id, JamCommand(type="position", seconds=207), sender)
    assert room.position_seconds == 207


@pytest.mark.anyio
async def test_commands_that_do_not_move_the_playhead_leave_the_reports_alone():
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1, duration=300)]), sender)
    room.moved_at -= 10
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(2)]), sender)     # to the queue's end
    await hub.handle_command(room, room.host_id, JamCommand(type="only_host_plays", on=True), sender)
    await hub.handle_command(room, room.host_id, JamCommand(type="position", seconds=100), sender)
    assert room.position_seconds == 100, "a song added to the queue does not make the next report wait"


@pytest.mark.anyio
async def test_a_host_who_keeps_seeking_still_moves_the_room():
    """Dropping reports must never drop commands: only the heartbeat waits."""
    hub, room, sender = fresh_room()
    await hub.handle_command(room, room.host_id, JamCommand(type="add", listings=[make_listing(1, duration=300)]), sender)
    for seconds in (20, 40, 60):
        await hub.handle_command(room, room.host_id, JamCommand(type="seek", seconds=seconds), sender)
        assert room.position_seconds == seconds


# ---------- 29 Dec: whose songs come next. The starter's music kept playing: autoplay had lined up ten songs
# from the first one, and they stayed ahead of what anyone put on after; and a song tapped in a playlist came alone ----------

def named(*ids) -> list[ListingIn]:
    return [make_listing(i) for i in ids]


def queue(room) -> list[tuple[str, str]]:
    return [(e.listing.id.removeprefix("jam-"), e.origin) for e in room.queue]


async def room_with_autoplay(*ids):
    """A host and a member in a room playing song 0, and autoplay's songs `ids` after it."""
    hub = jam.JamHub()
    room, host, member, host_ws, member_ws = two_people_in_a_room(hub)
    await hub.handle_command(room, host, JamCommand(type="add", listings=named(0)), host_ws)
    hub.offered(host, room, [f"jiosaavn:jam-{i}" for i in ids])
    await hub.handle_command(room, host, JamCommand(type="add", listings=named(*ids)), host_ws)
    return hub, room, host, member, host_ws, member_ws


@pytest.mark.anyio
async def test_the_room_knows_which_songs_autoplay_added_and_who_added_the_rest():
    hub, room, host, member, _, member_ws = await room_with_autoplay(1, 2)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(9)), member_ws)
    assert room.current.origin == "person" and room.current.added_by == host
    assert room.queue[0].added_by == member and room.queue[0].origin == "person"
    assert hub.state(room).model_dump(mode="json")["queue"][1]["origin"] == "autoplay"


@pytest.mark.anyio
async def test_a_song_someone_adds_comes_before_autoplays_and_sends_them_away():
    """One is kept, so the room never falls silent while the host's app asks for songs that follow the new one. It is the last:
    the app asks once per last song, and may have asked after an earlier one."""
    hub, room, host, member, host_ws, member_ws = await room_with_autoplay(1, 2, 3, 4)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(9)), member_ws)
    assert queue(room) == [("9", "person"), ("4", "autoplay")]
    hub.offered(host, room, ["jiosaavn:jam-11", "jiosaavn:jam-12"])
    await hub.handle_command(room, host, JamCommand(type="add", listings=named(11, 12)), host_ws)
    assert queue(room) == [("9", "person"), ("11", "autoplay"), ("12", "autoplay")], "the old one has gone"


@pytest.mark.anyio
async def test_a_song_someone_puts_on_now_turns_the_jam_to_it():
    hub, room, _, member, _, member_ws = await room_with_autoplay(1, 2, 3, 4)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(9), placement="now"), member_ws)
    assert room.current.listing.id == "jam-9" and queue(room) == [("4", "autoplay")]


@pytest.mark.anyio
async def test_an_answer_that_was_on_its_way_when_someone_chose_a_song_does_not_fill_the_queue():
    hub, room, host, member, host_ws, member_ws = await room_with_autoplay(1)
    hub.offered(host, room, ["jiosaavn:jam-2", "jiosaavn:jam-3", "jiosaavn:jam-4"])
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(9), placement="now"), member_ws)
    await hub.handle_command(room, host, JamCommand(type="add", listings=named(2, 3, 4)), host_ws)
    assert queue(room) == [("4", "autoplay")], "one, and the host's app asks again for songs that follow 9"
    hub.offered(host, room, ["jiosaavn:jam-11", "jiosaavn:jam-12"])
    await hub.handle_command(room, host, JamCommand(type="add", listings=named(11, 12)), host_ws)
    assert queue(room) == [("11", "autoplay"), ("12", "autoplay")]


@pytest.mark.anyio
async def test_with_the_hosts_app_gone_autoplays_songs_stay():
    hub, room, _, member, host_ws, member_ws = await room_with_autoplay(1, 2, 3)
    hub.unregister(host_ws)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(9)), member_ws)
    assert queue(room) == [("9", "person"), ("1", "autoplay"), ("2", "autoplay"), ("3", "autoplay")]


@pytest.mark.anyio
async def test_autoplay_going_on_keeps_what_it_had():
    hub, room, host, _, host_ws, _ = await room_with_autoplay(1, 2)
    hub.offered(host, room, ["jiosaavn:jam-3"])
    await hub.handle_command(room, host, JamCommand(type="add", listings=named(3)), host_ws)
    assert queue(room) == [("1", "autoplay"), ("2", "autoplay"), ("3", "autoplay")]


@pytest.mark.anyio
async def test_a_song_the_host_adds_by_hand_is_the_hosts():
    hub, room, host, _, host_ws, _ = await room_with_autoplay(1, 2)
    await hub.handle_command(room, host, JamCommand(type="add", listings=named(1)), host_ws)
    assert queue(room)[0] == ("1", "person")


@pytest.mark.anyio
async def test_a_song_tapped_in_a_playlist_goes_on_with_the_playlist_after_what_people_asked_for():
    hub, room, _, member, _, member_ws = await room_with_autoplay(1, 2)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(9)), member_ws)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(20, 21, 22), placement="now", rest_of_list=True), member_ws)
    assert room.current.listing.id == "jam-20"
    assert queue(room) == [("9", "person"), ("21", "list"), ("22", "list"), ("2", "autoplay")]
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(8)), member_ws)
    assert queue(room)[:2] == [("9", "person"), ("8", "person")], "what people add plays before the list goes on"
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(30, 31), placement="now", rest_of_list=True), member_ws)
    assert queue(room) == [("9", "person"), ("8", "person"), ("31", "list"), ("2", "autoplay")], "another list takes its place"


@pytest.mark.anyio
async def test_a_long_list_is_cut_to_what_fits_not_refused():
    hub, room, _, member, _, member_ws = await room_with_autoplay()
    for start in range(0, jam.MAX_QUEUE - 10, 10):
        await hub.handle_command(room, member, JamCommand(type="add", listings=named(*range(100 + start, 110 + start))), member_ws)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(*range(50)), placement="now", rest_of_list=True), member_ws)
    assert len(room.queue) == jam.MAX_QUEUE and member_ws.last()["type"] == "state"


@pytest.mark.anyio
async def test_a_song_of_autoplays_moved_up_by_hand_is_someones_and_stays():
    hub, room, _, member, _, member_ws = await room_with_autoplay(1, 2, 3)
    await hub.handle_command(room, member, JamCommand(type="move", entry_id=room.queue[2].entry_id, to_index=0), member_ws)
    await hub.handle_command(room, member, JamCommand(type="add", listings=named(9)), member_ws)
    assert queue(room) == [("3", "person"), ("9", "person"), ("2", "autoplay")]


def test_what_a_jam_should_follow_is_the_last_song_someone_chose_and_the_others_choices():
    hub = jam.JamHub()
    room, host, member, *_ = two_people_in_a_room(hub)
    entry = lambda i, who, origin="person": jam.JamQueueEntry(entry_id=uuid4(), listing=make_listing(i), added_by=who, origin=origin)
    room.played = [entry(1, member), entry(2, host), entry(3, host)]
    room.current, room.queue = entry(4, host), [entry(5, host, "autoplay")]
    assert [e.listing.id for e in jam.JamHub.chosen(room)] == ["jam-4", "jam-1", "jam-3", "jam-2"]
    assert hub.hosting(host, {"jiosaavn:jam-4"}) is room and hub.hosting(host, {"jiosaavn:jam-77"}) is None
    assert hub.hosting(member, {"jiosaavn:jam-4"}) is None, "only the host's app asks for the room"
