// Search keeps the songs it led you to, as songs (23 Dec: "actual song cards instead of just the text", "if I search for a
// song and just play it from the results, the search is not recorded"), and nothing on a phone opens the keyboard but a tap
// on a field (23 Dec: closing a Genius note showed "a text box").
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/library.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/ui/lyrics_panel.dart';
import 'package:nononsense/ui/now_playing.dart';
import 'package:nononsense/ui/scope.dart';
import 'package:nononsense/ui/shell.dart';
import 'package:nononsense/ui/song_row.dart';

import 'fake_http.dart' show FakeServer, useServer;
import 'library_home_test.dart' show stored, track;
import 'phone_navigation_test.dart' show phone, settle, systemBack;
import 'redesign_shell_test.dart' show close;

Map<String, dynamic> result(String id) {
  final s = stored(id);
  return {'title': 'Song $id', 'artists': ['Alex'], 'duration': 200, 'score': 0, 'image': null, 'best': s['best'], 'listings': s['listings']};
}

void main() {
  late FakeServer server;
  setUp(() => useServer(server = FakeServer((method, path, body) async => switch ('$method $path') {
        'GET /search' => (200, {'query': 'song', 'sources': [], 'songs': [result('a'), result('b')]}),
        'POST /searched' => (200, {'song_id': 'song-a'}),
        'POST /liked' => (200, {'song_id': 'song-a'}),
        'DELETE /searched' || 'DELETE /searched/song-old' => (204, null),
        _ => (404, {'detail': 'Not Found'}),
      })));
  tearDown(() => Api.token = null);

  Library library(WidgetTester tester) => Scope.of(tester.element(find.byType(Shell))).library;

  Future<void> openSearch(WidgetTester tester) async {
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Search')));
    await settle(tester);
  }

  testWidgets('a song played from the results is a card under the empty field the next time', (tester) async {
    await phone(tester, playing: false);
    await openSearch(tester);
    await tester.enterText(find.byType(TextField), 'song');
    await settle(tester);
    await tester.tap(find.text('Song a'));
    await settle(tester);
    expect(server.count('POST /searched'), 1);
    await tester.enterText(find.byType(TextField), '');
    await settle(tester);
    expect(find.widgetWithText(SongRow, 'Song a'), findsOneWidget, reason: 'the song itself, with its cover and heart');
    expect(find.widgetWithText(SongRow, 'Song b'), findsNothing, reason: 'only what was chosen');
    await close(tester);
  });

  testWidgets('× in the field empties it, which shows the history; an empty field has none', (tester) async {
    await phone(tester, playing: false);
    library(tester).searched = [LibrarySong('song-old', track('old'))];
    await openSearch(tester);
    expect(find.byTooltip('Clear the search'), findsNothing);
    await tester.enterText(find.byType(TextField), 'song');
    await settle(tester);
    expect(find.text('Song old'), findsNothing);
    await tester.tap(find.byTooltip('Clear the search'));
    await settle(tester);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '');
    expect(find.text('Song old'), findsOneWidget);
    await close(tester);
  });

  testWidgets('so is one liked or queued there', (tester) async {
    await phone(tester, playing: false);
    await openSearch(tester);
    await tester.enterText(find.byType(TextField), 'song');
    await settle(tester);
    await tester.tap(find.descendant(of: find.widgetWithText(SongRow, 'Song a'), matching: find.byTooltip('Like')));
    await tester.drag(find.text('Song b'), const Offset(-320, 0));
    await settle(tester);
    expect([for (final s in library(tester).searched) s.track.title], ['Song b', 'Song a']);
    await close(tester);
  });

  testWidgets('× forgets one and Clear all of them', (tester) async {
    await phone(tester, playing: false);
    library(tester).searched = [LibrarySong('song-old', track('old')), LibrarySong('song-c', track('c'))];
    await openSearch(tester);
    await tester.tap(find.byTooltip('Remove Song old'));
    await settle(tester);
    expect(find.text('Song old'), findsNothing);
    expect(server.count('DELETE /searched/song-old'), 1);
    await tester.tap(find.text('Clear'));
    await settle(tester);
    expect(find.byType(SongRow), findsNothing);
    expect(find.text('Clear'), findsNothing);
    await close(tester);
  });

  testWidgets('a Genius note closed over Now Playing leaves you there: no keyboard, though Search was open under it', (tester) async {
    final player = await phone(tester);
    await openSearch(tester);
    expect(tester.testTextInput.isVisible, isTrue, reason: 'Search opens ready to type');
    tester.testTextInput.hide(); // Android's Back puts the keyboard away; the field keeps the focus
    player.setShowNowPlaying(true);
    await settle(tester);
    for (final leave in [() => tester.tap(find.text('Close')), () => tester.binding.handlePopRoute()]) {
      showGeniusNote(tester.element(find.byType(NowPlaying)), const GeniusNote('a line', 'A made-up note'), null);
      await settle(tester);
      expect(find.text('A made-up note'), findsOneWidget);
      await leave();
      await settle(tester);
      expect(find.text('A made-up note'), findsNothing);
      expect((player.showNowPlaying, tester.testTextInput.isVisible), (true, false));
    }
    await close(tester);
  });

  testWidgets("a song's menu closed on Search does not bring the keyboard back", (tester) async {
    await phone(tester, playing: false);
    library(tester).searched = [LibrarySong('song-old', track('old'))];
    await openSearch(tester);
    tester.testTextInput.hide();
    await tester.longPress(find.text('Song old'));
    await settle(tester);
    expect(find.text('Play Next'), findsOneWidget);
    await systemBack(tester);
    expect(find.text('Play Next'), findsNothing);
    expect(tester.testTextInput.isVisible, isFalse);
    await close(tester);
  });
}
