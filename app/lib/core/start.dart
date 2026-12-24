import 'catalog.dart';
import 'download_store.dart';
import 'library.dart';
import 'models.dart';
import 'player.dart';

/// One tap to music (24 Dec): Home's Play and moods, Search's mix, the command bar's moods. The answer of an older tap is
/// dropped when something else was chosen to play meanwhile (Player.choices).
class Start {
  /// A song you love, alone: Autoplay goes on from it. With no answer soon (no server), what this device has instead: your
  /// downloads, else the songs you liked, else those you played.
  static Future<void> loved(Player player, Library library) async {
    final mine = ++player.choices;
    List<Track> songs;
    try {
      songs = [await Catalog.start().timeout(const Duration(seconds: 4))];
    } catch (_) {
      final own = [for (final item in DownloadStore.shared.items) item.track];
      final liked = [for (final song in library.liked) song.track];
      songs = [...own.isNotEmpty ? own : liked.isNotEmpty ? liked : library.recentQueue]..shuffle();
    }
    if (mine == player.choices && songs.isNotEmpty) await player.play(songs);
  }

  /// Songs for a mood, or for any [words] about one; [name] is what a problem calls it.
  static Future<void> mood(Player player, String words, {String? name}) async {
    final mine = ++player.choices;
    try {
      final songs = await Catalog.mood(words);
      if (mine != player.choices) return;
      if (songs.isEmpty) return player.say('No songs found for “${name ?? words}”.');
      await player.play(songs, wholeList: true);
    } catch (_) {
      if (mine == player.choices) player.say("Couldn't get songs for “${name ?? words}”. Try again in a moment.");
    }
  }
}
