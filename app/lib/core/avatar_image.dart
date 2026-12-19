// A chosen photo made into a display picture: a square, 192 px, as a PNG. The server takes only small pictures (150 KB)
// and keeps nothing a photo carries besides its pixels; a phone's photo is 3 to 12 MB and a megapixel count away from
// that, so it is shrunk here, before it is sent. The Mac and iPhone apps do the same with ImageIO (Social.swift).
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'api.dart';

/// The side of a picture, in pixels: sharp at 96 dp on a 2x screen. A PNG of that size is under 125 KB even when it is
/// pure noise (tested), so it is always inside the server's 150 KB; a photograph is about 80 KB.
const avatarSide = 192;

/// [source] (a JPEG, PNG, WebP, … as chosen) cropped to its middle square and shrunk to [avatarSide], as PNG bytes.
/// Decodes at the small size, not the full one: a 12-megapixel photo is never held whole. Throws when [source] is not a
/// picture the system can read.
Future<Uint8List> squarePng(Uint8List source, {int side = avatarSide}) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(source);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final w = descriptor.width, h = descriptor.height;
    if (w <= 0 || h <= 0) throw const FormatException('The picture has no size.');
    // scale so the short side is [side]; the long side is cropped to the middle below
    final scale = side / (w < h ? w : h);
    final codec = await descriptor.instantiateCodec(
        targetWidth: (w * scale).round().clamp(side, 4096), targetHeight: (h * scale).round().clamp(side, 4096));
    final frame = (await codec.getNextFrame()).image;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawImageRect(
      frame,
      ui.Rect.fromLTWH((frame.width - side) / 2, (frame.height - side) / 2, side.toDouble(), side.toDouble()),
      ui.Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.medium,
    );
    final square = await recorder.endRecording().toImage(side, side);
    final png = await square.toByteData(format: ui.ImageByteFormat.png);
    frame.dispose();
    square.dispose();
    codec.dispose();
    descriptor.dispose();
    if (png == null) throw const FormatException('The picture could not be made.');
    return png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  } finally {
    buffer.dispose();
  }
}

/// Pictures of people, fetched once each and kept in memory. A picture's address carries its version, so a changed picture
/// is a different entry and an old one is simply let go; the server sends them to the person and their friends only, so
/// each request carries the session. Several places asking for the same picture at once make one request.
class AvatarImages {
  AvatarImages({this.keep = 80});

  /// The app's one cache.
  static AvatarImages shared = AvatarImages();

  /// How many pictures are held: at about 80 KB each, a few megabytes at most.
  final int keep;
  final _held = <String, Uint8List>{};
  final _fetching = <String, Future<Uint8List?>>{};

  /// The bytes of [userId]'s picture at [version], or null when they cannot be had (not a friend, taken down, no
  /// connection). A failure is not kept, so the next ask tries again.
  Future<Uint8List?> get(String userId, int version) {
    final key = '$userId:$version';
    final have = _held.remove(key);
    if (have != null) {
      _held[key] = have; // most recently used last
      return Future.value(have);
    }
    return _fetching[key] ??= _fetch(key, userId, version);
  }

  Future<Uint8List?> _fetch(String key, String userId, int version) async {
    try {
      final bytes = await Api.getBytes('avatars/$userId', {'v': '$version'});
      _held[key] = bytes;
      while (_held.length > keep) {
        _held.remove(_held.keys.first);
      }
      return bytes;
    } catch (_) {
      return null;
    } finally {
      _fetching.remove(key);
    }
  }
}
