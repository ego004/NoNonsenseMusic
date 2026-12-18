// The playback log: a plain-text file of what the player did when a song did not play as it should (18 Dec: a lo-fi
// playlist stopped on the phone, and nothing was left to read about why). One line each, newest last, cut to its newest
// part when it grows past its limit, and nothing at all where the app has no folder (a unit test).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/auth.dart';
import 'package:nononsense/core/library.dart';
import 'package:nononsense/core/lyrics.dart';
import 'package:nononsense/core/playback_log.dart';
import 'package:nononsense/core/player.dart';
import 'package:nononsense/core/settings.dart';
import 'package:nononsense/ui/scope.dart';
import 'package:nononsense/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('playback_log'));
  tearDown(() {
    PlaybackLog.folder = null;
    dir.deleteSync(recursive: true);
  });

  test('lines are kept in order, each with the time it was written', () async {
    PlaybackLog.folder = dir;
    PlaybackLog.add('first');
    PlaybackLog.add('second');
    final lines = (await PlaybackLog.read()).trimRight().split('\n');
    expect(lines.length, 2);
    expect(lines[0], matches(RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d  first$')));
    expect(lines[1], endsWith('  second'));
  });

  test('past its limit the newest half stays, from the start of a whole line', () async {
    PlaybackLog.folder = dir;
    final filler = 'x' * 1000;
    for (var i = 0; i < 700; i++) {
      PlaybackLog.add('line $i $filler');
    }
    final text = await PlaybackLog.read();
    expect(text.length, lessThan(PlaybackLog.maxBytes + 2000), reason: 'cut to its limit');
    final lines = text.trimRight().split('\n');
    expect(lines.last, contains('line 699 '), reason: 'the newest line stays');
    expect(lines.first, matches(RegExp(r'^\d{4}-\d\d-\d\d ')), reason: 'the cut is at the start of a line, not in one');
    expect(lines.length, greaterThan(100));
  });

  test('where the app has no folder nothing is written and nothing fails', () async {
    PlaybackLog.folder = null;
    PlaybackLog.add('nowhere');
    expect(await PlaybackLog.read(), '');
  });

  testWidgets('Settings has a row that copies the newest lines of the log, and says how many', (tester) async {
    tester.view.physicalSize = const Size(400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Api.client = MockClient((_) async => http.Response('{}', 200));
    SharedPreferences.setMockInitialValues({});
    final settings = Settings();
    await settings.load();
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clipboard = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(Scope(
      player: Player(),
      library: Library(),
      lyrics: LyricsStore(),
      settings: settings,
      auth: Auth(store: MemoryTokenStore()),
      child: const MaterialApp(home: Scaffold(body: SettingsScreen())),
    ));
    await tester.pump();
    final row = find.widgetWithText(ListTile, 'Copy Playback Log');
    await tester.scrollUntilVisible(row, 300, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(row); // built is not shown: the row can still lie past the screen's edge
    await tester.pumpAndSettle();

    // an empty log: nothing is put on the clipboard, and the row says why
    await tester.runAsync(() async {
      PlaybackLog.folder = dir;
      await tester.tap(row);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(clipboard, isNull);
    expect(find.textContaining('the log is empty'), findsOneWidget);

    // 250 lines: the newest 200 are copied
    await tester.runAsync(() async {
      for (var i = 0; i < 250; i++) {
        PlaybackLog.add('line $i');
      }
      await PlaybackLog.read();
      await tester.tap(row);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    final copied = clipboard!.split('\n');
    expect(copied.length, 200);
    expect(copied.first, endsWith('line 50'));
    expect(copied.last, endsWith('line 249'));
    expect(find.text('Copied the newest 200 lines.'), findsOneWidget);
  });
}
