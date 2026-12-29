// Settings › Account: your picture, and whether friends see what you are playing (19 Dec 2026).
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/avatar_image.dart';
import '../core/social.dart';
import 'friends.dart';
import 'layout.dart';

/// Your picture with Choose Photo and Remove Photo, and the switch that lets friends see what you play.
///
/// A chosen photo is cut to its middle square and shrunk here (squarePng) before it is sent: a phone's photo is megabytes
/// and the server takes 150 KB, and it keeps only the pixels. Until a photo is chosen friends see your initial on the
/// colour your name gives you, as before.
class ProfileSettings extends StatefulWidget {
  final Social social;
  final String name, userId;

  /// Gives the chosen file's bytes, or null for none chosen; the system's file chooser unless a test gives another.
  final Future<Uint8List?> Function()? pick;
  ProfileSettings({super.key, Social? social, required this.name, required this.userId, this.pick}) : social = social ?? Social.shared;

  @override
  State<ProfileSettings> createState() => _ProfileSettingsState();
}

class _ProfileSettingsState extends State<ProfileSettings> {
  bool _working = false;
  String? _problem;

  Future<Uint8List?> _choose() async {
    if (widget.pick != null) return widget.pick!();
    final picked = await FilePicker.pickFiles(type: FileType.image);
    return picked.isEmpty ? null : await picked.first.readAsBytes();
  }

  Future<void> _setPhoto() async {
    if (_working) return;
    final bytes = await _choose();
    if (bytes == null || !mounted) return;
    setState(() {
      _working = true;
      _problem = null;
    });
    String? problem;
    try {
      problem = await widget.social.setPicture(await squarePng(bytes));
    } catch (_) {
      problem = 'That file could not be read as a picture.';
    }
    if (mounted) {
      setState(() {
        _working = false;
        _problem = problem;
      });
    }
  }

  Future<void> _removePhoto() async {
    if (_working) return;
    setState(() {
      _working = true;
      _problem = null;
    });
    final problem = await widget.social.removePicture();
    if (mounted) {
      setState(() {
        _working = false;
        _problem = problem;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    return ListenableBuilder(
      listenable: widget.social,
      builder: (context, _) {
        final profile = widget.social.profile;
        final has = profile?.avatarVersion != null;
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const SizedBox(height: 16),
          Row(children: [
            Avatar(name: widget.name, size: 56, userId: widget.userId, version: profile?.avatarVersion),
            const SizedBox(width: 16),
            Expanded(
              child: Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                OutlinedButton(
                  onPressed: _working || profile == null ? null : _setPhoto,
                  child: Text(_working ? 'Saving…' : opens('Choose Photo…')),
                ),
                if (has) TextButton(onPressed: _working ? null : _removePhoto, child: const Text('Remove Photo')),
              ]),
            ),
          ]),
          if (_problem != null) ...[
            const SizedBox(height: 8),
            Text(_problem!, style: TextStyle(color: theme.colorScheme.error)),
          ],
          const SizedBox(height: 4),
          Text('Friends see it beside your name.',
              style: theme.textTheme.bodySmall?.copyWith(color: muted)),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: profile?.shareActivity ?? true,
            onChanged: profile == null
                ? null
                : (v) async {
                    final problem = await widget.social.setShareActivity(v);
                    if (problem != null && context.mounted) {
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(problem)));
                    }
                  },
            title: const Text('Let friends see what I\'m listening to'),
            subtitle: const Text('They see the song you are playing, and the last one you played. Off hides you from their list, and jams play nothing because you know it.'),
          ),
        ]);
      },
    );
  }
}
