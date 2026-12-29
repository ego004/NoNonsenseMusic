import 'dart:math';

import 'models.dart';
import 'shuffle.dart';

/// Repeat: off → all → one → off, as in Apple Music.
enum Repeat {
  off,
  all,
  one;

  Repeat get next => switch (this) { Repeat.off => Repeat.all, Repeat.all => Repeat.one, Repeat.one => Repeat.off };
}

/// One place in the queue.
class Entry {
  final Track track;

  /// Position in the user-chosen order: with shuffle off the entries sort by it, so that order comes back.
  double n;

  /// Names this entry for later edits: a playlist item id, so a song added twice is two entries.
  final String key;

  /// Added by Play Next or Add to Queue: not one of the list's songs, so a playlist sync keeps it.
  final bool queued;

  /// Added by Add to Queue: its place is the end of Up Next, not right after the playing song.
  final bool atEnd;

  /// Added by Autoplay: shown under its own heading in Up Next, after the songs the user queued.
  final bool autoplay;

  Entry(this.track, this.n, this.key, {this.queued = false, this.atEnd = false, this.autoplay = false});
  Entry copyWith({Track? track, double? n, bool? autoplay}) =>
      Entry(track ?? this.track, n ?? this.n, key, queued: queued, atEnd: atEnd, autoplay: autoplay ?? this.autoplay);
}

int _keys = 0;
String _newKey() => 'q${_keys++}-${DateTime.now().microsecondsSinceEpoch}';

/// The order songs play in, apart from the audio: shuffle, repeat, Play Next, Add to Queue, and keeping a playing
/// playlist's queue in step with edits to it. A plain value with no audio, so every rule has a unit test
/// (test/play_queue_test.dart). Ported rule for rule from the Mac app's PlayQueue.swift.
class PlayQueue {
  List<Entry> entries = [];
  int index = 0;
  bool isShuffled = false;
  Repeat repeat = Repeat.off;

  /// Where the queue came from (`playlist:<id>`): that playlist's edits reach the queue only then.
  String? source;

  /// Where the queue was started, shown as "From “Gym”". A change by hand clears `source` but keeps this.
  String? origin;

  /// The queue as kept between launches: each song with its copies, its place in your order, and how it got there.
  Map<String, dynamic> toJson() => {
        'songs': [
          for (final e in entries)
            {
              'best': e.track.best.toJson(), 'listings': [for (final l in e.track.listings) l.toJson()],
              'image': e.track.image, 'n': e.n, 'key': e.key, 'queued': e.queued, 'atEnd': e.atEnd, 'autoplay': e.autoplay,
              'chosen': e.track.chosen,
            }
        ],
        'index': index, 'shuffled': isShuffled, 'repeat': repeat.name, 'source': source, 'origin': origin,
        'above': above.toList(),
      };

  /// The queue as it was, each song playing the same copy. Throws, changing nothing, on a file it cannot read.
  void restore(Map<String, dynamic> j) {
    final songs = [
      for (final s in (j['songs'] as List).cast<Map<String, dynamic>>())
        Entry(
            Track(Listing.fromJson(s['best'] as Map<String, dynamic>),
                [for (final l in s['listings'] as List) Listing.fromJson(l as Map<String, dynamic>)],
                image: s['image'] as String?, choosingVersion: false, chosen: s['chosen'] == true),
            (s['n'] as num).toDouble(), s['key'] as String,
            queued: s['queued'] as bool, atEnd: s['atEnd'] as bool, autoplay: s['autoplay'] as bool),
    ];
    final at = j['index'] as int, again = Repeat.values.byName(j['repeat'] as String);
    entries = songs;
    index = at >= 0 && at < songs.length ? at : 0;
    isShuffled = j['shuffled'] as bool;
    repeat = again;
    source = j['source'] as String?;
    origin = j['origin'] as String?;
    above = {...?(j['above'] as List?)?.cast<String>()}; // none: saved by a version before 0.8.1
  }

  List<Track> get tracks => entries.map((e) => e.track).toList();
  Track? get current => index >= 0 && index < entries.length ? entries[index].track : null;
  String? get currentKey => index >= 0 && index < entries.length ? entries[index].key : null;

  /// The entries after the current one, in play order: what Up Next shows.
  List<Entry> get upcoming => index + 1 < entries.length ? entries.sublist(index + 1) : [];
  List<Track> get upNext => upcoming.map((e) => e.track).toList();

  /// With the queue repeating, the songs that come round after its last one, down to the one playing.
  List<Track> get fromTop => repeat == Repeat.all ? entries.take(index + 1).map((e) => e.track).toList() : const [];

  /// The song Autoplay's station follows: the last one in the queue that Autoplay did not add.
  Track? get autoplaySeed => entries.where((e) => !e.autoplay).lastOrNull?.track;

  /// A new queue. `keys` name the entries (playlist item ids); without them each entry gets its own.
  void load(List<Track> tracks, int startAt, {List<String>? keys, String? source, required bool shuffled, Random? rng}) {
    entries = [
      for (var n = 0; n < tracks.length; n++)
        Entry(tracks[n], n.toDouble(), keys != null && n < keys.length ? keys[n] : _newKey()),
    ];
    index = startAt >= 0 && startAt < tracks.length ? startAt : 0;
    this.source = source;
    origin = source;
    isShuffled = false;
    above = !shuffled && isList(source) ? {for (final e in entries.take(index)) e.key} : {};
    if (shuffled && entries.isNotEmpty) {
      // the chosen song first, then every other song shuffled, including the ones above it, as in Apple Music
      final chosen = entries.removeAt(index);
      entries = [chosen, ...Shuffle.artistSpread(entries, _artist, rng ?? Random())];
      index = 0;
      isShuffled = true;
    }
  }

  static String _artist(Entry e) => e.track.artists.isEmpty ? '' : e.track.artists.first;

  /// On: the songs after the current one are shuffled, while played songs and the current one stay. Off: the
  /// original order returns with the same song playing.
  void setShuffle(bool on, {Random? rng}) {
    if (on == isShuffled) return;
    isShuffled = on;
    final key = currentKey;
    if (key == null) return;
    if (on) {
      entries = [...entries.sublist(0, index + 1), ...Shuffle.artistSpread(entries.sublist(index + 1), _artist, rng ?? Random())];
    } else {
      entries.sort((a, b) => a.n.compareTo(b.n));
      index = entries.indexWhere((e) => e.key == key).clamp(0, entries.length);
    }
  }

  /// A song ends by itself: repeat one plays it again; at the end, repeat all starts over, repeat off stops (null).
  int? indexAfterEnd() => repeat == Repeat.one ? index : _step(1);

  /// Skip forward: always another song (repeat one does not trap the user), wrapping round unless repeat is off.
  int? indexAfterNext() => _step(1);

  /// Step back one song (after 3 s into a song the player restarts it instead).
  int? indexAfterPrevious() => _step(-1);

  int? _step(int by) {
    if (entries.isEmpty) return null;
    final target = index + by;
    if (target >= 0 && target < entries.length) return target;
    return repeat == Repeat.off ? null : (target + entries.length) % entries.length;
  }

  void moveTo(int i) {
    if (i < 0 || i >= entries.length) return;
    index = i;
    above.removeAll(entries.skip(i).map((e) => e.key)); // gone back to: it and the ones after it play from here
  }

  /// The songs above the one you tapped in a list, not played yet, by key: they come after its last one ([goRound]).
  Set<String> above = {};

  /// Whether a queue from [source] is a list you put on, which plays whole: a playlist, an album, Liked Songs,
  /// Downloads. Not an artist's top songs, a search or Recently Played. As on the Mac and iPhone.
  static bool isList(String? source) =>
      source != null &&
      (source.startsWith('playlist:') || source.startsWith('album:') || source == 'liked' || source == 'downloads');

  /// The list is running out: the songs above the one you started it from come next, so a playlist plays whole before
  /// Autoplay adds anything. False when there are none.
  bool goRound({Random? rng}) {
    final back = entries.where((e) => above.contains(e.key)).toList();
    above = {};
    final playing = currentKey;
    if (back.isEmpty || playing == null) return false;
    final rest = entries.where((e) => !back.contains(e)).toList();
    var n = rest.map((e) => e.n).reduce(max);
    if (isShuffled) back.shuffle(rng);
    entries = [...rest, for (final e in back) e.copyWith(n: ++n)];
    index = entries.indexWhere((e) => e.key == playing);
    source = null; // an edit to the list now would put them back above
    return true;
  }

  /// Autoplay's songs still to come go, all but the next: you left the last ones, so others are asked for.
  void dropAutoplay() {
    final next = upcoming.where((e) => e.autoplay).firstOrNull;
    entries = [
      ...entries.take(index + 1),
      for (final e in upcoming)
        if (!e.autoplay || identical(e, next)) e,
    ];
  }

  /// The playing song has [more] copies than were known: they come after its own.
  void addCopies(List<Listing> more) => entries[index] = entries[index].copyWith(track: entries[index].track.withCopies(more));

  /// Play Next: right after the current song, in the user's order so it stays there when shuffle goes off.
  void insertNext(Track track) {
    if (current == null) return load([track], 0, shuffled: false);
    final here = entries[index].n;
    final following = entries.map((e) => e.n).where((n) => n > here).fold<double?>(null, (m, n) => m == null || n < m ? n : m);
    final n = following == null ? here + 1 : (here + following) / 2;
    entries.insert(index + 1, Entry(track, n, _newKey(), queued: true));
  }

  /// Add to Queue: appended after everything the user queued, at the end of Up Next. Songs Autoplay added stay after
  /// it, so a song the user queues never waits behind them.
  void append(Track track) {
    if (entries.isEmpty) return load([track], 0, shuffled: false);
    var at = entries.length;
    while (at - 1 > index && entries[at - 1].autoplay) {
      at--;
    }
    if (at == entries.length) {
      final last = entries.map((e) => e.n).reduce(max);
      entries.add(Entry(track, last + 1, _newKey(), queued: true, atEnd: true));
    } else {
      entries.insert(at, Entry(track, (entries[at - 1].n + entries[at].n) / 2, _newKey(), queued: true, atEnd: true));
    }
  }

  /// Autoplay: songs like the last one, appended at the very end of Up Next.
  void appendAutoplay(Track track) {
    if (entries.isEmpty) return;
    final last = entries.map((e) => e.n).reduce(max);
    entries.add(Entry(track, last + 1, _newKey(), queued: true, atEnd: true, autoplay: true));
  }

  /// Up Next rearranged by hand. `from` and `to` count from the first song after the current one; `to` is the
  /// moved row's place once moved. The current song never moves. [autoplay]: which side of the Autoplay heading the
  /// song landed on, when Up Next shows one: an Autoplay song dragged up among yours becomes yours, and one of yours
  /// dragged down becomes Autoplay's (Up Next is one queue; the heading only marks where Autoplay's part begins).
  void moveUpcoming(int from, int to, {bool? autoplay}) {
    final list = upcoming;
    if (from < 0 || from >= list.length) return;
    var moving = list.removeAt(from);
    if (autoplay != null) moving = moving.copyWith(autoplay: autoplay);
    list.insert(to.clamp(0, list.length), moving);
    entries = [...entries.sublist(0, index + 1), ...list];
    _handEdited();
  }

  /// Remove one song from Up Next. `offset` counts from the first song after the current one.
  void removeUpcoming(int offset) {
    if (offset < 0 || offset >= upcoming.length) return;
    entries.removeAt(index + 1 + offset);
    _handEdited();
  }

  void clearUpcoming() {
    if (current == null) return;
    entries = entries.sublist(0, index + 1);
    _handEdited();
  }

  /// After a change by hand the queue detaches: its playlist no longer reorders it, and with shuffle off the
  /// arranged order becomes the play order.
  void _handEdited() {
    source = null;
    if (!isShuffled) {
      for (var i = 0; i < entries.length; i++) {
        entries[i].n = i.toDouble();
      }
    }
  }

  /// Apply an edit to the playlist this queue came from. The queue follows it: removed items leave (except the
  /// playing one), new items join at the end, and the playlist's order becomes the play order. Play Next songs
  /// stay next, Add to Queue songs last.
  void sync(String source, List<(String key, Track track)> items) {
    final playing = currentKey;
    if (this.source != source || playing == null) return;
    final queued = upcoming.where((e) => e.queued && !e.atEnd).toList();
    final atEnd = upcoming.where((e) => e.queued && e.atEnd).toList();
    final order = <String, double>{};
    for (var i = 0; i < items.length; i++) {
      order.putIfAbsent(items[i].$1, () => i.toDouble());
    }
    entries.removeWhere((e) => (e.queued || !order.containsKey(e.key)) && e.key != playing);
    for (final e in entries) {
      final n = order[e.key];
      if (n != null) e.n = n;
    }
    final known = entries.map((e) => e.key).toSet();
    for (var i = 0; i < items.length; i++) {
      if (!known.contains(items[i].$1)) entries.add(Entry(items[i].$2, i.toDouble(), items[i].$1));
    }
    if (!isShuffled) entries.sort((a, b) => a.n.compareTo(b.n));
    index = entries.indexWhere((e) => e.key == playing).clamp(0, entries.length);
    final last = entries.isEmpty ? 0.0 : entries.map((e) => e.n).reduce(max);
    for (var i = 0; i < atEnd.length; i++) {
      entries.add(atEnd[i].copyWith(n: last + i + 1));
    }
    if (queued.isEmpty || index >= entries.length) return;
    final here = entries[index].n;
    final following = entries.map((e) => e.n).where((n) => n > here).fold<double?>(null, (m, n) => m == null || n < m ? n : m) ?? here + 1;
    for (var i = 0; i < queued.length; i++) {
      entries.insert(index + 1 + i, queued[i].copyWith(n: here + (following - here) * (i + 1) / (queued.length + 1)));
    }
  }
}
