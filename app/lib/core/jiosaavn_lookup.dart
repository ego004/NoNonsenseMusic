import 'dart:convert';

import 'api.dart';

/// Songs looked for on JioSaavn by this device, not by the server. JioSaavn shows each country its own songs: asked from
/// a server abroad it had 1 of 40 YouTube-only songs, asked from inside the country 20 of the same 40. It gives any of
/// them by id, so the server reads what is found here, says which is the song, and keeps it (`POST /copies`). The Mac's
/// JioSaavnLookup.swift does the same.
///
/// A JioSaavn copy is the better one to have: 320 kbps for YouTube's 129, and YouTube cuts songs off after their first
/// seconds in some launches (AudioDownload.isCutOff). One request a song, about 14 KB; nothing is kept on this device.
class JioSaavnLookup {
  /// The ids of the songs a search for this one finds, best first: the whole title and the first artist.
  static Future<List<String>> ids(String title, String? artist) async {
    final r = await Api.client
        .get(Uri.https('www.jiosaavn.com', '/api.php', {
          '__call': 'search.getResults', 'p': '1', 'n': '10', '_format': 'json', '_marker': '0', 'api_version': '4',
          'ctx': 'web6dot0', 'q': [title, ?artist].join(' '),
        }))
        .timeout(const Duration(seconds: 6));
    final found = (jsonDecode(utf8.decode(r.bodyBytes)) as Map)['results'] as List? ?? const [];
    return [for (final song in found) (song as Map)['id'] as String];
  }
}
