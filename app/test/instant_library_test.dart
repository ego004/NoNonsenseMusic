// A like and an add to a playlist show on the screen when tapped, not when the server has answered and the lists have been
// downloaded again (17 Dec: "when adding a song to album, its so slow.. and it shows so late.. same for liking").
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/library.dart';
import 'package:nononsense/core/models.dart';

import 'fake_http.dart' show FakeServer, useServer;

Track song(String id) {
  final l = Listing(source: 'jiosaavn', id: id, title: 'Song $id', artists: const ['A'], duration: 200);
  return Track(l, [l], choosingVersion: false);
}

void main() {
  late Library library;
  late List<String> problems;

  setUp(() {
    problems = [];
    library = Library()..problem = problems.add;
  });

  /// A server that answers nothing until [answer] is completed; what else it is asked gets an empty list.
  FakeServer held(Completer<(int, Object?)> answer) {
    final server = FakeServer((method, path, body) async => method == 'GET' ? (200, []) : answer.future);
    useServer(server);
    return server;
  }

  group('a like', () {
    test('is in Liked Songs before the server answers, and nothing is downloaded again', () async {
      final answer = Completer<(int, Object?)>();
      final server = held(answer);
      final done = library.toggleLike(song('1'));
      expect(library.liked.map((s) => s.track.title), ['Song 1']);
      answer.complete((200, {'song_id': 's1'}));
      await done;
      expect(library.liked.single.songId, 's1');
      expect(server.asked, ['POST /liked']);
    });

    test('an unlike leaves Liked Songs at once; one the server never got comes back where it was', () async {
      final three = [for (var i = 1; i <= 3; i++) LibrarySong('s$i', song('$i')).toJson()];
      useServer(FakeServer((method, path, body) async =>
          (200, path == '/liked' ? three : path == '/playlists' ? {'playlists': []} : [])));
      await library.refresh();
      final answer = Completer<(int, Object?)>();
      held(answer);
      final done = library.toggleLike(song('2'));
      expect(library.liked.map((s) => s.songId), ['s1', 's3']);
      answer.complete((500, {'detail': 'no'}));
      await done;
      expect(library.liked.map((s) => s.songId), ['s1', 's2', 's3']);
      expect(problems.single, startsWith("Couldn't unlike"));
    });

    test('the server never got is taken out of Liked Songs again', () async {
      final answer = Completer<(int, Object?)>();
      held(answer);
      final done = library.toggleLike(song('1'));
      answer.complete((500, {'detail': 'no'}));
      await done;
      expect(library.liked, isEmpty);
      expect(library.isLiked(song('1')), isFalse);
    });

    test('stays when a reload answers before the server has the like', () async {
      final answer = Completer<(int, Object?)>();
      held(answer); // GETs answer with empty lists meanwhile
      final done = library.toggleLike(song('1'));
      useServer(FakeServer((method, path, body) async =>
          method == 'GET' ? (200, path == '/playlists' ? {'playlists': []} : []) : answer.future));
      await library.refresh();
      expect(library.liked.map((s) => s.track.title), ['Song 1']);
      expect(library.isLiked(song('1')), isTrue);
      answer.complete((200, {'song_id': 's1'}));
      await done;
    });
  });

  group('adding to a playlist', () {
    setUp(() {
      library.playlists = [PlaylistSummary('gym', 'Gym', 0, 0), PlaylistSummary('chill', 'Chill', 0, 0)];
      library.details['gym'] = PlaylistDetail(library.playlists[0], const []);
    });

    test('shows the row and the count before the server answers, and loads no playlist again', () async {
      final answer = Completer<(int, Object?)>();
      final server = held(answer);
      final done = library.add(song('1'), 'gym');
      expect(library.details['gym']!.tracks.map((t) => t.title), ['Song 1']);
      expect(library.playlists.first.songCount, 1);
      answer.complete((201, {'item_id': 'r9', 'song_id': 's1'}));
      expect(await done, isTrue);
      expect(library.details['gym']!.keys, ['r9']);
      expect(server.asked.where((a) => a.startsWith('GET /playlists/')), isEmpty);
    });

    test('reaches a queue that is playing that playlist, even when it was never opened', () async {
      // a queue restored from last time plays "Chill"; its rows are not loaded, so the new song has to be fetched for it
      final reached = <String>[];
      library
        ..playlistChanged = ((d) => reached.add(d.queueSource))
        ..playingSource = () => 'playlist:chill';
      useServer(FakeServer((method, path, body) async => switch ((method, path)) {
            ('POST', '/playlists/containing') => (200, []),
            ('POST', _) => (201, {'item_id': 'r9', 'song_id': 's1'}),
            (_, '/playlists') => (200, {'playlists': []}),
            _ => (200, {'id': 'chill', 'name': 'Chill', 'song_count': 1, 'duration': 200,
                        'items': [{'item_id': 'r9', 'song': LibrarySong('s1', song('1')).toJson()}]}),
          }));
      expect(await library.add(song('1'), 'chill'), isTrue);
      expect(reached, ['playlist:chill']);
    });

    test('that the server refuses takes the row out again', () async {
      final answer = Completer<(int, Object?)>();
      held(answer);
      final done = library.add(song('1'), 'gym');
      answer.complete((500, {'detail': 'no'}));
      expect(await done, isFalse);
      expect(library.details['gym']!.items, isEmpty);
      expect(library.playlists.first.songCount, 0);
      expect(problems.single, startsWith("Couldn't add to “Gym”"));
    });
  });

  group('which playlists have the song', () {
    setUp(() => library.playlists = [PlaylistSummary('gym', 'Gym', 1, 200), PlaylistSummary('chill', 'Chill', 0, 0)]);

    test('is one question, not a download of every playlist', () async {
      final server = FakeServer((method, path, body) async => (200, [{'playlist_id': 'gym', 'item_ids': ['r1']}]));
      useServer(server);
      await library.loadMembership(song('1'));
      expect(library.entriesOf(song('1'), 'gym'), ['r1']);
      expect(library.entriesOf(song('1'), 'chill'), isEmpty);
      expect(library.entriesOf(song('2'), 'gym'), isNull, reason: 'asked about another song');
      expect(server.asked, ['POST /playlists/containing']);
    });

    test('a server from before has no such question: each playlist is loaded, as it was', () async {
      final server = FakeServer((method, path, body) async => path == '/playlists/containing'
          ? (405, {'detail': 'Method Not Allowed'})
          : (200, {'id': path.split('/').last, 'name': 'P', 'song_count': 0, 'duration': 0, 'items': []}));
      useServer(server);
      await library.loadMembership(song('1'));
      expect(library.entriesOf(song('1'), 'gym'), isEmpty);
      expect(server.asked.toSet(), {'POST /playlists/containing', 'GET /playlists/gym', 'GET /playlists/chill'});
    });
  });
}
