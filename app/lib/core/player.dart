import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileSystemException, Platform, SocketException, TlsException;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart' as ja;
import 'package:shared_preferences/shared_preferences.dart';

import 'android_sound.dart';
import 'api.dart';
import 'audio_cache.dart';
import 'audio_download.dart';
import 'autoplay.dart';
import 'catalog.dart';
import 'download_store.dart';
import 'loopback_audio.dart';
import 'jam.dart';
import 'jiosaavn_lookup.dart';
import 'models.dart';
import 'mp4_defrag.dart';
import 'play_queue.dart';
import 'playback_log.dart';
import 'saved.dart';
import 'youtube.dart';

/// Playback: the queue (PlayQueue) plus the audio, the events the server records (play, skip, finish), copies that
/// fail falling back to the song's other copies, and the next songs prefetched. It has the same behaviour as the
/// Mac app's Player.swift.
///
/// The audio is each system's own player (just_audio): Media Foundation on Windows, ExoPlayer on Android, AVPlayer on
/// the Mac preview. A bundled engine (mpv, through media_kit) cost ~1.05% of a core on its own while playing, the
/// whole budget whatever its buffers; the system's player is what the Mac app uses at ~0.3% in all.
///
/// Footprint: listeners hear about changes of song, play/pause, buffering, the queue and Now Playing, never about
/// the position, which is read when needed (`readPosition`).
class Player extends ChangeNotifier implements JamPlayer {
  final ja.AudioPlayer _audio;
  final queue = PlayQueue();

  /// What plays next, for every view that shows it: the room's queue in a jam, else this device's Up Next, each song with
  /// what playing it does. One answer for all of them: Home's card read this device's queue in a jam, and showed nothing
  /// while Now Playing showed the room's (24 Oct).
  List<NextSong> get nextSongs {
    final room = jam?.state;
    if (room != null) {
      final session = jam!;
      return [for (final e in room.queue) NextSong(e.entryId, e.track, () => session.jump(e))];
    }
    final from = queue.index + 1;
    return [for (final (i, t) in queue.upNext.indexed) NextSong('${from + i}|${t.id}', t, () => jump(from + i))];
  }
  final List<StreamSubscription> _subs = [];

  /// The playing song's id, on its own: song rows listen to this, not to every play/pause and buffering change.
  final currentId = ValueNotifier<String?>(null);
  @override
  bool isPlaying = false;
  bool isBuffering = false;
  bool showNowPlaying = false;
  /// Beside the song in Now Playing: 'upNext', 'lyrics' or 'none'.
  /// A phone opens on the cover, as the iPhone does (Up Next over it covered the artwork every time); a computer has the room
  /// for Up Next beside it.
  String panel = defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS ? 'none' : 'upNext';
  double volume = 1;
  String? message; // "Couldn't play …", shown for a few seconds
  Timer? _messageTimer;

  /// Settings › Playback › Autoplay, applied by Settings: on by default.
  static bool autoplay = true;

  final _autoplay = Autoplay();
  final AudioCache _cache;
  final AudioDownloads _fetches;
  final _downloads = DownloadStore.shared;

  /// How long the player may take to open a copy before it counts as one that will not load.
  @visibleForTesting
  static Duration loadTimeout = const Duration(seconds: 15);

  /// The waits between tries at a song when the network fails, not the copy: ~30 s, about what a phone needs to go from
  /// wifi to mobile data or through a tunnel.
  static const usualWaits = [
    Duration(milliseconds: 400), Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4), Duration(seconds: 8), Duration(seconds: 15),
  ];
  @visibleForTesting
  static List<Duration> networkWaits = usualWaits;

  /// The file the loaded audio plays from (a download or a cached song), or null when it streams from the network. A
  /// file that will not play is deleted and the song is loaded again from the network.
  File? _fromFile;
  bool _fromDownload = false;

  int _copy = 0; // which of the current song's listings is loaded
  final Set<int> _tried = {}; // the copies of the current song already tried: a failed copy is not tried again
  int _failuresInARow = 0;
  bool _reported = false; // the current song's "play" was sent
  /// Which way the queue is being walked: -1 after ⏮, else 1. A song that will not load is passed in the same
  /// direction (it went forward whichever way you were going, so ⏮ onto a failing song jumped forward again, 29 Oct).
  int _heading = 1;
  int _loads = 0; // each load's number: news about a replaced copy is ignored
  bool _loading = false;
  bool _given = false; // the copy being loaded was handed to the player: what it says before that is of the last one
  bool _ready = false; // the loaded copy has been ready: a "completed" before that is the replaced copy's
  double _startsAt = 0; // where the copy being loaded will start: the song's place until it is ready
  bool _hushed = false; // the song before this one, silent while this one's address is looked up
  // How long the loaded copy has really played, from _heardFrom (its start or the last seek). A copy that "finishes" far
  // sooner than its length did not play: Windows takes a fragmented MP4 with an edit list (YouTube Music's) as already
  // over, jumps to its end and reports it finished, which moved on to the next song without a word
  final _heard = Stopwatch();
  double _heardFrom = 0;
  bool _refetched = false; // this copy's file was already dropped and fetched again once: a second failure moves on
  // Where the song last stopped short (a stream cut off mid-song), kept for the next copy to carry on from; and where it
  // was last picked up again from a new link. A song cut again within 10 s of where it was picked up is given up on
  // (that link or copy is bad); one that played on past that was a second blip, and is picked up again.
  double? _cutAt;
  double _pickedUpAt = -1000;
  int _networkTries = 0; // tries at the current song that the network failed
  bool _waiting = false; // for the network, between two of them
  bool _askedForCopies = false; // the server was asked for other copies of the current song
  int _pausesAtLoad = 0; // _pauses when the load running now began: more since, and you paused meanwhile

  /// YouTube sent the start of the last song asked of it and refused the rest (AudioDownload.isCutOff). It then does so to
  /// every song until the app starts again, so its other copies are passed over. Over once a whole song of its comes in.
  bool _youTubeCutsOff = false;
  static const _cutOffReason = "YouTube isn't sending whole songs right now.";

  /// What JioSaavn has of the songs asked about, by Track.id (empty when it has none), and the asking still going on.
  final _onJioSaavn = <String, List<Listing>>{};
  final _askingJioSaavn = <String, Future<List<Listing>?>>{};

  /// [audio] and [fetches]: tests give fakes; the app uses the system's player and the shared cache.
  Player({ja.AudioPlayer? audio, AudioDownloads? fetches})
      : _audio = audio ?? ja.AudioPlayer(audioPipeline: AndroidSound.available ? AndroidSound.shared.pipeline : null),
        _fetches = fetches ?? AudioDownloads.shared,
        _cache = (fetches ?? AudioDownloads.shared).cache {
    _fetches.onEnded = _fetchEnded;
    _applyVolume();
    _subs.add(_audio.playerStateStream.listen((st) {
      final playing = st.playing && st.processingState != ja.ProcessingState.completed;
      final buffering = _waiting ||
          st.playing && (st.processingState == ja.ProcessingState.loading || st.processingState == ja.ProcessingState.buffering);
      playing ? _heard.start() : _heard.stop();
      if (playing != isPlaying || buffering != isBuffering) _set(() { isPlaying = playing; isBuffering = buffering; });
      if (st.processingState == ja.ProcessingState.ready && _given && !_ready) {
        _ready = true;
        _heard.reset(); // heard from when it can be: not while it opened
        // the run of failures ends once a song is heard (_ended, _skipIfPlaying), not here: a copy can load and still
        // not play
        if (!_reported) {
          _reported = true;
          _report('play', current, 0);
        }
      }
      // while a load runs, "completed" is the previous copy's state, not news: acting on it skipped the song loading.
      // Nor after it, until the new copy has been ready: Windows' player still reported the replaced copy's "completed"
      // once the load had returned, which ended the new copy before it started ("Couldn't play" with a copy that plays,
      // and a jam host skipped the room's song, 15 Oct, #30)
      if (st.processingState == ja.ProcessingState.completed && !_loading && _ready) {
        _endedTooSoon() ? _failed(playing: true) : _ended();
      }
    }));
    // a copy that dies while playing; a failed load is caught in _load (counted once, not twice)
    _subs.add(_audio.playbackEventStream.listen((_) {}, onError: (Object _, StackTrace _) { if (!_loading) _failed(); }));
  }

  /// Where the song is now (the player keeps it: no reports per second).
  Future<double> readPosition() async => position;

  Track? get current => queue.current;

  /// The copy that is loaded: the song's best at first, then the one the user chose, or the next after a failure.
  Listing? get playingListing {
    final t = current;
    return t == null ? null : t.listings[_copy.clamp(0, t.listings.length - 1)];
  }

  /// Until the song's own audio is ready, where it will start: the player still gives the place of the song before it,
  /// which the bar, the lyrics and the lock screen showed for this one (24 Dec).
  @override
  double get position => _restoredAt ?? (_ready ? _audio.position.inMilliseconds / 1000 : _startsAt);

  /// The playing copy's length: its audio's, but never past its listed length + 1 s. Apple's player reports YouTube's
  /// AAC files at about twice their length (Blinding Lights, 3:20, showed 6:42 left); the listing's length is the
  /// song's.
  double get duration {
    final audio = (_audio.duration?.inMilliseconds ?? 0) / 1000;
    final t = current;
    final listed = t == null ? 0.0 : t.listings[_copy.clamp(0, t.listings.length - 1)].duration.toDouble();
    if (audio <= 0) return listed;
    return listed > 0 ? math.min(audio, listed + 1) : audio;
  }


  void _set(VoidCallback change) {
    change();
    notifyListeners();
  }

  // MARK: queue

  /// How many times something was chosen to play: songs asked for before the last of them are not played (core/start.dart).
  int choices = 0;

  /// [wholeList]: a list's own Play or Shuffle button. In a jam it plays the list (up to 50 songs) for the room, and so
  /// does a tap on a song in a list ([PlayQueue.isList]), from that song and round to the ones above it; a song of a
  /// search or a shelf comes alone.
  Future<void> play(List<Track> tracks,
      {int startAt = 0, List<String>? keys, String? source, bool shuffled = false, bool wholeList = false}) async {
    _heading = 1;
    choices++;
    if (jam != null) {
      if (startAt >= tracks.length) return;
      // the jam says what it did (JamSession.add)
      final rest = wholeList || PlayQueue.isList(source) ? [...tracks.skip(startAt + 1), ...tracks.take(startAt)] : <Track>[];
      final list = [tracks[startAt], ...rest];
      if (shuffled) wholeList ? list.shuffle() : list.setAll(1, rest..shuffle());
      return jam!.add(list, placement: 'now', asList: rest.isNotEmpty);
    }
    await _skipIfPlaying();
    queue.load(tracks, startAt, keys: keys, source: source, shuffled: shuffled);
    _autoplay.reset();
    _start();
  }

  void playNext(Track t) {
    if (jam != null) return jam!.add([t], placement: 'next');
    if (current == null) { play([t]); return; }
    queue.insertNext(t);
    _announce();
    notifyListeners();
  }

  void addToQueue(Track t) {
    if (jam != null) return jam!.add([t]);
    if (current == null) { play([t]); return; }
    queue.append(t);
    _announce();
    notifyListeners();
  }

  Future<void> next() async {
    if (jam != null) return jam!.skip();
    if (current != null) _autoplay.skipped(queue.entries[queue.index], await readPosition());
    await _skipIfPlaying();
    _heading = 1;
    _go(queue.indexAfterNext());
  }

  Future<void> previous() async {
    if (jam != null) return jam!.previous(); // the room's last song, or this one from the start: the server decides
    if (await readPosition() > 3) return seek(0);
    await _skipIfPlaying();
    _heading = -1;
    _go(queue.indexAfterPrevious());
  }

  Future<void> jump(int i) async {
    await _skipIfPlaying();
    _heading = 1;
    _go(i);
  }

  void moveUpNext(int from, int to, {bool? autoplay}) {
    queue.moveUpcoming(from, to, autoplay: autoplay);
    _announce();
    notifyListeners();
  }

  void removeFromUpNext(int offset) {
    queue.removeUpcoming(offset);
    _announce();
    notifyListeners();
  }

  /// A playlist changed: if the queue came from it, the queue follows (PlayQueue.sync).
  void playlistChanged(PlaylistDetail d) {
    if (queue.source != d.queueSource) return;
    queue.sync(d.queueSource, d.items);
    _announce();
    notifyListeners();
  }

  /// Autoplay was switched on: the queue may need songs now.
  void upNextChanged() => _refill();

  void toggleShuffle() {
    queue.setShuffle(!queue.isShuffled);
    _announce();
    notifyListeners();
  }

  void cycleRepeat() => setRepeat(queue.repeat.next);

  /// Up Next may need Autoplay's songs now: it has none of them while the queue repeats.
  void setRepeat(Repeat to) {
    _set(() => queue.repeat = to);
    _refill();
  }

  int _pauses = 0; // each pause the app asked for: a play retried by _play gives way to one

  /// Starts the audio. On Windows a play can be cancelled before it reaches the player: just_audio_windows reports
  /// what Media Foundation is doing ("not playing" while it opens a file) where just_audio expects what was asked
  /// for, and just_audio adopts the report. One that lands while play() is starting turns it back off, and play() then
  /// returns without telling the plugin (12 Oct: a JioSaavn song from the cache, and so a jam host's song, never
  /// started, with no error). So on Windows a play that has not taken is asked again for a moment, unless the song
  /// changed or something paused it meanwhile.
  void _play() {
    _audio.play();
    if (!Platform.isWindows) return;
    final load = _loads, pauses = _pauses;
    () async {
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (load != _loads || pauses != _pauses || _audio.playing) return;
        _audio.play();
      }
    }();
  }

  void _pause() {
    _pauses++;
    _audio.pause();
  }

  void togglePlayPause() {
    if (jam != null) return jam!.setPlaying(!isPlaying); // what the button shows, as on the Mac (docs/jam.md)
    if (current == null) return;
    final from = _restoredAt;
    if (from != null) {
      _resumeAt = from; // brought back from the last launch: loaded now, from where you left it
      _start();
      return;
    }
    _audio.playing ? _pause() : _play();
  }

  void seek(double seconds) {
    if (jam != null) return jam!.seek(seconds);
    _seekLocal(seconds);
  }

  /// From a line of the lyrics, or a note's "Play from here": a paused song plays too, as on the Mac.
  void playFrom(double seconds) {
    seek(seconds);
    if (!isPlaying) togglePlayPause();
  }

  void _seekLocal(double seconds) {
    if (_restoredAt != null) {
      _restoredAt = seconds; // not loaded yet: play starts here
      notifyListeners();
      return;
    }
    if (!_ready) _startsAt = seconds;
    if (_loading && !_ready) return notifyListeners(); // still opening: it starts here (_load)
    _heard.reset();
    _heardFrom = seconds;
    _audio.seek(Duration(milliseconds: (seconds * 1000).round()));
    notifyListeners(); // the line and the lyrics follow at once
    unawaited(_keepSpot(seconds)); // the player may still say the old place
  }

  Future<void> seekBy(double seconds) async {
    seek((await readPosition() + seconds).clamp(0, duration));
  }

  /// Now Playing's source menu: the song now playing switches to another of its copies and carries on from the same
  /// second, paused if it was paused. The cover and the queue do not change, only the audio.
  void switchCopy(Listing listing) {
    final t = current;
    if (t == null) return;
    final i = t.listings.indexWhere((l) => l.key == listing.key);
    if (i < 0 || i == _copy) return;
    final at = position, wasPlaying = isPlaying;
    _tried
      ..clear()
      ..add(i);
    _copy = i;
    _refetched = false;
    _cutAt = null; // a copy chosen by hand starts its own account: where an earlier copy was cut says nothing of it
    _pickedUpAt = -1000;
    _load(t.listings[i], start: wasPlaying, resumeAt: at);
    notifyListeners();
  }

  static const _volumeKey = 'playerVolume';
  static const _beforeMuteKey = 'playerBeforeMute';
  Timer? _saveVolumeTimer;

  void _persistVolume() {
    _saveVolumeTimer?.cancel();
    _saveVolumeTimer = Timer(const Duration(milliseconds: 200), _saveVolume);
  }

  Future<void> _saveVolume() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setDouble(_volumeKey, volume);
      await p.setDouble(_beforeMuteKey, _beforeMute);
    } catch (_) {}
  }

  /// Restores the volume and mute state from preferences.
  Future<void> restore({SharedPreferences? prefs}) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      final v = p.getDouble(_volumeKey);
      if (v != null) {
        volume = v.clamp(0, 1);
        _applyVolume();
      }
      final bm = p.getDouble(_beforeMuteKey);
      if (bm != null) {
        _beforeMute = bm.clamp(0, 1);
      }
      notifyListeners();
    } catch (_) {}
  }

  double _beforeMute = 1;
  void toggleMute() {
    if (volume > 0) {
      _beforeMute = volume;
      setVolume(0);
    } else {
      setVolume(_beforeMute > 0 ? _beforeMute : 1);
    }
  }

  /// [v] is the slider's place, 0…1; the player is given [gain] of it.
  void setVolume(double v) {
    volume = v.clamp(0, 1);
    _applyVolume();
    _persistVolume();
    notifyListeners();
  }

  /// The gain for a slider place: its place to the power 5/3. Players take a linear gain, but loudness is heard in ratios:
  /// +10 dB sounds about twice as loud, so for the slider to change the loudness evenly, half way must sound half as loud:
  /// -10 dB, a quarter -20 dB, a tenth -33 dB. A straight line put a quarter of the way at -12 dB, barely quieter than
  /// full; the cube that followed (13 to 29 Oct) put half at -18 dB and a quarter at -36 dB, which nothing below half
  /// could be heard through.
  static double gain(double place) => place <= 0 ? 0 : math.pow(place, 5 / 3).toDouble();

  void _applyVolume() => _audio.setVolume(_jamSilent || _hushed ? 0 : gain(volume));

  bool _jamSilent = false;
  @override
  void jamSetSilent(bool silent) {
    if (silent == _jamSilent) return;
    _jamSilent = silent;
    _applyVolume();
  }

  void setPanel(String p) => _set(() => panel = panel == p ? 'none' : p);

  void setShowNowPlaying(bool on) => _set(() => showNowPlaying = on && current != null);

  /// Signed out: the music stops and the queue empties (the next request would be refused anyway, and the next
  /// account must not inherit this one's queue).
  Future<void> stop() async {
    _loads++; // a load still asking the server says nothing now
    queue.load(const [], 0, shuffled: false);
    _autoplay.reset();
    currentId.value = null;
    _fetches.keep({});
    _messageTimer?.cancel();
    _resumeAt = null;
    _restoredAt = null;
    _forgetPlace(); // the next account does not get this one's queue
    _set(() {
      isPlaying = false;
      isBuffering = false;
      showNowPlaying = false;
      message = null;
    });
    await _audio.stop();
  }

  // MARK: where you left off (16 Dec)

  double? _restoredAt; // a queue brought back and not loaded yet: the second its song starts at when you press play
  bool _keeps = false; // from restorePlace on: a player nobody asked to restore (a test's) keeps nothing
  String _keptQueue = '';
  String _keptSpot = '';
  Timer? _placeTimer; // only while a song plays
  static const _spotKey = 'resume';

  @override
  void notifyListeners() {
    super.notifyListeners();
    _keepPlace();
  }

  /// The queue (written when it changes), and the song and second. Not in a jam: that queue is the room's.
  void _keepPlace() {
    if (!_keeps || jam != null || current == null) return;
    unawaited(_keepSpot(position));
    final stamp = '${queue.entries.map((e) => e.key).join(',')}|${queue.index}|${queue.isShuffled}|${queue.repeat.name}';
    if (stamp != _keptQueue) {
      _keptQueue = stamp;
      unawaited(Saved.write('queue', {'server': Api.base, ...queue.toJson()}));
    }
    if (isPlaying) {
      _placeTimer ??= Timer.periodic(const Duration(seconds: 10), (_) => unawaited(_keepSpot(position)));
    } else {
      _placeTimer?.cancel();
      _placeTimer = null;
    }
  }

  Future<void> _keepSpot(double at) async {
    final t = current;
    if (!_keeps || jam != null || t == null) return;
    final spot = jsonEncode({'song': t.id, 'at': at.floor()});
    if (spot == _keptSpot) return; // on Windows every write rewrites the whole settings file
    _keptSpot = spot;
    try {
      await (await SharedPreferences.getInstance()).setString(_spotKey, spot);
    } catch (_) {}
  }

  void _forgetPlace() {
    _keptQueue = '';
    _keptSpot = '';
    _placeTimer?.cancel();
    _placeTimer = null;
    unawaited(Saved.delete('queue'));
    unawaited(SharedPreferences.getInstance().then((p) => p.remove(_spotKey)).catchError((_) => false));
  }

  /// At launch: the queue, song and second you left, paused. Nothing is fetched until you press play. From here on
  /// they are kept as they change.
  Future<void> restorePlace() async {
    _keeps = true;
    final mine = _loads;
    final j = await Saved.read('queue');
    Map<String, dynamic> spot = const {};
    try {
      spot = jsonDecode((await SharedPreferences.getInstance()).getString(_spotKey) ?? '{}') as Map<String, dynamic>;
    } catch (_) {}
    // something played, or you signed out, while the files were read
    if (j == null || mine != _loads || current != null || jam != null || j['server'] != Api.base) return;
    try {
      queue.restore(j);
    } catch (_) {
      return;
    }
    final t = current;
    if (t == null) return;
    _copy = 0;
    _restoredAt = spot['song'] == t.id ? (spot['at'] as num).toDouble() : 0;
    currentId.value = t.id;
    notifyListeners();
  }

  // MARK: jam (JamSession)

  /// In a jam the room decides what plays, and the transport sends it commands; null otherwise.
  @override
  JamSession? jam;
  double? _resumeAt; // where the room's song was when it was loaded: the room's playhead once ready (JamSession.playhead)
  bool _startPaused = false; // the room is paused: the loaded song waits

  @override
  bool get jamLoading => _loading;

  @override
  String? get jamPlayingKey => playingListing?.key;

  @override
  JamSong? get jamSong {
    final t = current, playing = playingListing;
    if (t == null || playing == null) return null;
    return JamSong(playing, position, playing: isPlaying, copies: JamCommand.otherCopies(t, playing: playing));
  }

  @override
  Future<List<Track>> jamRadio(Listing seed, List<Listing> exclude) async =>
      autoplay ? Catalog.radio(seed, exclude, limit: 10) : const <Track>[];

  @override
  void jamSay(String text) => _show(text);

  /// The host's player: the room's current song, from the room's playhead.
  @override
  Future<void> jamLoad(Track track, double at, {required bool playing}) async {
    await _skipIfPlaying();
    queue.load([track], 0, source: 'jam', shuffled: false);
    _startPaused = !playing;
    _start();
    _resumeAt = at;
    if (!playing) _pause();
  }

  /// The host's player: playing or paused as the room is. While a song loads, the load starts it or not.
  @override
  void jamFollowPlaying(bool playing) {
    _startPaused = !playing;
    if (_loading || _audio.playing == playing) return;
    playing ? _play() : _pause();
  }

  /// The host's player: the room's playhead after someone seeked.
  @override
  void jamFollowSeek(double seconds) => _seekLocal(seconds);

  /// The room's next songs: their audio links are looked up now. This device's own queue holds only the room's current song,
  /// so [_announce] never saw the next ones.
  @override
  void jamWarm(List<Listing> next) => Api.prefetch(next).catchError((_) {});

  // MARK: loading

  void _go(int? i) {
    if (i == null) {
      _pause();
      seek(0);
      return;
    }
    queue.moveTo(i);
    _start();
  }

  void _start() {
    if (current == null) return;
    final first = _startCopy(current!);
    // found on JioSaavn since the song was queued: with its other copies from here on
    if (!current!.listings.any((l) => l.key == first.key)) queue.addCopies(_onJioSaavn[current!.id]!);
    final t = current!;
    _copy = t.listings.indexWhere((l) => l.key == first.key);
    _tried
      ..clear()
      ..add(_copy);
    _reported = false;
    _refetched = false;
    _cutAt = null;
    _pickedUpAt = -1000;
    _networkTries = 0;
    _askedForCopies = false;
    currentId.value = t.id;
    // the song before this one goes silent now, not when this one's address arrives (as on the Mac and the iPhone).
    // Silent, not paused: the player's "playing" is what the buttons show, and what the new song starts with
    _hushed = true;
    _applyVolume();
    _load(first);
    _announce();
    unawaited(_findOnJioSaavn(t));
    notifyListeners();
  }

  /// The copy a song starts with: its best; for one known only on YouTube, JioSaavn's when it was found there in the same
  /// version. While YouTube is cutting songs off, any other source's. One already kept on this device plays whole.
  Listing _startCopy(Track t) {
    final best = t.best;
    if (jam != null || t.chosen || !YouTubeLookup.resolvesOnDevice(best.source)) return best;
    if (_downloads.folder != null && _downloads.fileFor(t) != null || _cache.peek(best.key) != null) return best;
    if (_jioSaavnFirst) {
      for (final l in _onJioSaavn[t.id] ?? const <Listing>[]) {
        if (l.explicit == null || best.explicit == null || l.explicit == best.explicit) return l;
      }
    }
    return _worthAsking(best) ? best : t.listings.where(_worthAsking).firstOrNull ?? best;
  }

  /// JioSaavn's copies come first, unless Settings › Playback › Preferred Source says YouTube.
  static bool get _jioSaavnFirst => Track.preferredSource == null || Track.preferredSource == 'jiosaavn';

  bool _worthAsking(Listing l) => !(_youTubeCutsOff && YouTubeLookup.resolvesOnDevice(l.source));

  /// A song's copies on JioSaavn, looked for from here (JioSaavnLookup) once a run. None for a song that has one already.
  Future<List<Listing>> _lookOnJioSaavn(Track t) async {
    if (t.listings.any((l) => l.source == 'jiosaavn')) return const [];
    final known = _onJioSaavn[t.id];
    if (known != null) return known;
    final found = await (_askingJioSaavn[t.id] ??= () async {
      try {
        final ids = await JioSaavnLookup.ids(t.title, t.artists.firstOrNull);
        return ids.isEmpty ? const <Listing>[] : await Catalog.copies(t.listings, onJioSaavn: ids);
      } catch (_) {
        return null; // no answer: asked again the next time
      }
    }());
    _askingJioSaavn.remove(t.id);
    if (found != null) _onJioSaavn[t.id] = found;
    return found ?? const [];
  }

  /// The song that just started, and has only YouTube's copies: JioSaavn's join them. It plays on as it is; they are there
  /// at once if YouTube cuts it off, in the source menu, and first the next time.
  Future<void> _findOnJioSaavn(Track t) async {
    if (jam != null || !_jioSaavnFirst) return;
    final found = await _lookOnJioSaavn(t);
    if (current?.id != t.id) return;
    final more = _unknown(found);
    if (more.isEmpty) return;
    queue.addCopies(more);
    notifyListeners();
  }

  /// Those of [found] the current song does not have.
  List<Listing> _unknown(List<Listing> found) {
    final known = {...?current?.listings.map((l) => l.key)};
    return [for (final l in found) if (!known.contains(l.key)) l];
  }

  /// A song's fetch is over. Refused after its start, the song playing goes to another copy now, or says why it cannot,
  /// instead of playing the seconds it has and standing silent. Paused, it waits: nothing starts by itself.
  void _fetchEnded(AudioDownload d) {
    if (!YouTubeLookup.resolvesOnDevice(d.key.split(':').first)) return;
    if (d.isComplete) _youTubeCutsOff = false;
    if (!d.isCutOff) return;
    _youTubeCutsOff = true;
    if (playingListing?.key != d.key || _fromFile != null || !(_audio.playing || _loading)) return;
    _failed(paused: _loading && _pauses != _pausesAtLoad);
  }

  /// Loads [l] and plays it, or leaves it paused with [start] false. [resumeAt] is the second to carry on from when a
  /// copy is chosen in the middle of a song; a second or less, or the last two, start the copy from its beginning.
  Future<void> _load(Listing l, {bool fresh = false, bool start = true, double? resumeAt}) async {
    final mine = ++_loads, pauses = _pausesAtLoad = _pauses;
    final began = DateTime.now();
    _restoredAt = null;
    _startsAt = math.max(0, resumeAt ?? _resumeAt ?? 0);
    _loading = true;
    _given = _ready = false;
    if (_waiting) _set(() => _waiting = isBuffering = false);
    try {
      final Uri uri;
      try {
        uri = await _plan(l, fresh: fresh);
      } catch (e) {
        if (mine != _loads || !_isNetwork(e)) rethrow;
        _log('no network: $e');
        unawaited(_tryAgain(start: start, resumeAt: resumeAt)); // not loading while it waits: play can be pressed
        return;
      }
      if (mine != _loads) return; // replaced while asking
      _networkTries = 0;
      final child = ja.AudioSource.uri(uri);
      _given = true;
      _hushed = false;
      _applyVolume();
      // Bounded, so that a copy the player never finishes opening fails like any other and the next one is tried:
      // Windows' player, given a file that is not there, stayed "loading" with no error, and the song sat at 0:00
      // (15 Oct, #30). Only the player's own opening counts: a slow fetch in _plan is not timed.
      if (Platform.isMacOS || Platform.isIOS) {
        // Apple's player: the song ends at its listed length + 1 s, as in the Mac app (a misread length played on in
        // silence there); the clip is AVPlayer's own end time, nothing measured per second
        await _audio
            .setAudioSource(ja.ClippingAudioSource(child: child, end: l.duration > 0 ? Duration(seconds: l.duration + 1) : null))
            .timeout(loadTimeout);
      } else {
        await _audio.setAudioSource(child).timeout(loadTimeout);
      }
      if (mine != _loads) return;
      // The room's song, ready before its beat (docs/jam.md, "The start beat"): held until then, so every device starts
      // it from 0:00 together. A song that is ready after its beat starts where the room is, as it always did.
      final forRoom = jam != null && _resumeAt != null;
      final loadedIn = DateTime.now().difference(began).inMilliseconds;
      var held = 0;
      if (forRoom) {
        final wait = jam?.untilStart ?? 0;
        if (wait > 0) {
          held = (wait * 1000).round();
          await Future<void>.delayed(Duration(milliseconds: held));
          if (mine != _loads) return;
        }
        _log(held > 0
            ? 'jam: ready in $loadedIn ms, held $held ms for the room to start'
            : 'jam: ready in $loadedIn ms, after the room started (it began at ${(jam?.playhead ?? 0).toStringAsFixed(1)} s)');
      }
      // a copy chosen mid-song (resumeAt) or the room's song in a jam (_resumeAt) carries on from that second; a second
      // or less, or the last two, start from the beginning
      final at = forRoom && resumeAt == null ? jam?.playhead ?? _startsAt : _startsAt;
      _resumeAt = null;
      var from = 0.0;
      if (at > 1) {
        final length = _audio.duration;
        if (length == null || at < length.inMilliseconds / 1000 - 2) {
          await _audio.seek(Duration(milliseconds: (at * 1000).round()));
          from = at;
        }
      }
      if (mine != _loads) return;
      _heard.reset();
      // where the copy starts, as asked, not as read back: Windows' player can still report the replaced copy's place
      // (224 s of a copy that had not started), which made a copy that ended at once look heard to its end (#30)
      _heardFrom = from;
      if (start && pauses == _pauses && !(jam != null && _startPaused)) _play(); // paused meanwhile: it stays paused
    } catch (e) {
      // why a copy did not load (on the Mac preview, YouTube copies fail with -1 "unknown error")
      final why = e is ja.PlayerException ? 'code ${e.code}, ${e.message}' : e;
      debugPrint('copy did not load (${l.source}): $why');
      if (mine != _loads) return; // an older load's failure says nothing now
      _log('did not load: $why');
      // a file that will not play is deleted and the song fetched again, once, before any other copy is tried
      if (await _refetch(l, start: start, resumeAt: resumeAt)) return;
      if (mine == _loads) _failed(paused: pauses != _pauses); // a copy that will not load
    } finally {
      if (mine == _loads) _loading = false;
    }
  }

  /// The network failed, not a copy or the server's answer.
  static bool _isNetwork(Object e) => e is http.ClientException || e is SocketException || e is TimeoutException || e is TlsException;

  /// The current song once more after a wait ([networkWaits]), from the next of its copies that has not failed: one source
  /// can be out of reach while another answers. After the last wait it stops there and keeps the place, so play goes on
  /// from it. Every copy was blamed, then the song passed over, all within a second of the network going (24 Dec).
  Future<void> _tryAgain({required bool start, double? resumeAt}) async {
    final t = current;
    if (t == null) return;
    final mine = _loads;
    _audio.pause(); // the song before this one, if it is still playing
    if (jam == null) _restoredAt = resumeAt ?? _resumeAt ?? 0; // not loaded: play, pressed now or later, starts it here
    if (_networkTries >= networkWaits.length) {
      _networkTries = 0;
      if (jam != null) return _show("Couldn't play “${t.title}”. The jam plays on.");
      PlaybackLog.add('  → stopped: no network');
      return _show('No connection. Press play to try again.');
    }
    final wait = networkWaits[_networkTries++];
    _set(() => _waiting = isBuffering = true);
    if (_networkTries > 1) _show('No connection. Trying again…');
    await Future<void>.delayed(wait);
    if (mine != _loads || t != current) return;
    _tried.remove(_copy); // the network's fault, not this copy's
    final n = t.listings.length;
    _copy = [for (var i = 1; i <= n; i++) (_copy + i) % n].firstWhere((i) => !_tried.contains(i), orElse: () => _copy);
    _tried.add(_copy);
    await _load(t.listings[_copy], fresh: resumeAt != null, start: start, resumeAt: resumeAt);
  }

  /// Every copy known has failed: the server is asked once for others of the same recording (a video taken down is often
  /// there under another id, or on the other source), before the song is given up on.
  Future<void> _findCopies(Track t, {required bool start}) async {
    final mine = ++_loads;
    _askedForCopies = _loading = true;
    try {
      var more = _unknown(await _lookOnJioSaavn(t));
      if (mine != _loads) return;
      if (more.isEmpty) more = _unknown((await Catalog.copies(t.listings)).where(_worthAsking).toList());
      if (mine != _loads) return;
      if (more.isNotEmpty) {
        queue.addCopies(more);
        PlaybackLog.add('  → another copy found: ${more.first.source} ${more.first.id}');
        _copy = current!.listings.indexWhere((l) => l.key == more.first.key);
        _tried.add(_copy);
        _refetched = false;
        return await _load(more.first, start: start, resumeAt: _cutAt);
      }
    } catch (e) {
      if (mine != _loads) return;
      if (_isNetwork(e)) {
        _askedForCopies = false;
        return await _tryAgain(start: start, resumeAt: _cutAt);
      }
    } finally {
      if (mine == _loads) _loading = false;
    }
    _failed();
  }

  /// The address to play [l] from: its downloaded file, else its cached file, else the network. With the cache on, a
  /// song from the network is fetched whole in bounded ranges while it plays (LoopbackAudio serves it to the player)
  /// and kept; with it off, the player gets the audio's own address as before.
  Future<Uri> _plan(Listing l, {bool fresh = false}) async {
    _fromFile = null;
    final t = current;
    if (t != null && _downloads.folder != null) {
      // the default copy plays whichever copy of the song was downloaded; another copy only when it is the one downloaded
      final saved = _downloads.fileFor(t, copy: l.key == t.listings.first.key ? null : l);
      if (saved != null && saved.existsSync()) {
        // the user's own file: one that cannot be made playable is passed over for the next copy, never deleted
        await _plain(saved);
        _fromFile = saved;
        _fromDownload = true;
        return saved.uri;
      }
    }
    final cached = _cache.file(l.key);
    if (cached != null) {
      _fromFile = cached; // first: a cached file that cannot be made playable is deleted and fetched again
      _fromDownload = false;
      return (await _plain(cached)).uri;
    }
    final url = await Api.audioUrl(l, fresh: fresh);
    // Windows cannot play YouTube Music's fragmented MP4 as it arrives (see Mp4Defrag): a YouTube copy is fetched whole
    // first, with the cache off too (its file then goes at the next song's fetch, AudioCache.evict); given the link
    // instead, Windows ended a YouTube Music copy at once (15 Oct, #30). Bounded ranges come at full speed, so that is a
    // second or two on a good connection
    if (Platform.isWindows && YouTubeLookup.resolvesOnDevice(l.source) && _cache.folder != null) {
      final download = _fetches.fetch(l.key, Uri.parse(url))..start();
      _fetches.keep(_wanted(l.key));
      await download.whole();
      if (!download.isComplete) {
        throw StateError('The audio did not arrive whole: ${download.failure ?? (download.isCancelled ? 'cancelled' : 'unfinished')}');
      }
      final file = _cache.path(l.key);
      _fromFile = file;
      _fromDownload = false;
      return (await _plain(file)).uri;
    }
    if (!_cache.enabled) return Uri.parse(url);
    try {
      final download = _fetches.fetch(l.key, Uri.parse(url))..start();
      _fetches.keep(_wanted(l.key));
      return await LoopbackAudio.shared.serve(download);
    } catch (_) {
      return Uri.parse(url); // the loopback server could not start: the audio plays as it did without a cache
    }
  }

  /// [f], ready for the player: on Windows rewritten as a plain MP4 when it is a fragmented one (YouTube's, see
  /// Mp4Defrag). Throws when [f] is not there or cannot be rewritten, which fails the load. Both were handed to the
  /// player before: a YouTube Music copy left fragmented ended at once, and a missing file never finished opening, so
  /// the song sat at 0:00 with no word (15 Oct, #30).
  Future<File> _plain(File f) async {
    if (!f.existsSync()) throw FileSystemException('The audio file is not there', f.path);
    if (Platform.isWindows) await Mp4Defrag.ensurePlain(f);
    return f;
  }

  /// Whether the copy that just "finished" stopped far short of its length: heard for under half of what was left
  /// when it started or was last moved, on a song long enough to tell.
  bool _endedTooSoon() {
    final left = duration - _heardFrom;
    return left > 10 && _heard.elapsedMilliseconds / 1000 < left / 2;
  }

  /// Deletes the file the loaded audio plays from, when it plays from one. Returns whether there was one.
  Future<bool> _dropFile() async {
    final f = _fromFile;
    if (f == null) return false;
    _fromFile = null;
    try {
      if (_fromDownload) {
        await _downloads.dropFile(f);
      } else if (f.existsSync()) {
        f.deleteSync();
      }
    } catch (e) {
      // another program has it open: the copy is loaded again all the same, and the next copy follows if it fails
      // again (unhandled, this error stopped the song from loading again at all)
      debugPrint('could not delete ${f.path}: $e');
    }
    return true;
  }

  /// A copy that would not play from its file: the file is deleted and the copy loaded again from the network, with a
  /// new link, once; then the next copy is tried. Returns whether it loaded it again.
  Future<bool> _refetch(Listing l, {required bool start, double? resumeAt}) async {
    if (_refetched || _fromFile == null) return false;
    _refetched = true;
    final load = _loads;
    await _dropFile();
    if (load != _loads) return true; // another copy or song was loaded meanwhile
    if (YouTubeLookup.resolvesOnDevice(l.source)) YouTubeLookup.instance.forget(l.id);
    await _load(l, start: start, resumeAt: resumeAt);
    return true;
  }

  /// The songs whose fetch is worth keeping: the playing one and the next.
  Set<String> _wanted(String? playing) {
    final next = queue.upNext.firstOrNull;
    return {?playing, if (next != null) _startCopy(next).key};
  }

  /// One line in the playback log about the copy that is playing.
  void _log(String what) {
    final t = current;
    if (t == null) return;
    final l = t.listings[_copy.clamp(0, t.listings.length - 1)];
    PlaybackLog.add('$what  ${l.source} ${l.id}  “${t.title}”');
  }

  /// A copy failed: the next copy at once (and the server told, so its cache fetches a fresh link); after the last
  /// copy, the next song. Three songs in a row that will not play stop the player instead of cycling the queue.
  /// [playing]: the copy was meant to be playing, though the player no longer says so (it "finished" too soon).
  /// [paused]: the user paused while it loaded.
  void _failed({bool playing = false, bool paused = false}) {
    final t = current;
    if (t == null) return;
    final start = playing || isPlaying || !paused && (_loading || !_reported);
    if (_fromFile != null && !_refetched) {
      // a file that stopped playing: deleted, and the same copy loaded again from the network, once
      unawaited(_refetch(t.listings[_copy], start: start));
      return;
    }
    // A song that had been playing and stopped short (a dropped connection, a link that stopped working when the phone
    // left the wifi: YouTube's are tied to the address they were asked from) is picked up again where it stopped, from a
    // new link, before any copy is blamed. It was the next copy from 0:00, or the next song, with no word (the lo-fi
    // playlist, 18 Dec). A copy that never became ready was not cut (its place was the song's before it, and the next
    // copy started there: 0:14 into a song nobody had heard, 24 Dec). Nor was a copy that jumped to its own end
    // (Windows' player, for a fragmented MP4): that is a bad copy.
    final at = position;
    final cut = _ready && at > 3 && at < duration - 3;
    if (cut) _cutAt = at;
    final failedCopy = t.listings[_copy];
    final cutOff = !_worthAsking(failedCopy); // YouTube refuses the rest of every song: a new link changes nothing
    if (cut && !cutOff && at > _pickedUpAt + 10) {
      _pickedUpAt = at;
      _log('cut off at ${at.round()} s of ${duration.round()} s: picked up again from a new link');
      _load(failedCopy, fresh: true, start: start, resumeAt: at);
      return;
    }
    _log(cutOff ? 'YouTube refused it past its start' : cut ? 'cut off again at ${at.round()} s, near where it was picked up: this copy is given up on' : 'would not play');
    // a YouTube link this device looked up and that would not play: never handed out again
    if (YouTubeLookup.resolvesOnDevice(failedCopy.source)) YouTubeLookup.instance.forget(failedCopy.id);
    _tried.add(_copy);
    final next = List.generate(t.listings.length, (i) => i).where((i) => !_tried.contains(i) && _worthAsking(t.listings[i])).firstOrNull;
    if (next != null) {
      final failed = failedCopy.sourceName, to = t.listings[next].sourceName;
      _copy = next;
      _tried.add(next);
      _refetched = false;
      // "another" when both copies are from one source: "didn't load. Playing the YouTube Music copy" reads as nonsense
      PlaybackLog.add('  → the ${t.listings[next].source} ${t.listings[next].id} copy${_cutAt == null ? '' : ', from ${_cutAt!.round()} s'}');
      _show('${cutOff ? _cutOffReason : "That $failed copy didn't load."} Playing ${failed == to ? 'another' : 'the'} $to copy.');
      // paused by the user and then failing hands over paused; a copy that failed while loading was meant to play
      _load(t.listings[next], start: start, resumeAt: _cutAt);
      return;
    }
    if (!_askedForCopies) {
      unawaited(_findCopies(t, start: start));
      return;
    }
    // In a jam a copy failing is this device's alone: the room plays on, and this device waits for the next song
    // (docs/jam.md). A skip here moved the room on for everyone: a member's failure until 12 Oct, the host's until 17 Oct
    if (jam != null) return _show("Couldn't play “${t.title}”. The jam plays on.");
    _failuresInARow++;
    PlaybackLog.add('  → no copy left: $_failuresInARow song${_failuresInARow == 1 ? '' : 's'} in a row');
    if (_failuresInARow >= 3) {
      _failuresInARow = 0;
      _pause();
      _restoredAt = _cutAt ?? 0; // play loads this song again: the player still holds the last one that played
      _show("Stopped: “${t.title}” and the two before it didn't play. Press play to try again.");
      return;
    }
    final cutsIt = _youTubeCutsOff && t.listings.any((l) => YouTubeLookup.resolvesOnDevice(l.source));
    _show("Couldn't play “${t.title}”.${cutsIt ? ' $_cutOffReason' : ''}");
    // on in the direction of travel (a song that was heard first failed mid-song: forward); with nothing before it,
    // the song after, back to where ⏮ started
    final back = _heading < 0 && _heard.elapsed < const Duration(seconds: 3);
    _go(back ? queue.indexAfterPrevious() ?? queue.indexAfterNext() : queue.indexAfterNext());
  }

  void _ended() {
    _failuresInARow = 0; // a song played to its end
    _heading = 1;
    _report('finish', current, duration.round());
    if (jam != null) return jam!.songEnded(); // the room moves on at the first device to finish (docs/jam.md)
    _go(queue.indexAfterEnd());
  }

  Future<void> _skipIfPlaying() async {
    final t = current;
    if (t == null || !_reported) return;
    if (_heard.elapsed >= const Duration(seconds: 3)) _failuresInARow = 0; // this one was heard before moving on
    final at = await readPosition();
    if (duration - at > 3) _report('skip', t, at.round());
  }

  void _report(String type, Track? t, int at) {
    if (t == null) return;
    Api.event(t.listings, type, at).catchError((_) {});
  }

  /// The next [prefetchAhead] songs are made ready: their audio links looked up, so they start at once.
  static const prefetchAhead = 2;

  void _announce() {
    unawaited(_makeReady());
    _refill();
  }

  int _readying = 0; // the newest _makeReady: an older one, waiting for JioSaavn's answer, stops

  Future<void> _makeReady() async {
    final mine = ++_readying;
    final playing = playingListing?.key;
    _fetches.keep(_wanted(playing));
    final next = queue.upNext.take(prefetchAhead).toList();
    // a song known only on YouTube is looked for on JioSaavn first: made ready before that, it was fetched from both
    if (jam == null && _jioSaavnFirst) {
      final unknown = next.where((t) => !t.chosen && !_onJioSaavn.containsKey(t.id));
      await Future.wait(unknown.map(_lookOnJioSaavn));
      if (mine != _readying) return;
      _fetches.keep(_wanted(playing));
    }
    Api.prefetch(next.map(_startCopy).toList()).catchError((_) {});
    // the next song whole, once the playing one is all in; a song that is neither is no longer fetched
    _fetches
        .prefetchNext(playingKey: playing, next: next.isEmpty ? null : _startCopy(next.first),
            linkFor: (l) async => Uri.parse(await Api.audioUrl(l)))
        .catchError((_) {});
  }

  /// Asks the server's radio for songs like the last one the user chose when Up Next runs low (see [Autoplay]).
  /// A list played from its middle goes round to its first songs before that.
  Future<void> _refill() async {
    final waiting = queue.upcoming.length;
    if (autoplay && jam == null && queue.repeat != Repeat.all && waiting <= Autoplay.lowWater && queue.goRound()) {
      _announce();
      notifyListeners();
      return;
    }
    final due = _autoplay.due(queue, enabled: autoplay, blocked: jam != null);
    if (queue.upcoming.length != waiting) notifyListeners();
    if (due == null) return;
    final last = queue.tracks.last;
    final List<Track> songs;
    try {
      songs = await Catalog.radio(due.seed, due.exclude, left: due.left);
    } catch (_) {
      return _autoplay.failed(last);
    }
    if (songs.isEmpty || queue.tracks.lastOrNull?.id != due.lastId) return; // the queue changed meanwhile
    final queued = {for (final t in queue.tracks) ...t.listings.map((l) => l.key)};
    final fresh = songs.where((t) => !t.listings.any((l) => queued.contains(l.key)));
    if (fresh.isEmpty) return;
    for (final t in fresh) {
      queue.appendAutoplay(t);
    }
    _announce();
    notifyListeners();
  }

  /// Something else in the app has a message for the screen (a like or a playlist change that did not go through).
  void say(String text) => _show(text);

  void _show(String text) {
    message = text;
    _messageTimer?.cancel();
    _messageTimer = Timer(const Duration(seconds: 4), () => _set(() => message = null));
    notifyListeners();
  }

  /// Lets the audio go before the window closes (main.dart), while the engine can still hear the native player go.
  Future<void> release() async {
    _placeTimer?.cancel();
    await _keepSpot(position);
    _saveVolumeTimer?.cancel();
    await _saveVolume();
    await _audio.dispose();
  }

  @override
  void dispose() {
    _placeTimer?.cancel();
    _saveVolumeTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _audio.dispose();
    super.dispose();
  }
}

/// One song of what plays next (Player.nextSongs): the song, and playing it from there, in a jam or not.
class NextSong {
  final String id;
  final Track track;
  final void Function() play;
  const NextSong(this.id, this.track, this.play);
}
