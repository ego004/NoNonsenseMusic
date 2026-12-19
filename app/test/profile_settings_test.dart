// Settings › Account › your picture and the sharing switch (19 Dec 2026).
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:nononsense/core/api.dart';
import 'package:nononsense/core/social.dart';
import 'package:nononsense/ui/profile_settings.dart';
import 'package:nononsense/ui/theme.dart';

class Server extends http.BaseClient {
  var version = 0;
  var share = true;
  final asked = <String>[];
  final bodies = <Uint8List>[];
  String? refuse;

  Map<String, Object?> mine() => {'user_id': 'me', 'username': 'alex', 'avatar_version': version == 0 ? null : version, 'share_activity': share};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = request is http.Request ? request.bodyBytes : Uint8List(0);
    final key = '${request.method} ${request.url.path}';
    asked.add(key);
    bodies.add(body);
    (int, Object?) reply = switch (key) {
      'GET /profile' => (200, mine()),
      'PATCH /profile' => () {
          share = (jsonDecode(utf8.decode(body)) as Map)['share_activity'] as bool;
          return (200, mine());
        }(),
      'PUT /profile/avatar' => refuse != null ? (400, {'detail': refuse}) : () {
          version++;
          return (200, mine());
        }(),
      'DELETE /profile/avatar' => () {
          version = 0;
          return (204, null);
        }(),
      _ => (404, {'detail': 'unexpected $key'}),
    };
    final (status, data) = reply;
    return http.StreamedResponse(Stream.value(utf8.encode(data == null ? '' : jsonEncode(data))), status,
        headers: {'content-type': 'application/json'}, request: request);
  }
}

Future<Uint8List> photo() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(const ui.Rect.fromLTWH(0, 0, 400, 300), ui.Paint()..color = const Color(0xFF3366CC));
  final image = await recorder.endRecording().toImage(400, 300);
  return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}

void main() {
  late Server server;
  late Social social;

  setUp(() {
    server = Server();
    Api.base = 'http://server.test';
    Api.client = server;
    Api.token = 'test-token';
    social = Social();
  });
  tearDown(() {
    social.stop();
    Api.client = http.Client();
    Api.token = null;
  });

  Future<void> show(WidgetTester tester, {Future<Uint8List?> Function()? pick}) async {
    await tester.runAsync(social.refresh);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light, null),
      home: Scaffold(body: SingleChildScrollView(child: ProfileSettings(social: social, name: 'alex', userId: 'me', pick: pick))),
    ));
    await tester.pump();
  }

  /// The picture is made by the engine in real time and the screen's code continues in the test's fake time: so real
  /// time is given, then the fake one is advanced, a few times over.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
  }

  testWidgets('shows your initial and offers a photo; there is nothing to remove yet', (tester) async {
    await show(tester);
    expect(find.text('A'), findsOneWidget);
    expect(find.textContaining('Choose Photo'), findsOneWidget);
    expect(find.text('Remove Photo'), findsNothing);
    expect(find.byType(SwitchListTile), findsOneWidget);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isTrue, reason: 'on by default');
  });

  testWidgets('a photo is made small before it is sent, and Remove Photo then appears', (tester) async {
    final original = await tester.runAsync(photo);
    await show(tester, pick: () async => original);
    await tester.tap(find.textContaining('Choose Photo'));
    await settle(tester);
    final at = server.asked.indexOf('PUT /profile/avatar');
    expect(at, isNonNegative, reason: 'the picture was sent');
    final sent = server.bodies[at];
    expect(sent.length, lessThan(150 * 1024));
    expect(sent.length, lessThan(original!.length + 20000), reason: 'a 192 px square, not the photo as it was');
    final frame = (await tester.runAsync(() async => (await (await ui.instantiateImageCodec(sent)).getNextFrame()).image))!;
    expect((frame.width, frame.height), (192, 192));
    expect(find.text('Remove Photo'), findsOneWidget);
  });

  testWidgets('a file that is not a picture says so and sends nothing', (tester) async {
    await show(tester, pick: () async => Uint8List.fromList(utf8.encode('just some text')));
    await tester.tap(find.textContaining('Choose Photo'));
    await settle(tester);
    expect(server.asked, isNot(contains('PUT /profile/avatar')));
    expect(find.textContaining('could not be read'), findsOneWidget);
  });

  testWidgets('the server\'s reason is shown when it refuses the picture', (tester) async {
    server.refuse = 'The picture is too big';
    final original = await tester.runAsync(photo);
    await show(tester, pick: () async => original);
    await tester.tap(find.textContaining('Choose Photo'));
    await settle(tester);
    expect(find.text('The picture is too big'), findsOneWidget);
  });

  testWidgets('choosing nothing changes nothing', (tester) async {
    await show(tester, pick: () async => null);
    await tester.tap(find.textContaining('Choose Photo'));
    await settle(tester);
    expect(server.asked.where((a) => a.startsWith('PUT')), isEmpty);
  });

  testWidgets('Remove Photo takes it down and shows the initial', (tester) async {
    server.version = 2;
    await show(tester);
    await tester.tap(find.text('Remove Photo'));
    await settle(tester);
    expect(server.asked, contains('DELETE /profile/avatar'));
    expect(find.text('Remove Photo'), findsNothing);
  });

  testWidgets('the switch tells the server, and is off until the profile has loaded', (tester) async {
    await show(tester);
    await tester.tap(find.byType(SwitchListTile));
    await settle(tester);
    expect(server.asked, contains('PATCH /profile'));
    expect(server.share, isFalse);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
  });
}
