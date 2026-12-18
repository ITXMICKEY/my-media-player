import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:webview_flutter/webview_flutter.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.mymediaplayer.channel.audio',
    androidNotificationChannelName: 'My Media Player',
    androidNotificationOngoing: true,
  );
  runApp(const MyMediaPlayerApp());
}

class MyMediaPlayerApp extends StatelessWidget {
  const MyMediaPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'My Media Player',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF121212),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF1DB954),
          brightness: Brightness.dark,
          primary: const Color(0xFF1DB954),
          surface: const Color(0xFF1E1E1E),
        ),
        useMaterial3: true,
      ),
      home: const HomeScreen(),
    );
  }
}

class MediaTrack {
  final AssetEntity entity;
  final String id;
  final String title;
  final String folder;
  final int duration;
  final DateTime created;

  MediaTrack({
    required this.entity,
    required this.id,
    required this.title,
    required this.folder,
    required this.duration,
    required this.created,
  });
}

String formatDuration(Duration d) {
  final totalSeconds = d.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final mins = (totalSeconds % 3600) ~/ 60;
  final secs = (totalSeconds % 60).toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:${mins.toString().padLeft(2, '0')}:$secs';
  }
  return '$mins:$secs';
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final AudioPlayer _audioPlayer = AudioPlayer();
  final ValueNotifier<int> _playerUiTick = ValueNotifier<int>(0);
  late final WebViewController _ytController;

  int _selectedTab = 0;
  bool _isLoading = true;
  bool _permissionDenied = false;

  List<MediaTrack> _allSongs = [];
  List<MediaTrack> _allVideos = [];
  List<MediaTrack> _queue = [];
  int _currentIndex = -1;

  Set<String> _favoriteIds = {};
  Map<String, List<String>> _playlists = {};

  String _musicSearch = '';
  String _videoSearch = '';
  String _musicFilter = 'All'; // All, Favorites, Recent
  String? _selectedFolder;

  bool _isShuffle = false;
  bool _isRepeat = false;
  double _speed = 1.0;
  double _volume = 1.0;
  int _sleepMinutes = 0;
  Timer? _sleepTimer;
  StreamSubscription<PlayerState>? _playerStateSub;

  MediaTrack? get _currentTrack =>
      (_currentIndex >= 0 && _currentIndex < _queue.length)
          ? _queue[_currentIndex]
          : null;

  @override
  void initState() {
    super.initState();
    _ytController = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF121212))
      ..loadRequest(Uri.parse('https://m.youtube.com'));

    _playerStateSub = _audioPlayer.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        if (_isRepeat) {
          _audioPlayer.seek(Duration.zero);
          _audioPlayer.play();
        } else {
          _playNext();
        }
      }
      _notifyPlayerUi();
    });

    _initData();
  }

  void _notifyPlayerUi() {
    _playerUiTick.value++;
    if (mounted) setState(() {});
  }

  Future<void> _initData() async {
    await _loadSavedData();
    await _scanDeviceMedia();
  }

  Future<void> _loadSavedData() async {
    final prefs = await SharedPreferences.getInstance();
    final favs = prefs.getStringList('favorites') ?? [];
    final rawPlaylists = prefs.getString('playlists');
    final Map<String, List<String>> loadedPlaylists = {};
    if (rawPlaylists != null) {
      final decoded = jsonDecode(rawPlaylists) as Map<String, dynamic>;
      decoded.forEach((key, value) {
        loadedPlaylists[key] = List<String>.from(value as List);
      });
    }
    if (mounted) {
      setState(() {
        _favoriteIds = favs.toSet();
        _playlists = loadedPlaylists;
      });
    }
  }

  Future<void> _saveFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('favorites', _favoriteIds.toList());
  }

  Future<void> _savePlaylists() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('playlists', jsonEncode(_playlists));
  }

  Future<void> _scanDeviceMedia() async {
    setState(() {
      _isLoading = true;
      _permissionDenied = false;
    });

    final statuses = await [
      Permission.audio,
      Permission.videos,
      Permission.storage,
      Permission.notification,
    ].request();

    final hasNativePermission =
        (statuses[Permission.audio]?.isGranted ?? false) ||
            (statuses[Permission.videos]?.isGranted ?? false) ||
            (statuses[Permission.storage]?.isGranted ?? false);

    if (hasNativePermission) {
      PhotoManager.setIgnorePermissionCheck(true);
    } else {
      final ps = await PhotoManager.requestPermissionExtend();
      if (!ps.isAuth && !ps.hasAccess) {
        if (mounted) {
          setState(() {
            _isLoading = false;
            _permissionDenied = true;
          });
        }
        return;
      }
    }

    final songs = await _fetchAssets(RequestType.audio);
    final videos = await _fetchAssets(RequestType.video);

    if (mounted) {
      setState(() {
        _allSongs = songs;
        _allVideos = videos;
        _isLoading = false;
      });
    }
  }

  Future<List<MediaTrack>> _fetchAssets(RequestType type) async {
    final paths = await PhotoManager.getAssetPathList(
      type: type,
      onlyAll: true,
    );
    if (paths.isEmpty) return [];

    final allAlbum = paths.first;
    final count = await allAlbum.assetCountAsync;
    if (count == 0) return [];

    final entities = await allAlbum.getAssetListRange(start: 0, end: count);
    return entities.map((e) {
      final rawTitle = (e.title ?? 'Unknown').trim();
      final cleanTitle = rawTitle.replaceFirst(RegExp(r'\.[^./\\]+$'), '');
      final pathParts = (e.relativePath ?? 'Device')
          .split('/')
          .where((p) => p.isNotEmpty)
          .toList();
      final folderName = pathParts.isNotEmpty ? pathParts.last : 'Device';
      return MediaTrack(
        entity: e,
        id: e.id,
        title: cleanTitle.isEmpty ? 'Unknown' : cleanTitle,
        folder: folderName,
        duration: e.duration,
        created: e.createDateTime,
      );
    }).toList();
  }

  Future<void> _playFromList(List<MediaTrack> list, int index) async {
    if (list.isEmpty || index < 0 || index >= list.length) return;
    _queue = List<MediaTrack>.from(list);
    _currentIndex = index;
    await _loadAndPlayCurrent();
  }

  Future<void> _loadAndPlayCurrent() async {
    final track = _currentTrack;
    if (track == null) return;

    final File? file = await track.entity.file;
    if (file == null || !await file.exists()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open this audio file.')),
        );
      }
      return;
    }

    try {
      await _audioPlayer.setAudioSource(
        AudioSource.uri(
          Uri.file(file.path),
          tag: MediaItem(
            id: track.id,
            title: track.title,
            artist: track.folder,
            duration: Duration(seconds: track.duration),
          ),
        ),
      );
      await _audioPlayer.setSpeed(_speed);
      await _audioPlayer.setVolume(_volume);
      _notifyPlayerUi();
      await _audioPlayer.play();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Playback error: $e')),
        );
      }
    }
  }

  Future<void> _playNext() async {
    if (_queue.isEmpty) return;
    if (_isShuffle && _queue.length > 1) {
      final rand = Random();
      int nextIdx;
      do {
        nextIdx = rand.nextInt(_queue.length);
      } while (nextIdx == _currentIndex);
      _currentIndex = nextIdx;
    } else {
      _currentIndex = (_currentIndex + 1) % _queue.length;
    }
    await _loadAndPlayCurrent();
  }

  Future<void> _playPrevious() async {
    if (_queue.isEmpty) return;
    if (_audioPlayer.position.inSeconds > 3) {
      await _audioPlayer.seek(Duration.zero);
      return;
    }
    _currentIndex = (_currentIndex - 1 + _queue.length) % _queue.length;
    await _loadAndPlayCurrent();
  }

  void _toggleFavorite(String id) {
    setState(() {
      if (_favoriteIds.contains(id)) {
        _favoriteIds.remove(id);
      } else {
        _favoriteIds.add(id);
      }
    });
    _saveFavorites();
    _notifyPlayerUi();
  }

  void _setSleepTimer(int minutes) {
    _sleepTimer?.cancel();
    _sleepMinutes = minutes;
    if (minutes > 0) {
      _sleepTimer = Timer(Duration(minutes: minutes), () {
        _audioPlayer.pause();
        _sleepMinutes = 0;
        _notifyPlayerUi();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Sleep timer finished. Paused!')),
          );
        }
      });
    }
    _notifyPlayerUi();
  }

  void _showAddToPlaylistDialog(MediaTrack track) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      builder: (ctx) {
        final names = _playlists.keys.toList();
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.add_circle, color: Color(0xFF1DB954)),
                title: const Text('Create New Playlist'),
                onTap: () {
                  Navigator.pop(ctx);
                  _showCreatePlaylistDialog(initialTrackId: track.id);
                },
              ),
              const Divider(height: 1),
              if (names.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Text('No custom playlists yet.'),
                )
              else
                ...names.map((name) {
                  final exists = _playlists[name]!.contains(track.id);
                  return ListTile(
                    leading: Icon(
                      exists ? Icons.check_circle : Icons.queue_music,
                      color: exists ? const Color(0xFF1DB954) : Colors.white70,
                    ),
                    title: Text(name),
                    subtitle: Text('${_playlists[name]!.length} songs'),
                    onTap: () {
                      setState(() {
                        if (exists) {
                          _playlists[name]!.remove(track.id);
                        } else {
                          _playlists[name]!.add(track.id);
                        }
                      });
                      _savePlaylists();
                      Navigator.pop(ctx);
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            exists
                                ? 'Removed from "$name"'
                                : 'Added to "$name"',
                          ),
                        ),
                      );
                    },
                  );
                }),
            ],
          ),
        );
      },
    );
  }

  void _showCreatePlaylistDialog({String? initialTrackId}) {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E1E),
        title: const Text('New Playlist'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Playlist name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isEmpty) return;
              setState(() {
                _playlists.putIfAbsent(name, () => []);
                if (initialTrackId != null &&
                    !_playlists[name]!.contains(initialTrackId)) {
                  _playlists[name]!.add(initialTrackId);
                }
              });
              _savePlaylists();
              Navigator.pop(ctx);
            },
            child: const Text('Create'),
          ),
        ],
      ),
    );
  }

  void _openNowPlayingSheet() {
    if (_currentTrack == null) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF141414),
      builder: (ctx) {
        return ListenableBuilder(
          listenable: _playerUiTick,
          builder: (_, __) {
            final track = _currentTrack;
            if (track == null) return const SizedBox.shrink();
            final isFav = _favoriteIds.contains(track.id);

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 42,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: 170,
                      height: 170,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF1DB954), Color(0xFF123B22)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: const Icon(
                        Icons.music_note_rounded,
                        size: 86,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              Text(
                                track.folder,
                                style: const TextStyle(color: Colors.white60),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          icon: Icon(
                            isFav ? Icons.favorite : Icons.favorite_border,
                            color: isFav ? Colors.redAccent : Colors.white70,
                          ),
                          onPressed: () => _toggleFavorite(track.id),
                        ),
                        IconButton(
                          icon: const Icon(Icons.playlist_add),
                          onPressed: () => _showAddToPlaylistDialog(track),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    StreamBuilder<Duration>(
                      stream: _audioPlayer.positionStream,
                      builder: (_, posSnap) {
                        final pos = posSnap.data ?? Duration.zero;
                        final dur = _audioPlayer.duration ??
                            Duration(seconds: track.duration);
                        final maxMs = dur.inMilliseconds > 0
                            ? dur.inMilliseconds.toDouble()
                            : 1.0;
                        final valMs =
                            pos.inMilliseconds.toDouble().clamp(0.0, maxMs);
                        return Column(
                          children: [
                            Slider(
                              value: valMs,
                              max: maxMs,
                              activeColor: const Color(0xFF1DB954),
                              onChanged: (v) {
                                _audioPlayer
                                    .seek(Duration(milliseconds: v.toInt()));
                              },
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(formatDuration(pos),
                                    style: const TextStyle(
                                        fontSize: 12, color: Colors.white70)),
                                Text(formatDuration(dur),
                                    style: const TextStyle(
                                        fontSize: 12, color: Colors.white70)),
                              ],
                            ),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        IconButton(
                          icon: Icon(
                            Icons.shuffle,
                            color: _isShuffle
                                ? const Color(0xFF1DB954)
                                : Colors.white70,
                          ),
                          onPressed: () {
                            _isShuffle = !_isShuffle;
                            _notifyPlayerUi();
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.skip_previous, size: 32),
                          onPressed: _playPrevious,
                        ),
                        IconButton(
                          icon: const Icon(Icons.replay_10, size: 28),
                          onPressed: () {
                            final next = _audioPlayer.position -
                                const Duration(seconds: 10);
                            _audioPlayer.seek(
                                next < Duration.zero ? Duration.zero : next);
                          },
                        ),
                        StreamBuilder<PlayerState>(
                          stream: _audioPlayer.playerStateStream,
                          builder: (_, snap) {
                            final playing = snap.data?.playing ?? false;
                            return CircleAvatar(
                              radius: 30,
                              backgroundColor: const Color(0xFF1DB954),
                              child: IconButton(
                                icon: Icon(
                                  playing ? Icons.pause : Icons.play_arrow,
                                  color: Colors.black,
                                  size: 34,
                                ),
                                onPressed: () {
                                  if (playing) {
                                    _audioPlayer.pause();
                                  } else {
                                    _audioPlayer.play();
                                  }
                                },
                              ),
                            );
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.forward_10, size: 28),
                          onPressed: () {
                            final dur = _audioPlayer.duration ?? Duration.zero;
                            final next = _audioPlayer.position +
                                const Duration(seconds: 10);
                            _audioPlayer.seek(next > dur ? dur : next);
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.skip_next, size: 32),
                          onPressed: _playNext,
                        ),
                        IconButton(
                          icon: Icon(
                            Icons.repeat_one,
                            color: _isRepeat
                                ? const Color(0xFF1DB954)
                                : Colors.white70,
                          ),
                          onPressed: () {
                            _isRepeat = !_isRepeat;
                            _notifyPlayerUi();
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        const Icon(Icons.volume_up,
                            size: 20, color: Colors.white70),
                        Expanded(
                          child: Slider(
                            value: _volume,
                            min: 0,
                            max: 1,
                            activeColor: const Color(0xFF1DB954),
                            onChanged: (v) {
                              _volume = v;
                              _audioPlayer.setVolume(v);
                              _notifyPlayerUi();
                            },
                          ),
                        ),
                        DropdownButton<double>(
                          value: _speed,
                          dropdownColor: const Color(0xFF262626),
                          underline: const SizedBox.shrink(),
                          items: const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
                              .map((s) => DropdownMenuItem(
                                  value: s, child: Text('${s}x')))
                              .toList(),
                          onChanged: (val) {
                            if (val == null) return;
                            _speed = val;
                            _audioPlayer.setSpeed(val);
                            _notifyPlayerUi();
                          },
                        ),
                        const SizedBox(width: 8),
                        DropdownButton<int>(
                          value: _sleepMinutes,
                          dropdownColor: const Color(0xFF262626),
                          underline: const SizedBox.shrink(),
                          items: const [
                            DropdownMenuItem(value: 0, child: Text('⏱ Off')),
                            DropdownMenuItem(value: 15, child: Text('15m')),
                            DropdownMenuItem(value: 30, child: Text('30m')),
                            DropdownMenuItem(value: 60, child: Text('60m')),
                          ],
                          onChanged: (val) {
                            if (val != null) _setSleepTimer(val);
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  List<MediaTrack> _getFilteredSongs() {
    List<MediaTrack> list = List<MediaTrack>.from(_allSongs);
    if (_selectedFolder != null) {
      list = list.where((t) => t.folder == _selectedFolder).toList();
    } else if (_musicFilter == 'Favorites') {
      list = list.where((t) => _favoriteIds.contains(t.id)).toList();
    } else if (_musicFilter == 'Recent') {
      list.sort((a, b) => b.created.compareTo(a.created));
    }
    if (_musicSearch.isNotEmpty) {
      final q = _musicSearch.toLowerCase();
      list = list
          .where((t) =>
              t.title.toLowerCase().contains(q) ||
              t.folder.toLowerCase().contains(q))
          .toList();
    }
    return list;
  }

  Widget _buildPermissionView() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.folder_open, size: 64, color: Color(0xFF1DB954)),
            const SizedBox(height: 16),
            const Text(
              'Allow Media Access',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'Grant permission so the app can automatically load all downloaded songs and videos from your phone.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _scanDeviceMedia,
              child: const Text('Grant Permission'),
            ),
            TextButton(
              onPressed: openAppSettings,
              child: const Text('Open Android Settings'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMusicTab() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_permissionDenied) return _buildPermissionView();

    final songs = _getFilteredSongs();
    final folders = _allSongs.map((e) => e.folder).toSet().toList()..sort();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          child: TextField(
            onChanged: (v) => setState(() => _musicSearch = v),
            decoration: InputDecoration(
              hintText: 'Search ${_allSongs.length} songs...',
              prefixIcon: const Icon(Icons.search),
              filled: true,
              fillColor: const Color(0xFF222222),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.symmetric(vertical: 0),
            ),
          ),
        ),
        SizedBox(
          height: 44,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              for (final chip in ['All', 'Favorites', 'Recent'])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(chip),
                    selected: _selectedFolder == null && _musicFilter == chip,
                    onSelected: (_) => setState(() {
                      _selectedFolder = null;
                      _musicFilter = chip;
                    }),
                  ),
                ),
              for (final folder in folders)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text('📁 $folder'),
                    selected: _selectedFolder == folder,
                    onSelected: (_) => setState(() {
                      _selectedFolder = folder;
                    }),
                  ),
                ),
            ],
          ),
        ),
        if (songs.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                Text('${songs.length} tracks',
                    style: const TextStyle(color: Colors.white60)),
                const Spacer(),
                TextButton.icon(
                  onPressed: () {
                    _isShuffle = true;
                    final idx = Random().nextInt(songs.length);
                    _playFromList(songs, idx);
                  },
                  icon: const Icon(Icons.shuffle, size: 18),
                  label: const Text('Shuffle All'),
                ),
              ],
            ),
          ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _scanDeviceMedia,
            child: songs.isEmpty
                ? ListView(
                    children: const [
                      SizedBox(height: 120),
                      Center(
                        child: Text(
                          'No songs found.\nPull down to rescan your phone.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white60),
                        ),
                      ),
                    ],
                  )
                : ListView.builder(
                    itemCount: songs.length,
                    itemBuilder: (_, idx) {
                      final song = songs[idx];
                      final isCurrent = _currentTrack?.id == song.id;
                      final isFav = _favoriteIds.contains(song.id);
                      return ListTile(
                        leading: CircleAvatar(
                          backgroundColor: isCurrent
                              ? const Color(0xFF1DB954)
                              : const Color(0xFF2A2A2A),
                          child: Icon(
                            isCurrent ? Icons.equalizer : Icons.music_note,
                            color: isCurrent ? Colors.black : Colors.white,
                          ),
                        ),
                        title: Text(
                          song.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isCurrent
                                ? const Color(0xFF1DB954)
                                : Colors.white,
                            fontWeight:
                                isCurrent ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                        subtitle: Text(
                          '${song.folder} • ${formatDuration(Duration(seconds: song.duration))}',
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white60),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: Icon(
                                isFav ? Icons.favorite : Icons.favorite_border,
                                color:
                                    isFav ? Colors.redAccent : Colors.white54,
                                size: 20,
                              ),
                              onPressed: () => _toggleFavorite(song.id),
                            ),
                            IconButton(
                              icon: const Icon(Icons.playlist_add, size: 22),
                              onPressed: () => _showAddToPlaylistDialog(song),
                            ),
                          ],
                        ),
                        onTap: () => _playFromList(songs, idx),
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildVideosTab() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_permissionDenied) return _buildPermissionView();

    final videos = _allVideos.where((v) {
      if (_videoSearch.isEmpty) return true;
      final q = _videoSearch.toLowerCase();
      return v.title.toLowerCase().contains(q) ||
          v.folder.toLowerCase().contains(q);
    }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          child: TextField(
            onChanged: (v) => setState(() => _videoSearch = v),
            decoration: InputDecoration(
              hintText: 'Search ${_allVideos.length} videos...',
              prefixIcon: const Icon(Icons.search),
              filled: true,
              fillColor: const Color(0xFF222222),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.symmetric(vertical: 0),
            ),
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _scanDeviceMedia,
            child: videos.isEmpty
                ? ListView(
                    children: const [
                      SizedBox(height: 120),
                      Center(
                        child: Text(
                          'No videos found.\nPull down to rescan your phone.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white60),
                        ),
                      ),
                    ],
                  )
                : ListView.builder(
                    itemCount: videos.length,
                    itemBuilder: (_, idx) {
                      final vid = videos[idx];
                      return ListTile(
                        leading: _VideoThumb(entity: vid.entity),
                        title: Text(
                          vid.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${vid.folder} • ${formatDuration(Duration(seconds: vid.duration))}',
                          style: const TextStyle(
                              fontSize: 12, color: Colors.white60),
                        ),
                        trailing: const Icon(Icons.play_circle_fill,
                            color: Color(0xFF1DB954)),
                        onTap: () async {
                          await _audioPlayer.pause();
                          final file = await vid.entity.file;
                          if (file == null || !mounted) return;
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => LocalVideoPlayerScreen(
                                file: file,
                                title: vid.title,
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildPlaylistsTab() {
    final favTracks =
        _allSongs.where((s) => _favoriteIds.contains(s.id)).toList();
    final playlistNames = _playlists.keys.toList();

    return Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _showCreatePlaylistDialog(),
        backgroundColor: const Color(0xFF1DB954),
        foregroundColor: Colors.black,
        icon: const Icon(Icons.add),
        label: const Text('New Playlist'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Card(
            color: const Color(0xFF1E1E1E),
            child: ListTile(
              leading: const CircleAvatar(
                backgroundColor: Colors.redAccent,
                child: Icon(Icons.favorite, color: Colors.white),
              ),
              title: const Text('Favorites',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              subtitle: Text('${favTracks.length} songs'),
              trailing: const Icon(Icons.play_arrow),
              onTap: () {
                if (favTracks.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                        content: Text('Tap the heart icon on any song first!')),
                  );
                } else {
                  _playFromList(favTracks, 0);
                  _openNowPlayingSheet();
                }
              },
            ),
          ),
          const SizedBox(height: 8),
          if (playlistNames.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 40),
              child: Center(
                child: Text(
                  'Create custom playlists using the button below\nor tap the playlist icon next to any song.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white60),
                ),
              ),
            )
          else
            ...playlistNames.map((name) {
              final ids = _playlists[name]!.toSet();
              final tracks =
                  _allSongs.where((s) => ids.contains(s.id)).toList();
              return Card(
                color: const Color(0xFF1E1E1E),
                child: ListTile(
                  leading: const CircleAvatar(
                    backgroundColor: Color(0xFF1DB954),
                    child: Icon(Icons.queue_music, color: Colors.black),
                  ),
                  title: Text(name,
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                  subtitle: Text('${tracks.length} songs'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.play_arrow),
                        onPressed: () {
                          if (tracks.isEmpty) return;
                          _playFromList(tracks, 0);
                          _openNowPlayingSheet();
                        },
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline,
                            color: Colors.white54),
                        onPressed: () {
                          setState(() => _playlists.remove(name));
                          _savePlaylists();
                        },
                      ),
                    ],
                  ),
                  onTap: () {
                    if (tracks.isNotEmpty) {
                      _playFromList(tracks, 0);
                      _openNowPlayingSheet();
                    }
                  },
                ),
              );
            }),
        ],
      ),
    );
  }

  Widget _buildYouTubeTab() {
    return Column(
      children: [
        Container(
          color: const Color(0xFF1B1B1B),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            children: [
              IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () async {
                  if (await _ytController.canGoBack()) {
                    await _ytController.goBack();
                  }
                },
              ),
              IconButton(
                icon: const Icon(Icons.arrow_forward),
                onPressed: () async {
                  if (await _ytController.canGoForward()) {
                    await _ytController.goForward();
                  }
                },
              ),
              IconButton(
                icon: const Icon(Icons.home),
                onPressed: () =>
                    _ytController.loadRequest(Uri.parse('https://m.youtube.com')),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.refresh),
                onPressed: () => _ytController.reload(),
              ),
            ],
          ),
        ),
        Expanded(child: WebViewWidget(controller: _ytController)),
      ],
    );
  }

  Widget _buildMiniPlayer() {
    final track = _currentTrack;
    if (track == null || _selectedTab == 3) return const SizedBox.shrink();

    return GestureDetector(
      onTap: _openNowPlayingSheet,
      child: Container(
        margin: const EdgeInsets.fromLTRB(8, 0, 8, 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFF242424),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(
          children: [
            const Icon(Icons.music_note, color: Color(0xFF1DB954)),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  Text(
                    track.folder,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, color: Colors.white60),
                  ),
                ],
              ),
            ),
            StreamBuilder<PlayerState>(
              stream: _audioPlayer.playerStateStream,
              builder: (_, snap) {
                final playing = snap.data?.playing ?? false;
                return IconButton(
                  icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                  onPressed: () {
                    if (playing) {
                      _audioPlayer.pause();
                    } else {
                      _audioPlayer.play();
                    }
                  },
                );
              },
            ),
            IconButton(
              icon: const Icon(Icons.skip_next),
              onPressed: _playNext,
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    _playerStateSub?.cancel();
    _playerUiTick.dispose();
    _audioPlayer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final titles = ['My Music', 'My Videos', 'Playlists', 'YouTube'];

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF181818),
        title: Text(
          titles[_selectedTab],
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          if (_selectedTab == 0 || _selectedTab == 1)
            IconButton(
              tooltip: 'Rescan Phone',
              icon: const Icon(Icons.refresh),
              onPressed: _scanDeviceMedia,
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: IndexedStack(
              index: _selectedTab,
              children: [
                _buildMusicTab(),
                _buildVideosTab(),
                _buildPlaylistsTab(),
                _buildYouTubeTab(),
              ],
            ),
          ),
          _buildMiniPlayer(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF181818),
        selectedIndex: _selectedTab,
        onDestinationSelected: (idx) {
          if (idx == 3) _audioPlayer.pause();
          setState(() => _selectedTab = idx);
        },
        destinations: const [
          NavigationDestination(
              icon: Icon(Icons.music_note_outlined),
              selectedIcon: Icon(Icons.music_note),
              label: 'Music'),
          NavigationDestination(
              icon: Icon(Icons.video_library_outlined),
              selectedIcon: Icon(Icons.video_library),
              label: 'Videos'),
          NavigationDestination(
              icon: Icon(Icons.queue_music_outlined),
              selectedIcon: Icon(Icons.queue_music),
              label: 'Playlists'),
          NavigationDestination(
              icon: Icon(Icons.play_circle_outline),
              selectedIcon: Icon(Icons.play_circle),
              label: 'YouTube'),
        ],
      ),
    );
  }
}

class _VideoThumb extends StatefulWidget {
  final AssetEntity entity;
  const _VideoThumb({required this.entity});

  @override
  State<_VideoThumb> createState() => _VideoThumbState();
}

class _VideoThumbState extends State<_VideoThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _loadThumb();
  }

  Future<void> _loadThumb() async {
    final data =
        await widget.entity.thumbnailDataWithSize(const ThumbnailSize(120, 80));
    if (mounted && data != null) {
      setState(() => _bytes = data);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: 72,
        height: 48,
        color: const Color(0xFF2A2A2A),
        child: _bytes != null
            ? Image.memory(_bytes!, fit: BoxFit.cover)
            : const Icon(Icons.movie, color: Colors.white54),
      ),
    );
  }
}

class LocalVideoPlayerScreen extends StatefulWidget {
  final File file;
  final String title;

  const LocalVideoPlayerScreen({
    super.key,
    required this.file,
    required this.title,
  });

  @override
  State<LocalVideoPlayerScreen> createState() => _LocalVideoPlayerScreenState();
}

class _LocalVideoPlayerScreenState extends State<LocalVideoPlayerScreen> {
  late VideoPlayerController _controller;
  bool _initialized = false;
  bool _isLandscape = false;
  bool _showControls = true;
  double _speed = 1.0;

  @override
  void initState() {
    super.initState();
    _controller = VideoPlayerController.file(widget.file)
      ..initialize().then((_) {
        if (!mounted) return;
        setState(() => _initialized = true);
        _controller.play();
      });
    _controller.addListener(() {
      if (mounted) setState(() {});
    });
  }

  void _toggleOrientation() {
    setState(() => _isLandscape = !_isLandscape);
    if (_isLandscape) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    }
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pos = _controller.value.position;
    final dur = _controller.value.duration;
    final maxMs = dur.inMilliseconds > 0 ? dur.inMilliseconds.toDouble() : 1.0;
    final valMs = pos.inMilliseconds.toDouble().clamp(0.0, maxMs);

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: _isLandscape
          ? null
          : AppBar(
              backgroundColor: Colors.black,
              title: Text(widget.title, overflow: TextOverflow.ellipsis),
            ),
      body: GestureDetector(
        onTap: () => setState(() => _showControls = !_showControls),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Center(
              child: _initialized
                  ? AspectRatio(
                      aspectRatio: _controller.value.aspectRatio > 0
                          ? _controller.value.aspectRatio
                          : 16 / 9,
                      child: VideoPlayer(_controller),
                    )
                  : const CircularProgressIndicator(),
            ),
            if (_showControls && _initialized)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  color: const Color(0xBB000000),
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Slider(
                        value: valMs,
                        max: maxMs,
                        activeColor: const Color(0xFF1DB954),
                        onChanged: (v) {
                          _controller.seekTo(Duration(milliseconds: v.toInt()));
                        },
                      ),
                      Row(
                        children: [
                          Text(
                            '${formatDuration(pos)} / ${formatDuration(dur)}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          const Spacer(),
                          IconButton(
                            icon: const Icon(Icons.replay_10),
                            onPressed: () {
                              final next = pos - const Duration(seconds: 10);
                              _controller.seekTo(
                                  next < Duration.zero ? Duration.zero : next);
                            },
                          ),
                          IconButton(
                            icon: Icon(_controller.value.isPlaying
                                ? Icons.pause
                                : Icons.play_arrow),
                            onPressed: () {
                              _controller.value.isPlaying
                                  ? _controller.pause()
                                  : _controller.play();
                            },
                          ),
                          IconButton(
                            icon: const Icon(Icons.forward_10),
                            onPressed: () {
                              final next = pos + const Duration(seconds: 10);
                              _controller.seekTo(next > dur ? dur : next);
                            },
                          ),
                          DropdownButton<double>(
                            value: _speed,
                            dropdownColor: const Color(0xFF222222),
                            underline: const SizedBox.shrink(),
                            items: const [0.5, 1.0, 1.25, 1.5, 2.0]
                                .map((s) => DropdownMenuItem(
                                    value: s, child: Text('${s}x')))
                                .toList(),
                            onChanged: (v) {
                              if (v == null) return;
                              setState(() => _speed = v);
                              _controller.setPlaybackSpeed(v);
                            },
                          ),
                          IconButton(
                            icon: Icon(_isLandscape
                                ? Icons.fullscreen_exit
                                : Icons.fullscreen),
                            onPressed: _toggleOrientation,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
