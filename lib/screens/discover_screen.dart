import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../main.dart';
import '../models/song.dart';
import '../services/free_sources/free_sources.dart';
import '../services/home_service.dart';
import '../services/jiosaavn_service.dart';
import '../services/youtube_service.dart';
import '../theme/spotify_theme.dart';
import 'liked_songs_screen.dart';
import 'player_screen.dart';

// Tinder-style action colours, kept fixed so the gestures read the same
// on every theme.
const _nopeColor = Color(0xFFFF4D6D);
const _likeColor = Color(0xFF1ED760);
const _playColor = Color(0xFF3DB7FF);
const _undoColor = Color(0xFFFFC14D);

/// Discover: a Tinder-style deck of songs. Each top card plays its best
/// part; swipe right to like, left to skip, up to play it fully.
class DiscoverScreen extends StatefulWidget {
  const DiscoverScreen({super.key, this.active = true});

  /// False while another tab is showing — previews stop.
  final bool active;

  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

enum _Swipe { nope, like, play }

class _Mode {
  const _Mode(this.id, this.label);
  final String id;
  final String label;
}

class _Card {
  _Card(this.song, this.reason);
  final Song song;
  final String reason;
}

class _DiscoverScreenState extends State<DiscoverScreen>
    with TickerProviderStateMixin {
  static const _modes = [
    _Mode('foryou', 'For you'),
    _Mode('trending', 'Trending'),
    _Mode('new', 'New'),
    _Mode('Hindi', 'Hindi'),
    _Mode('Kannada', 'Kannada'),
    _Mode('Tamil', 'Tamil'),
    _Mode('Telugu', 'Telugu'),
    _Mode('English', 'English'),
    _Mode('indie', 'Indie (free)'),
  ];

  final _home = HomeService();
  final _yt = YoutubeService();
  final _saavn = JiosaavnService();

  String _mode = 'foryou';
  final List<_Card> _deck = [];
  final List<(_Card, _Swipe)> _history = [];
  final Set<String> _seen = {};
  bool _loading = true;
  bool _loadingMore = false;
  bool _previews = true;
  int _likedThisSession = 0;
  String? _playingId;
  int _loadToken = 0;

  // Drag state for the top card.
  Offset _drag = Offset.zero;
  late final AnimationController _fly = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 260));
  Animation<Offset>? _flyAnim;
  _Swipe? _flying;

  @override
  void initState() {
    super.initState();
    _fly.addListener(() {
      final a = _flyAnim;
      if (a != null) setState(() => _drag = a.value);
    });
    _init();
  }

  @override
  void didUpdateWidget(covariant DiscoverScreen old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) {
      if (widget.active) {
        // Don't cut off music you're already listening to; previews
        // start with your first swipe instead.
        final busy = audioHandler.playbackState.value.playing &&
            audioHandler.currentSong?.id != _playingId;
        if (!busy) _previewTop();
      } else if (_playingId != null &&
          audioHandler.currentSong?.id == _playingId) {
        audioHandler.pause();
      }
    }
  }

  @override
  void dispose() {
    _fly.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      final p = await SharedPreferences.getInstance();
      _seen.addAll(p.getStringList('discover_seen') ?? const []);
      _previews = p.getBool('discover_previews') ?? true;
    } catch (_) {}
    await _reload();
  }

  Future<void> _saveSeen() async {
    try {
      final p = await SharedPreferences.getInstance();
      final list = _seen.toList();
      await p.setStringList('discover_seen',
          list.length > 3000 ? list.sublist(list.length - 3000) : list);
    } catch (_) {}
  }

  // ── Feeds ──

  Future<List<_Card>> _fetch(String mode) async {
    Future<List<Song>> safe(Future<List<Song>> f) =>
        f.timeout(const Duration(seconds: 20)).catchError((_) => <Song>[]);
    List<_Card> tag(List<Song> l, String why) =>
        [for (final s in l) _Card(s, why)];

    switch (mode) {
      case 'trending':
        final r = await Future.wait([
          safe(_home.getTrendingNow()),
          safe(_home.getBiggestHits()),
          safe(_home.getTopCharts()),
        ]);
        return [
          ...tag(r[0], 'Trending now'),
          ...tag(r[1], 'Biggest hits'),
          ...tag(r[2], 'Top charts'),
        ];
      case 'new':
        final r = await Future.wait([
          safe(_home.getYtmShelf('new music this week', limit: 25)),
          safe(_saavn.search('new songs ${DateTime.now().year}', limit: 25)),
        ]);
        return [...tag(r[0], 'New this week'), ...tag(r[1], 'New on JioSaavn')];
      case 'indie':
        await FreeSources.instance.load();
        final out = <_Card>[];
        for (final s in FreeSources.instance.active) {
          final l = await safe(s.trending(limit: 30));
          out.addAll(tag(l, 'Trending on ${s.name}'));
        }
        return out;
      case 'foryou':
        // Radio seeded by what you like and play, mixed with what's hot.
        final seeds = <Song>[
          ...storage.getLikedSongs().take(8),
          ...storage.getPlayedHistory().take(8),
        ].where((s) => s.id.length == 11).toList()
          ..shuffle();
        final picks = seeds.take(3).toList();
        final radios = await Future.wait(
            [for (final s in picks) safe(_yt.getYtmRadio(s.id))]);
        final saavnSeeds = [
          ...storage.getLikedSongs(),
          ...storage.getPlayedHistory(),
        ].where((s) => s.isFromJiosaavn).take(2).toList();
        final similar = await Future.wait([
          for (final s in saavnSeeds) safe(_saavn.songSuggestions(s.jiosaavnId!)),
        ]);
        final out = <_Card>[
          for (var i = 0; i < picks.length; i++)
            ...tag(radios[i].skip(1).toList(), 'Because you like ${picks[i].title}'),
          for (var i = 0; i < saavnSeeds.length; i++)
            ...tag(similar[i], 'Similar to ${saavnSeeds[i].title}'),
        ];
        if (out.length < 15) {
          out.addAll(tag(await safe(_home.getTrendingNow()), 'Trending now'));
        }
        out.shuffle();
        return out;
      default: // a language
        final r = await Future.wait([
          safe(_saavn.search('trending $mode songs', limit: 30)),
          safe(_saavn.search('latest $mode hits', limit: 30)),
        ]);
        return [
          ...tag(r[0], 'Trending in $mode'),
          ...tag(r[1], 'Latest $mode hits'),
        ]..shuffle();
    }
  }

  bool _fresh(Song s) =>
      s.id.isNotEmpty &&
      !_seen.contains(s.id) &&
      !storage.isLiked(s.id) &&
      !_deck.any((c) => c.song.id == s.id);

  Future<void> _reload() async {
    final token = ++_loadToken;
    setState(() {
      _loading = true;
      _deck.clear();
      _drag = Offset.zero;
    });
    final cards = await _fetch(_mode);
    if (!mounted || token != _loadToken) return;
    setState(() {
      for (final c in cards) {
        if (_fresh(c.song)) _deck.add(c);
      }
      _loading = false;
    });
    _previewTop();
  }

  Future<void> _topUp() async {
    if (_loadingMore || _deck.length > 6) return;
    _loadingMore = true;
    final token = _loadToken;
    try {
      final cards = await _fetch(_mode);
      if (!mounted || token != _loadToken) return;
      setState(() {
        for (final c in cards) {
          if (_fresh(c.song)) _deck.add(c);
        }
      });
    } finally {
      _loadingMore = false;
    }
  }

  // ── Preview playback ──

  Future<void> _previewTop() async {
    if (!_previews || !widget.active || _deck.isEmpty) return;
    final song = _deck.first.song;
    if (_playingId == song.id) return;
    _playingId = song.id;
    await audioHandler.setQueue([song]);
    // Jump to roughly the chorus once the length is known.
    try {
      final d = await audioHandler.durationStream
          .firstWhere((d) => d != null && d.inSeconds > 0)
          .timeout(const Duration(seconds: 12));
      if (_playingId != song.id || d == null) return;
      if (d.inSeconds > 75) {
        final target = Duration(seconds: math.min(70, (d.inSeconds * 0.32).round()));
        for (var i = 0; i < 10; i++) {
          if (_playingId != song.id) return;
          if (await audioHandler.seekSafe(target)) break;
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }
    } catch (_) {}
  }

  Future<void> _togglePreviews() async {
    setState(() => _previews = !_previews);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool('discover_previews', _previews);
    } catch (_) {}
    if (_previews) {
      _playingId = null;
      _previewTop();
    } else if (audioHandler.currentSong?.id == _playingId) {
      audioHandler.pause();
    }
  }

  // ── Swipes ──

  void _commit(_Swipe s) {
    if (_deck.isEmpty) return;
    final card = _deck.removeAt(0);
    _history.add((card, s));
    if (_history.length > 30) _history.removeAt(0);
    _seen.add(card.song.id);
    unawaited(_saveSeen());
    switch (s) {
      case _Swipe.like:
        _likedThisSession++;
        storage.setLiked(card.song, true);
        HapticFeedback.mediumImpact();
      case _Swipe.nope:
        HapticFeedback.selectionClick();
      case _Swipe.play:
        HapticFeedback.heavyImpact();
        _playingId = null;
        // Full play with a radio built from this song, then open player.
        audioHandler.startRadio(card.song);
        Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => const PlayerScreen()));
    }
    setState(() {
      _drag = Offset.zero;
      _flying = null;
    });
    if (s != _Swipe.play) _previewTop();
    if (_deck.length <= 6) _topUp();
  }

  Future<void> _swipe(_Swipe s) async {
    if (_deck.isEmpty || _fly.isAnimating) return;
    final size = MediaQuery.sizeOf(context);
    final end = switch (s) {
      _Swipe.like => Offset(size.width * 1.5, _drag.dy + 40),
      _Swipe.nope => Offset(-size.width * 1.5, _drag.dy + 40),
      _Swipe.play => Offset(_drag.dx, -size.height * 1.2),
    };
    _flying = s;
    _flyAnim = Tween(begin: _drag, end: end)
        .animate(CurvedAnimation(parent: _fly, curve: Curves.easeIn));
    await _fly.forward(from: 0);
    _commit(s);
  }

  Future<void> _springBack() async {
    _flyAnim = Tween(begin: _drag, end: Offset.zero)
        .animate(CurvedAnimation(parent: _fly, curve: Curves.elasticOut));
    _fly.duration = const Duration(milliseconds: 500);
    await _fly.forward(from: 0);
    _fly.duration = const Duration(milliseconds: 260);
  }

  void _onPanEnd(DragEndDetails d, Size card) {
    final v = d.velocity.pixelsPerSecond;
    if (_drag.dx > card.width * 0.28 || v.dx > 900) {
      _swipe(_Swipe.like);
    } else if (_drag.dx < -card.width * 0.28 || v.dx < -900) {
      _swipe(_Swipe.nope);
    } else if (_drag.dy < -card.height * 0.22 || v.dy < -1100) {
      _swipe(_Swipe.play);
    } else {
      _springBack();
    }
  }

  void _undo() {
    if (_history.isEmpty || _fly.isAnimating) return;
    final (card, how) = _history.removeLast();
    if (how == _Swipe.like) {
      storage.setLiked(card.song, false);
      _likedThisSession = math.max(0, _likedThisSession - 1);
    }
    _seen.remove(card.song.id);
    HapticFeedback.lightImpact();
    setState(() => _deck.insert(0, card));
    _playingId = null;
    _previewTop();
  }

  // ── UI ──

  @override
  Widget build(BuildContext context) {
    final top = _deck.isNotEmpty ? _deck.first.song : null;
    return Scaffold(
      backgroundColor: SpotifyColors.background,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Spotify-style blurred backdrop from the current card.
          if (top != null && top.thumbnail.isNotEmpty)
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 500),
              child: SizedBox.expand(
                key: ValueKey(top.id),
                child: ImageFiltered(
                  imageFilter: ImageFilter.blur(sigmaX: 60, sigmaY: 60),
                  child: CachedNetworkImage(
                    imageUrl: top.thumbnail,
                    fit: BoxFit.cover,
                    errorWidget: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  SpotifyColors.background.withValues(alpha: 0.55),
                  SpotifyColors.background.withValues(alpha: 0.85),
                  SpotifyColors.background,
                ],
              ),
            ),
          ),
          SafeArea(
            bottom: false,
            child: Column(
              children: [
                _header(),
                _modeChips(),
                Expanded(child: _deckArea()),
                _actions(),
                // Room for the mini player + nav bar.
                const SizedBox(height: 150),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Text('Discover',
                style: TextStyle(
                    color: SpotifyColors.textPrimary,
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5)),
          ),
          if (_likedThisSession > 0)
            TextButton.icon(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const LikedSongsScreen())),
              icon: const Icon(Icons.favorite_rounded,
                  color: _likeColor, size: 18),
              label: Text('$_likedThisSession',
                  style: TextStyle(
                      color: SpotifyColors.textPrimary,
                      fontWeight: FontWeight.w700)),
            ),
          IconButton(
            tooltip: _previews ? 'Mute previews' : 'Play previews',
            onPressed: _togglePreviews,
            icon: Icon(
                _previews ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                color: SpotifyColors.textPrimary),
          ),
        ],
      ),
    );
  }

  Widget _modeChips() {
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        children: [
          for (final m in _modes)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                label: Text(m.label),
                selected: _mode == m.id,
                showCheckmark: false,
                selectedColor: SpotifyColors.green,
                backgroundColor: SpotifyColors.surfaceLight.withValues(alpha: 0.8),
                side: BorderSide.none,
                labelStyle: TextStyle(
                  color: _mode == m.id
                      ? SpotifyColors.onAccent
                      : SpotifyColors.textPrimary,
                  fontWeight: FontWeight.w600,
                ),
                onSelected: (_) {
                  if (_mode == m.id) return;
                  setState(() => _mode = m.id);
                  _playingId = null;
                  _reload();
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _deckArea() {
    if (_loading) {
      return Center(
          child: CircularProgressIndicator(color: SpotifyColors.green));
    }
    if (_deck.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.style_rounded,
                  size: 56, color: SpotifyColors.textTertiary),
              const SizedBox(height: 12),
              Text('You\'ve seen everything here',
                  style: TextStyle(
                      color: SpotifyColors.textPrimary,
                      fontSize: 17,
                      fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              Text('Try another mix above, or load a fresh batch.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: SpotifyColors.textSecondary)),
              const SizedBox(height: 16),
              FilledButton(onPressed: _reload, child: const Text('Load more')),
            ],
          ),
        ),
      );
    }
    return LayoutBuilder(builder: (context, box) {
      final cardSize = Size(box.maxWidth - 32, box.maxHeight - 12);
      final visible = _deck.take(3).toList();
      return Stack(
        alignment: Alignment.center,
        children: [
          for (var i = visible.length - 1; i >= 0; i--)
            _positioned(visible[i], i, cardSize),
        ],
      );
    });
  }

  Widget _positioned(_Card card, int depth, Size size) {
    final progress =
        (_drag.distance / (size.width * 0.6)).clamp(0.0, 1.0);
    if (depth > 0) {
      // Cards underneath grow into place as the top card moves away.
      final scale = 1 - 0.05 * depth + 0.05 * progress * (depth == 1 ? 1 : 0);
      final dy = 14.0 * depth - 14 * progress * (depth == 1 ? 1 : 0);
      return Transform.translate(
        offset: Offset(0, dy),
        child: Transform.scale(
          scale: scale,
          child: SizedBox.fromSize(
              size: size, child: _SongCard(card: card, isTop: false)),
        ),
      );
    }
    final angle = (_drag.dx / size.width) * 0.35;
    return GestureDetector(
      onPanUpdate: (d) {
        if (_fly.isAnimating) return;
        setState(() => _drag += d.delta);
      },
      onPanEnd: (d) => _onPanEnd(d, size),
      onDoubleTap: () => _swipe(_Swipe.like),
      child: Transform.translate(
        offset: _drag,
        child: Transform.rotate(
          angle: angle,
          child: SizedBox.fromSize(
            size: size,
            child: Stack(
              fit: StackFit.expand,
              children: [
                _SongCard(
                  card: card,
                  isTop: true,
                  playing: _previews && _playingId == card.song.id,
                ),
                _stamps(size),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _stamps(Size size) {
    final like = _flying == _Swipe.like
        ? 1.0
        : (_drag.dx / (size.width * 0.28)).clamp(0.0, 1.0);
    final nope = _flying == _Swipe.nope
        ? 1.0
        : (-_drag.dx / (size.width * 0.28)).clamp(0.0, 1.0);
    final play = _flying == _Swipe.play
        ? 1.0
        : (-_drag.dy / (size.height * 0.22)).clamp(0.0, 1.0) *
            (1 - math.max(like, nope));
    return IgnorePointer(
      child: Stack(
        children: [
          Positioned(
            top: 36,
            left: 24,
            child: _Stamp('LIKE', _likeColor, like, -0.3),
          ),
          Positioned(
            top: 36,
            right: 24,
            child: _Stamp('NOPE', _nopeColor, nope, 0.3),
          ),
          Positioned(
            bottom: 140,
            left: 0,
            right: 0,
            child: Center(child: _Stamp('PLAY', _playColor, play, 0)),
          ),
        ],
      ),
    );
  }

  Widget _actions() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 14, 24, 0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          _RoundAction(
            icon: Icons.replay_rounded,
            color: _undoColor,
            size: 48,
            tooltip: 'Undo',
            onTap: _history.isEmpty ? null : _undo,
          ),
          _RoundAction(
            icon: Icons.close_rounded,
            color: _nopeColor,
            size: 64,
            tooltip: 'Skip',
            onTap: _deck.isEmpty ? null : () => _swipe(_Swipe.nope),
          ),
          _RoundAction(
            icon: Icons.play_arrow_rounded,
            color: _playColor,
            size: 48,
            tooltip: 'Play full song',
            onTap: _deck.isEmpty ? null : () => _swipe(_Swipe.play),
          ),
          _RoundAction(
            icon: Icons.favorite_rounded,
            color: _likeColor,
            size: 64,
            tooltip: 'Like',
            onTap: _deck.isEmpty ? null : () => _swipe(_Swipe.like),
          ),
        ],
      ),
    );
  }
}

// ═════════════════════════════════════════════
// Pieces
// ═════════════════════════════════════════════

class _SongCard extends StatelessWidget {
  const _SongCard({required this.card, required this.isTop, this.playing = false});

  final _Card card;
  final bool isTop;
  final bool playing;

  String get _source {
    final s = card.song;
    if (s.isFromJiosaavn) return 'JioSaavn';
    final f = FreeSources.instance.sourceOf(s);
    return f?.name ?? 'YouTube Music';
  }

  @override
  Widget build(BuildContext context) {
    final s = card.song;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isTop ? 0.45 : 0.25),
            blurRadius: isTop ? 28 : 12,
            offset: const Offset(0, 14),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(26),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: SpotifyColors.surfaceLight),
            if (s.thumbnail.isNotEmpty)
              CachedNetworkImage(
                imageUrl: s.thumbnail,
                fit: BoxFit.cover,
                fadeInDuration: const Duration(milliseconds: 200),
                errorWidget: (_, __, ___) => Icon(Icons.music_note_rounded,
                    size: 80, color: SpotifyColors.textTertiary),
              ),
            // Readability gradient, Tinder-card style.
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x33000000),
                    Color(0x00000000),
                    Color(0x00000000),
                    Color(0xCC000000),
                    Color(0xF2000000),
                  ],
                  stops: [0, 0.18, 0.5, 0.82, 1],
                ),
              ),
            ),
            if (isTop)
              Positioned(
                top: 12,
                left: 14,
                right: 14,
                child: _PreviewBar(songId: s.id, active: playing),
              ),
            Positioned(
              left: 20,
              right: 20,
              bottom: 22,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      _Pill(text: _source, icon: Icons.graphic_eq_rounded),
                      if (playing) ...[
                        const SizedBox(width: 8),
                        const _Pill(text: 'Preview', icon: Icons.volume_up_rounded),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(s.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 28,
                          height: 1.1,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.5)),
                  const SizedBox(height: 4),
                  Text(s.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 17,
                          fontWeight: FontWeight.w500)),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      const Icon(Icons.auto_awesome_rounded,
                          size: 14, color: Colors.white60),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(card.reason,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white60, fontSize: 13)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Thin segmented bar at the top of the card (like Tinder's photo bar),
/// filled by the preview's playback position.
class _PreviewBar extends StatelessWidget {
  const _PreviewBar({required this.songId, required this.active});
  final String songId;
  final bool active;

  @override
  Widget build(BuildContext context) {
    if (!active) {
      return Container(
        height: 4,
        decoration: BoxDecoration(
          color: Colors.white24,
          borderRadius: BorderRadius.circular(2),
        ),
      );
    }
    return StreamBuilder<Duration>(
      stream: audioHandler.positionStream,
      builder: (context, pos) => StreamBuilder<Duration?>(
        stream: audioHandler.durationStream,
        builder: (context, dur) {
          final t = dur.data?.inMilliseconds ?? 0;
          final v = t <= 0
              ? 0.0
              : ((pos.data?.inMilliseconds ?? 0) / t).clamp(0.0, 1.0);
          return ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: v,
              minHeight: 4,
              color: Colors.white,
              backgroundColor: Colors.white24,
            ),
          );
        },
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.text, required this.icon});
  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          color: Colors.white.withValues(alpha: 0.16),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: Colors.white),
              const SizedBox(width: 5),
              Text(text,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700)),
            ],
          ),
        ),
      ),
    );
  }
}

class _Stamp extends StatelessWidget {
  const _Stamp(this.text, this.color, this.opacity, this.angle);
  final String text;
  final Color color;
  final double opacity;
  final double angle;

  @override
  Widget build(BuildContext context) {
    if (opacity <= 0.01) return const SizedBox.shrink();
    return Opacity(
      opacity: opacity,
      child: Transform.rotate(
        angle: angle,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: BoxDecoration(
            border: Border.all(color: color, width: 4),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text(text,
              style: TextStyle(
                  color: color,
                  fontSize: 38,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 2)),
        ),
      ),
    );
  }
}

class _RoundAction extends StatefulWidget {
  const _RoundAction({
    required this.icon,
    required this.color,
    required this.size,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final double size;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  State<_RoundAction> createState() => _RoundActionState();
}

class _RoundActionState extends State<_RoundAction> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return Tooltip(
      message: widget.tooltip,
      child: GestureDetector(
        onTapDown: enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: () => setState(() => _down = false),
        onTapUp: (_) => setState(() => _down = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _down ? 0.88 : 1,
          duration: const Duration(milliseconds: 110),
          child: AnimatedOpacity(
            opacity: enabled ? 1 : 0.35,
            duration: const Duration(milliseconds: 150),
            child: Container(
              width: widget.size,
              height: widget.size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: SpotifyColors.surface.withValues(alpha: 0.9),
                border: Border.all(
                    color: widget.color.withValues(alpha: 0.55), width: 1.5),
                boxShadow: [
                  BoxShadow(
                    color: widget.color.withValues(alpha: 0.22),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Icon(widget.icon,
                  color: widget.color, size: widget.size * 0.5),
            ),
          ),
        ),
      ),
    );
  }
}
