import 'package:flutter/foundation.dart';

import 'api.dart';
import 'models.dart';

/// A song in one target language: what [LyricsTranslations] keeps its answers by.
typedef _SongIn = (String songId, String language);

/// Translates the lyrics of a song once per session and language, by the server (POST /translate), which reads each line in
/// its own language and script. Here the whole song went to Google as one text, and Punjabi in Latin letters was read as
/// Hindi, a Hindi song with English lines as English (23 Dec).
///
/// The answer is kept per song and target language and never asked for again. Another language in Settings › Lyrics ›
/// Translate into translates the song again, and the first one chosen back shows its answer without a request (#19: kept
/// per song only, the first language's answer stayed). Nothing is sent until the Translate button is pressed.
class LyricsTranslations extends ChangeNotifier {
  /// [language] gives the target as Google takes it (one of [languages], or [deviceLanguage]); it is read at each use,
  /// so a change in Settings applies the next time the lyrics show.
  LyricsTranslations({String Function()? language}) : _language = language ?? deviceLanguage;

  final String Function() _language;
  final Map<_SongIn, List<String>> _lines = {};
  final Set<_SongIn> _sameLanguage = {}, _failed = {}, _asking = {};

  _SongIn _key(String songId) => (songId, _language());

  /// The translation of each lyric line of the song ('' for a gap), or null when not translated (yet).
  List<String>? linesOf(String songId) => _lines[_key(songId)];

  /// The song's lyrics are already in the reader's language: there is nothing to translate.
  bool inReadersLanguage(String songId) => _sameLanguage.contains(_key(songId));
  bool failed(String songId) => _failed.contains(_key(songId));
  bool isTranslating(String songId) => _asking.contains(_key(songId));

  /// Translates [lines] of [song] into the reader's language. Returns at once when the song was answered or is being
  /// asked in that language; a failure is kept until [retry], so showing the panel again does not ask again.
  Future<void> translate(Track song, List<LyricLine> lines) async {
    final key = _key(song.id);
    if (_lines.containsKey(key) || _sameLanguage.contains(key) || _failed.contains(key) || _asking.contains(key)) {
      return;
    }
    final target = key.$2;
    final own = providedTranslations(lines, target);
    if (own != null) {
      _lines[key] = own;
      notifyListeners();
      return;
    }
    if (lines.every((l) => l.text.trim().isEmpty)) return;
    _asking.add(key);
    notifyListeners();
    try {
      final (translated, same) = await Api.translate(song, [for (final l in lines) l.text], target);
      if (same) {
        _sameLanguage.add(key);
      } else {
        if (translated.length != lines.length) throw const FormatException('the lines did not match');
        _lines[key] = translated;
      }
    } catch (_) {
      _failed.add(key);
    }
    _asking.remove(key);
    notifyListeners();
  }

  /// Lets a failed song be asked once more, on the person's request.
  void retry(String songId) {
    if (_failed.remove(_key(songId))) notifyListeners();
  }

  /// The lyrics' own translations (the uploader included them) when they are in the reader's language, the one chosen
  /// in Settings › Lyrics › Translate into or else the device's; null otherwise.
  ///
  /// The device cannot tell languages apart, only scripts: the translations count as the reader's when most of their
  /// letters are in the script of [target] (an English or Spanish reader with translations written in Hindi gets a
  /// request instead). Between two languages in one script, the uploader's translation is trusted.
  static List<String>? providedTranslations(List<LyricLine> lines, String target) {
    if (target == hinglish) return null; // an uploader's translation in Latin letters is mostly English
    final given = [for (final l in lines) l.translation?.trim() ?? ''];
    if (!given.any((t) => t.isNotEmpty)) return null;
    return inScript(given.join('\n'), target) ? given : null;
  }

  /// Whether most letters of [text] are written in the script the language [target] uses.
  static bool inScript(String text, String target) {
    final script = RegExp(_scriptPattern(target), unicode: true);
    final letter = RegExp(r'\p{L}', unicode: true);
    var letters = 0, inTarget = 0;
    for (final m in letter.allMatches(text)) {
      letters++;
      if (script.hasMatch(m.group(0)!)) inTarget++;
    }
    return letters > 0 && inTarget * 10 >= letters * 8;
  }

  static String _scriptPattern(String language) => language == hinglish ? r'\p{Script=Latin}' : switch (language.split('-').first) {
        'hi' || 'mr' || 'ne' || 'sa' => r'\p{Script=Devanagari}',
        'bn' || 'as' => r'\p{Script=Bengali}',
        'ta' => r'\p{Script=Tamil}',
        'te' => r'\p{Script=Telugu}',
        'kn' => r'\p{Script=Kannada}',
        'ml' => r'\p{Script=Malayalam}',
        'gu' => r'\p{Script=Gujarati}',
        'pa' => r'\p{Script=Gurmukhi}',
        'ar' || 'fa' || 'ur' => r'\p{Script=Arabic}',
        'he' || 'iw' || 'yi' => r'\p{Script=Hebrew}',
        'ru' || 'uk' || 'bg' || 'sr' || 'be' || 'mk' => r'\p{Script=Cyrillic}',
        'el' => r'\p{Script=Greek}',
        'th' => r'\p{Script=Thai}',
        'ko' => r'\p{Script=Hangul}',
        'ja' => r'[\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Han}]',
        'zh' => r'\p{Script=Han}',
        _ => r'\p{Script=Latin}',
      };

  /// Hindi in Latin letters, as most people text it. Its code says the script (BCP 47).
  static const hinglish = 'hi-Latn';

  /// Settings › Lyrics › Translate into: the languages offered besides the device's own, by Google's code, with their
  /// own names, in the order of those names. Those Apple's on-device translation also takes, so the Mac app offers the
  /// same list (#19); not all of Google's 240. Hinglish the Mac translates through Google only.
  static const languages = {
    'id': 'Bahasa Indonesia',
    'de': 'Deutsch',
    'en': 'English',
    'es': 'Español',
    'fr': 'Français',
    hinglish: 'Hinglish',
    'it': 'Italiano',
    'nl': 'Nederlands',
    'pl': 'Polski',
    'pt': 'Português',
    'vi': 'Tiếng Việt',
    'tr': 'Türkçe',
    'ru': 'Русский',
    'uk': 'Українська',
    'ar': 'العربية',
    'hi': 'हिन्दी',
    'th': 'ไทย',
    'ja': '日本語',
    'zh-CN': '简体中文',
    'zh-TW': '繁體中文',
    'ko': '한국어',
  };

  /// The device's language as Google's translate takes it: "en", "hi", "zh-CN" or "zh-TW".
  static String deviceLanguage() {
    final l = PlatformDispatcher.instance.locale;
    if (l.languageCode != 'zh') return l.languageCode;
    return l.scriptCode == 'Hant' || const {'TW', 'HK', 'MO'}.contains(l.countryCode) ? 'zh-TW' : 'zh-CN';
  }
}
