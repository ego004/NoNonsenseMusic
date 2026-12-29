// YouTube sends the first seconds of a song and refuses the rest, in some launches and then for every song (29 Dec):
// the player goes to another copy at once instead of playing the seconds it has. And JioSaavn's copy, found by this
// device, is the one a song starts with.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' as ja;
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/audio_cache.dart';
import 'package:nononsense/core/audio_download.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/playback_log.dart';
import 'package:nononsense/core/player.dart';
import 'package:nononsense/core/range_fetcher.dart';
import 'package:nononsense/core/youtube.dart';

import 'audio_cache_test.dart' show FakeAudioHost, blob;
import 'player_recovery_test.dart' show AppServer, FakeAudio, FakeYouTube;

Listing copy(String source, String id, {String title = 'Regardless', bool? explicit}) =>
    Listing(source: source, id: id, title: title, artists: const ['Alex'], duration: 224, explicit: explicit);
Track song(List<Listing> copies) => Track(copies.first, copies, choosingVersion: false);

void main() {
  late AppServer server;
  late FakeAudio audio;
  late Directory dir;
  late FakeAudioHost host;
  late Player p;
  var links = 0;

  setUp(() {
    server = AppServer();
    Api.base = 'http://server.test';
    Api.client = server;
    Api.token = 'test-token';
    Player.autoplay = false;
    Track.preferredSource = null;
    links = 0;
    YouTubeLookup.instance = YouTubeLookup()..client = FakeYouTube(() => 'http://audio.test/yt.m4a?n=${++links}');
    audio = FakeAudio();
    dir = Directory.systemTemp.createTempSync('cut_off');
    PlaybackLog.folder = dir;
    host = FakeAudioHost()..files['/yt.m4a'] = blob(900 * 1024);
    p = Player(audio: audio, fetches: AudioDownloads(cache: AudioCache(dir), fetcher: RangeFetcher(host, retryDelay: Duration.zero)));
  });
  tearDown(() async {
    p.dispose();
    Track.preferredSource = null;
    await PlaybackLog.read();
    PlaybackLog.folder = null;
    dir.deleteSync(recursive: true);
  });

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 250));

  test('a song YouTube cuts off after its start goes to its other copy at once, and says why', () async {
    host.cut['/yt.m4a'] = null;
    unawaited(p.play([song([copy('ytmusic', 'y'), copy('youtube', 'v'), copy('jiosaavn', 'j')])]));
    await settle();
    expect(p.playingListing?.id, 'j', reason: 'not the other YouTube copy: it would be cut off too');
    expect(p.message, "YouTube isn't sending whole songs right now. Playing the JioSaavn copy.");
    expect(links, 2, reason: 'one new link is tried, for a link that had only grown old');
  });

  test('a new link that works carries the same song on, with no word', () async {
    host.cut['/yt.m4a'] = null;
    host.files['/new.m4a'] = blob(900 * 1024);
    YouTubeLookup.instance.client = FakeYouTube(() => 'http://audio.test/${++links == 1 ? 'yt' : 'new'}.m4a');
    unawaited(p.play([song([copy('ytmusic', 'y'), copy('jiosaavn', 'j')])]));
    await settle();
    expect(audio.loaded.length, 1);
    expect((p.playingListing?.id, p.message), ('y', null));
    expect(AudioCache(dir).path('ytmusic:y').lengthSync(), 900 * 1024, reason: 'it came in whole');
  });

  test('with no other copy anywhere the message says it is YouTube, not the song', () async {
    host.cut['/yt.m4a'] = null;
    unawaited(p.play([song([copy('ytmusic', 'y')])]));
    await settle();
    expect(p.message, "Couldn't play “Regardless”. YouTube isn't sending whole songs right now.");
  });

  test('paused when it is cut off, it stays paused', () async {
    final refuse = Completer<void>();
    host.cut['/yt.m4a'] = refuse.future;
    unawaited(p.play([song([copy('ytmusic', 'y'), copy('jiosaavn', 'j')])]));
    await settle();
    await audio.pause();
    audio.send(ja.ProcessingState.ready, playing: false);
    await settle();
    refuse.complete();
    await settle();
    expect((audio.loaded.length, p.isPlaying, p.message), (1, false, null));
  }, skip: Platform.isWindows ? 'a YouTube song plays there only once it is whole, so none is cut off while it plays' : null);

  test('a song known only on YouTube is looked for on JioSaavn while the one before it plays, and starts there', () async {
    server.onJioSaavn['Second'] = copy('jiosaavn', 'second');
    unawaited(p.play([song([copy('jiosaavn', 'first', title: 'First')]), song([copy('ytmusic', 'y', title: 'Second')])]));
    await settle();
    expect(server.searched, ['Second Alex'], reason: 'nothing to look for on behalf of a song that has a JioSaavn copy');
    p.next();
    await settle();
    expect((p.current?.id, p.playingListing?.id), ('ytmusic:y', 'second'), reason: 'the same song in the queue, another copy');
    expect(links, 0, reason: 'YouTube was not asked at all');
  });

  test('the clean JioSaavn copy does not stand in for the explicit song', () async {
    server.onJioSaavn['Second'] = copy('jiosaavn', 'clean', explicit: false);
    unawaited(p.play([song([copy('jiosaavn', 'first', title: 'First')]), song([copy('ytmusic', 'y', title: 'Second', explicit: true)])]));
    await settle();
    p.next();
    await settle();
    expect(p.playingListing?.id, 'y');
  });

  test('a copy picked by hand, and YouTube as the preferred source, are kept to', () async {
    server.onJioSaavn['Second'] = copy('jiosaavn', 'second');
    final picked = song([copy('ytmusic', 'y', title: 'Second')]).playing(copy('ytmusic', 'y', title: 'Second'));
    unawaited(p.play([song([copy('jiosaavn', 'first', title: 'First')]), picked]));
    await settle();
    expect(server.searched, isEmpty);
    p.next();
    await settle();
    expect(p.playingListing?.id, 'y', reason: 'looked for only now, for if YouTube cuts it off');
    server.searched.clear();

    Track.preferredSource = 'ytmusic';
    unawaited(p.play([song([copy('ytmusic', 'z', title: 'Second')])]));
    await settle();
    expect((server.searched.length, p.playingListing?.id), (0, 'z'));
  });
}
