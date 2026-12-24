// Home (24 Dec): one tap plays (Play, or a mood), and its shelves are songs you liked or searched for lately, ones you have
// not heard for a while, and artists new to you, not what was just played (23 Dec: "I can't just play and get into it").
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/ui/song_row.dart';

import 'fake_http.dart' show FakeServer, useServer;
import 'library_home_test.dart' show stored;
import 'phone_navigation_test.dart' show phone, settle;
import 'redesign_shell_test.dart' show close;
import 'ui_v2_home_test.dart' show box, ctrlK, window;

void main() {
  late FakeServer server;
  late Map<String, (int, Object?)> answers;
  late List<String> asked; // the words moods were asked with
  setUp(() {
    asked = [];
    answers = {
      '/liked': (200, [stored('liked', liked: true)]),
      '/recent': (200, [stored('played')]),
      '/playlists': (200, {'playlists': []}),
      '/home': (200, {'back': [stored('back')], 'missed': [stored('missed', liked: true)],
          'moods': [{'name': 'Chill', 'words': 'chill songs'}, {'name': 'Gym', 'words': 'gym workout'}]}),
      '/searched': (200, []),
      '/discover': (200, [stored('new1'), stored('new2')]),
      '/start': (200, stored('loved', liked: true)),
      '/mood': (200, [stored('m1'), stored('m2')]),
      '/search': (200, {'query': 'q', 'sources': [], 'songs': []}),
    };
    useServer(server = FakeServer((method, path, body) async {
      final a = answers[path] ?? (404, {'detail': 'Not Found'});
      if (a.$1 == 0) throw http.ClientException('no network');
      return a;
    }));
    Api.client = _Words(server, asked);
  });
  tearDown(() => Api.token = null);

  /// The app asks for its library as it opens.
  Future<void> loaded(WidgetTester tester) => settle(tester);

  List<String> queue(dynamic player) => [for (final t in player.queue.tracks as List<Track>) t.best.id];

  testWidgets('Play starts a song you love, alone: Autoplay goes on from it', (tester) async {
    final p = await phone(tester, playing: false);
    await loaded(tester);
    await tester.tap(find.text('Play'));
    await settle(tester);
    expect(p.current?.best.id, 'loved');
    await close(tester);
  });

  testWidgets('a mood plays its songs in order; one with none, or that fails, says so and leaves the music alone', (tester) async {
    final p = await phone(tester, playing: false);
    await loaded(tester);
    await tester.tap(find.text('Chill'));
    await settle(tester);
    expect(asked, ['chill songs']);
    expect(queue(p).take(2), ['m1', 'm2']);
    for (final bad in [(200, <Object>[]), (502, {'detail': 'Playlists are unavailable right now'})]) {
      answers['/mood'] = bad;
      await tester.tap(find.text('Gym'));
      await settle(tester);
      expect(queue(p).first, 'm1');
      expect(p.message, contains('Gym'));
    }
    await close(tester);
  });

  testWidgets('with no server, Play still plays: a song you liked', (tester) async {
    final p = await phone(tester, playing: false);
    await loaded(tester);
    answers['/start'] = (0, null);
    await tester.tap(find.text('Play'));
    await settle(tester);
    expect(p.current?.best.id, 'liked');
    await close(tester);
  });

  testWidgets('the shelves: Jump back in is what you liked or searched for, not what was just played', (tester) async {
    final p = await phone(tester, playing: false);
    await loaded(tester);
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(find.text('Song back'), findsOneWidget);
    expect(find.text('Song played'), findsNothing);
    expect([top('Play'), top('Jump back in'), top('New to you')], isA<List<double>>().having((l) => [...l]..sort(), 'in order', [top('Play'), top('Jump back in'), top('New to you')]));
    await tester.tap(find.text('Song back'));
    await settle(tester);
    expect(queue(p).first, 'back');
    expect(queue(p), isNot(contains('missed')));
    await tester.scrollUntilVisible(find.text("It's been a while"), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('Song missed'), findsOneWidget);
    await close(tester);
  });

  testWidgets('New to you plays on through the shelf from the song tapped', (tester) async {
    final p = await phone(tester, playing: false);
    await loaded(tester);
    await tester.tap(find.text('Song new1'));
    await settle(tester);
    expect(queue(p).take(2), ['new1', 'new2']);
    await close(tester);
  });

  testWidgets('a server from before all this: Home has what was played, and no empty shelf or row', (tester) async {
    answers.removeWhere((path, _) => const {'/home', '/discover', '/searched', '/start', '/mood'}.contains(path));
    await phone(tester, playing: false);
    await loaded(tester);
    expect(find.text('Song played'), findsOneWidget);
    expect(find.text('New to you'), findsNothing);
    expect(find.text("It's been a while"), findsNothing);
    await close(tester);
  });

  testWidgets('someone new, with nothing liked or played, is offered the moods and not Play', (tester) async {
    answers
      ..['/liked'] = (200, [])
      ..['/recent'] = (200, []);
    await phone(tester, playing: false);
    await loaded(tester);
    expect(find.text('Play'), findsNothing);
    expect(find.text('Chill'), findsOneWidget);
    await close(tester);
  });

  testWidgets('Search offers a mix of what was typed, first, also when nothing else is found', (tester) async {
    final p = await phone(tester, playing: false);
    await loaded(tester);
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Search')));
    await settle(tester);
    await tester.enterText(find.byType(TextField), 'rainy evening');
    await settle(tester);
    expect(find.byType(SongRow), findsNothing);
    await tester.tap(find.text('Mix: rainy evening'));
    await settle(tester);
    expect(asked, ['rainy evening']);
    expect(queue(p).take(2), ['m1', 'm2']);
    await close(tester);
  });

  testWidgets('words that name an artist or a song get no mix; your own songs stay above one', (tester) async {
    await phone(tester, playing: false);
    await loaded(tester);
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Search')));
    await settle(tester);
    answers['/search'] = (200, {'query': 'q', 'sources': [], 'songs': [], 'mix': false});
    await tester.enterText(find.byType(TextField), 'someone');
    await settle(tester);
    expect(find.textContaining('Mix:'), findsNothing);
    answers['/search'] = (200, {'query': 'q', 'sources': [], 'songs': [], 'mix': true});
    await tester.enterText(find.byType(TextField), 'song played');
    await settle(tester);
    expect(tester.getTopLeft(find.text('Mix: song played')).dy, greaterThan(tester.getTopLeft(find.text('Song played')).dy));
    await close(tester);
  });

  testWidgets('a computer has the same row and shelves, and its command bar plays a mood', (tester) async {
    final p = await window(tester, const Size(1280, 1400), playing: false);
    await loaded(tester);
    for (final text in ['Play', 'Chill', 'Jump back in', 'New to you', "It's been a while", 'Song new1']) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    await ctrlK(tester);
    await tester.enterText(box, 'chil');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(queue(p).take(2), ['m1', 'm2']);
    await close(tester);
  });
}

/// Notes the words /mood was asked with; the fake server records the path alone.
class _Words extends http.BaseClient {
  _Words(this.server, this.asked);
  final FakeServer server;
  final List<String> asked;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.path == '/mood') asked.add(request.url.queryParameters['words']!);
    return server.send(request);
  }
}
