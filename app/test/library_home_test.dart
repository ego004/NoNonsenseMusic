// What Home and Search show of you (24 Dec): the songs you searched for, what to pick up again, songs new to you and the
// moods, from the server and kept between launches (core/library.dart).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nononsense/core/library.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/saved.dart';

import 'fake_http.dart';

Map<String, dynamic> stored(String id, {bool liked = false}) {
  final l = {'source': 'ytmusic', 'id': id, 'title': 'Song $id', 'artists': ['Alex'], 'album': null, 'duration': 200, 'popularity': null};
  return {'id': 'song-$id', 'best': l, 'listings': [l], 'image': null, 'liked': liked};
}

Track track(String id) => Track.fromSong(stored(id));

void main() {
  late Directory dir;
  late FakeServer server;
  var answers = <String, (int, Object?)>{};
  Object? sent;
  void Function(Object?)? onPost;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('library_home');
    Saved.folder = dir;
    answers = {
      'GET /liked': (200, []),
      'GET /recent': (200, [stored('played')]),
      'GET /playlists': (200, {'playlists': []}),
      'GET /home': (200, {'back': [stored('back')], 'missed': [stored('missed', liked: true)], 'moods': [{'name': 'Chill', 'words': 'chill songs'}]}),
      'GET /searched': (200, [stored('b'), stored('a')]),
      'GET /discover': (200, [stored('new')]),
      'POST /searched': (200, {'song_id': 'song-c'}),
    };
    useServer(server = FakeServer((method, path, body) async {
      if (method == 'POST') {
        sent = body;
        onPost?.call(body);
      }
      final a = answers['$method $path'];
      if (a == null) return (method == 'DELETE' ? 204 : 404, method == 'DELETE' ? null : {'detail': 'Not Found'});
      if (a.$1 == 0) throw http.ClientException('no network');
      return a;
    }));
  });
  tearDown(() {
    onPost = null;
    Saved.folder = null;
    dir.deleteSync(recursive: true);
  });

  List<String> ids(Iterable<LibrarySong> songs) => [for (final s in songs) s.track.best.id];

  test('Home is what the server says of you, and is there at the next launch before it answers', () async {
    final library = Library();
    await library.refresh();
    await library.homeLoaded;
    void check(Library l) {
      expect([ids(l.back), ids(l.missed), ids(l.searched)], [['back'], ['missed'], ['b', 'a']]);
      expect([for (final t in l.newSongs) t.best.id], ['new']);
      expect([for (final m in l.moods) (m.name, m.words)], [('Chill', 'chill songs')]);
    }

    check(library);
    final next = Library();
    await next.restoreSaved();
    check(next);
  });

  test("a server that has none of it, or an answer that fails, leaves the library as it was", () async {
    answers
      ..remove('GET /home')
      ..['GET /discover'] = (502, {'detail': 'unavailable'});
    final library = Library();
    await library.refresh();
    await library.homeLoaded;
    expect([library.reachable, ids(library.recent)], [true, ['played']]);
    expect([...library.back, ...library.newSongs], isEmpty);
    expect(ids(library.searched), ['b', 'a'], reason: 'each is asked by itself');
  });

  test('a song played from a search is at the top of the history at once, once, and the server is told', () async {
    final library = Library();
    await library.refresh();
    await library.homeLoaded;
    final told = library.searchedFor(track('a'));
    expect(ids(library.searched), ['a', 'b']);
    expect(ids(library.back), ['a', 'back'], reason: 'Home has it too, without asking again');
    await told;
    expect(server.count('POST /searched'), 1);
    expect(((sent as Map)['listings'] as List).single['id'], 'a');
  });

  test('one forgotten before the server has answered for it is forgotten there too, and only that one', () async {
    final library = Library();
    await library.refresh();
    await library.homeLoaded;
    final told = library.searchedFor(track('c'));
    await library.forgetSearched(library.searched.first);
    await told;
    expect(ids(library.searched), ['b', 'a']);
    expect(server.count('DELETE /searched/song-c'), 1);
    expect(server.count('DELETE /searched/'), 0, reason: 'the server reads that as all of them');
  });

  test('songs searched for with the server out of reach are told to it when it is back, the first one first', () async {
    final library = Library();
    answers['POST /searched'] = (0, null);
    await library.searchedFor(track('c'));
    await library.searchedFor(track('d'));
    expect(ids(library.searched), ['d', 'c']);
    answers['POST /searched'] = (200, {'song_id': 'song-c'});
    final told = <Object?>[];
    onPost = (body) => told.add(body);
    answers['GET /searched'] = (200, [stored('d'), stored('c'), stored('b')]);
    await library.refresh();
    await library.homeLoaded;
    expect([for (final b in told) RegExp('Song (.)').firstMatch('$b')?[1]], ['c', 'd']);
    expect(ids(library.searched), ['d', 'c', 'b']);
  });

  test('one the server still does not have when it answers stays in the history, on top', () async {
    final library = Library();
    answers['POST /searched'] = (0, null);
    await library.searchedFor(track('c'));
    await library.refresh();
    await library.homeLoaded;
    expect(ids(library.searched), ['c', 'b', 'a']);
  });

  test('one can be forgotten, and all of them', () async {
    final library = Library();
    await library.refresh();
    await library.homeLoaded;
    await library.forgetSearched(library.searched.first);
    expect(ids(library.searched), ['a']);
    expect(server.count('DELETE /searched/song-b'), 1);
    await library.forgetSearched();
    expect(library.searched, isEmpty);
    expect(server.count('DELETE /searched'), 1);
  });

  test('signed out, nothing of it is left', () async {
    final library = Library();
    await library.refresh();
    await library.homeLoaded;
    library.clear();
    expect([...library.back, ...library.missed, ...library.searched, ...library.newSongs], isEmpty);
  });

  test('liking a song puts it on Home at once', () async {
    final library = Library();
    await library.refresh();
    await library.homeLoaded;
    answers['POST /liked'] = (200, {'song_id': 'song-x'});
    await library.toggleLike(track('x'));
    expect(ids(library.back), ['x', 'back']);
  });

  test('Home is asked for once in ten minutes, whatever is opened meanwhile, and again when it could not be had', () async {
    final library = Library();
    final home = answers.remove('GET /home')!;
    await library.refresh();
    await library.homeLoaded;
    answers['GET /home'] = home;
    for (var i = 0; i < 3; i++) {
      await library.refresh();
      await library.homeLoaded;
    }
    expect([server.count('GET /home'), server.count('GET /liked')], [2, 4]);
  });
}
