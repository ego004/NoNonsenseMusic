// "Instant" (16 Dec): requests by the server's faster address, the library on screen before the server answers, and the
// queue, song and second you left brought back paused.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/audio_cache.dart';
import 'package:nononsense/core/audio_download.dart';
import 'package:nononsense/core/fast_route.dart';
import 'package:nononsense/core/library.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/player.dart';
import 'package:nononsense/core/range_fetcher.dart';
import 'package:nononsense/core/saved.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_cache_test.dart' show FakeAudioHost;
import 'player_recovery_test.dart' show AppServer, FakeAudio;

const hosted = 'https://music.example.com';
const near = 'https://four-random-words.trycloudflare.com';

/// The network between the app and a hosted server with a tunnel: what was asked, and how each side answers.
class Net extends http.BaseClient {
  final asked = <String>[];
  String answer = jsonEncode({'url': near});
  int nearStatus = 200;
  Object? nearError;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final url = request.url.toString();
    asked.add('${request.method} $url');
    var status = 200;
    var body = '[]';
    if (request.url.path == '/fast-address') {
      body = answer;
    } else if (url.startsWith(near) && request.url.path != '/health') {
      if (nearError != null) throw nearError!;
      status = nearStatus;
    }
    return http.StreamedResponse(Stream.value(utf8.encode(body)), status, request: request);
  }
}

Listing copy(String id) =>
    Listing(source: 'jiosaavn', id: id, title: 'Song $id', artists: const ['Someone'], duration: 200);
Track song(String id) => Track(copy(id), [copy(id)], choosingVersion: false);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the faster address', () {
    late Net net;
    late RoutedClient client;
    setUp(() {
      net = Net();
      client = RoutedClient(net, () => hosted);
    });

    /// Asks for the near address and waits for the answer: a request never does, so tests of the near road start here.
    Future<void> found() async {
      client.route.current(Uri.parse(hosted));
      await client.route.settled();
    }

    test('no request waits for it: the first go the old way, later ones the near way', () async {
      await Future.wait([client.get(Uri.parse('$hosted/liked')), client.get(Uri.parse('$hosted/recent'))]);
      expect(net.asked, containsAll(['GET $hosted/liked', 'GET $hosted/recent']));
      expect(net.asked.where((a) => a.endsWith('/fast-address')).length, 1);
      await client.route.settled();
      expect(net.asked, contains('GET $near/health'));
      await client.get(Uri.parse('$hosted/search?q=a%20b'));
      expect(net.asked.last, 'GET $near/search?q=a%20b');
    });

    test('is not asked for on this computer or the local network, and other hosts are left alone', () async {
      for (final base in ['http://127.0.0.1:8000', 'https://localhost:8000', 'https://nas.local', 'https://192.168.1.5',
          'http://music.example.com', near]) {
        expect(FastRoute.eligible(Uri.parse(base)), isFalse, reason: base);
      }
      await client.get(Uri.parse('https://cdn.example.net/a.jpg'));
      expect(net.asked, ['GET https://cdn.example.net/a.jpg']);
    });

    test('is only a quick tunnel\'s address', () {
      for (final bad in ['http://x.trycloudflare.com', 'https://evil.com', 'https://x.trycloudflare.com.evil.com',
          'https://u@x.trycloudflare.com', 'https://x.trycloudflare.com:444', 'https://x.trycloudflare.com/p',
          'https://x.trycloudflare.com?a=1']) {
        expect(FastRoute.accept(jsonEncode({'url': bad})), isNull, reason: bad);
      }
      expect(FastRoute.accept('junk'), isNull);
      expect(FastRoute.accept('{"detail":"no"}'), isNull);
      expect(FastRoute.accept(jsonEncode({'url': near}))?.host, 'four-random-words.trycloudflare.com');
    });

    test('never carries a password', () async {
      for (final path in ['auth/signin', 'auth/signup', 'auth/recover', 'auth/recovery-codes']) {
        await client.post(Uri.parse('$hosted/$path'), body: '{}');
        expect(net.asked.last, 'POST $hosted/$path');
      }
    });

    test('gone at Cloudflare: the request goes again by the permanent address, a POST too', () async {
      await found();
      net.nearStatus = 530;
      final r = await client.post(Uri.parse('$hosted/events'), body: '{"a":1}');
      expect(r.statusCode, 200);
      expect(net.asked.sublist(net.asked.length - 2), ['POST $near/events', 'POST $hosted/events']);
    });

    test('cut off: a read goes again, a write the server may have had does not', () async {
      await found();
      net.nearError = http.ClientException('Connection closed before full header was received');
      await client.get(Uri.parse('$hosted/recent'));
      expect(net.asked.last, 'GET $hosted/recent');
      // dropped, so it is asked for again and the near road is taken again
      net.nearError = null;
      await found();
      await client.get(Uri.parse('$hosted/liked'));
      expect(net.asked.last, 'GET $near/liked');
      net.nearError = http.ClientException('Connection closed before full header was received');
      await expectLater(client.post(Uri.parse('$hosted/events'), body: '{}'), throwsA(isA<http.ClientException>()));
      expect(net.asked.last, 'POST $near/events');
    });

    test('a server without one is used as before, and not asked at every request', () async {
      net.answer = '{"detail":"Not Found"}';
      await found();
      await client.get(Uri.parse('$hosted/liked'));
      await client.get(Uri.parse('$hosted/recent'));
      expect(net.asked, ['GET $hosted/fast-address', 'GET $hosted/liked', 'GET $hosted/recent']);
    });
  });

  group('kept between launches', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('saved');
      Saved.folder = dir;
      SharedPreferences.setMockInitialValues({});
      Api.base = 'http://server.test';
      Api.token = 'test-token';
      Player.autoplay = false;
    });
    tearDown(() async {
      await Saved.settled();
      Saved.folder = null;
      dir.deleteSync(recursive: true);
    });

    Map<String, dynamic> stored(String id) =>
        {'id': 'song-$id', 'best': copy(id).toJson(), 'listings': [copy(id).toJson()], 'image': null};

    test('the library is there before the server answers, and sign-out removes it', () async {
      Api.client = Answers({'/liked': [stored('a')], '/recent': [stored('b')], '/playlists': {'playlists': [
        {'id': 'p1', 'name': 'Gym', 'song_count': 1, 'duration': 200}
      ]}});
      await Library().refresh();
      await Saved.settled();
      final next = Library();
      await next.restoreSaved();
      expect(next.liked.single.track.title, 'Song a');
      expect(next.recent.single.track.title, 'Song b');
      expect(next.playlists.single.name, 'Gym');
      expect(next.isLiked(song('a')), isTrue);
      next.clear();
      await Saved.settled();
      final after = Library();
      await after.restoreSaved();
      expect(after.liked, isEmpty);
    });

    test('a queue started from Home holds the last 50 of the 200, so autoplay is not hours away', () {
      final library = Library()..recent = [for (var i = 0; i < 200; i++) LibrarySong('s$i', song('$i'))];
      expect(library.recentQueue.map((t) => t.best.id), [for (var i = 0; i < 50; i++) '$i']);
    });

    test('an answer that arrives after sign-out is dropped', () async {
      final held = Completer<void>();
      Api.client = Answers({'/liked': [stored('a')], '/recent': [], '/playlists': {'playlists': []}}, after: held.future);
      final library = Library();
      final asked = library.refresh();
      library.clear();
      held.complete();
      await asked;
      await Saved.settled();
      expect(library.liked, isEmpty);
      final next = Library();
      await next.restoreSaved();
      expect(next.liked, isEmpty);
    });

    Player player(FakeAudio audio, AppServer server) {
      Api.client = server;
      final cache = Directory('${dir.path}/audio')..createSync();
      final p = Player(audio: audio, fetches: AudioDownloads(cache: AudioCache(cache)..limitMB = 0,
          fetcher: RangeFetcher(FakeAudioHost(), retryDelay: Duration.zero)));
      addTearDown(p.dispose);
      return p;
    }

    /// A first run: two songs queued, the second playing, seeked to [at] and paused.
    Future<void> leaveAt(double at) async {
      final audio = FakeAudio(), p = player(audio, AppServer());
      await p.restorePlace();
      unawaited(p.play([song('a'), song('b')], startAt: 1));
      await pumpEventQueue(times: 50);
      p.seek(at);
      p.cycleRepeat();
      await pumpEventQueue(times: 50);
      await Saved.settled();
    }

    test('the queue, song and second come back paused, and play starts there', () async {
      await leaveAt(90);
      final audio = FakeAudio()..dur = null, server = AppServer(), p = player(audio, server); // nothing loaded: no length
      await p.restorePlace();
      expect(p.current?.title, 'Song b');
      expect(p.queue.tracks.map((t) => t.title), ['Song a', 'Song b']);
      expect(p.queue.repeat.name, 'all');
      expect(p.position, 90);
      expect(p.duration, 200);
      expect(p.isPlaying, isFalse);
      expect(audio.loaded, isEmpty, reason: 'nothing is fetched until you press play');
      p.togglePlayPause();
      await pumpEventQueue(times: 50);
      expect(audio.loaded.single.path, '/jiosaavn/b.m4a');
      expect(audio.pos, const Duration(seconds: 90));
      expect(audio.playing, isTrue);
    });

    test('choosing another song instead records no skip for the one brought back', () async {
      await leaveAt(90);
      final server = AppServer(), p = player(FakeAudio(), server);
      await p.restorePlace();
      await p.previous(); // past 3 s: back to its start, still not loaded
      expect(p.position, 0);
      p.seek(40);
      expect(p.position, 40);
      await p.jump(0);
      await pumpEventQueue(times: 50);
      expect(server.events, isNot(contains('skip')));
      expect(p.current?.title, 'Song a');
    });

    test('signed out: nothing is brought back', () async {
      await leaveAt(90);
      final first = player(FakeAudio(), AppServer());
      await first.restorePlace();
      await first.stop();
      await Saved.settled();
      final p = player(FakeAudio(), AppServer());
      await p.restorePlace();
      expect(p.current, isNull);
    });
  });
}

/// Answers each path with its JSON, after [after] when given.
class Answers extends http.BaseClient {
  Answers(this.byPath, {this.after});
  final Map<String, Object> byPath;
  final Future<void>? after;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await after;
    return http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(byPath[request.url.path] ?? []))), 200,
        request: request);
  }
}
