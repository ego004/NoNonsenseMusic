import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';

import '../core/avatar_image.dart';
import '../core/models.dart';
import '../core/social.dart';
import 'scope.dart';
import 'glass_menu.dart';
import 'layout.dart';
import 'playlist_screen.dart';

/// A button sized for a row: shorter and narrower than the theme's, so two fit beside a name on a phone.
final ButtonStyle compactButton = FilledButton.styleFrom(
  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
  minimumSize: const Size(0, 32),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
);

/// A person in a circle: their picture when they have one ([userId] and [version], from the friends list), else the first
/// letter of their name. The colour comes from the name, so a person keeps theirs everywhere. The letter shows while a
/// picture loads and stays when it cannot be had, so nothing ever shows as a blank or a broken image.
class Avatar extends StatefulWidget {
  final String name;
  final double size;
  final String? userId;
  final int? version;
  const Avatar({super.key, required this.name, required this.size, this.userId, this.version});

  @override
  State<Avatar> createState() => _AvatarState();
}

class _AvatarState extends State<Avatar> {
  Future<Uint8List?>? _picture;

  bool get _hasPicture => widget.userId != null && widget.version != null;

  @override
  void initState() {
    super.initState();
    _ask();
  }

  @override
  void didUpdateWidget(Avatar old) {
    super.didUpdateWidget(old);
    if (old.userId != widget.userId || old.version != widget.version) _ask();
  }

  void _ask() => _picture = _hasPicture ? AvatarImages.shared.get(widget.userId!, widget.version!) : null;

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    final hue = avatarHue(widget.name).toDouble();
    final name = widget.name;
    final initial = name.isEmpty ? '?' : String.fromCharCode(name.runes.first).toUpperCase();
    final letter = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [HSVColor.fromAHSV(1, hue, 0.45, 0.9).toColor(), HSVColor.fromAHSV(1, hue, 0.6, 0.72).toColor()],
        ),
      ),
      child: Text(initial, style: TextStyle(fontSize: size * 0.45, fontWeight: FontWeight.w600, color: Colors.white)),
    );
    return ExcludeSemantics(
      child: _picture == null
          ? letter
          : FutureBuilder<Uint8List?>(
              future: _picture,
              builder: (context, snap) {
                final bytes = snap.data;
                if (bytes == null) return letter;
                // decoded at the size it is drawn at: a 192 px picture in a 20 px chip is not held at 192
                final px = (size * MediaQuery.devicePixelRatioOf(context)).round();
                return SizedBox(
                  width: size,
                  height: size,
                  child: ClipOval(
                    child: Image.memory(
                      bytes,
                      width: size,
                      height: size,
                      fit: BoxFit.cover,
                      cacheWidth: px,
                      cacheHeight: px,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => letter,
                    ),
                  ),
                );
              },
            ),
    );
  }
}

/// A person: an avatar, the name, a line of detail and actions on the right. A long name gives way to the actions.
class PersonRow extends StatelessWidget {
  final String name, detail;
  final String? userId;
  final int? version;
  final List<Widget> actions;
  const PersonRow({super.key, required this.name, required this.detail, this.userId, this.version, this.actions = const []});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
      child: Row(children: [
        Avatar(name: name, size: 36, userId: userId, version: version),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
            Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
          ]),
        ),
        for (final a in actions) Padding(padding: const EdgeInsets.only(left: 8), child: a),
      ]),
    );
  }
}

/// One friend's song: their picture, their name, the song and artist, and "Listening now" or how long ago. A tap plays it.
/// The status takes the end of the row, so a long name or title gives way to it and not the other way round.
class ActivityRow extends StatelessWidget {
  final FriendActivity activity;
  final VoidCallback onTap;
  const ActivityRow({super.key, required this.activity, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final a = activity;
    final track = a.song.track;
    final artist = track.artistLine;
    final status = a.live ? 'Listening now' : agoText(a.at);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
        child: Row(children: [
          Avatar(name: a.username, size: 36, userId: a.userId, version: a.avatarVersion),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(a.username, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
              Text(artist.isEmpty ? track.title : '${track.title} · $artist',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall),
            ]),
          ),
          const SizedBox(width: 8),
          Text(status,
              maxLines: 1,
              style: theme.textTheme.bodySmall?.copyWith(
                  color: a.live ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                  fontWeight: a.live ? FontWeight.w600 : null)),
        ]),
      ),
    );
  }
}

/// Shows the Friends screen: requests waiting on the user (Accept, Decline), the ones the user sent, then friends.
/// Add Friend sends a request by username. It stays current through [Social]'s socket, so it has no refresh button.
class FriendsScreen extends StatefulWidget {
  final Social social;

  /// Plays a friend's song; the app's player unless a test gives another.
  final void Function(Track track)? onPlay;
  FriendsScreen({super.key, Social? social, this.onPlay}) : social = social ?? Social.shared;

  @override
  State<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends State<FriendsScreen> {
  Timer? _again;

  @override
  void initState() {
    super.initState();
    widget.social.refresh(); // what changed while the screen was closed is already in; this catches the rest
    widget.social.refreshActivity();
    // what friends are playing changes without a message to tell us, so it is asked for while this screen is open: one
    // small request every 30 s, and none once the screen is closed
    _again = Timer.periodic(const Duration(seconds: 30), (_) => widget.social.refreshActivity());
  }

  @override
  void dispose() {
    _again?.cancel();
    super.dispose();
  }

  void _play(Track track) => (widget.onPlay ?? (t) => Scope.of(context).player.play([t]))(track);

  void _say(String? problem) {
    if (problem != null) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(problem)));
  }

  Future<void> _add() async {
    final sentTo = await showGlassDialog<String>(context: context, builder: (_) => AddFriendDialog(social: widget.social));
    if (sentTo != null && mounted) _say('Request sent to $sentTo');
  }

  Future<void> _remove(Friend friend) async {
    if (await confirm(context, 'Remove ${friend.username}?', null, action: 'Remove Friend')) _say(await widget.social.remove(friend));
  }

  String _on(String prefix, String since) {
    final day = shortDay(since);
    return day.isEmpty ? prefix : '$prefix $day';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pad = gutter(context);
    Widget heading(String text) => SliverPadding(
          padding: EdgeInsets.fromLTRB(pad, 18, pad, 4),
          sliver: SliverToBoxAdapter(child: Text(text, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold))),
        );
    Widget rows<T>(List<T> people, Widget Function(T) row) => SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: pad - 8),
          sliver: SliverList.builder(itemCount: people.length, itemBuilder: (_, i) => row(people[i])),
        );
    return ListenableBuilder(
      listenable: widget.social,
      builder: (context, _) {
        final s = widget.social;
        final empty = s.friends.isEmpty && s.incoming.isEmpty && s.outgoing.isEmpty;
        return CustomScrollView(slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(pad, isPhone(context) ? phoneTop : 36, pad, 8),
            sliver: SliverToBoxAdapter(
              child: Row(children: [
                Expanded(child: Text('Friends', style: theme.textTheme.headlineLarge?.copyWith(fontWeight: FontWeight.bold))),
                const SizedBox(width: 12),
                FilledButton.icon(
                  onPressed: _add,
                  icon: const Icon(FluentIcons.person_add_24_regular, size: 18),
                  label: const Text('Add Friend'),
                ),
              ]),
            ),
          ),
          if (empty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Padding(
                padding: EdgeInsets.only(bottom: bottomClearance(context)),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(FluentIcons.people_24_regular, size: 44, color: theme.colorScheme.onSurface.withValues(alpha: 0.55)),
                  const SizedBox(height: 10),
                  Text('No Friends Yet', style: theme.textTheme.titleLarge),
                  const SizedBox(height: 4),
                  // Add Friend is the header's: a second button here said the same thing twice on an empty screen (20 Oct)
                  Text('Add a friend by their username.', style: TextStyle(color: theme.colorScheme.onSurface.withValues(alpha: 0.55))),
                ]),
              ),
            ),
          if (s.incoming.isNotEmpty) ...[
            heading('Requests'),
            rows(
              s.incoming,
              (p) => PersonRow(name: p.username, detail: 'Wants to be friends', actions: [
                TextButton(
                  style: compactButton,
                  onPressed: () async => _say(await s.respond(p.username, accept: false)),
                  child: const Text('Decline'),
                ),
                FilledButton(
                  style: compactButton,
                  onPressed: () async => _say(await s.respond(p.username, accept: true)),
                  child: const Text('Accept'),
                ),
              ]),
            ),
          ],
          if (s.outgoing.isNotEmpty) ...[
            heading('Sent'),
            rows(s.outgoing, (p) => PersonRow(name: p.username, detail: _on('Request sent', p.since))),
          ],
          if (s.activity.isNotEmpty) ...[
            heading('Listening'),
            rows(s.activity, (a) => ActivityRow(activity: a, onTap: () => _play(a.song.track))),
          ],
          if (s.friends.isNotEmpty) ...[
            heading('Your Friends'),
            rows(
              s.friends,
              (f) => PersonRow(name: f.username, detail: _on('Friends since', f.since), userId: f.userId, version: f.avatarVersion, actions: [
                GlassMenuButton<String>(
                  tooltip: 'More about ${f.username}',
                  icon: const Icon(FluentIcons.more_horizontal_24_regular, size: 20),
                  entries: () => [GlassMenuEntry('remove', opens('Remove Friend…'))],
                  onSelected: (_) => _remove(f),
                ),
              ]),
            ),
          ],
          // room for the player bar
          if (!empty) SliverToBoxAdapter(child: SizedBox(height: isPhone(context) ? 170 : 120)),
        ]);
      },
    );
  }
}

/// Add Friend: a username, then Send Request. The server's reason shows under the field when it refuses. Pops with the
/// username the request went to.
class AddFriendDialog extends StatefulWidget {
  final Social social;
  const AddFriendDialog({super.key, required this.social});

  @override
  State<AddFriendDialog> createState() => _AddFriendDialogState();
}

class _AddFriendDialogState extends State<AddFriendDialog> {
  final _field = TextEditingController();
  String? _problem;
  bool _working = false;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final name = _field.text.trim();
    if (name.isEmpty || _working) return;
    setState(() => _working = true);
    final problem = await widget.social.addFriend(name);
    if (!mounted) return;
    if (problem == null) return Navigator.pop(context, name);
    setState(() {
      _working = false;
      _problem = problem;
    });
  }

  @override
  Widget build(BuildContext context) {
    return GlassDialog(
      title: const Text('Add Friend'),
      content: SizedBox(
        width: 320,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(
            controller: _field,
            autofocus: true,
            enabled: !_working,
            decoration: const InputDecoration(labelText: 'Username'),
            onChanged: (_) => setState(() => _problem = null),
            onSubmitted: (_) => _send(),
          ),
          if (_problem != null) ...[
            const SizedBox(height: 10),
            Text(_problem!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: _field.text.trim().isEmpty || _working ? null : _send,
          child: Text(_working ? 'Sending…' : 'Send Request'),
        ),
      ],
    );
  }
}

/// The number of friend requests waiting, in a small pill; nothing when there are none. Sits at the end of the
/// sidebar's Friends entry.
class RequestCount extends StatelessWidget {
  final Social social;
  RequestCount({super.key, Social? social}) : social = social ?? Social.shared;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: social,
      builder: (context, _) {
        final n = social.incoming.length;
        if (n == 0) return const SizedBox.shrink();
        return Container(
          margin: const EdgeInsets.only(right: 10),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(color: scheme.primary, borderRadius: BorderRadius.circular(9)),
          child: Text('$n', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: scheme.onPrimary)),
        );
      },
    );
  }
}

/// The Friends icon for the phone's bottom bar, with the number of friend requests waiting as its badge.
class FriendsNavIcon extends StatelessWidget {
  final Social social;
  FriendsNavIcon({super.key, Social? social}) : social = social ?? Social.shared;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: social,
        builder: (context, _) => Badge(
          isLabelVisible: social.incoming.isNotEmpty,
          label: Text('${social.incoming.length}'),
          child: const Icon(FluentIcons.people_24_regular),
        ),
      );
}

/// Friends as one-tap choices, for a dialog that adds people (a playlist's collaborators, a jam's invitations).
///
/// [exclude] holds the usernames already there. Nothing shows when every friend is. [onPick] receives the username.
class FriendPicks extends StatelessWidget {
  final Set<String> exclude;
  final void Function(String username) onPick;
  final bool enabled;
  final Social social;
  FriendPicks({super.key, required this.exclude, required this.onPick, this.enabled = true, Social? social})
      : social = social ?? Social.shared;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: social,
      builder: (context, _) {
        final choices = [for (final f in social.friends) if (!exclude.contains(f.username)) f];
        if (choices.isEmpty) return const SizedBox.shrink();
        final theme = Theme.of(context);
        return Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Friends', style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 96),
              child: SingleChildScrollView(
                child: Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final f in choices)
                    ActionChip(
                      avatar: Avatar(name: f.username, size: 20),
                      label: Text(f.username),
                      onPressed: enabled ? () => onPick(f.username) : null,
                    ),
                ]),
              ),
            ),
          ]),
        );
      },
    );
  }
}
