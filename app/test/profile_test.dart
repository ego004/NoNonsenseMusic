// Friends' activity, display pictures and the sharing switch (19 Dec 2026): the service against a fake server, the photo
// made into a small square, the picture cache, and the Friends screen's feed.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/avatar_image.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/social.dart';
import 'package:nononsense/ui/friends.dart';
import 'package:nononsense/ui/theme.dart';

/// A server that answers JSON routes and picture requests, and records what each request carried.
class Server extends http.BaseClient {
  Server(this.answer);
  final Future<(int, Object?)> Function(String method, String path, Map<String, String> query, Uint8List body) answer;
  final asked = <String>[];
  final bodies = <Uint8List>[];
  final types = <String?>[];
  final auth = <String?>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request ? request.bodyBytes : Uint8List(0);
    asked.add('${request.method} ${request.url.path}${request.url.hasQuery ? '?${request.url.query}' : ''}');
    bodies.add(body);
    types.add(request.headers['content-type']);
    auth.add(request.headers['authorization']);
    final (status, reply) = await answer(request.method, request.url.path, request.url.queryParameters, body);
    final bytes = reply is Uint8List ? reply : utf8.encode(reply == null ? '' : jsonEncode(reply));
    return http.StreamedResponse(Stream.value(bytes), status,
        headers: {'content-type': reply is Uint8List ? 'image/png' : 'application/json'}, request: request);
  }
}

void use(Server s) {
  Api.base = 'http://server.test';
  Api.client = s;
  Api.token = 'test-token';
}

Map<String, dynamic> song(String id, String title) => {
      'id': 'song-$id',
      'best': {'source': 'jiosaavn', 'id': id, 'title': title, 'artists': ['Alex'], 'duration': 200},
      'listings': [
        {'source': 'jiosaavn', 'id': id, 'title': title, 'artists': ['Alex'], 'duration': 200}
      ],
    };

Map<String, dynamic> doing(String id, String name, String title, {bool live = false, int? version, String at = '2026-12-19T10:00:00+00:00'}) =>
    {'user_id': id, 'username': name, 'avatar_version': version, 'song': song('t-$id', title), 'at': at, 'live': live};

Future<Uint8List> picture(int w, int h) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(ui.Rect.fromLTWH(0, 0, w / 2, h.toDouble()), ui.Paint()..color = const Color(0xFFCC3322));
  canvas.drawRect(ui.Rect.fromLTWH(w / 2, 0, w / 2, h.toDouble()), ui.Paint()..color = const Color(0xFF2233CC));
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => AvatarImages.shared = AvatarImages());
  tearDown(() {
    Api.client = http.Client();
    Api.token = null;
  });

  group('a friend and their picture', () {
    test('the version of a friend\'s picture is read, and a new picture makes a different friend', () {
      final a = Friend.fromJson({'user_id': 'u1', 'username': 'sam', 'since': '', 'avatar_version': 3});
      expect(a.avatarVersion, 3);
      expect(Friend.fromJson({'user_id': 'u1', 'username': 'sam', 'since': ''}).avatarVersion, isNull);
      expect(a == Friend.fromJson({'user_id': 'u1', 'username': 'sam', 'since': '', 'avatar_version': 4}), isFalse,
          reason: 'or the list would not redraw when a friend changes their picture');
    });
  });

  group('how long ago', () {
    final now = DateTime.utc(2026, 12, 19, 12, 0);
    String ago(String at) => agoText(at, now: now);
    test('in the words a person uses', () {
      expect(ago('2026-12-19T11:59:40+00:00'), 'just now');
      expect(ago('2026-12-19T11:55:00+00:00'), '5 min ago');
      expect(ago('2026-12-19T09:00:00+00:00'), '3 h ago');
      expect(ago('2026-12-18T09:00:00+00:00'), 'yesterday');
      expect(ago('2026-12-15T09:00:00+00:00'), '4 days ago');
      expect(ago('2026-11-02T09:00:00+00:00'), '2 Nov 2026');
      expect(ago('nonsense'), '');
      expect(ago('2026-12-19T12:00:30+00:00'), 'just now', reason: 'a clock a little ahead is not "in the future"');
    });
  });

  group('the feed', () {
    test('is read in the server\'s order, each song whole, and an entry that cannot be read is skipped', () async {
      final server = Server((m, p, q, b) async => p == '/friends/activity'
          ? (200, [doing('u1', 'sam', 'Night Drive', live: true, version: 2), {'user_id': 'u9'}, doing('u2', 'kai', 'Morning')])
          : (404, {'detail': 'no'}));
      use(server);
      final social = Social();
      await social.refreshActivity();
      expect([for (final a in social.activity) (a.username, a.live, a.song.track.title, a.avatarVersion)],
          [('sam', true, 'Night Drive', 2), ('kai', false, 'Morning', null)]);
    });

    test('stays as it was when the server cannot be reached, and tells its listeners only when it changed', () async {
      var down = false;
      final server = Server((m, p, q, b) async => down ? (500, {'detail': 'down'}) : (200, [doing('u1', 'sam', 'Night Drive')]));
      use(server);
      final social = Social();
      var told = 0;
      social.addListener(() => told++);
      await social.refreshActivity();
      await social.refreshActivity();
      expect((social.activity.length, told), (1, 1), reason: 'the same feed twice is one change');
      down = true;
      await social.refreshActivity();
      expect((social.activity.length, told), (1, 1));
    });

    test('is emptied on sign-out, so the next account sees none of it', () async {
      use(Server((m, p, q, b) async => (200, [doing('u1', 'sam', 'Night Drive')])));
      final social = Social();
      await social.refreshActivity();
      social.stop();
      expect(social.activity, isEmpty);
      expect(social.profile, isNull);
    });
  });

  group('your profile', () {
    Server profileServer({int version = 0, bool share = true, Future<(int, Object?)> Function()? patch}) {
      var v = version;
      var s = share;
      return Server((m, p, q, b) async {
        switch ('$m $p') {
          case 'GET /profile':
            return (200, {'user_id': 'me', 'username': 'alex', 'avatar_version': v == 0 ? null : v, 'share_activity': s});
          case 'PATCH /profile':
            if (patch != null) return patch();
            s = (jsonDecode(utf8.decode(b)) as Map)['share_activity'] as bool;
            return (200, {'user_id': 'me', 'username': 'alex', 'avatar_version': v == 0 ? null : v, 'share_activity': s});
          case 'PUT /profile/avatar':
            v++;
            return (200, {'user_id': 'me', 'username': 'alex', 'avatar_version': v, 'share_activity': s});
          case 'DELETE /profile/avatar':
            v = 0;
            return (204, null);
        }
        return (404, {'detail': 'unexpected $m $p'});
      });
    }

    test('is loaded: the picture\'s version and whether friends see what you play', () async {
      use(profileServer(version: 4, share: false));
      final social = Social();
      await social.refresh();
      expect((social.profile?.avatarVersion, social.profile?.shareActivity), (4, false));
    });

    test('the switch moves at once, the server follows, and a refusal puts it back with the reason', () async {
      final server = profileServer();
      use(server);
      final social = Social();
      await social.refresh();
      final seen = <bool?>[];
      social.addListener(() => seen.add(social.profile?.shareActivity));
      final answer = social.setShareActivity(false);
      expect(social.profile?.shareActivity, isFalse, reason: 'before the server has answered');
      expect(await answer, isNull);
      expect(server.asked, contains('PATCH /profile'));

      use(profileServer(patch: () async => (429, {'detail': 'Too many requests'})));
      final refused = await social.setShareActivity(true);
      expect(refused, isNotNull);
      expect(social.profile?.shareActivity, isFalse, reason: 'back to what the server holds');
    });

    test('a picture goes up as it is, with its type, and its new version is kept', () async {
      final server = profileServer();
      use(server);
      final social = Social();
      await social.refresh();
      final png = await picture(64, 64);
      expect(await social.setPicture(png), isNull);
      final at = server.asked.indexOf('PUT /profile/avatar');
      expect(server.bodies[at], png);
      expect(server.types[at], 'image/png');
      expect(server.auth[at], 'Bearer test-token');
      expect(social.profile?.avatarVersion, 1);
    });

    test('a picture the server refuses gives its reason and changes nothing', () async {
      use(Server((m, p, q, b) async =>
          p == '/profile/avatar' ? (400, {'detail': 'That file is not a picture'}) : (200, {'user_id': 'me', 'username': 'alex', 'avatar_version': 2, 'share_activity': true})));
      final social = Social();
      await social.refresh();
      final why = await social.setPicture(Uint8List.fromList([1, 2, 3]));
      expect(why, contains('not a picture'));
      expect(social.profile?.avatarVersion, 2);
    });

    test('taking the picture down shows the initial again at once', () async {
      final server = profileServer(version: 3);
      use(server);
      final social = Social();
      await social.refresh();
      final answer = social.removePicture();
      expect(social.profile?.avatarVersion, isNull);
      expect(await answer, isNull);
      expect(server.asked, contains('DELETE /profile/avatar'));
    });
  });

  group('a photo made into a picture', () {
    test('is cut to its middle square and shrunk, whatever shape it was', () async {
      for (final (w, h) in [(800, 400), (300, 900), (192, 192), (90, 60)]) {
        final out = await squarePng(await picture(w, h));
        expect(out.sublist(0, 8), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], reason: '$w x $h: a PNG');
        final codec = await ui.instantiateImageCodec(out);
        final frame = (await codec.getNextFrame()).image;
        expect((frame.width, frame.height), (avatarSide, avatarSide), reason: '$w x $h');
        expect(out.length, lessThan(150 * 1024), reason: 'the server\'s limit');
      }
    });

    test('keeps the middle: a picture red on the left and blue on the right stays that way when it was wide', () async {
      final out = await squarePng(await picture(800, 400));
      final frame = (await (await ui.instantiateImageCodec(out)).getNextFrame()).image;
      final raw = (await frame.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      int px(int x, int y) => (y * frame.width + x) * 4;
      expect(raw.getUint8(px(10, 96)), greaterThan(150), reason: 'left edge is red');
      expect(raw.getUint8(px(180, 96) + 2), greaterThan(150), reason: 'right edge is blue');
    });

    test('even pure noise, the worst a PNG can do, is inside the server\'s limit at that size', () async {
      const side = 600;
      final pixels = Uint8List(side * side * 4);
      var x = 12345;
      for (var i = 0; i < pixels.length; i++) {
        x = (x * 1103515245 + 12345) & 0x7fffffff;
        pixels[i] = i % 4 == 3 ? 255 : (x >> 16) & 0xff;
      }
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(pixels, side, side, ui.PixelFormat.rgba8888, done.complete);
      final noise = (await (await done.future).toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      final out = await squarePng(noise);
      expect(out.length, lessThan(150 * 1024));
      expect(out.length, greaterThan(100 * 1024), reason: 'it really was noise: this is the worst case, not a typical one');
    });

    test('something that is not a picture throws, so the screen can say so', () async {
      expect(squarePng(Uint8List.fromList(utf8.encode('this is a text file'))), throwsA(anything));
    });
  });

  group('the picture cache', () {
    Server pictures({bool fail = false}) => Server((m, p, q, b) async => fail ? (404, {'detail': 'No picture'}) : (200, Uint8List.fromList([1, 2, 3, int.parse(q['v'] ?? '0')])));

    test('one request for a picture however many places show it, sent with the session', () async {
      final server = pictures();
      use(server);
      final cache = AvatarImages();
      final all = await Future.wait([for (var i = 0; i < 4; i++) cache.get('u1', 2)]);
      expect(all.every((b) => b != null && b.last == 2), isTrue);
      await cache.get('u1', 2);
      expect(server.asked, ['GET /avatars/u1?v=2']);
      expect(server.auth.single, 'Bearer test-token');
    });

    test('a changed picture is a new request, and each person\'s is their own', () async {
      final server = pictures();
      use(server);
      final cache = AvatarImages();
      await cache.get('u1', 2);
      await cache.get('u1', 3);
      await cache.get('u2', 2);
      expect(server.asked, ['GET /avatars/u1?v=2', 'GET /avatars/u1?v=3', 'GET /avatars/u2?v=2']);
    });

    test('a failure is not kept: the next ask tries again', () async {
      var failing = true;
      final server = Server((m, p, q, b) async => failing ? (500, {'detail': 'down'}) : (200, Uint8List.fromList([9])));
      use(server);
      final cache = AvatarImages();
      expect(await cache.get('u1', 1), isNull);
      failing = false;
      expect(await cache.get('u1', 1), isNotNull);
    });

    test('keeps the latest few and lets the oldest go', () async {
      final server = pictures();
      use(server);
      final cache = AvatarImages(keep: 3);
      for (final id in ['a', 'b', 'c', 'd']) {
        await cache.get(id, 1);
      }
      await cache.get('d', 1);
      expect(server.asked.length, 4, reason: 'the newest is still held');
      await cache.get('a', 1);
      expect(server.asked.length, 5, reason: 'the oldest was let go');
    });
  });

  group('the Friends screen', () {
    Widget app(Widget page) => MaterialApp(theme: buildTheme(Brightness.light, null), home: Scaffold(body: page));

    Server world({List<Object?>? feed, int? sam}) => Server((m, p, q, b) async {
          switch ('$m $p') {
            case 'GET /friends':
              return (200, [
                {'user_id': 'u1', 'username': 'sam', 'since': '2026-10-01T08:00:00', 'avatar_version': sam}
              ]);
            case 'GET /friends/requests':
              return (200, {'incoming': [], 'outgoing': []});
            case 'GET /notifications':
              return (200, {'notifications': [], 'unread_count': 0});
            case 'GET /friends/activity':
              return (200, feed ?? []);
            case 'GET /profile':
              return (200, {'user_id': 'me', 'username': 'alex', 'avatar_version': null, 'share_activity': true});
          }
          return (404, {'detail': 'unexpected $m $p'});
        });

    for (final (w, h) in [(360.0, 740.0), (1280.0, 800.0)]) {
      testWidgets('lists who is listening now and who was lately, at ${w.toInt()} wide, and a tap plays the song', (tester) async {
        tester.view.physicalSize = Size(w, h);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        use(world(feed: [
          doing('u1', 'sam', 'Night Drive', live: true),
          doing('u2', 'a-very-long-username-that-goes-on-and-on', 'A Song With A Very Long Title That Will Not Fit On One Line', at: '2026-12-19T09:00:00+00:00'),
        ]));
        final social = Social();
        await social.refresh();
        await social.refreshActivity();
        Track? played;
        await tester.pumpWidget(app(FriendsScreen(social: social, onPlay: (t) => played = t)));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'no overflow');
        expect(find.text('Listening'), findsOneWidget);
        expect(find.text('Night Drive · Alex'), findsOneWidget);
        expect(find.text('Listening now'), findsOneWidget);
        await tester.tap(find.text('Night Drive · Alex'));
        expect(played?.title, 'Night Drive');
        social.stop();
      });
    }

    testWidgets('has no Listening section when nobody has played anything', (tester) async {
      use(world());
      final social = Social();
      await social.refresh();
      await tester.pumpWidget(app(FriendsScreen(social: social, onPlay: (_) {})));
      await tester.pump();
      expect(find.text('Listening'), findsNothing);
      expect(find.text('Your Friends'), findsOneWidget);
      social.stop();
    });

    testWidgets('a person with a picture shows it over their initial, and without one the initial alone', (tester) async {
      final gate = Completer<void>();
      use(Server((m, p, q, b) async {
        if (p == '/avatars/u1') {
          await gate.future;
          return (200, Uint8List.fromList([1, 2, 3]));
        }
        return (404, {'detail': 'no'});
      }));
      await tester.pumpWidget(app(const Column(children: [
        Avatar(name: 'sam', size: 40, userId: 'u1', version: 2),
        Avatar(name: 'kai', size: 40),
      ])));
      expect(find.text('S'), findsOneWidget, reason: 'while the picture loads');
      expect(find.byType(Image), findsNothing);
      gate.complete();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      expect(find.byType(Image), findsOneWidget, reason: 'sam\'s picture arrived; kai has none to ask for');
      expect(find.text('K'), findsOneWidget);
    });

    testWidgets('a picture that cannot be fetched leaves the initial', (tester) async {
      use(Server((m, p, q, b) async => (404, {'detail': 'No picture'})));
      await tester.pumpWidget(app(const Avatar(name: 'sam', size: 40, userId: 'u1', version: 2)));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      expect(find.text('S'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
    });
  });
}
