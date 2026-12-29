// The player's way out of a copy that will not play (#30), with a fake audio player: a leftover "completed" from the
// replaced copy ends nothing, a load that never returns moves on to the next copy, and a copy fetched again after its
// file failed is really fetched again (never handed back as the deleted file).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart' as ja;
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/audio_cache.dart';
import 'package:nononsense/core/audio_download.dart';
import 'package:nononsense/core/jam.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/playback_log.dart';
import 'package:nononsense/core/player.dart';
import 'package:nononsense/core/range_fetcher.dart';
import 'package:nononsense/core/youtube.dart';

import 'audio_cache_test.dart' show FakeAudioHost, blob;
import 'fake_http.dart' show FakeLink;

/// The system's player as the test drives it: what it was given, and the states the test sends.
class FakeAudio extends ja.AudioPlayer {
  FakeAudio() : super(handleInterruptions: false, handleAudioSessionActivation: false);

  final _states = StreamController<ja.PlayerState>.broadcast();
  final loaded = <Uri>[];
  final onDisk = <bool>[]; // for each file given, whether it was there
  final seeks = <Duration>[]; // where it was told to go
  Future<void>? holdFirst; // the first load returns only when this completes
  Duration pos = Duration.zero;
  Duration? dur = const Duration(seconds: 224);
  bool _playing = false;

  void send(ja.ProcessingState state, {required bool playing}) => _states.add(ja.PlayerState(playing, state));

  @override
  Stream<ja.PlayerState> get playerStateStream => _states.stream;
  @override
  Stream<ja.PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Duration get position => pos;
  @override
  Duration? get duration => dur;
  @override
  bool get playing => _playing;

  @override
  Future<Duration?> setAudioSource(ja.AudioSource audioSource,
      {bool preload = true, int? initialIndex, Duration? initialPosition}) async {
    final source = audioSource is ja.ClippingAudioSource ? audioSource.child : audioSource as ja.UriAudioSource;
    loaded.add(source.uri);
    if (source.uri.isScheme('file')) onDisk.add(File.fromUri(source.uri).existsSync());
    if (loaded.length == 1 && holdFirst != null) await holdFirst;
    return dur;
  }

  @override
  Future<void> play() async => _playing = true;
  @override
  Future<void> pause() async => _playing = false;
  @override
  Future<void> seek(Duration? position, {int? index}) async {
    pos = position ?? Duration.zero;
    seeks.add(pos);
  }
  @override
  Future<void> setVolume(double volume) async => heardAt = volume;
  double? heardAt; // how loud it is
  @override
  Future<void> stop() async => _playing = false;
  @override
  Future<void> dispose() => _states.close();
}

/// The app's server: /play answers with the audio's address, a jam room for the jam's calls; the play events are
/// recorded.
class AppServer extends http.BaseClient {
  final events = <String>[];
  final plays = <String>[]; // each /play asked, with its query: "?serve_fresh=true" is a new link asked for
  Map<String, dynamic>? room;
  bool down = false; // no network: every request fails as the phone's does
  final gone = <String>{}; // copies the source has no more
  final slow = <String, Completer<void>>{}; // copies whose address comes only when the test says
  List<Listing> others = const []; // what /copies finds
  final onJioSaavn = <String, Listing>{}; // what JioSaavn's own search finds, by the title searched for
  final searched = <String>[]; // the searches made there
  List<Listing> radio = const []; // what Autoplay's request is answered with
  int radioAsked = 0, radioFails = 0; // how often it was asked; how many of the next ones fail

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (down) {
      if (path.startsWith('/play/')) plays.add('$path (no network)');
      throw http.ClientException('Failed host lookup', request.url);
    }
    if (gone.any(path.endsWith)) {
      plays.add('$path (gone)');
      return http.StreamedResponse(Stream.value(utf8.encode('{"detail": "gone"}')), 404, request: request);
    }
    if (path.startsWith('/play/')) {
      await slow[path.split('/').last]?.future;
      plays.add('$path${request.url.hasQuery ? '?${request.url.query}' : ''}');
      return http.StreamedResponse(const Stream.empty(), 302,
          headers: {'location': 'http://audio.test${path.substring('/play'.length)}.m4a'}, request: request);
    }
    if (request.url.host == 'www.jiosaavn.com') {
      final asked = request.url.queryParameters['q']!;
      searched.add(asked);
      final found = [for (final e in onJioSaavn.entries) if (asked.startsWith(e.key)) {'id': e.value.id}];
      return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode({'results': found}))), 200, request: request);
    }
    if (path == '/radio') {
      radioAsked++;
      if (radioFails > 0) {
        radioFails--;
        return http.StreamedResponse(Stream.value(utf8.encode('{"detail": "unavailable right now"}')), 502, request: request);
      }
    }
    final body = request is http.Request && request.body.isNotEmpty ? jsonDecode(request.body) : null;
    if (path == '/events') events.add((body as Map)['type'] as String);
    final (status, answer) = switch (path) {
      '/ws-ticket' => (200, {'ticket': 't', 'expires_in': 30}),
      '/jam' => (201, room),
      '/radio' => (200, {'songs': [for (final l in radio) {'best': l.toJson(), 'listings': [l.toJson()]}]}),
      '/copies' => (200, {'listings': [
          for (final l in (body as Map)['jiosaavn'] == null
              ? others
              : onJioSaavn.values.where((l) => (body['jiosaavn'] as List).contains(l.id)))
            l.toJson()
        ]}),
      _ => (200, <String, dynamic>{}),
    };
    return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(answer))), status,
        headers: {'content-type': 'application/json'}, request: request);
  }
}

Listing copy(String source, String id) =>
    Listing(source: source, id: id, title: 'Regardless', artists: const ['Asim Azhar'], duration: 224);

void main() {
  late AppServer server;
  late FakeAudio audio;
  late Directory dir;
  late AudioDownloads fetches;
  late FakeAudioHost host;

  setUp(() {
    server = AppServer();
    Api.base = 'http://server.test';
    Api.client = server;
    Api.token = 'test-token';
    Player.autoplay = false;
    audio = FakeAudio();
    dir = Directory.systemTemp.createTempSync('player_recovery');
    PlaybackLog.folder = dir;
    host = FakeAudioHost();
    // the cache off: copies stream from their address (YouTube's on Windows are still fetched whole)
    fetches = AudioDownloads(cache: AudioCache(dir)..limitMB = 0, fetcher: RangeFetcher(host, retryDelay: Duration.zero));
  });
  tearDown(() async {
    Player.networkWaits = Player.usualWaits;
    Player.loadTimeout = const Duration(seconds: 15);
    await PlaybackLog.read(); // the last lines are written before the folder goes
    PlaybackLog.folder = null;
    dir.deleteSync(recursive: true);
  });

  Future<void> settle() => pumpEventQueue(times: 50);

  /// The first copy loads, is ready, and "finishes" at once at its end, as Windows played YouTube Music's fragmented
  /// file: the player moves on to the second copy. Then the replaced copy's leftover "completed" arrives.
  Future<void> firstCopyEndsAtOnce() async {
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    audio.pos = const Duration(seconds: 224);
    audio.send(ja.ProcessingState.completed, playing: true);
    await settle();
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/a.m4a', '/jiosaavn/b.m4a']);
    audio.send(ja.ProcessingState.completed, playing: false); // the leftover: Windows still at the old copy's end
    await settle();
  }

  test('a leftover "completed" from the replaced copy does not end the copy that replaced it', () async {
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([Track(copy('jiosaavn', 'a'), [copy('jiosaavn', 'a'), copy('jiosaavn', 'b')], choosingVersion: false)]));
    await settle();
    await firstCopyEndsAtOnce();
    expect(server.events, isNot(contains('finish')), reason: 'the second copy has not even started');
    expect(p.message, "That JioSaavn copy didn't load. Playing another JioSaavn copy.");
    expect(p.playingListing?.id, 'b');

    audio.pos = Duration.zero;
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    expect(p.isPlaying, isTrue);
    audio.send(ja.ProcessingState.completed, playing: true); // its own, once it has been ready: counted (far too soon)
    await settle();
    expect(p.message, "Couldn't play “Regardless”.");
  });

  test("a jam host's player does not skip the room's song for a leftover \"completed\"", () async {
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    final link = FakeLink();
    final jam = JamSession(connect: (_) async => link)
      ..player = p
      ..me = 'me';
    server.room = {
      'room_id': 'room1', 'code': 'abc12', 'name': null, 'host_id': 'me', 'is_playing': true, 'position_seconds': 0,
      'members': [{'user_id': 'me', 'username': 'kai'}],
      'current': {'entry_id': 'e1', 'listing': copy('jiosaavn', 'a').toJson(), 'copies': [copy('jiosaavn', 'b').toJson()]},
      'queue': <Object>[],
    };
    expect(await jam.start(), isNull);
    await settle();
    await firstCopyEndsAtOnce();
    expect(link.sent.where((s) => s.contains('"skip"')), isEmpty);
    expect(p.playingListing?.id, 'b');
    jam.leaveLocally();
  });

  /// A jam room playing [copy]'s song 'a' that [startsIn] seconds from now starts (a song that has just begun), as the
  /// server describes it; [position] is where the room is when the song is ready, if its beat has passed.
  Map<String, dynamic> beatRoom({required double startsIn, double position = 0}) => {
        'room_id': 'room1', 'code': 'abc12', 'name': null, 'host_id': 'me', 'is_playing': true,
        'position_seconds': position, if (startsIn > 0) 'starts_in': startsIn,
        'members': [{'user_id': 'me', 'username': 'kai'}],
        'current': {'entry_id': 'e1', 'listing': copy('jiosaavn', 'a').toJson(), 'copies': <Object>[]},
        'queue': <Object>[],
      };

  test("a song loaded before the room's beat waits for it, and plays from 0:00 when it comes (19 Dec)", () async {
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    final jam = JamSession(connect: (_) async => FakeLink())
      ..player = p
      ..me = 'me';
    server.room = beatRoom(startsIn: 0.8);
    expect(await jam.start(), isNull);
    await settle();
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/a.m4a'], reason: 'it loads at once: the wait is for the beat, not the load');
    expect(audio.playing, isFalse, reason: 'ready, but the room has not started');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await settle();
    expect(audio.playing, isFalse, reason: 'half the beat is left');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await settle();
    expect(audio.playing, isTrue, reason: 'the beat has come');
    expect(audio.pos, Duration.zero, reason: 'from the start of the song, with no seek');
    expect(await PlaybackLog.read(), contains('jam: ready in'));
    jam.leaveLocally();
  });

  test('a song loaded after the beat starts where the room is, as it always did', () async {
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    final jam = JamSession(connect: (_) async => FakeLink())
      ..player = p
      ..me = 'me';
    server.room = beatRoom(startsIn: 0, position: 5);
    expect(await jam.start(), isNull);
    await settle();
    expect(audio.playing, isTrue, reason: 'nothing to wait for');
    expect(audio.pos.inSeconds, inInclusiveRange(5, 6), reason: "at the room's playhead");
    jam.leaveLocally();
  });

  test('a song cut off mid-way is picked up again at the same second from a new link, before any other copy is tried',
      () async {
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([Track(copy('jiosaavn', 'a'), [copy('jiosaavn', 'a'), copy('jiosaavn', 'b')], choosingVersion: false)]));
    await settle();
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    expect(server.plays, ['/play/jiosaavn/a']);

    // the stream ends at 1:35 of 3:44 (a dropped connection, or a link that stopped working: the phone left the wifi)
    audio.pos = const Duration(seconds: 95);
    audio.send(ja.ProcessingState.completed, playing: true);
    await settle();
    expect(server.plays, ['/play/jiosaavn/a', '/play/jiosaavn/a?serve_fresh=true'], reason: 'the same copy, a new link');
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/a.m4a', '/jiosaavn/a.m4a']);
    expect(audio.pos, const Duration(seconds: 95), reason: 'carried on from where it stopped, not from 0:00');
    expect(p.playingListing?.id, 'a');
    expect(p.message, isNull, reason: 'nothing to say: the song went on');

    // the new link is cut within seconds too: now another copy, still from where the song had got to
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    audio.pos = const Duration(seconds: 100);
    audio.send(ja.ProcessingState.completed, playing: true);
    await settle();
    expect(p.playingListing?.id, 'b');
    expect(p.message, "That JioSaavn copy didn't load. Playing another JioSaavn copy.");
    expect(audio.pos, const Duration(seconds: 100), reason: 'the other copy carries on from 1:40, not from the start');

    // and the log says what happened, so a song that stopped on a phone leaves something to read
    final log = (await PlaybackLog.read()).trimRight().split('\n').map((l) => l.substring(21)).toList();
    expect(log, [
      'cut off at 95 s of 224 s: picked up again from a new link  jiosaavn a  “Regardless”',
      'cut off again at 100 s, near where it was picked up: this copy is given up on  jiosaavn a  “Regardless”',
      '  → the jiosaavn b copy, from 100 s',
    ]);
  });

  test('a song that is cut off again after it had played on for a while is picked up again, not given up on', () async {
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([Track(copy('jiosaavn', 'a'), [copy('jiosaavn', 'a'), copy('jiosaavn', 'b')], choosingVersion: false)]));
    await settle();
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    audio.pos = const Duration(seconds: 40);
    audio.send(ja.ProcessingState.completed, playing: true);
    await settle();
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    // it played on for 70 seconds, then the connection dropped again: a second blip, not a bad copy
    audio.pos = const Duration(seconds: 110);
    audio.send(ja.ProcessingState.completed, playing: true);
    await settle();
    expect(p.playingListing?.id, 'a');
    expect(server.plays.where((x) => x.endsWith('serve_fresh=true')).length, 2);
    expect(audio.pos, const Duration(seconds: 110));
  });

  test('a first copy that will not load starts the next one at 0:00, not where the song before it was (24 Dec)', () async {
    final player = Player(audio: audio, fetches: fetches);
    addTearDown(player.dispose);
    server.gone.add('/bad');
    final before = copy('jiosaavn', 'before'), bad = copy('jiosaavn', 'bad');
    player.play([
      Track(before, [before]),
      Track(bad, [bad, copy('jiosaavn', 'good')]),
    ], startAt: 0, source: 'test');
    await pumpEventQueue();
    audio.send(ja.ProcessingState.ready, playing: true);
    await pumpEventQueue();
    audio.pos = const Duration(seconds: 100); // the player still says this while the next song's copy fails to load
    player.next();
    await pumpEventQueue();
    expect(audio.loaded.last.path, '/jiosaavn/good.m4a');
    expect(audio.seeks, isEmpty, reason: 'the song starts at its beginning');
    expect(server.plays.where((p) => p.contains('serve_fresh')), isEmpty, reason: 'nothing was cut off: no second try');
  });

  group('while the next song\'s address is on its way (24 Dec)', () {
    late Player player;
    late double loud;
    setUp(() async {
      player = Player(audio: audio, fetches: fetches);
      addTearDown(player.dispose);
      loud = audio.heardAt!;
      final first = copy('jiosaavn', 'first'), second = copy('jiosaavn', 'second');
      server.slow['second'] = Completer();
      player.play([Track(first, [first]), Track(second, [second])], startAt: 0, source: 'test');
      await pumpEventQueue();
      audio.send(ja.ProcessingState.ready, playing: true);
      await pumpEventQueue();
      audio.pos = const Duration(seconds: 100);
      server.events.clear();
      player.next();
      await pumpEventQueue();
    });

    test('the song before it is silent, and the new one is at 0:00; then it sounds', () async {
      expect(audio.heardAt, 0);
      expect(player.position, 0, reason: 'the bar, the lyrics and the lock screen say where this song is');
      server.slow['second']!.complete();
      await pumpEventQueue();
      expect(audio.loaded.last.path, '/jiosaavn/second.m4a');
      expect(audio.heardAt, loud);
    });

    test('⏮ goes back to the song before it, not to the start of that one', () async {
      await player.previous();
      await pumpEventQueue();
      expect(player.current!.id, 'jiosaavn:first');
      expect(audio.seeks, isEmpty);
    });

    test('moved along the bar meanwhile, it starts there', () async {
      player.seek(40);
      expect(player.position, 40);
      expect(audio.seeks, isEmpty, reason: 'the song before it is not moved');
      server.slow['second']!.complete();
      await pumpEventQueue();
      expect(audio.seeks, [const Duration(seconds: 40)]);
    });

    test('paused meanwhile, it is ready and paused', () async {
      audio.play();
      player.togglePlayPause();
      server.slow['second']!.complete();
      await pumpEventQueue();
      expect(audio.loaded.last.path, '/jiosaavn/second.m4a');
      expect(audio.playing, isFalse);
    });

    test('pausing does not count it as played', () async {
      server.events.clear();
      audio.send(ja.ProcessingState.ready, playing: false); // what the player says of the song it still holds
      await pumpEventQueue();
      expect(server.events, isNot(contains('play')));
    });
  });

  test('stopped after three songs that would not play, play tries the song shown, never the one that played before',
      () async {
    final player = Player(audio: audio, fetches: fetches);
    addTearDown(player.dispose);
    final songs = [for (final id in ['good', 'x1', 'x2', 'x3']) copy('jiosaavn', id)];
    server.gone.addAll(['/x1', '/x2', '/x3']);
    player.play([for (final l in songs) Track(l, [l])], startAt: 0, source: 'test');
    await pumpEventQueue();
    audio.send(ja.ProcessingState.ready, playing: true);
    await pumpEventQueue();
    player.next();
    await pumpEventQueue(times: 200);
    expect(player.message, startsWith('Stopped'));
    server.gone.clear();
    player.togglePlayPause();
    await pumpEventQueue();
    expect(audio.loaded.last.path, '/jiosaavn/x3.m4a');
  });

  test('a copy chosen by hand after a cut is picked up again if it is cut too: the old cut says nothing of it', () async {
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([Track(copy('jiosaavn', 'a'), [copy('jiosaavn', 'a'), copy('jiosaavn', 'b')], choosingVersion: false)]));
    await settle();
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    audio.pos = const Duration(seconds: 95);
    audio.send(ja.ProcessingState.completed, playing: true); // cut at 1:35: picked up again from a new link
    await settle();
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();

    p.switchCopy(copy('jiosaavn', 'b')); // Now Playing's source menu, from the same second
    await settle();
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    audio.pos = const Duration(seconds: 100); // 5 s on, the new copy is cut: within 10 s of where the old one was picked up
    audio.send(ja.ProcessingState.completed, playing: true);
    await settle();
    expect(server.plays.last, '/play/jiosaavn/b?serve_fresh=true', reason: 'the chosen copy is picked up again, not blamed');
    expect(p.playingListing?.id, 'b');
  });

  test('a copy the player never finishes opening counts as one that will not load: the next copy, with a word',
      () async {
    Player.loadTimeout = const Duration(milliseconds: 100);
    audio.holdFirst = Completer<void>().future; // never returns, as Windows' player for a file that is not there
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([Track(copy('jiosaavn', 'a'), [copy('jiosaavn', 'a'), copy('jiosaavn', 'b')], choosingVersion: false)]));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/a.m4a', '/jiosaavn/b.m4a']);
    expect(p.message, "That JioSaavn copy didn't load. Playing another JioSaavn copy.");
  });

  Track song(String id, [List<String> others = const []]) =>
      Track(copy('jiosaavn', id), [copy('jiosaavn', id), for (final o in others) copy('jiosaavn', o)], choosingVersion: false);

  test('with the network gone for a moment the song waits for it, and plays: nothing is skipped (24 Dec)', () async {
    Player.networkWaits = const [Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 200)];
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    server.down = true;
    unawaited(p.play([song('a', ['b']), song('next')]));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(server.plays, ['/play/jiosaavn/a (no network)', '/play/jiosaavn/b (no network)', '/play/jiosaavn/a (no network)'],
        reason: 'the copies take turns: one source can be out of reach while another answers');
    expect((p.current?.id, p.isBuffering, p.message), ('jiosaavn:a', true, 'No connection. Trying again…'));
    server.down = false;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/b.m4a']);
    expect((p.current?.id, audio.playing), ('jiosaavn:a', true), reason: 'the same song');
  });

  test('with no network at all it stops on the song and keeps its place; play tries again', () async {
    Player.networkWaits = const [Duration(milliseconds: 10)];
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([song('a'), song('next')]));
    await settle();
    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    server.down = true;
    audio.pos = const Duration(seconds: 95);
    audio.send(ja.ProcessingState.completed, playing: true); // the stream ended at 1:35
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect((p.current?.id, p.isPlaying, p.isBuffering, p.message),
        ('jiosaavn:a', false, false, 'No connection. Press play to try again.'));
    expect(p.position, 95);

    server.down = false;
    audio.pos = Duration.zero;
    p.togglePlayPause();
    await settle();
    expect((p.current?.id, audio.playing, audio.pos), ('jiosaavn:a', true, const Duration(seconds: 95)));
  });

  test('play pressed while it waits for the network tries at once', () async {
    Player.networkWaits = const [Duration(seconds: 30)];
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    server.down = true;
    unawaited(p.play([song('a')]));
    await settle();
    expect((p.isBuffering, audio.playing), (true, false));
    server.down = false;
    p.togglePlayPause();
    await settle();
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/a.m4a']);
    expect((audio.playing, p.isBuffering), (true, false));
  });

  test('another song chosen while one waits for the network plays, and the waiting one says nothing', () async {
    Player.networkWaits = const [Duration(milliseconds: 60)];
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    server.down = true;
    unawaited(p.play([song('a')]));
    await settle();
    server.down = false;
    unawaited(p.play([song('c')]));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/c.m4a']);
    expect((p.current?.id, p.isBuffering), ('jiosaavn:c', false));
  });

  test('a song whose only copy is gone plays from another the server finds, before it is given up on (24 Dec)', () async {
    server
      ..gone.add('/a')
      ..others = [copy('jiosaavn', 'found')];
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([song('a'), song('next')]));
    await settle();
    expect(audio.loaded.map((u) => u.path), ['/jiosaavn/found.m4a']);
    expect((p.current?.id, p.playingListing?.id), ('jiosaavn:a', 'found'));
    expect(await PlaybackLog.read(), contains('another copy found: jiosaavn found'));
  });

  test('when the server knows no other copy, the next song plays, with a word', () async {
    server.gone.add('/a');
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([song('a'), song('next')]));
    await settle();
    expect((p.current?.id, p.message), ('jiosaavn:next', "Couldn't play “Regardless”."));
  });

  test('a copy that failed playing from its fetched file is fetched again, with a new link; never the deleted file',
      () async {
    var lookups = 0;
    YouTubeLookup.instance
      ..forget('HLhAG6X785o')
      ..client = FakeYouTube(() => 'http://audio.test/ytm.m4a?clen=3000&n=${++lookups}');
    host.files['/ytm.m4a'] = blob(3000);
    final p = Player(audio: audio, fetches: fetches);
    addTearDown(p.dispose);
    unawaited(p.play([Track(copy('ytmusic', 'HLhAG6X785o'), [copy('ytmusic', 'HLhAG6X785o'), copy('youtube', 'k_Pkyyn7UE0')],
        choosingVersion: false)]));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(audio.onDisk, [true]);
    final asked = host.asked.length;

    audio.send(ja.ProcessingState.ready, playing: true);
    await settle();
    audio.send(ja.ProcessingState.completed, playing: true); // at 0:00: far too soon, so it did not play
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(audio.loaded.length, 2, reason: 'the same copy again');
    expect(audio.onDisk, [true, true], reason: 'a file that is there');
    expect(lookups, 2, reason: 'a new link');
    expect(host.asked.length, 2 * asked, reason: 'fetched again');
    expect((p.playingListing?.source, p.message), ('ytmusic', null));
  }, skip: !Platform.isWindows ? 'Windows fetches YouTube copies whole; elsewhere they stream' : null);
}

/// YouTube's home page and player API, answering the lookup with [link] for the audio.
class FakeYouTube extends http.BaseClient {
  FakeYouTube(this.link);
  final String Function() link;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request.url.path.endsWith('/player')
        ? jsonEncode({
            'playabilityStatus': {'status': 'OK'},
            'streamingData': {
              'adaptiveFormats': [
                {'itag': 140, 'url': link()},
              ],
            },
          })
        : '<script>{"VISITOR_DATA":"visitor"}</script>';
    return http.StreamedResponse(Stream.value(utf8.encode(body)), 200, request: request);
  }
}
