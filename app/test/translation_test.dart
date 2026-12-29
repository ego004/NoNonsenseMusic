// Lyrics translation, asked of the server (POST /translate, services/translate.py): one request per song and language, the
// uploader's own translations first, and what the pane shows. All lyrics are made up.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/auth.dart';
import 'package:nononsense/core/library.dart';
import 'package:nononsense/core/lyrics.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/player.dart';
import 'package:nononsense/core/settings.dart';
import 'package:nononsense/core/translation.dart';
import 'package:nononsense/ui/lyrics_panel.dart';
import 'package:nononsense/ui/scope.dart';
import 'package:nononsense/ui/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

final song = Track(const Listing(source: 'jiosaavn', id: 'made-up', title: 'Made-Up Song', artists: ['Kai'], duration: 200), const []);
final other = Track(const Listing(source: 'jiosaavn', id: 'other', title: 'Another', artists: ['Kai'], duration: 200), const []);

LyricLine line(String text, {String? translation}) => LyricLine(null, text, translation: translation);

void main() {
  tearDown(() => Api.client = http.Client());

  group('asking', () {
    late List<http.BaseRequest> asked;
    void answer(http.Response Function(http.Request) with_) {
      asked = [];
      Api.client = MockClient((r) async {
        asked.add(r);
        return with_(r);
      });
    }

    http.Response ok(List<String> lines, {bool same = false}) =>
        http.Response.bytes(utf8.encode(jsonEncode({'lines': lines, 'same': same})), 200);

    test('Hinglish never takes the uploader\'s translation: in Latin letters, it is mostly English', () {
      expect(LyricsTranslations.providedTranslations([line('हर रात', translation: 'every night')], LyricsTranslations.hinglish), isNull);
    });

    test('the server is asked for the whole song at once, with its name, which says what language it is in', () async {
      answer((_) => ok(['Hello how are you?', '', 'I love you very much']));
      final t = LyricsTranslations(language: () => 'en');
      await t.translate(song, [line('Hola, ¿cómo estás?'), line(''), line('Yo te quiero mucho')]);
      final request = asked.single as http.Request;
      expect('${request.method} ${request.url.path}', 'POST /translate');
      expect(jsonDecode(request.body), {
        'title': 'Made-Up Song', 'artists': ['Kai'], 'target': 'en', 'lines': ['Hola, ¿cómo estás?', '', 'Yo te quiero mucho'],
      });
      expect(t.linesOf(song.id), ['Hello how are you?', '', 'I love you very much']);
    });

    test('an answer with another number of lines is no answer: a line under the wrong original would mislead', () async {
      answer((_) => ok(['one']));
      final t = LyricsTranslations(language: () => 'en');
      await t.translate(song, [line('uno'), line('dos')]);
      expect([t.failed(song.id), t.linesOf(song.id)], [true, null]);
    });

    test('a song is never asked about twice, whether it was translated or not', () async {
      answer((_) => ok(['x', 'y', 'z']));
      final t = LyricsTranslations(language: () => 'en');
      final lines = [line('a'), line('b'), line('c')];
      await t.translate(song, lines);
      await t.translate(song, lines);
      expect(asked, hasLength(1));
    });

    test('lyrics already in the reader\'s language say so and show nothing translated', () async {
      answer((_) => ok(['', ''], same: true));
      final t = LyricsTranslations(language: () => 'en');
      await t.translate(song, [line('Hello'), line('there')]);
      expect((t.inReadersLanguage(song.id), t.linesOf(song.id)), (true, null));
      await t.translate(song, [line('Hello'), line('there')]);
      expect(asked, hasLength(1));
    });

    test('the uploader\'s own translations are used, without a request, when they are in the reader\'s script', () async {
      answer((_) => ok(['x', 'y', 'z']));
      final t = LyricsTranslations(language: () => 'en');
      await t.translate(song, [line('Hola', translation: 'Hello'), line('Adiós', translation: 'Goodbye')]);
      expect(asked, isEmpty);
      expect(t.linesOf(song.id), ['Hello', 'Goodbye']);
    });

    test('uploader translations in another script are not trusted: the song is asked about', () async {
      answer((_) => ok(['x', 'y', 'z']));
      final t = LyricsTranslations(language: () => 'en');
      await t.translate(song, [line('a', translation: 'नमस्ते'), line('b', translation: 'अलविदा'), line('c')]);
      expect(asked, hasLength(1));
    });

    test('Devanagari lyrics are told apart from a Hindi reader\'s translations by script', () {
      expect(LyricsTranslations.inScript('तुम ही हो', 'hi'), isTrue);
      expect(LyricsTranslations.inScript('you are the one', 'hi'), isFalse);
      expect(LyricsTranslations.inScript('you are the one', 'en'), isTrue);
    });

    test('a failure says so, is kept, and is asked again only on request', () async {
      answer((_) => http.Response('', 503));
      final t = LyricsTranslations(language: () => 'en');
      await t.translate(song, [line('a'), line('b')]);
      expect((t.failed(song.id), t.linesOf(song.id)), (true, null));
      await t.translate(song, [line('a'), line('b')]);
      expect(asked, hasLength(1));
      t.retry(song.id);
      answer((_) => ok(['x', 'y']));
      await t.translate(song, [line('a'), line('b')]);
      expect(t.linesOf(song.id), ['x', 'y']);
    });
  });

  group('the language chosen (Settings › Lyrics › Translate into, #19)', () {
    late List<String> asked; // the language each request asked for
    /// Made-up Spanish lyrics (the server's answer too), translated into Hindi or English by the language asked for;
    /// [from] is the language the lyrics are in.
    void answerByLanguage({String from = 'es', int status = 200}) {
      asked = [];
      Api.client = MockClient((r) async {
        if (r.url.path.endsWith('/lyrics')) {
          return http.Response.bytes(utf8.encode(jsonEncode({'lyrics_source': 'lrclib', 'synced': false, 'lines': [{'text': 'Hola'}, {'text': 'Adiós'}]})), 200,
              headers: {'content-type': 'application/json'});
        }
        final tl = (jsonDecode(r.body) as Map)['target'] as String;
        asked.add(tl);
        final (a, b) = tl == 'hi' ? ('नमस्ते', 'अलविदा') : ('Hello', 'Goodbye');
        return http.Response.bytes(utf8.encode(jsonEncode(from == tl ? {'lines': ['', ''], 'same': true} : {'lines': [a, b], 'same': false})), status);
      });
    }

    final spanish = [line('Hola'), line('Adiós')];
    tearDown(() => LyricsStore.translateInto = '');

    test('a song translated is translated again in another language, and each answer is kept for its language', () async {
      answerByLanguage();
      var into = 'en';
      final t = LyricsTranslations(language: () => into);
      await t.translate(song, spanish);
      expect(t.linesOf(song.id), ['Hello', 'Goodbye']);
      into = 'hi';
      expect(t.linesOf(song.id), isNull, reason: 'the English answer is not the Hindi one');
      await t.translate(song, spanish);
      expect(t.linesOf(song.id), ['नमस्ते', 'अलविदा']);
      into = 'en';
      expect(t.linesOf(song.id), ['Hello', 'Goodbye']);
      await t.translate(song, spanish);
      expect(asked, ['en', 'hi'], reason: 'one request per song and language: English again is not asked for');
    });

    test('"already in your language" and a failure each hold for their own language', () async {
      answerByLanguage(from: 'en');
      var into = 'en';
      final t = LyricsTranslations(language: () => into);
      await t.translate(song, spanish);
      expect(t.inReadersLanguage(song.id), isTrue);
      into = 'hi';
      expect(t.inReadersLanguage(song.id), isFalse);
      answerByLanguage(status: 503);
      await t.translate(song, spanish);
      expect(t.failed(song.id), isTrue);
      into = 'es';
      expect(t.failed(song.id), isFalse, reason: 'Hindi failed, Spanish has not been asked');
      into = 'hi';
      t.retry(song.id);
      answerByLanguage();
      await t.translate(song, spanish);
      expect(t.linesOf(song.id), ['नमस्ते', 'अलविदा']);
    });

    test('the uploader\'s translations are used only when they are in the chosen language\'s script', () async {
      answerByLanguage();
      var into = 'en';
      final t = LyricsTranslations(language: () => into);
      final inEnglish = [line('Hola', translation: 'Hi there'), line('Adiós', translation: 'Bye now')];
      await t.translate(song, inEnglish);
      expect(t.linesOf(song.id), ['Hi there', 'Bye now']);
      expect(asked, isEmpty);
      into = 'hi';
      await t.translate(song, inEnglish);
      expect(asked, ['hi'], reason: 'English is not a Hindi reader\'s: the server is asked');
      expect(t.linesOf(song.id), ['नमस्ते', 'अलविदा']);
      final inHindi = [line('Hola', translation: 'नमस्ते दोस्त'), line('Adiós', translation: 'फिर मिलेंगे')];
      await t.translate(other, inHindi);
      expect(t.linesOf(other.id), ['नमस्ते दोस्त', 'फिर मिलेंगे']);
      expect(asked, ['hi'], reason: 'in Devanagari: used as they are, no request');
    });

    test('the languages offered: each by its own name, in the order of those names, each told apart by its script', () {
      final names = LyricsTranslations.languages.values.toList();
      expect(names, [...names]..sort());
      for (final MapEntry(key: code, value: name) in LyricsTranslations.languages.entries) {
        expect(LyricsTranslations.inScript(name, code), isTrue, reason: '$name ($code) in its own script');
      }
    });

    test('the setting: the device\'s language by default; a language chosen is kept, and the lyrics are asked in it', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = Settings();
      await settings.load();
      expect(settings.translateInto, '');
      final store = LyricsStore();
      answerByLanguage();
      await store.translations.translate(song, spanish);
      expect(asked, [LyricsTranslations.deviceLanguage()]);
      await settings.setTranslateInto('hi');
      await store.translations.translate(song, spanish);
      expect(asked.last, 'hi');
      expect(store.translations.linesOf(song.id), ['नमस्ते', 'अलविदा']);
      final next = Settings(); // the next launch
      await next.load();
      expect(next.translateInto, 'hi');
      await next.setTranslateInto('');
      expect(store.translations.linesOf(song.id), ['Hello', 'Goodbye'], reason: 'the device\'s language again, as first answered');
      expect(asked, hasLength(2));
    });

    test('a saved language no longer offered is the device\'s again', () async {
      SharedPreferences.setMockInitialValues({'translateInto': 'tlh'});
      final settings = Settings();
      await settings.load();
      expect((settings.translateInto, LyricsStore.translateInto), ('', ''));
    });

    testWidgets('Settings › Lyrics › Translate into: System language first, then the languages; a choice is applied', (tester) async {
      tester.view.physicalSize = const Size(1280, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Api.client = MockClient((_) async => http.Response('{}', 200));
      SharedPreferences.setMockInitialValues({});
      final settings = Settings();
      await settings.load();
      await tester.pumpWidget(Scope(
        player: Player(),
        library: Library(),
        lyrics: LyricsStore(),
        settings: settings,
        auth: Auth(store: MemoryTokenStore()),
        child: const MaterialApp(home: Scaffold(body: SettingsScreen())),
      ));
      await tester.pump();
      final row = find.ancestor(of: find.text('Translate into'), matching: find.byType(ListTile));
      await tester.scrollUntilVisible(row, 300, scrollable: find.byType(Scrollable).first);
      final menu = find.descendant(of: row, matching: find.byType(DropdownButton<String>));
      // the row's top showing is not enough: on Windows (a Window section above) the menu sat 18 px under the screen
      await tester.ensureVisible(menu);
      await tester.pumpAndSettle();
      expect(tester.widget<DropdownButton<String>>(menu).items!.map((i) => i.value),
          ['', ...LyricsTranslations.languages.keys]);
      expect(find.descendant(of: row, matching: find.text('System language')), findsOneWidget);
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('हिन्दी').last);
      await tester.pumpAndSettle();
      expect((settings.translateInto, LyricsStore.translateInto), ('hi', 'hi'));
      expect(find.descendant(of: row, matching: find.text('हिन्दी')), findsOneWidget);
    });

    testWidgets('lyrics showing translated follow the setting: translated again on a change, the first answer kept', (tester) async {
      SharedPreferences.setMockInitialValues({'lyricsTranslated': true, 'translateInto': 'en'});
      final settings = Settings();
      await settings.load();
      answerByLanguage();
      final song = Track(const Listing(source: 'jiosaavn', id: 'made-up', title: 'Made-Up Song', artists: ['Kai'], duration: 200), const []);
      final player = Player();
      addTearDown(player.dispose);
      player.queue.load([song], 0, shuffled: false);
      player.currentId.value = song.id;
      await tester.pumpWidget(Scope(
        player: player,
        library: Library(),
        lyrics: LyricsStore(),
        settings: settings,
        auth: Auth(store: MemoryTokenStore()),
        child: const MaterialApp(home: Scaffold(body: LyricsPanel())),
      ));
      Future<void> settle() async {
        for (var i = 0; i < 5; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
      }

      await settle();
      expect(find.text('Hello'), findsOneWidget);
      await settings.setTranslateInto('hi');
      await settle();
      expect(find.text('नमस्ते'), findsOneWidget);
      expect(find.text('Hello'), findsNothing);
      await settings.setTranslateInto('en');
      await settle();
      expect(find.text('Hello'), findsOneWidget);
      expect(asked, ['en', 'hi'], reason: 'English came from the first answer');
    });
  });

  group('the pane', () {
    final track = Track(const Listing(source: 'jiosaavn', id: 'song', title: 'Made-Up Song', artists: ['Kai'], duration: 200), const []);
    Future<void> show(WidgetTester tester, LyricsTranslations t, List<LyricLine> lines) => tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SizedBox(width: 340, child: TranslatedLyrics(lyrics: Lyrics(null, false, lines), track: track, translations: t)))));

    testWidgets('timed lyrics stay timed once translated: each line as sung, small, over its translation', (tester) async {
      Api.client = MockClient((_) async => http.Response('{"lines": ["Hello", "", "Bye"], "same": false}', 200));
      final t = LyricsTranslations(language: () => 'en');
      final lines = [LyricLine(0, 'Hola'), LyricLine(2000, ''), LyricLine(4000, 'Adios')];
      await t.translate(track, lines);
      SharedPreferences.setMockInitialValues({});
      final settings = Settings();
      await settings.load();
      final player = Player();
      addTearDown(player.dispose);
      await tester.pumpWidget(Scope(
        player: player,
        library: Library(),
        lyrics: LyricsStore(),
        settings: settings,
        auth: Auth(store: MemoryTokenStore()),
        child: MaterialApp(
            home: Scaffold(
                body: SizedBox(width: 340, height: 600,
                    child: TranslatedLyrics(lyrics: Lyrics(null, true, lines), track: track, translations: t)))),
      ));
      await tester.pump();
      expect(find.byType(ListView), findsOneWidget);
      // the timed list (one row per line, gaps included), not the still one: each translation under its line
      expect(find.text('Hola'), findsOneWidget);
      expect(find.text('Hello'), findsOneWidget);
      expect(tester.getTopLeft(find.text('Hello')).dy, greaterThan(tester.getTopLeft(find.text('Hola')).dy));
      expect(tester.getSize(find.text('Hola')).height, lessThan(tester.getSize(find.text('Hello')).height));
      expect(find.text('♪').evaluate().length + find.text('').evaluate().length, greaterThan(0), reason: 'the gap keeps its row');
    });

    testWidgets('where the lyrics come from stands after the last line, timed or not', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final settings = Settings();
      await settings.load();
      final player = Player();
      addTearDown(player.dispose);
      for (final synced in [true, false]) {
        final lines = [for (var i = 0; i < 3; i++) LyricLine(synced ? i * 1000 : null, 'line $i')];
        await tester.pumpWidget(Scope(
          player: player,
          library: Library(),
          lyrics: LyricsStore(),
          settings: settings,
          auth: Auth(store: MemoryTokenStore()),
          child: MaterialApp(
              home: Scaffold(
                  body: SizedBox(width: 340, height: 600,
                      child: TranslatedLyrics(
                          lyrics: Lyrics('lrclib', synced, lines), track: track, translations: LyricsTranslations(language: () => 'en'))))),
        ));
        await tester.pump();
        final credit = find.text('Lyrics from LRCLIB');
        expect(credit, findsOneWidget, reason: 'synced: $synced');
        expect(tester.getTopLeft(credit).dy, greaterThan(tester.getBottomLeft(find.text('line 2')).dy));
      }
    });

    testWidgets('each line shows with its translation under it, and a gap is left out', (tester) async {
      Api.client = MockClient((_) async => http.Response('{"lines": ["Hello", "", "Bye"], "same": false}', 200));
      final t = LyricsTranslations(language: () => 'en');
      final lines = [line('Hola'), line(''), line('Adios')];
      await t.translate(track, lines);
      await show(tester, t, lines);
      expect(find.text('Hola'), findsOneWidget);
      expect(find.text('Hello'), findsOneWidget);
      expect(find.text('Adios'), findsOneWidget);
      expect(find.text('Bye'), findsOneWidget);
    });

    testWidgets('a line with nothing to translate (English in a Hindi song) shows as it is, once', (tester) async {
      Api.client = MockClient((_) async => http.Response('{"lines": ["Hello", ""], "same": false}', 200));
      final t = LyricsTranslations(language: () => 'en');
      final lines = [line('Hola'), line('all night')];
      await t.translate(track, lines);
      await show(tester, t, lines);
      expect(find.text('all night'), findsOneWidget);
      expect(find.text(''), findsNothing, reason: 'no empty line under it');
      expect(tester.getSize(find.text('all night')).height, tester.getSize(find.text('Hello')).height, reason: 'read as the translations are');
    });

    testWidgets('the lyrics are there while their translation is on its way', (tester) async {
      final answer = Completer<http.Response>();
      Api.client = MockClient((_) => answer.future);
      final t = LyricsTranslations(language: () => 'en');
      final lines = [line('Hola')];
      final asked = t.translate(track, lines);
      await show(tester, t, lines);
      expect(find.text('Hola'), findsOneWidget);
      answer.complete(http.Response('{"lines": ["Hello"], "same": false}', 200));
      await asked;
    });

    testWidgets('a failure says "Couldn\'t translate these lyrics", over the lyrics', (tester) async {
      Api.client = MockClient((_) async => http.Response('', 500));
      final t = LyricsTranslations(language: () => 'en');
      final lines = [line('Hola')];
      await t.translate(track, lines);
      await show(tester, t, lines);
      expect(find.text("Couldn't translate these lyrics"), findsOneWidget);
      expect(find.text('Try Again'), findsOneWidget);
      expect(find.text('Hola'), findsOneWidget);
    });
  });
}
