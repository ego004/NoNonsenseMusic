import 'dart:async';

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'catalog.dart';
import 'download_store.dart';
import 'models.dart';
import 'saved.dart';

/// The user's liked songs, recently played tracks and playlists; the Mac app's equivalent is LibraryStore.
class Library extends ChangeNotifier {
  List<LibrarySong> liked = [];
  List<LibrarySong> recent = [];

  /// Home's own shelves and the search history (server: services/home.py): the songs you liked or searched for lately, the
  /// ones you like and have not played for a month, the ones a search led you to, songs by artists new to you, and the
  /// moods Home offers.
  List<LibrarySong> back = [], missed = [], searched = [];
  List<Track> newSongs = [];
  List<Mood> moods = [];

  /// The last load of those, which [refresh] does not wait for, and when it was: they change little, and [refresh] runs
  /// each time Home or Liked Songs opens.
  Future<void> homeLoaded = Future.value();
  DateTime? _homeAt;
  static const _homeEvery = Duration(minutes: 10);
  bool reachable = true;
  int _account = 0; // sign-out moves it on: an answer asked for before is dropped
  final Map<String, String> _songIds = {}; // maps a listing key to the song id stored on the server
  Set<String> _likedKeys = {};
  final Map<String, Future<void>> _turns = {}; // likes and unlikes of one song run in sequence, so presses do not race

  /// What a tap on Home queues from Recently Played: the last 50. The whole list (200) would leave autoplay hours away.
  List<Track> get recentQueue => [for (final s in recent.take(50)) s.track];

  // Playlists.
  List<PlaylistSummary> playlists = [];
  final Map<String, PlaylistDetail> details = {};
  final Map<String, int> _localEdits = {}; // per playlist: a response older than an edit on screen is dropped
  /// The player sets this: a playing playlist's queue follows edits made anywhere.
  void Function(PlaylistDetail)? playlistChanged;
  /// Which list the queue came from (`playlist:<id>`), so a song added to the playlist that is playing reaches the queue
  /// even when this app has not opened it (a queue restored from last time).
  String? Function()? playingSource;

  /// Where an action that did not go through says so (main.dart: the player's message chip). Without it a like, an add
  /// or a delete that failed looked as if nothing had happened, or as if it had worked.
  void Function(String)? problem;

  void _failed(String what, Object error) => problem?.call("Couldn't $what: ${whyNoAnswer(error) ?? error}");

  String _nameOf(String playlist) => playlists.where((p) => p.id == playlist).map((p) => p.name).firstOrNull ?? 'the playlist';

  bool isLiked(Track t) => t.listings.any((l) => _likedKeys.contains(l.key));

  /// The songs of yours this app holds when the server cannot be reached: the downloads first (they play with no
  /// server), then the liked songs and the playlists opened since the app started. A search finds yours among them
  /// then, by the server's rule (core/matching.dart, #26).
  Iterable<Track> held(DownloadStore downloads) => [
        for (final song in recent) song.track, // what you played lately first: Search shows them in this order
        for (final item in downloads.items) item.track,
        for (final song in liked) song.track,
        for (final playlist in details.values) ...playlist.tracks,
      ];

  /// The user's own playlists, in their order; the server sends the shared ones after them.
  Iterable<PlaylistSummary> get ownPlaylists => playlists.where((p) => p.isOwner);
  Iterable<PlaylistSummary> get sharedPlaylists => playlists.where((p) => !p.isOwner);

  /// The user's pinned albums (playlists of kind "album"), in their order. They are also in [ownPlaylists], as on the
  /// Mac; Home and the sidebar tell them apart by kind.
  Iterable<PlaylistSummary> get pinnedAlbums => playlists.where((p) => p.isOwner && p.isAlbum);

  /// The user's own playlists that are not pinned albums.
  Iterable<PlaylistSummary> get ownPlaylistsOnly => ownPlaylists.where((p) => !p.isAlbum);

  /// The user's pinned copy of a source's album, if they pinned it.
  PlaylistSummary? pinned(AlbumRef album) {
    for (final p in playlists) {
      if (p.isAlbum && p.source == album.source && p.sourceId == album.id) return p;
    }
    return null;
  }

  /// Copies the album into the user's playlists as a pinned album, shown on Home. Returns null on success, else the
  /// reason. An album already pinned (409), perhaps on another device, counts as pinned: the list is reloaded.
  Future<String?> pin(AlbumRef album) async {
    try {
      await Catalog.pinAlbum(album);
      await _refreshPlaylists();
      return null;
    } on ApiError catch (e) {
      if (e.status == 409) {
        await _refreshPlaylists();
        return null;
      }
      return e.toString();
    } catch (e) {
      return e.toString();
    }
  }

  /// Removes a pinned album; its songs stay in the library. Returns null on success, else the reason.
  Future<String?> unpin(PlaylistSummary album) async {
    try {
      await Api.delete(album.id);
      playlists = playlists.where((p) => p.id != album.id).toList();
      details.remove(album.id);
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// On sign-out, nothing of that account stays on screen; the next account's library loads when it signs in.
  void clear() {
    _account++;
    unawaited(Saved.delete('library')); // the next account does not see this one's
    liked = [];
    recent = [];
    back = [];
    missed = [];
    searched = [];
    newSongs = [];
    _homeAt = null;
    playlists = [];
    details.clear();
    _songIds.clear();
    _pending.clear();
    _membership = null;
    _likedKeys = {};
    _localEdits.clear();
    notifyListeners();
  }

  /// Reloads liked songs, recent plays and playlists from the server; sets reachable to false when that fails.
  Future<void> refresh() async {
    final account = _account;
    try {
      final r = await Future.wait([Api.liked(), Api.recent()]);
      if (account != _account) return;
      liked = _withPending(r[0]); // a like still on its way is not in this answer yet
      recent = r[1];
      final fresh = await Api.playlists();
      if (account != _account) return;
      playlists = fresh;
      reachable = true;
      _index();
      unawaited(_save());
      if (_homeAt == null || DateTime.now().difference(_homeAt!) > _homeEvery) homeLoaded = _loadHome(account);
    } catch (_) {
      if (account != _account) return;
      reachable = false;
    }
    notifyListeners();
  }

  /// Each by itself: one the server cannot give (or does not know, being older) leaves what is on screen.
  Future<void> _loadHome(int account) async {
    Future<void> ask<T>(Future<T> answer, void Function(T) take) async {
      try {
        final found = await answer;
        if (account != _account) return;
        take(found);
        notifyListeners();
      } catch (_) {}
    }

    await Future.wait([
      ask(Catalog.home(), (h) {
        _homeAt = DateTime.now();
        back = h.back;
        missed = h.missed;
        moods = h.moods;
      }),
      ask(_searchesTold(), (songs) {
        // one the server still does not have stays, on top
        searched = [for (final s in searched) if (s.songId.isEmpty && !songs.any((o) => _sameSong(s.track, o.track))) s, ...songs];
      }),
      ask(Catalog.discover(), (songs) => newSongs = songs),
    ]);
    if (account == _account) await _save();
  }

  /// The server's search history, once it was told of the songs searched for while it was out of reach, the first one
  /// first: they were dropped at the next refresh.
  Future<List<LibrarySong>> _searchesTold() async {
    try {
      for (final s in searched.reversed.toList()) {
        if (s.songId.isEmpty && !_telling.containsKey(s.track.id)) await Catalog.addSearched(s.track.listings);
      }
    } catch (_) {} // still out of reach, or an older server
    return Catalog.searched();
  }

  /// [songs] with [t] at the top, once.
  static List<LibrarySong> _first(Track t, List<LibrarySong> songs) => [
        LibrarySong(songs.where((s) => _sameSong(t, s.track)).firstOrNull?.songId ?? '', t),
        for (final s in songs) if (!_sameSong(t, s.track)) s,
      ];

  /// [t] was played, liked or queued from a search: first in the history and on Home at once. Nothing is said when the
  /// server does not get it: the song itself plays.
  Future<void> searchedFor(Track t) async {
    searched = _first(t, searched);
    back = _first(t, back);
    notifyListeners();
    final adding = _telling[t.id] = Catalog.addSearched(t.listings).then<String?>((id) => id, onError: (_) => null);
    final id = await adding;
    if (_telling[t.id] == adding) _telling.remove(t.id);
    if (id == null) return;
    searched = [for (final s in searched) _sameSong(t, s.track) ? LibrarySong(id, s.track) : s];
    unawaited(_save());
  }

  /// The searches the server has not answered yet, by song: each gives the song's id there, null when it did not get it.
  final Map<String, Future<String?>> _telling = {};

  /// Takes one song out of the search history, or all of them.
  Future<void> forgetSearched([LibrarySong? song]) async {
    final before = searched;
    searched = [for (final s in searched) if (song != null && s != song) s];
    notifyListeners();
    // one just added has no id until the server answers, and is there only from then
    final asked = song == null ? null : _telling[song.track.id];
    if (song == null) await Future.wait(_telling.values);
    final id = asked != null ? await asked : song?.songId;
    if (song != null && (id == null || id.isEmpty)) return; // it never got there
    try {
      await Catalog.forgetSearched(id);
      unawaited(_save());
    } catch (e) {
      searched = before;
      notifyListeners();
      _failed('clear that from your searches', e);
    }
  }

  void _index() {
    _likedKeys = {for (final s in liked) ...s.track.listings.map((l) => l.key)};
    for (final s in [...liked, ...recent]) {
      for (final l in s.track.listings) {
        if (s.songId.isNotEmpty) _songIds[l.key] = s.songId; // empty: a like the server has not named yet
      }
    }
  }

  /// Likes and unlikes the server has not answered yet, by song: what Liked Songs shows whatever a reload says meanwhile.
  final Map<String, (Track, bool)> _pending = {};

  static bool _sameSong(Track a, Track b) {
    final keys = {for (final l in a.listings) l.key};
    return b.listings.any((l) => keys.contains(l.key));
  }

  List<LibrarySong> _withPending(List<LibrarySong> server) {
    var shown = server;
    for (final (track, like) in _pending.values) {
      if (!like) {
        shown = [for (final s in shown) if (!_sameSong(track, s.track)) s];
      } else if (!shown.any((s) => _sameSong(track, s.track))) {
        shown = [LibrarySong('', track), ...shown];
      }
    }
    return shown;
  }

  // Kept between launches (16 Dec): the app opens on your library, not on an empty window while it is asked for.

  /// At launch: what was saved, unless the server has already answered.
  Future<void> restoreSaved() async {
    final account = _account;
    final j = await Saved.read('library');
    if (j == null || account != _account || j['server'] != Api.base || liked.isNotEmpty || recent.isNotEmpty) return;
    try {
      final savedLiked = [for (final s in j['liked'] as List) LibrarySong.fromJson(s as Map<String, dynamic>)];
      final savedRecent = [for (final s in j['recent'] as List) LibrarySong.fromJson(s as Map<String, dynamic>)];
      final savedPlaylists = [for (final p in j['playlists'] as List) PlaylistSummary.fromJson(p as Map<String, dynamic>)];
      liked = savedLiked;
      recent = savedRecent;
      if (playlists.isEmpty) playlists = savedPlaylists;
      List<LibrarySong> songs(String name) => [for (final s in j[name] as List? ?? const []) LibrarySong.fromJson(s as Map<String, dynamic>)];
      back = songs('back');
      missed = songs('missed');
      searched = songs('searched');
      newSongs = [for (final s in songs('new')) s.track];
      moods = [for (final m in j['moods'] as List? ?? const []) Mood.fromJson(m as Map<String, dynamic>)];
    } catch (_) {
      return; // written by another version: the server's answer is on its way
    }
    _index();
    notifyListeners();
  }

  Future<void> _save() => Saved.write('library', {
        'server': Api.base,
        'liked': [for (final s in liked) s.toJson()],
        'recent': [for (final s in recent) s.toJson()],
        'playlists': [for (final p in playlists) p.toJson()],
        'back': [for (final s in back) s.toJson()],
        'missed': [for (final s in missed) s.toJson()],
        'searched': [for (final s in searched) s.toJson()],
        'new': [for (final t in newSongs) LibrarySong('', t).toJson()],
        'moods': [for (final m in moods) m.toJson()],
      });

  Future<void> toggleLike(Track t) async {
    final was = isLiked(t);
    // the heart and Liked Songs change before the call, so the screen does not wait for the network
    final index = liked.indexWhere((s) => _sameSong(t, s.track));
    final taken = index < 0 ? null : liked[index];
    if (was) {
      _likedKeys.removeAll(t.listings.map((l) => l.key));
    } else {
      _likedKeys.addAll(t.listings.map((l) => l.key));
    }
    _pending[t.id] = (t, !was);
    liked = _withPending(liked);
    if (!was) back = _first(t, back); // Home has it at once too
    notifyListeners();
    final previous = _turns[t.id];
    final turn = () async {
      await previous;
      try {
        if (was) {
          final id = t.listings.map((l) => _songIds[l.key]).firstWhere((id) => id != null, orElse: () => null);
          if (id != null) await Api.unlike(id);
        } else {
          final id = await Api.like(t.listings);
          for (final l in t.listings) {
            _songIds[l.key] = id;
          }
          liked = [for (final s in liked) s.songId.isEmpty && _sameSong(t, s.track) ? LibrarySong(id, s.track) : s];
        }
      } catch (e) {
        // the server never got it: the heart and the list go back to what they were
        _pending.remove(t.id);
        if (was) {
          _likedKeys.addAll(t.listings.map((l) => l.key));
          if (taken != null && !liked.any((s) => _sameSong(t, s.track))) {
            liked = [...liked]..insert(index.clamp(0, liked.length), taken);
          }
        } else {
          _likedKeys.removeAll(t.listings.map((l) => l.key));
          liked = [for (final s in liked) if (!_sameSong(t, s.track)) s];
        }
        notifyListeners();
        _failed('${was ? 'unlike' : 'like'} “${t.title}”', e);
      }
    }();
    _turns[t.id] = turn;
    await turn;
    if (_turns[t.id] != turn) return; // a newer press took over; that press refreshes
    _turns.remove(t.id);
    _pending.remove(t.id);
    unawaited(_save()); // the list on screen is already right: nothing is downloaded again
  }

  /// Loads a playlist's detail, returning false when it no longer exists for the user.
  Future<bool> loadPlaylist(String id) async {
    final edits = _localEdits[id] ?? 0;
    try {
      final d = await Api.playlist(id);
      if ((_localEdits[id] ?? 0) != edits) return true; // an edit on screen is newer than this response
      details[id] = d;
      playlistChanged?.call(d);
      notifyListeners();
      return true;
    } on ApiError catch (e) {
      if (e.status == 404) {
        // deleted, or no longer shared with the user: it leaves the list too
        details.remove(id);
        await _refreshPlaylists();
        return false;
      }
      return true;
    } catch (_) {
      return true;
    }
  }

  void _update(PlaylistDetail d) {
    _localEdits[d.summary.id] = (_localEdits[d.summary.id] ?? 0) + 1;
    details[d.summary.id] = d;
    playlistChanged?.call(d);
    notifyListeners();
  }

  Future<void> _refreshPlaylists() async {
    final account = _account;
    try {
      final fresh = await Api.playlists();
      if (account != _account) return;
      playlists = fresh;
      unawaited(_save());
      notifyListeners();
    } catch (_) {}
  }

  /// Returns null on success, else the server's reason ("A playlist with this name already exists").
  Future<String?> createPlaylist(String name, {Track? adding}) async {
    try {
      final p = await Api.create(name);
      await _refreshPlaylists();
      if (adding != null) await add(adding, p.id, allowDuplicate: true); // new: empty, nothing to check
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  Future<String?> renamePlaylist(String id, String name) async {
    try {
      await Api.rename(id, name);
      await _refreshPlaylists();
      await loadPlaylist(id);
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// Shares a playlist the user owns with an account named by username, as 'viewer' or 'editor'; sharing an existing
  /// member changes their role. Returns null on success, else the server's reason ("No account with that username").
  Future<String?> share(String id, String username, String role) async {
    try {
      await Api.share(id, username, role);
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// Sets whether anyone signed in may open the playlist by its id, or only the people it is shared with. Owner only.
  Future<String?> setPublic(String id, bool public) async {
    try {
      await Api.setPublic(id, public);
      await _refreshPlaylists();
      await loadPlaylist(id);
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  /// Removes the user from a shared playlist's members; the playlist leaves their list.
  Future<String?> leave(String id, String myUserId) async {
    try {
      await Api.removeMember(id, myUserId);
      details.remove(id);
      await _refreshPlaylists();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  Future<void> deletePlaylist(String id) async {
    try {
      await Api.delete(id);
    } catch (e) {
      _failed('delete “${_nameOf(id)}”', e); // it is still there: it stays in the list
      return;
    }
    details.remove(id);
    await _refreshPlaylists();
  }

  /// The rows of [playlist] that are this song, by any of its copies; empty when it is not there, null while the playlist's
  /// rows have not been loaded ([loadMembership]).
  List<String>? entriesOf(Track t, String playlist) {
    final d = details[playlist];
    if (d != null) {
      final keys = t.listings.map((l) => l.key).toSet();
      return [for (final (id, track) in d.items) if (track.listings.any((l) => keys.contains(l.key))) id];
    }
    final m = _membership;
    if (m == null || m.$1 != t.id || !playlists.any((p) => p.id == playlist && p.canEdit)) return null;
    return m.$2[playlist] ?? const [];
  }

  /// Which playlists have one song, as the server said for it: what the picker ticks without loading every playlist.
  (String, Map<String, List<String>>)? _membership;
  int _adding = 0; // names the rows the server has not named yet

  /// Learns which playlists have [of]: one question to the server, for the playlists not already loaded. A server from
  /// before that question, each of those playlists is loaded instead.
  Future<void> loadMembership(Track of) async {
    final missing = [for (final p in playlists) if (p.canEdit && details[p.id] == null) p.id];
    if (missing.isEmpty) return;
    try {
      final rows = await Api.containing(of.listings);
      _membership = (of.id, rows);
      notifyListeners();
    } catch (_) {
      await Future.wait([for (final id in missing) loadPlaylist(id)]);
    }
  }

  /// The playlist's count and length on screen, until the server's own list arrives.
  void _count(String playlist, int by, num seconds) {
    playlists = [
      for (final p in playlists)
        p.id != playlist
            ? p
            : PlaylistSummary(p.id, p.name, p.songCount + by, p.duration + (by * seconds).round(),
                public: p.public, role: p.role, kind: p.kind, source: p.source, sourceId: p.sourceId),
    ];
  }

  /// A change to a playlist's rows on screen only: a load that left before it must not undo it.
  void _show(String playlist, List<(String, Track)> Function(List<(String, Track)>) change) {
    final d = details[playlist];
    if (d == null) return;
    _localEdits[playlist] = (_localEdits[playlist] ?? 0) + 1;
    details[playlist] = d.withItems(change(d.items));
  }

  /// Adds the song unless the playlist already has it: then it says so and adds nothing ([allowDuplicate]: the picker's
  /// "Add Again", after asking; a song added twice is two rows). True when it was added. The row and the count are on
  /// screen before the server answers, and taken out again if it refuses.
  Future<bool> add(Track t, String playlist, {bool allowDuplicate = false}) async {
    if (!allowDuplicate) {
      if (entriesOf(t, playlist) == null) await loadMembership(t);
      if (entriesOf(t, playlist)?.isNotEmpty ?? false) {
        problem?.call('“${t.title}” is already in “${_nameOf(playlist)}”');
        return false;
      }
    }
    final temporary = 'adding:${_adding++}';
    void tick(List<String> Function(List<String>) change) {
      final m = _membership;
      if (m != null && m.$1 == t.id) m.$2[playlist] = change(m.$2[playlist] ?? const []);
    }

    _show(playlist, (rows) => [...rows, (temporary, t)]);
    tick((ids) => [...ids, temporary]);
    _count(playlist, 1, t.duration);
    notifyListeners();
    try {
      final item = await Api.add(t.listings, playlist);
      tick((ids) => [for (final id in ids) id == temporary ? item : id]);
      final d = details[playlist];
      // now with its id: a queue playing this playlist gets the song too
      if (d != null) {
        _update(d.withItems([...d.items.where((i) => i.$1 != temporary && i.$1 != item), (item, t)]));
      } else if (playingSource?.call() == 'playlist:$playlist') {
        await loadPlaylist(playlist); // playing it without having opened it: the queue still gets the song
      }
      await _refreshPlaylists();
      return true;
    } catch (e) {
      _show(playlist, (rows) => [for (final row in rows) if (row.$1 != temporary) row]);
      tick((ids) => [for (final id in ids) if (id != temporary) id]);
      _count(playlist, -1, t.duration);
      notifyListeners();
      _failed('add to “${_nameOf(playlist)}”', e);
      return false;
    }
  }

  Future<void> remove(String itemId, String playlist) async {
    final d = details[playlist];
    _membership?.$2[playlist]?.remove(itemId);
    if (d != null) _update(d.withItems(d.items.where((i) => i.$1 != itemId).toList()));
    notifyListeners();
    try {
      await Api.remove(itemId, playlist);
      await _refreshPlaylists();
    } catch (e) {
      await loadPlaylist(playlist);
      _failed('remove a song from “${_nameOf(playlist)}”', e);
    }
  }

  /// Moves row `from` to position `to`: the screen updates at once, then the server learns the new neighbours.
  Future<void> moveItem(String playlist, int from, int to) async {
    final d = details[playlist];
    if (d == null || from == to || from < 0 || from >= d.items.length) return;
    final items = [...d.items];
    final moved = items.removeAt(from);
    items.insert(to.clamp(0, items.length), moved);
    _update(d.withItems(items));
    final k = items.indexOf(moved);
    try {
      await Api.moveItem(playlist, moved.$1, k > 0 ? items[k - 1].$1 : null, k + 1 < items.length ? items[k + 1].$1 : null);
    } catch (e) {
      await loadPlaylist(playlist);
      _failed('move a song in “${_nameOf(playlist)}”', e);
    }
  }
}
