import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Small JSON files the app keeps between launches: the library and the queue (16 Dec). Where there is no folder for
/// them (a unit test), nothing is kept.
class Saved {
  /// Tests give a folder of their own.
  @visibleForTesting
  static Directory? folder;

  static Future<void> _turn = Future.value(); // writes and deletes, one at a time and in order

  static Future<File?> _file(String name) async {
    try {
      final dir = folder ?? await getApplicationSupportDirectory();
      return File('${dir.path}/$name.json');
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> read(String name) async {
    await _turn;
    try {
      final f = await _file(name);
      if (f == null || !await f.exists()) return null;
      return jsonDecode(await f.readAsString()) as Map<String, dynamic>;
    } catch (_) {
      return null; // a file cut short or from another version: as if there were none
    }
  }

  /// Written whole or not at all: to a second file, then renamed over the first.
  static Future<void> write(String name, Map<String, dynamic> json) => _turn = _turn.then((_) async {
        try {
          final f = await _file(name);
          if (f == null) return;
          await f.parent.create(recursive: true);
          final part = File('${f.path}.part');
          await part.writeAsString(jsonEncode(json));
          await part.rename(f.path);
        } catch (e) {
          debugPrint('could not keep $name: $e');
        }
      });

  static Future<void> delete(String name) => _turn = _turn.then((_) async {
        try {
          final f = await _file(name);
          if (f != null && await f.exists()) await f.delete();
        } catch (e) {
          debugPrint('could not remove $name: $e');
        }
      });

  /// Every write asked for so far has happened.
  @visibleForTesting
  static Future<void> settled() => _turn;
}
