// Repeat and Up Next (29 Dec): with repeat on, Autoplay stopped without a word and Up Next stood empty, as if it were broken.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/audio_cache.dart';
import 'package:nononsense/core/audio_download.dart';
import 'package:nononsense/core/auth.dart';
import 'package:nononsense/core/library.dart';
import 'package:nononsense/core/lyrics.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/play_queue.dart';
import 'package:nononsense/core/playback_log.dart';
import 'package:nononsense/core/player.dart';
import 'package:nononsense/core/range_fetcher.dart';
import 'package:nononsense/core/settings.dart';
import 'package:nononsense/ui/now_playing.dart';
import 'package:nononsense/ui/scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_cache_test.dart' show FakeAudioHost;
import 'player_recovery_test.dart' show AppServer, FakeAudio;

Listing copy(String name) => Listing(source: 'jiosaavn', id: name, title: name, artists: const ['Alex'], duration: 224);
Track song(String name) => Track(copy(name), [copy(name)], choosingVersion: false);

void main() {
  late AppServer server;
  late FakeAudio audio;
  late Directory dir;
  late Player p;

  setUp(() {
    server = AppServer()..radio = [copy('Like One'), copy('Like Two'), copy('Like Three')];
    Api.base = 'http://server.test';
    Api.client = server;
    Api.token = 'test-token';
    Player.autoplay = true;
    Track.preferredSource = null;
    audio = FakeAudio();
    dir = Directory.systemTemp.createTempSync('repeat');
    PlaybackLog.folder = dir;
    p = Player(
        audio: audio,
        fetches: AudioDownloads(cache: AudioCache(dir)..limitMB = 0, fetcher: RangeFetcher(FakeAudioHost(), retryDelay: Duration.zero)));
  });
  tearDown(() async {
    p.dispose();
    await PlaybackLog.read();
    PlaybackLog.folder = null;
    dir.deleteSync(recursive: true);
  });

  Future<void> settle() => pumpEventQueue(times: 80);
  List<String> next() => [for (final t in p.queue.upNext) t.title];

  test('one song repeating: Autoplay lines songs up, the song plays again, and ⏭ goes to the first of them', () async {
    p.queue.repeat = Repeat.one;
    unawaited(p.play([song('Mine')]));
    await settle();
    expect(next(), ['Like One', 'Like Two', 'Like Three']);
    expect(p.queue.indexAfterEnd(), p.queue.index, reason: 'repeat one still repeats');
    unawaited(p.jump(p.queue.index)); // the song again, as at its end
    await settle();
    expect(server.radioAsked, 1, reason: 'not asked again at each round');
    unawaited(p.next());
    await settle();
    expect(p.current?.title, 'Like One', reason: 'it was the same song again');
  });

  test('repeat switched off, or on to one song: Up Next fills at once, not at the next song', () async {
    p.queue.repeat = Repeat.all;
    unawaited(p.play([song('Mine')]));
    await settle();
    expect((next().length, server.radioAsked), (0, 0), reason: 'the queue goes round: nothing is added');
    p.cycleRepeat();
    await settle();
    expect((p.queue.repeat, next().length), (Repeat.one, 3));

    p.queue.repeat = Repeat.all;
    unawaited(p.play([song('Other')]));
    await settle();
    p.queue.repeat = Repeat.one; // as it was saved by an earlier version, with nothing lined up
    p.cycleRepeat();
    await settle();
    expect((p.queue.repeat, next().length), (Repeat.off, 3));
  });

  test('a request that failed is made again at the next song, not given up for the whole queue', () async {
    server.radioFails = 1;
    unawaited(p.play([song('First'), song('Second')]));
    await settle();
    expect((next().join(), server.radioAsked), ('Second', 1));
    unawaited(p.next());
    await settle();
    expect((next().length, server.radioAsked), (3, 2));
  });

  Future<void> show(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = Settings();
    await settings.load();
    await tester.pumpWidget(Scope(
        player: p, library: Library(), lyrics: LyricsStore(), settings: settings, auth: Auth(store: MemoryTokenStore()),
        child: const MaterialApp(home: Scaffold(body: SizedBox(width: 380, height: 700, child: UpNext())))));
    await tester.pump();
  }

  testWidgets('Up Next says that the queue repeats, shows the song that comes round, and switches repeat off', (tester) async {
    p.queue
      ..load([song('Top'), song('Middle'), song('Last')], 2, shuffled: false)
      ..repeat = Repeat.all;
    await show(tester);
    expect(find.text('Repeating the queue'), findsOneWidget);
    expect(find.text('From the Top'), findsOneWidget);
    expect(find.text('Top'), findsOneWidget, reason: 'what plays after the last song');
    expect(find.textContaining('Nothing queued'), findsNothing);
    await tester.tap(find.text('Turn Off'));
    await tester.pump();
    expect(p.queue.repeat, Repeat.off);
    expect(find.text('Repeating the queue'), findsNothing);
    expect(find.text('From the Top'), findsNothing);
  });

  testWidgets('one song repeating is said, above what ⏭ goes to', (tester) async {
    p.queue
      ..load([song('Mine'), song('After')], 0, shuffled: false)
      ..repeat = Repeat.one;
    await show(tester);
    expect(find.text('Repeating this song'), findsOneWidget);
    expect(find.text('After'), findsOneWidget);
    p.queue.repeat = Repeat.off;
    p.upNextChanged();
    await show(tester);
    expect(find.text('Repeating this song'), findsNothing);
  });
}
