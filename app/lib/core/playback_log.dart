import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// A plain-text log of what the player did when a song did not play as it should: a copy that would not load, a stream
/// cut off mid-song, and what was done about it. The Mac and iPhone apps have one (`playback.log`); this app had none,
/// so a lo-fi playlist that stopped on the phone (18 Dec) left nothing to read. One line each, in the app's support
/// folder, cut to its newest half when it passes [maxBytes]. Titles stay on this device. Where there is no folder
/// (a unit test), nothing is written.
class PlaybackLog {
  @visibleForTesting
  static Directory? folder;

  static const maxBytes = 400 * 1024;

  static Future<void> _turn = Future.value(); // lines are written one at a time and in order

  static Future<File?> _file() async {
    try {
      final dir = folder ?? await getApplicationSupportDirectory();
      return File('${dir.path}/playback.log');
    } catch (_) {
      return null;
    }
  }

  /// Writes one line, with the time. Never waits and never fails: a log that broke playback would be worse than none.
  static void add(String text) {
    final line = '${_stamp(DateTime.now())}  $text\n';
    _turn = _turn.then((_) => _append(line));
  }

  static String _stamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  static Future<void> _append(String line) async {
    try {
      final f = await _file();
      if (f == null) return;
      await f.parent.create(recursive: true);
      await f.writeAsString(line, mode: FileMode.append);
      if (await f.length() > maxBytes) {
        final text = await f.readAsString();
        final from = text.indexOf('\n', text.length ~/ 2); // the newest half, from the start of a whole line
        await f.writeAsString(from < 0 ? '' : text.substring(from + 1));
      }
    } catch (_) {}
  }

  /// The whole log, oldest line first; empty when there is none.
  static Future<String> read() async {
    await _turn;
    try {
      final f = await _file();
      return f != null && await f.exists() ? await f.readAsString() : '';
    } catch (_) {
      return '';
    }
  }
}
