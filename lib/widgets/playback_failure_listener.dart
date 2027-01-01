import 'dart:async';

import 'package:flutter/material.dart';

import '../audio/zen_audio_handler.dart';
import '../main.dart';

/// App-wide messenger so playback messages show on any screen.
final GlobalKey<ScaffoldMessengerState> appMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

/// Tells the user when a song couldn't be played on any source, instead
/// of silently jumping to the next one, and offers a retry.
class PlaybackFailureListener extends StatefulWidget {
  const PlaybackFailureListener({super.key, required this.child});
  final Widget child;

  @override
  State<PlaybackFailureListener> createState() =>
      _PlaybackFailureListenerState();
}

class _PlaybackFailureListenerState extends State<PlaybackFailureListener> {
  StreamSubscription<PlaybackFailure>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = audioHandler.playbackErrorStream.listen(_show);
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _show(PlaybackFailure f) {
    final m = appMessengerKey.currentState;
    if (m == null) return;
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(
      duration: const Duration(seconds: 5),
      content: Text(
        f.halted
            ? 'Couldn\'t play "${f.title}" on any source'
            : 'Couldn\'t play "${f.title}" — playing the next song',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      action: SnackBarAction(
        label: 'Retry',
        onPressed: audioHandler.retryFailedSong,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
