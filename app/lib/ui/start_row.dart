import 'package:flutter/material.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';

import '../core/start.dart';
import 'concept.dart';
import 'layout.dart';
import 'scope.dart';
import 'waiting.dart';

/// Home's first row (24 Dec): Play, then the moods, side by side. Each is one tap to music and nothing opens in between.
/// [shelf] lays them out as Home does its other shelves.
class StartRow extends StatefulWidget {
  final Widget Function(double height, int count, double gap, IndexedWidgetBuilder item) shelf;
  const StartRow({super.key, required this.shelf});
  @override
  State<StartRow> createState() => _StartRowState();
}

class _StartRowState extends State<StartRow> {
  String? _asking; // the pill whose songs are on their way

  Future<void> _run(String name, Future<void> Function() start) async {
    setState(() => _asking = name);
    await start();
    if (mounted && _asking == name) setState(() => _asking = null);
  }

  @override
  Widget build(BuildContext context) {
    final s = Scope.of(context);
    // Play starts from what you love: someone new has nothing for it yet, and starts from a mood
    final play = s.library.liked.isNotEmpty || s.library.recent.isNotEmpty;
    final moods = s.library.moods;
    if (!play && moods.isEmpty) return const SizedBox.shrink();
    return widget.shelf(44 + textGrowth(context, 14.5), moods.length + (play ? 1 : 0), 8, (_, i) {
      if (play && i == 0) return _pill('Play', filled: true, onTap: () => _run('Play', () => Start.loved(s.player, s.library)));
      final mood = moods[play ? i - 1 : i];
      return _pill(mood.name, onTap: () => _run(mood.name, () => Start.mood(s.player, mood.words, name: mood.name)));
    });
  }

  Widget _pill(String name, {bool filled = false, required VoidCallback onTap}) {
    final colors = Theme.of(context).colorScheme;
    final ink = filled ? colors.onPrimary : colors.onSurface;
    final waiting = _asking == name;
    final label = Row(mainAxisSize: MainAxisSize.min, children: [
      if (filled) ...[Icon(FluentIcons.play_24_filled, size: 17, color: ink), const SizedBox(width: 7)],
      Text(name, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: ink)),
    ]);
    return Semantics(
      button: true,
      child: Pressable(
        onTap: onTap,
        child: Container(
          alignment: Alignment.center,
          padding: EdgeInsets.symmetric(horizontal: filled ? 20 : 17),
          decoration: BoxDecoration(
              color: filled ? colors.primary : colors.onSurface.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(999)),
          // the words stay in place, faint, so that the row does not move while its songs are asked for
          child: Stack(alignment: Alignment.center, children: [
            Opacity(opacity: waiting ? 0.25 : 1, child: label),
            if (waiting) Waiting(tooltip: 'Getting songs for $name…'),
          ]),
        ),
      ),
    );
  }
}

/// Search's first row: songs for the words typed, from the playlists people named with them. A song row's shape.
class MixRow extends StatefulWidget {
  final String words;
  const MixRow({super.key, required this.words});
  @override
  State<MixRow> createState() => _MixRowState();
}

class _MixRowState extends State<MixRow> {
  bool _asking = false;

  Future<void> _play() async {
    setState(() => _asking = true);
    await Start.mood(Scope.of(context).player, widget.words);
    if (mounted) setState(() => _asking = false);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return InkWell(
      onTap: _asking ? null : _play,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(color: colors.primary.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(6)),
            child: _asking ? const Center(child: Waiting()) : Icon(FluentIcons.play_24_filled, size: 18, color: colors.primary),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Mix: ${widget.words}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w500)),
              const SizedBox(height: 2),
              Text('Songs from playlists with these words', maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: colors.onSurface.withValues(alpha: 0.6))),
            ]),
          ),
        ]),
      ),
    );
  }
}
