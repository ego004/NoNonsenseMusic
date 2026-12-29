"""Provide jam rooms: listening together. Every member's device plays the room's song in step and every member
controls it. Two host settings, both off by default: only_host_plays (the room plays on the host's device alone) and
only_host_controls (members only add songs; playback and the queue are the host's).

The room is stateless about audio: it keeps listings, the same data the apps already have from
search, and never a song id or a URL. Each member's player plays a listing through /play like any other song;
the room tracks only who is host, what is current, the queue, and where the playhead is. Rooms live
in this process's memory (app.state.jams): a position that moves every second is not worth a table.
They are written to the database only when the server stops, and read back when it starts (save_rooms,
load_rooms): every deploy restarts it, and a restart used to end every jam (#31). A control command mutates the
room synchronously, then broadcasts the new state over every member's WebSocket. No lock is needed:
the event loop runs one command at a time, and the mutation has no await inside it.

What the room does, and what each app does with it, is written once, for the server and both apps: docs/jam.md.
"""
import logging
import asyncio
import secrets
import time
from dataclasses import dataclass, field
from uuid import UUID, uuid4

from fastapi import WebSocket
from psycopg import AsyncConnection
from psycopg.types.json import Jsonb

from music_backend.models import JamCommand, JamMember, JamQueueEntry, JamSong, JamState

logger = logging.getLogger(__name__)

MAX_QUEUE = 200            # one person's queue, not a server-wide archive
MAX_COMMANDS = 60          # per member per room per minute: a human cannot usefully exceed ~2/s
# a command is a few hundred bytes; the largest legitimate one is 50 songs with up to 4 other copies each (about 120 KB).
# Below the deployment's uvicorn --ws-max-size (256 KB)
MAX_FRAME_BYTES = 192 * 1024
COMMAND_WINDOW = 60.0
MAX_ROOMS_PER_USER = 20
# A song that starts from its beginning starts this long after the room says so (19 Dec 2026). Every device has to load
# it first (1 to 3 s: a stream address, then the first bytes), and with the clock running from the command each one
# started where the clock had got to, so everyone missed the opening seconds, each by a different amount. A device that
# is ready sooner waits, and the others start in step; one slower than this still starts where the room is, as before.
# Below the apps' 2.5 s seek tolerance, so an app that does not know about it (an older one) is not pulled back.
START_LEAD = 2.0
# The host's app reports its place every 15 s. A report sent before it heard of the last seek or skip arrives after it, with
# the place from before; so one that arrives within this many seconds of the room moving is dropped. A round trip is under
# a second on a good line and a few on a bad one; the next report is 15 s away, so waiting costs nothing.
STALE_REPORT = 3.0
ROOM_IDLE_SECONDS = 2 * 60 * 60
MAX_SOCKETS_PER_USER = 5
SEND_TIMEOUT = 3.0
# with only_host_controls on, what a member may not do (an add is allowed, at the end of the queue)
MEMBER_LOCKED = {"play", "pause", "seek", "skip", "previous", "remove", "move", "jump"}
CODE_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"   # no l/1/0/o: a code read aloud or typed must not fail
# seconds: a room that was playing when the server stopped plays on if the server is back this soon. The members'
# players never stopped (a deploy takes about 4 s, 14 Oct), so the playhead counts the time between; after longer, the
# room waits, paused where it was
RESUME_WITHIN = 60
# seconds: a member's `ended` moves the room on only this close to the song's end by the room's clock. Every member's app
# sends one when the song ends there, so the room no longer waits for the host's app (gone, or hung as in #28); and a
# member's copy a second or two shorter than the host's (YouTube's video against YouTube Music's song) cannot cut the song
# for the others. The host's is taken whatever the playhead: its player is the room's clock, and when every copy is
# shorter than the listing says (a radio edit, YouTube Music copies of a JioSaavn listing) only the host's end moves on
END_WITHIN = 3.0
MAX_PLAYED = 50            # the songs a room keeps for Previous, newest last
# seconds: Previous this early in a song plays the last song again; later, it restarts the song (docs/jam.md, Previous)
PREVIOUS_WITHIN = 3.0


# the order the queue plays in, whatever order it was added in: what people ask for, the list someone put on, autoplay
ORDER = {"person": 0, "list": 1, "autoplay": 2}


class RoomNotFound(Exception):
    """Raised when no room matches the given id or code."""

class NotAMember(Exception):
    """Raised when the user is not on the room's member list."""


class RoomLimit(Exception):
    """Raised when creating another room would exceed one user's small active-room cap."""


class NotHost(Exception):
    """Raised when a member attempts a host-only room action."""


class SocketLimit(Exception):
    """Raised when a user opens too many simultaneous jam channels."""


@dataclass
class Room:
    id: UUID
    code: str
    name: str | None
    host_id: UUID
    members: dict[UUID, str]                       # user_id -> username
    join_order: list[UUID]                         # hostship succession: next here inherits
    current: JamQueueEntry | None = None
    is_playing: bool = False
    position_seconds: float = 0.0
    position_at: float = field(default_factory=time.time)
    queue: list[JamQueueEntry] = field(default_factory=list)
    played: list[JamQueueEntry] = field(default_factory=list)      # what Previous goes back to, newest last
    sockets: dict[WebSocket, UUID] = field(default_factory=dict)   # socket -> user_id
    only_host_plays: bool = False                  # the host's device plays the room alone; the others follow silently
    only_host_controls: bool = False               # members may only add songs to the end of the queue
    touched_at: float = field(default_factory=time.monotonic)
    moved_at: float = 0.0                          # when a command last moved the playhead (STALE_REPORT)
    offered: set[str] = field(default_factory=set)  # "source:id" of the songs autoplay last gave the host's app to add
    turned: bool = False                           # someone chose a song since autoplay's were added: they follow an older one
    late: bool = False                             # and since the host's app was given `offered`


class JamHub:
    """Hold every room in this process. Not thread-safe: only the event loop touches it."""

    def __init__(self) -> None:
        self._rooms: dict[UUID, Room] = {}
        self._by_code: dict[str, UUID] = {}
        self._command_hits: dict[tuple[UUID, UUID], list[float]] = {}   # (room, user) -> timestamps

    # ---- lifecycle ----

    def create(self, user_id: UUID, username: str, name: str | None, song: JamSong | None = None) -> Room:
        """Open a room with its creator as host and only member, and the song on their screen as its first, if any."""
        self._discard_expired()
        if sum(user_id in room.members for room in self._rooms.values()) >= MAX_ROOMS_PER_USER:
            raise RoomLimit()
        code = self._fresh_code()
        room = Room(id=uuid4(), code=code, name=name, host_id=user_id,
                    members={user_id: username}, join_order=[user_id])
        self._rooms[room.id] = room
        self._by_code[code] = room.id
        if song is not None:
            self._take(room, song, user_id)
        return room

    def get(self, room_id: UUID) -> Room | None:
        self._discard_expired()
        return self._rooms.get(room_id)

    def require(self, room_id: UUID, user_id: UUID) -> Room:
        """Return the room, or raise RoomNotFound if it is absent or the user is not a member."""
        self._discard_expired()
        room = self._rooms.get(room_id)
        if room is None or user_id not in room.members:
            raise RoomNotFound()
        self.touch(room)
        return room

    def join(self, user_id: UUID, username: str, code: str, song: JamSong | None = None) -> tuple[Room, bool]:
        """Add a member to the room whose code matches, ignoring case and surrounding space. A room with no song takes
        the one on the joiner's screen. Return the room and whether it changed (a new member, or the song).

        Raise RoomNotFound when no room has the code.
        """
        self._discard_expired()
        room_id = self._by_code.get(code.strip().lower())
        room = self._rooms.get(room_id) if room_id else None
        if room is None:
            raise RoomNotFound()
        added = user_id not in room.members
        if added:
            room.members[user_id] = username
            room.join_order.append(user_id)
        took = song is not None and room.current is None
        if took:
            self._take(room, song, user_id)
        self.touch(room)
        return room, added or took

    @staticmethod
    def _take(room: Room, song: JamSong, user_id: UUID) -> None:
        """Make `song` the room's current song, at its second, playing or paused as it was on the screen it came from."""
        room.current = JamQueueEntry(entry_id=uuid4(), listing=song.listing, copies=list(song.copies), added_by=user_id)
        duration = song.listing.duration
        room.position_seconds = min(song.seconds, duration) if duration > 0 else song.seconds
        room.position_at = time.time()
        room.is_playing = song.playing

    def leave(self, user_id: UUID, room_id: UUID) -> Room | None:
        """Remove a member from a room.

        Return the room, still open and possibly with a new host, or None when the last member
        left and the room closed. Raise RoomNotFound for an unknown room, NotAMember when the
        user is not on the member list.
        """
        self._discard_expired()
        room = self._rooms.get(room_id)
        if room is None:
            raise RoomNotFound()
        if user_id not in room.members:
            raise NotAMember()
        del room.members[user_id]
        room.join_order = [u for u in room.join_order if u != user_id]
        room.sockets = {ws: uid for ws, uid in room.sockets.items() if uid != user_id}
        if not room.members:
            del self._rooms[room.id]
            self._by_code.pop(room.code, None)
            self._command_hits = {k: v for k, v in self._command_hits.items() if k[0] != room.id}
            return None
        if room.host_id == user_id:
            room.host_id = room.join_order[0]     # next by join order inherits the speakers
        self.touch(room)
        return room

    def set_host(self, user_id: UUID, room_id: UUID, member_id: UUID) -> Room:
        room = self.require(room_id, user_id)
        if user_id != room.host_id:
            raise NotHost()
        if member_id not in room.members:
            raise NotAMember()
        room.host_id = member_id
        self.touch(room)
        return room

    def remove_member(self, user_id: UUID, room_id: UUID, member_id: UUID) -> Room | None:
        """Let the host remove another member; removing yourself remains the leave route."""
        room = self.require(room_id, user_id)
        if user_id != room.host_id:
            raise NotHost()
        if member_id == user_id:
            raise NotAMember()
        return self.leave(member_id, room_id)

    # ---- sockets ----

    def register(self, ws: WebSocket, user_id: UUID, room_id: UUID) -> Room:
        room = self.require(room_id, user_id)     # membership checked again at connect time
        if sum(uid == user_id for candidate in self._rooms.values() for uid in candidate.sockets.values()) >= MAX_SOCKETS_PER_USER:
            raise SocketLimit()
        room.sockets[ws] = user_id
        self.touch(room)
        return room

    def unregister(self, ws: WebSocket) -> tuple[UUID, UUID] | None:
        """Return the (room_id, user_id) the socket belonged to, or None if it belongs to no room.

        Membership is kept: a dropped connection is not a leave, and the member reconnects or
        leaves explicitly.
        """
        for room in self._rooms.values():
            if ws in room.sockets:
                user_id = room.sockets.pop(ws)
                self.touch(room)
                return room.id, user_id
        return None

    async def broadcast(self, room: Room, message: dict, skip: WebSocket | None = None) -> None:
        """Send one message to every open socket in the room, but `skip`.

        A socket that raises is removed from the room and left open: a member with two devices
        loses one socket, not the room.
        """
        sockets = [ws for ws in room.sockets if ws is not skip]

        async def send(ws: WebSocket) -> bool:
            try:
                await asyncio.wait_for(ws.send_json(message), timeout=SEND_TIMEOUT)
                return True
            except Exception:
                return False

        delivered = await asyncio.gather(*(send(ws) for ws in sockets))
        dead = [ws for ws, sent in zip(sockets, delivered) if not sent]
        for ws in dead:
            room.sockets.pop(ws, None)

    @staticmethod
    async def put_out(sockets: list[WebSocket], reason: str) -> None:
        """Tell sockets already off their room why ("removed": the host removed you; "left": you left on another device),
        then close them. A removed member's socket used to stay open and silent: its pings still worked, so the app went
        on showing the room, frozen, and never learnt it was out."""
        async def end(ws: WebSocket) -> None:
            try:
                await asyncio.wait_for(ws.send_json({"type": "out", "reason": reason}), timeout=SEND_TIMEOUT)
                await asyncio.wait_for(ws.close(code=4404, reason=reason), timeout=SEND_TIMEOUT)
            except Exception:
                pass
        await asyncio.gather(*(end(ws) for ws in sockets))

    # ---- state ----

    def playhead(self, room: Room) -> float:
        """Return the current playback position: the stored position plus the time elapsed while
        playing, clamped to the current song's duration. The host sends skip when a song ends;
        the server runs no timer.
        """
        if not room.is_playing:
            return room.position_seconds
        position = room.position_seconds + max(0.0, time.time() - room.position_at)   # position_at is ahead in the beat
        duration = room.current.listing.duration if room.current else 0
        return min(position, duration) if duration > 0 else position

    def state(self, room: Room) -> JamState:
        return JamState(
            room_id=room.id,
            code=room.code,
            name=room.name,
            host_id=room.host_id,
            members=[JamMember(user_id=u, username=name) for u, name in room.members.items()],
            current=room.current,
            is_playing=room.is_playing,
            position_seconds=self.playhead(room),
            starts_in=round(max(0.0, room.position_at - time.time()), 3) if room.is_playing else 0.0,
            queue=list(room.queue),
            only_host_plays=room.only_host_plays,
            only_host_controls=room.only_host_controls,
        )

    # ---- commands ----

    def command_allowed(self, room: Room, user_id: UUID) -> bool:
        """Record a message from a member (any message, valid or not) and return whether it fits the rate limit."""
        key = (room.id, user_id)
        now = time.time()
        hits = self._command_hits.setdefault(key, [])
        cutoff = now - COMMAND_WINDOW
        hits[:] = [t for t in hits if t > cutoff]
        if len(hits) >= MAX_COMMANDS:
            return False
        hits.append(now)
        return True

    async def handle_command(self, room: Room, user_id: UUID, cmd: JamCommand, sender: WebSocket) -> None:
        """Mutate the room from one member's command, then tell everyone.

        Every member controls playback, not only the host, unless the host turned on only_host_controls: then a
        member may only add songs to the end of the queue. Always host-only: the position heartbeat, because the
        host's player is the room's clock, and the two settings.
        An unknown or malformed command answers the sender alone; a successful one broadcasts
        full state, except a heartbeat, which pushes only the new position, and an `ended` that changes nothing.
        """
        if user_id not in room.members:
            # membership can shrink under a live socket (left from another device)
            await sender.send_json({"type": "error", "detail": "You are not in this room."})
            return
        if room.only_host_controls and user_id != room.host_id and (
                cmd.type in MEMBER_LOCKED or cmd.type == "add" and cmd.placement != "end"):
            await sender.send_json({"type": "error", "detail": "The host controls this jam. You can add songs to the queue."})
            return
        if cmd.type == "position":
            if user_id != room.host_id:
                await sender.send_json({"type": "error", "detail": "Only the host reports the playhead."})
                return
            # a heartbeat from before a pause is stale: dropping it, rather than setting is_playing
            # back to True, keeps the room frozen where the pause put it; an in-flight heartbeat
            # after a pause would otherwise desync the room until the host plays again
            if cmd.seconds is None or cmd.seconds < 0 or room.current is None or not room.is_playing:
                return
            # a report sent before the host's app heard of the last seek or skip arrives after it, with the place from
            # before: taken at its word it puts the room back and undoes the seek for everyone. Only a correction, and the
            # next comes in 15 s, so one that arrives soon after the room moved is dropped (docs/jam.md)
            if time.time() - room.moved_at < STALE_REPORT:
                return
            room.position_seconds = cmd.seconds
            room.position_at = time.time()
            self.touch(room)
            # not back to the host: its own place is the one thing it never needs (4 messages a minute, 17 Oct)
            await self.broadcast(room, {"type": "position", "seconds": self.playhead(room), "is_playing": True},
                                 skip=sender)
            return
        before = (room.position_seconds, room.position_at, room.is_playing, room.current and room.current.entry_id)
        if cmd.type == "ended":
            # every member's app sends it as the song ends there: the host's moves the room on, and so does the first
            # member's near the end; the others (the same entry again, or a member's far from the end) change nothing
            # and answer nothing
            if cmd.entry_id is None or room.current is None or cmd.entry_id != room.current.entry_id:
                return
            duration = room.current.listing.duration
            if user_id != room.host_id and duration > 0 and self.playhead(room) < duration - END_WITHIN:
                return
            self._advance(room)
        if cmd.type == "play":
            if room.current is None:
                await sender.send_json({"type": "error", "detail": "Nothing to play."})
                return
            if not room.is_playing:
                room.is_playing = True
                room.position_at = time.time()      # resume from where position_seconds stands
        elif cmd.type == "pause":
            room.position_seconds = self.playhead(room)
            room.is_playing = False
        elif cmd.type == "seek":
            if room.current is None or cmd.seconds is None or cmd.seconds < 0:
                await sender.send_json({"type": "error", "detail": "Nothing to seek."})
                return
            room.position_seconds = cmd.seconds
            room.position_at = time.time()
        elif cmd.type == "skip":
            if room.current is None and not room.queue:
                await sender.send_json({"type": "error", "detail": "Nothing to skip."})
                return
            self._advance(room)
        elif cmd.type == "previous":
            if room.current is None:
                await sender.send_json({"type": "error", "detail": "Nothing to go back from."})
                return
            if room.played and self.playhead(room) < PREVIOUS_WITHIN:
                room.queue.insert(0, room.current)       # Next comes back to it
                room.current = room.played.pop()
                self._begin(room)                        # another song: every device loads it
            else:
                room.position_seconds = 0.0              # the same song again: every device has it and only seeks
                room.position_at = time.time()
                room.is_playing = True
        elif cmd.type == "add":
            if not cmd.listings:
                await sender.send_json({"type": "error", "detail": "Nothing to add."})
                return
            if cmd.copies is not None and len(cmd.copies) != len(cmd.listings):
                await sender.send_json({"type": "error", "detail": "The copies don't match the songs."})
                return
            copies = cmd.copies or [[] for _ in cmd.listings]
            by_autoplay = user_id == room.host_id and cmd.placement == "end" and all(
                f"{listing.source}:{listing.id}" in room.offered for listing in cmd.listings)
            origins = ["autoplay" if by_autoplay else "list" if cmd.rest_of_list and n else "person" for n in range(len(copies))]
            entries = [JamQueueEntry(entry_id=uuid4(), listing=listing, copies=list(others), origin=origin, added_by=user_id)
                       for listing, others, origin in zip(cmd.listings, copies, origins)]
            waiting = self._making_way(room, by_autoplay, cmd.rest_of_list)
            if cmd.rest_of_list:                    # a long list plays as far as there is room
                entries = entries[:max(1, MAX_QUEUE - len(waiting) + (room.current is None or cmd.placement == "now"))]
            if len(waiting) + len(entries) > MAX_QUEUE + (cmd.rest_of_list and len(entries) > 1):
                await sender.send_json({"type": "error", "detail": f"Queue is full ({MAX_QUEUE})."})
                return
            if by_autoplay and room.late:
                entries = entries[-1:]              # chosen for the song before: one of them, and the app asks again
            room.queue = waiting
            room.turned = not by_autoplay or room.late
            room.late = not by_autoplay and bool(room.offered)
            if by_autoplay:
                room.offered = set()                # the same song added by hand later is the host's own
            now = room.current is None or cmd.placement == "now"        # adding to an idle room starts it
            if now:
                self._played(room)
                room.current = entries.pop(0)       # Play: this song at once; the one playing is dropped, as jump does
                self._begin(room)
            if cmd.placement in ("now", "next") and not cmd.rest_of_list:
                room.queue[0:0] = entries           # Play Next: first in the queue, in the order given
            else:
                for entry in entries:
                    self._place(room, entry)
        elif cmd.type == "remove":
            if cmd.entry_id is None:
                await sender.send_json({"type": "error", "detail": "Which entry?"})
                return
            if room.current and cmd.entry_id == room.current.entry_id:
                self._advance(room, played=False)    # removed: not a song to go back to
            else:
                before = len(room.queue)
                room.queue = [e for e in room.queue if e.entry_id != cmd.entry_id]
                if len(room.queue) == before:
                    await sender.send_json({"type": "error", "detail": "No such entry."})
                    return
        elif cmd.type == "move":
            if cmd.entry_id is None or cmd.to_index is None or not (0 <= cmd.to_index < len(room.queue)):
                await sender.send_json({"type": "error", "detail": "Bad move."})
                return
            index = next((i for i, e in enumerate(room.queue) if e.entry_id == cmd.entry_id), None)
            if index is None:
                await sender.send_json({"type": "error", "detail": "No such entry."})
                return
            # moved by hand: someone wants it there, so it is no longer autoplay's to take away
            entry = room.queue.pop(index).model_copy(update={"origin": "person"})
            room.queue.insert(cmd.to_index, entry)
        elif cmd.type in ("only_host_plays", "only_host_controls"):
            if user_id != room.host_id:
                await sender.send_json({"type": "error", "detail": "Only the host changes the jam's settings."})
                return
            if cmd.on is None:
                await sender.send_json({"type": "error", "detail": "On or off?"})
                return
            setattr(room, cmd.type, cmd.on)
        elif cmd.type == "jump":
            if cmd.entry_id is None:
                await sender.send_json({"type": "error", "detail": "Which entry?"})
                return
            index = next((i for i, e in enumerate(room.queue) if e.entry_id == cmd.entry_id), None)
            if index is None:
                await sender.send_json({"type": "error", "detail": "No such entry."})
                return
            self._played(room)
            room.current = room.queue.pop(index)      # the entry leaves the queue; the song playing is dropped
            self._begin(room)
        if before != (room.position_seconds, room.position_at, room.is_playing, room.current and room.current.entry_id):
            room.moved_at = time.time()                  # something moved the playhead: reports in flight are stale
        self.touch(room)
        await self.broadcast(room, {"type": "state", "data": self.state(room).model_dump(mode="json")})

    # ---- whose songs come next ----

    @staticmethod
    def _place(room: Room, entry: JamQueueEntry) -> None:
        """At the end of its kind: before the rest of a list when someone asked for it, before autoplay's when a list goes on."""
        after = (n for n, other in enumerate(room.queue) if ORDER[other.origin] > ORDER[entry.origin])
        room.queue.insert(next(after, len(room.queue)), entry)

    @staticmethod
    def _making_way(room: Room, by_autoplay: bool, a_list: bool) -> list[JamQueueEntry]:
        """The queue without what an add takes the place of. Autoplay's songs follow what was chosen before, so a song someone
        chooses sends them away, all but the last: with one left the host's app asks for more (once per last song, so not an
        earlier one, which it may have asked after), and the room is not silent until they come. That one goes when they do. Without the host's app there is nobody to ask, so they stay. Another list takes
        the place of the last."""
        queue = [e for e in room.queue if not (a_list and e.origin == "list")]
        if by_autoplay:
            return [e for e in queue if not (room.turned and e.origin == "autoplay")]
        if room.host_id not in room.sockets.values():
            return queue
        last = next((e for e in reversed(queue) if e.origin == "autoplay"), None)
        return [e for e in queue if e.origin != "autoplay" or e is last]

    @staticmethod
    def offered(user_id: UUID, room: Room, keys: list[str]) -> None:
        """The songs autoplay gave the host's app for the room: when it adds them they are autoplay's, not the host's."""
        if user_id == room.host_id:
            room.offered, room.late = set(keys), False

    def hosting(self, user_id: UUID, keys: set[str]) -> Room | None:
        """The room this person hosts whose current or queued songs include one of `keys`: their app is asking for it, not for
        their own queue on another device."""
        for room in self._rooms.values():
            if room.host_id == user_id and any(f"{e.listing.source}:{e.listing.id}" in keys
                                               for e in [room.current, *room.queue] if e is not None):
                return room
        return None

    @staticmethod
    def chosen(room: Room) -> list[JamQueueEntry]:
        """What people put on, not autoplay: the latest first, then the latest of each other person, then the rest. Whoever
        chose last leads, and nobody's songs are the only ones the jam follows."""
        by_time = [e for e in reversed([*room.played, *([room.current] if room.current else []), *room.queue]) if e.origin != "autoplay"]
        firsts: list[JamQueueEntry] = []
        for entry in by_time:
            if entry.added_by not in {e.added_by for e in firsts}:
                firsts.append(entry)
        return firsts + [e for e in by_time if e not in firsts]

    @staticmethod
    def _begin(room: Room) -> None:
        """The room's song, a new one, from its beginning, playing: the room's clock starts START_LEAD from now. Until then
        the playhead holds at 0 and the state says how long is left (`starts_in`), so a device that has loaded the song
        by then plays it from 0:00 on the beat."""
        room.position_seconds = 0.0
        room.position_at = time.time() + START_LEAD
        room.is_playing = True

    @staticmethod
    def _played(room: Room) -> None:
        """The song playing, kept for Previous as another takes its place."""
        if room.current is not None:
            room.played.append(room.current)
            del room.played[:-MAX_PLAYED]

    @classmethod
    def _advance(cls, room: Room, played: bool = True) -> None:
        """The next song in the queue, from its start, playing; with none left, the room is empty and still. The song
        that was playing is kept for Previous, unless it was removed (played=False)."""
        if played:
            cls._played(room)
        room.current = room.queue.pop(0) if room.queue else None
        if room.current is not None:
            cls._begin(room)
        else:
            room.position_seconds = 0.0
            room.position_at = time.time()
            room.is_playing = False

    def touch(self, room: Room) -> None:
        room.touched_at = time.monotonic()

    def _discard_expired(self) -> None:
        """Forget idle rooms before a create or lookup can grow the in-memory registry."""
        cutoff = time.monotonic() - ROOM_IDLE_SECONDS
        for room in [room for room in self._rooms.values() if room.touched_at <= cutoff]:
            self._close_room(room)

    def _close_room(self, room: Room) -> None:
        self._rooms.pop(room.id, None)
        self._by_code.pop(room.code, None)
        self._command_hits = {key: hits for key, hits in self._command_hits.items() if key[0] != room.id}

    async def close_user(self, user_id: UUID, *, code: int = 4401, reason: str = "signed out") -> None:
        """End a user's jam sockets; membership remains so another signed-in device can return."""
        sockets = [ws for room in self._rooms.values() for ws, uid in room.sockets.items() if uid == user_id]
        for room in self._rooms.values():
            room.sockets = {ws: uid for ws, uid in room.sockets.items() if uid != user_id}
        async def close(ws: WebSocket) -> None:
            try:
                await asyncio.wait_for(ws.close(code=code, reason=reason), timeout=SEND_TIMEOUT)
            except Exception:
                pass
        await asyncio.gather(*(close(ws) for ws in sockets), return_exceptions=True)

    # ---- across a restart (save_rooms, load_rooms) ----

    def snapshot(self) -> list[tuple[UUID, dict]]:
        """Every open room as JSON: everything but its sockets, the playhead as it stands now, and how long it has
        been idle."""
        self._discard_expired()
        now, idle_now = time.time(), time.monotonic()
        return [(room.id, {
            "code": room.code,
            "name": room.name,
            "host_id": str(room.host_id),
            "members": {str(user_id): username for user_id, username in room.members.items()},
            "join_order": [str(user_id) for user_id in room.join_order],
            "current": room.current.model_dump(mode="json") if room.current else None,
            "queue": [entry.model_dump(mode="json") for entry in room.queue],
            "played": [entry.model_dump(mode="json") for entry in room.played],
            "is_playing": room.is_playing,
            "position_seconds": self.playhead(room),
            "only_host_plays": room.only_host_plays,
            "only_host_controls": room.only_host_controls,
            "idle_seconds": idle_now - room.touched_at,
            "saved_at": now,
        }) for room in self._rooms.values()]

    def restore(self, saved: list[tuple[UUID, dict]]) -> None:
        """Reopen rooms from snapshot(). One that was playing plays on, its playhead counting the time the server
        was away, if it is back within RESUME_WITHIN; otherwise it waits, paused where it was. The time away counts as
        idle, so a room still closes ROOM_IDLE_SECONDS after its last use."""
        now = time.time()
        for room_id, s in saved:
            away = max(0.0, now - s["saved_at"])
            playing = s["is_playing"] and away <= RESUME_WITHIN and s["current"] is not None
            room = Room(
                id=room_id,
                code=s["code"],
                name=s["name"],
                host_id=UUID(s["host_id"]),
                members={UUID(user_id): username for user_id, username in s["members"].items()},
                join_order=[UUID(user_id) for user_id in s["join_order"]],
                current=JamQueueEntry.model_validate(s["current"]) if s["current"] else None,
                is_playing=playing,
                position_seconds=s["position_seconds"],
                position_at=s["saved_at"] if playing else now,
                queue=[JamQueueEntry.model_validate(entry) for entry in s["queue"]],
                played=[JamQueueEntry.model_validate(entry) for entry in s.get("played", [])],   # saved before 24 Oct: none
                only_host_plays=s["only_host_plays"],
                only_host_controls=s["only_host_controls"],
                touched_at=time.monotonic() - s["idle_seconds"] - away,
            )
            if not room.members or room.code in self._by_code:
                continue
            self._rooms[room.id] = room
            self._by_code[room.code] = room.id
        self._discard_expired()

    # ---- code ----

    def _fresh_code(self) -> str:
        for _ in range(20):
            code = "".join(secrets.choice(CODE_ALPHABET) for _ in range(8))
            if code not in self._by_code:
                return code
        raise RuntimeError("could not find a free room code")   # 8 chars from 32 symbols: not reachable


def artist_id(entry: JamQueueEntry) -> str | None:
    """YouTube Music's id of the song's artist, from whichever of its copies has one."""
    return next((l.artist_ids[0] for l in [entry.listing, *entry.copies] if l.source == "ytmusic" and l.artist_ids), None)


async def save_rooms(conn: AsyncConnection, hub: JamHub) -> int:
    """Write every open room for the next start, in place of what was saved before; return how many."""
    rooms = hub.snapshot()
    async with conn.transaction():
        await conn.execute("DELETE FROM jam_rooms")
        async with conn.cursor() as cur:
            await cur.executemany("INSERT INTO jam_rooms (id, state) VALUES (%s, %s)",
                                  [(room_id, Jsonb(state)) for room_id, state in rooms])
    return len(rooms)


async def load_rooms(conn: AsyncConnection, hub: JamHub) -> int:
    """Reopen the rooms saved when the server last stopped, and empty the table: a crash later never brings back rooms
    that have moved on since. Return how many."""
    rows = await (await conn.execute("DELETE FROM jam_rooms RETURNING id, state")).fetchall()
    hub.restore([(row["id"], row["state"]) for row in rows])
    return len(rows)
