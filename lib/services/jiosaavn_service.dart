import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/song.dart';
import '../models/collection.dart';

class PlaylistDetail {
  final Collection collection;
  final List<Song> songs;
  const PlaylistDetail(this.collection, this.songs);
}

class SaavnArtist {
  const SaavnArtist({required this.id, required this.name, required this.imageUrl});
  final String id;
  final String name;
  final String imageUrl;
}

class JiosaavnService {
  /// Primary host; requests are built against it and re-pointed at the
  /// other [servers] if it fails.
  static const _baseUrl = 'https://jiosaavn-api.vorlon-revora.workers.dev';

  /// JioSaavn API servers tried in order. A user's own deployment
  /// (Settings → JioSaavn server) goes first. The public shared server
  /// is often overloaded, which is why songs used to get skipped.
  static const defaultServers = [
    _baseUrl,
    'https://saavn.dev',
  ];

  /// Optional self-hosted server (e.g. a Cloudflare Workers deploy of
  /// github.com/sumitkolhe/jiosaavn-api). Loaded at startup.
  static String customServer = '';

  /// Index into [servers] of the last one that answered — tried first.
  static int _good = 0;

  static List<String> get servers => [
        if (customServer.isNotEmpty) customServer,
        ...defaultServers,
      ];

  static Future<void> loadSettings() async {
    try {
      final p = await SharedPreferences.getInstance();
      customServer = _clean(p.getString('saavn_server') ?? '');
    } catch (_) {}
  }

  static Future<void> setCustomServer(String url) async {
    customServer = _clean(url);
    _good = 0;
    final p = await SharedPreferences.getInstance();
    await p.setString('saavn_server', customServer);
  }

  static String _clean(String url) {
    var u = url.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    if (u.endsWith('/api')) u = u.substring(0, u.length - 4);
    if (u.isNotEmpty && !u.startsWith('http')) u = 'https://$u';
    return u;
  }

  final _client = http.Client();

  /// GET with server failover: tries the last good server first, then
  /// the others. A non-200 or a network error moves to the next one.
  Future<http.Response> _failoverGet(Uri uri, {int seconds = 12}) async {
    final list = servers;
    final order = [
      for (var i = 0; i < list.length; i++) (_good + i) % list.length,
    ];
    http.Response? last;
    Object? lastError;
    for (final i in order) {
      final base = Uri.parse(list[i]);
      final target = uri.replace(
        scheme: base.scheme,
        host: base.host,
        port: base.hasPort ? base.port : null,
        path: '${base.path}${uri.path}',
      );
      try {
        final r = await _client
            .get(target)
            .timeout(Duration(seconds: i == order.first ? seconds : 8));
        if (r.statusCode == 200 && !r.body.contains('"success":false')) {
          _good = i;
          return r;
        }
        last = r;
      } catch (e) {
        lastError = e;
      }
    }
    if (last != null) return last;
    throw Exception('All JioSaavn servers failed: $lastError');
  }

  // ═════════════════════════════════════════════
  // SONG SEARCH
  // ═════════════════════════════════════════════

  Future<List<Song>> search(String query, {int limit = 15}) async {
    try {
      final uri = Uri.parse('$_baseUrl/api/search/songs').replace(
        queryParameters: {
          'query': query,
          'limit': limit.toString(),
          'page': '0',
        },
      );

      final response = await _failoverGet(uri, seconds: 12);

      if (response.statusCode != 200) return [];

      final data = jsonDecode(response.body);
      final results = data['data']?['results'] as List<dynamic>? ?? [];

      final songs = <Song>[];
      for (final item in results) {
        if (item is! Map<String, dynamic>) continue;
        songs.add(_songFromSaavnJson(item));
      }

      return _filterRelevant(songs, query);
    } catch (e) {
      print('JiosaavnService.search error: $e');
      return [];
    }
  }

  Future<String?> fetchStreamUrl(String songId) async {
    try {
      final uri = Uri.parse('$_baseUrl/api/songs/$songId');
      final response = await _failoverGet(uri, seconds: 12);
      if (response.statusCode != 200) return null;

      final data = jsonDecode(response.body);
      final list = data['data'] as List<dynamic>? ?? [];
      if (list.isEmpty) return null;

      final dl = (list.first as Map<String, dynamic>)['downloadUrl']
      as List<dynamic>? ?? [];
      for (final d in dl) {
        final m = d as Map<String, dynamic>;
        if (m['quality'] == '320kbps') return m['url'] as String?;
      }
      return dl.isNotEmpty
          ? (dl.last as Map<String, dynamic>)['url'] as String?
          : null;
    } catch (e) {
      print('JiosaavnService.fetchStreamUrl error: $e');
      return null;
    }
  }

  // ═════════════════════════════════════════════
  // PLAYLISTS — search + detail
  // ═════════════════════════════════════════════

  Future<List<Collection>> searchPlaylists(String query,
      {int limit = 10}) async {
    try {
      final uri = Uri.parse('$_baseUrl/api/search/playlists').replace(
        queryParameters: {
          'query': query,
          'limit': limit.toString(),
          'page': '0',
        },
      );
      final response =
      await _failoverGet(uri, seconds: 12);
      if (response.statusCode != 200) return [];

      final data = jsonDecode(response.body);
      final results = data['data']?['results'] as List<dynamic>? ?? [];

      final playlists = <Collection>[];
      for (final item in results) {
        if (item is! Map<String, dynamic>) continue;
        playlists.add(Collection.fromPlaylistJson(item));
      }
      return playlists;
    } catch (e) {
      print('JiosaavnService.searchPlaylists error: $e');
      return [];
    }
  }

  Future<PlaylistDetail?> getPlaylist(String id) async {
    try {
      final uri =
      Uri.parse('$_baseUrl/api/playlists?id=$id&limit=100');
      final response =
      await _failoverGet(uri, seconds: 15);
      if (response.statusCode != 200) {
        print('JiosaavnService.getPlaylist: status ${response.statusCode}');
        return null;
      }

      final data = jsonDecode(response.body);
      if (data is! Map<String, dynamic>) return null;
      final payload = data['data'];
      if (payload is! Map<String, dynamic>) return null;

      final collection = Collection.fromPlaylistJson(payload);
      final songList = payload['songs'] as List<dynamic>? ?? [];
      final songs = <Song>[];
      for (final item in songList) {
        if (item is! Map<String, dynamic>) continue;
        songs.add(_songFromSaavnJson(item));
      }

      print('🎵 Playlist "${collection.title}": ${songs.length} songs loaded');
      return PlaylistDetail(collection, songs);
    } catch (e) {
      print('JiosaavnService.getPlaylist error: $e');
      return null;
    }
  }

  // ═════════════════════════════════════════════
  // ALBUMS — search + detail
  // ═════════════════════════════════════════════

  Future<List<Collection>> searchAlbums(String query,
      {int limit = 10}) async {
    try {
      final uri = Uri.parse('$_baseUrl/api/search/albums').replace(
        queryParameters: {
          'query': query,
          'limit': limit.toString(),
          'page': '0',
        },
      );
      final response =
      await _failoverGet(uri, seconds: 12);
      if (response.statusCode != 200) return [];

      final data = jsonDecode(response.body);
      final results = data['data']?['results'] as List<dynamic>? ?? [];

      final albums = <Collection>[];
      for (final item in results) {
        if (item is! Map<String, dynamic>) continue;
        albums.add(Collection.fromAlbumJson(item));
      }
      return albums;
    } catch (e) {
      print('JiosaavnService.searchAlbums error: $e');
      return [];
    }
  }

  Future<PlaylistDetail?> getAlbum(String id) async {
    try {
      final uri = Uri.parse('$_baseUrl/api/albums?id=$id&limit=100');
      final response =
      await _failoverGet(uri, seconds: 15);
      if (response.statusCode != 200) {
        print('JiosaavnService.getAlbum: status ${response.statusCode}');
        return null;
      }

      final data = jsonDecode(response.body);
      if (data is! Map<String, dynamic>) return null;
      final payload = data['data'];
      if (payload is! Map<String, dynamic>) return null;

      final collection = Collection.fromAlbumJson(payload);
      final songList = payload['songs'] as List<dynamic>? ?? [];
      final songs = <Song>[];
      for (final item in songList) {
        if (item is! Map<String, dynamic>) continue;
        songs.add(_songFromSaavnJson(item));
      }

      print('🎵 Album "${collection.title}": ${songs.length} songs loaded');
      return PlaylistDetail(collection, songs);
    } catch (e) {
      print('JiosaavnService.getAlbum error: $e');
      return null;
    }
  }

  // ═════════════════════════════════════════════
  // ARTISTS + SUGGESTIONS
  // ═════════════════════════════════════════════

  Future<Map<String, dynamic>?> _getJson(String path,
      [Map<String, String> q = const {}]) async {
    try {
      final uri = Uri.parse('$_baseUrl$path')
          .replace(queryParameters: q.isEmpty ? null : q);
      final response =
          await _failoverGet(uri, seconds: 12);
      if (response.statusCode != 200) return null;
      final data = jsonDecode(response.body);
      return data is Map<String, dynamic> ? data : null;
    } catch (e) {
      print('JiosaavnService $path error: $e');
      return null;
    }
  }

  List<Song> _songsFrom(dynamic list) => [
        if (list is List)
          for (final item in list)
            if (item is Map<String, dynamic>) _songFromSaavnJson(item),
      ];

  Future<List<SaavnArtist>> searchArtists(String query,
      {int limit = 10}) async {
    final data = await _getJson('/api/search/artists',
        {'query': query, 'limit': '$limit', 'page': '0'});
    final results = data?['data']?['results'];
    if (results is! List) return [];
    return [
      for (final r in results)
        if (r is Map<String, dynamic> && r['id'] != null)
          SaavnArtist(
            id: '${r['id']}',
            name: _decodeEntities('${r['name'] ?? r['title'] ?? 'Artist'}'),
            imageUrl: Collection.pickImage(r['image']),
          ),
    ];
  }

  /// An artist's songs, most popular first.
  Future<List<Song>> artistSongs(String artistId,
      {int page = 0, String sortBy = 'popularity'}) async {
    final data = await _getJson('/api/artists/$artistId/songs', {
      'page': '$page',
      'sortBy': sortBy,
      'sortOrder': 'desc',
    });
    final payload = data?['data'];
    return _songsFrom(payload is Map ? payload['songs'] : payload);
  }

  /// JioSaavn's own "similar songs" for autoplay / radio.
  Future<List<Song>> songSuggestions(String songId, {int limit = 15}) async {
    final data =
        await _getJson('/api/songs/$songId/suggestions', {'limit': '$limit'});
    return _songsFrom(data?['data']);
  }

  // ═════════════════════════════════════════════
  // SHARED PARSERS
  // ═════════════════════════════════════════════

  Song _songFromSaavnJson(Map<String, dynamic> map) {
    // ── Thumbnail (prefer 500×500) ──
    String thumb = '';
    final imageList = map['image'] as List<dynamic>? ?? [];
    for (final img in imageList) {
      final m = img as Map<String, dynamic>;
      if (m['quality'] == '500x500') {
        thumb = m['url'] as String? ?? '';
        break;
      }
    }
    if (thumb.isEmpty && imageList.isNotEmpty) {
      thumb =
          (imageList.last as Map<String, dynamic>)['url'] as String? ?? '';
    }

    // ── 320kbps stream URL ──
    String? stream320;
    final downloadUrls = map['downloadUrl'] as List<dynamic>? ?? [];
    for (final dl in downloadUrls) {
      final m = dl as Map<String, dynamic>;
      if (m['quality'] == '320kbps') {
        stream320 = m['url'] as String?;
        break;
      }
    }
    if (stream320 == null && downloadUrls.isNotEmpty) {
      int bestBitrate = 0;
      for (final dl in downloadUrls) {
        final m = dl as Map<String, dynamic>;
        final q = m['quality'] as String? ?? '';
        final br = int.tryParse(q.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
        if (br > bestBitrate) {
          bestBitrate = br;
          stream320 = m['url'] as String?;
        }
      }
    }

    // ── Primary artists ──
    final artists = map['artists'] is Map
        ? (map['artists']['primary'] as List<dynamic>? ?? [])
        : (map['artists'] as List<dynamic>? ?? []);
    final artistNames = artists
        .map((a) => a is Map ? (a['name'] as String? ?? '') : '')
        .where((s) => s.isNotEmpty)
        .join(', ');

    return Song(
      id: map['id'] as String? ?? '',
      title: _decodeEntities(map['name'] as String? ?? 'Unknown'),
      artist: _decodeEntities(artistNames.isNotEmpty
          ? artistNames
          : (map['primaryArtists'] as String? ?? 'Unknown')),
      thumbnail: thumb,
      duration: Duration(seconds: (map['duration'] as num?)?.toInt() ?? 0),
      jiosaavnId: map['id'] as String?,
      jiosaavnStreamUrl: stream320,
    );
  }

  static const _entities = {
    '&quot;': '"',
    '&amp;': '&',
    '&#039;': "'",
    '&apos;': "'",
    '&lt;': '<',
    '&gt;': '>',
    '&nbsp;': ' ',
  };

  String _decodeEntities(String input) {
    var out = input;
    _entities.forEach((entity, char) {
      out = out.replaceAll(entity, char);
    });
    return out;
  }

  // ═════════════════════════════════════════════
  // CLIENT-SIDE FILTERING (song search only)
  // ═════════════════════════════════════════════

  List<Song> _filterRelevant(List<Song> songs, String query) {
    final tokens = _tokens(query);
    if (tokens.isEmpty) return songs;

    final required = tokens.length >= 2 ? 2 : 1;

    return songs.where((s) {
      final text = '${s.title} ${s.artist}'.toLowerCase();
      int matches = 0;
      for (final t in tokens) {
        if (text.contains(t)) matches++;
      }
      return matches >= required;
    }).toList();
  }

  List<String> _tokens(String query) {
    const stopWords = {
      'the', 'and', 'for', 'from', 'with', 'feat', 'ft', 'of', 'a', 'an',
      'song', 'video', 'audio', 'lyrics', 'lyric',
    };
    return query
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((t) => t.length > 2 && !stopWords.contains(t))
        .toList();
  }

  void dispose() {
    _client.close();
  }
}