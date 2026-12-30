import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'caption_preference.dart';
import 'file_access.dart';
import 'library_screen.dart';
import 'progress_store.dart';
import 'streamer_client.dart';

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({super.key});

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> with WidgetsBindingObserver {
  static const _videoBookmarkKey = 'lastVideoBookmark';
  static const _folderBookmarkKey = 'lastFolderBookmark';
  static const _videoNameKey = 'lastVideoName';
  static const _captionOffKey = 'captionOff';
  static const _captionLanguageKey = 'captionLanguage';
  static const _captionTitleKey = 'captionTitle';
  static const _saveInterval = Duration(seconds: 5);

  final FileAccess _files = FileAccess();
  final StreamerClient _streamer = StreamerClient();

  Player? _player;
  VideoController? _videoController;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<bool>? _playingSub;
  Timer? _saveTimer;
  int _lastPositionMs = 0;
  int _playbackBaseMs = 0;
  final Stopwatch _playbackClock = Stopwatch();

  OpenedVideo? _opened;
  String? _status;
  bool _busy = false;
  bool _hasVideo = false;
  StreamSubscription<OpenedVideo>? _incomingSub;
  String? _handledIncomingBookmark;
  OpenedVideo? _queuedIncoming;
  StreamerServer? _networkServer;
  StreamerVideo? _networkVideo;
  LibraryCache? _libraryCache;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _incomingSub = _files.incomingVideos().listen((video) {
      unawaited(_openIncoming(video));
    });
    unawaited(_start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    unawaited(_saveProgress());
    unawaited(_errorSub?.cancel());
    unawaited(_positionSub?.cancel());
    unawaited(_playingSub?.cancel());
    unawaited(_incomingSub?.cancel());
    unawaited(_player?.dispose());
    unawaited(_files.setKeepAwake(false));
    unawaited(_files.release());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_saveProgress());
    }
  }

  Future<void> _start() async {
    try {
      final incoming = await _files.takeIncomingVideo();
      if (incoming != null) {
        await _openIncoming(incoming);
        return;
      }
    } on PlatformException catch (error) {
      setState(() {
        _status = error.message ?? 'Unable to open that file.';
      });
    } on MissingPluginException {
      // Tests and non-iOS hosts skip native open-with handling.
    }
    await _restoreLastVideo();
  }

  Future<void> _openIncoming(OpenedVideo video) async {
    if (_handledIncomingBookmark == video.bookmark) {
      return;
    }
    if (_busy) {
      _queuedIncoming = video;
      return;
    }
    _handledIncomingBookmark = video.bookmark;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await _saveProgress();
      var opened = video;
      if (!opened.canWriteProgress) {
        opened = await _ensureFolderAccess(opened) ?? opened;
      }
      await _remember(opened);
      await _openVideo(opened, resumePaused: true);
    } on PlatformException catch (error) {
      _showMessage(error.message ?? 'Unable to open that file.');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
      final queued = _queuedIncoming;
      _queuedIncoming = null;
      if (queued != null) {
        unawaited(_openIncoming(queued));
      }
    }
  }

  Future<void> _restoreLastVideo() async {
    setState(() {
      _busy = true;
      _status = 'Looking for the last video…';
    });
    try {
      final incoming = await _files.takeIncomingVideo();
      if (incoming != null) {
        if (mounted) {
          setState(() {
            _busy = false;
          });
        }
        await _openIncoming(incoming);
        return;
      }
      final prefs = await SharedPreferences.getInstance();
      final bookmark = prefs.getString(_videoBookmarkKey);
      if (bookmark == null || bookmark.isEmpty) {
        setState(() {
          _status = null;
        });
        return;
      }
      final restored = await _files.restore(
        videoBookmark: bookmark,
        folderBookmark: prefs.getString(_folderBookmarkKey),
      );
      if (restored == null) {
        setState(() {
          _status = 'The last video is not available.';
        });
        return;
      }
      await _openVideo(restored, resumePaused: true);
    } on PlatformException catch (error) {
      setState(() {
        _status = error.message ?? 'The last video is not available.';
      });
    } on MissingPluginException {
      setState(() {
        _status = null;
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _openNetworkLibrary() async {
    if (!mounted) {
      return;
    }
    await _saveProgress();
    _syncLibraryCacheProgress();
    if (!mounted) {
      return;
    }
    final choice = await Navigator.of(context).push<LibraryChoice>(
      MaterialPageRoute<LibraryChoice>(
        builder: (context) => LibraryScreen(
          cache: _libraryCache,
          onCacheChanged: (cache) => _libraryCache = cache,
        ),
      ),
    );
    if (choice == null || !mounted) {
      return;
    }
    await _openNetworkVideo(choice);
  }

  Future<void> _openNetworkVideo(LibraryChoice choice) async {
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await _saveProgress();
      final player = _ensurePlayer();
      _opened = null;
      _networkServer = choice.server;
      _networkVideo = choice.video;
      await _files.setKeepAwake(true);
      _lastPositionMs = 0;
      await player.open(Media(choice.video.url), play: false);
      await _waitUntilReady(player);
      var startMs = choice.startOver ? 0 : choice.video.progressMs;
      if (!choice.startOver) {
        try {
          final state = await _streamer.getState(choice.server, choice.video.id);
          startMs = state['progressMs'] as int? ?? startMs;
        } catch (_) {}
      }
      if (startMs > 0) {
        await player.seek(Duration(milliseconds: startMs));
        _lastPositionMs = startMs;
      }
      if (choice.startOver && choice.video.progressMs > 0) {
        await _streamer.saveState(
          choice.server,
          choice.video.id,
          progressMs: 0,
        );
      }
      await _applyNetworkTracks(player, choice.video);
      _resetPlaybackClock(startMs);
      await player.play();
      _startSaveTimer();
      if (mounted) {
        setState(() {
          _hasVideo = true;
        });
      }
    } catch (error) {
      _networkServer = null;
      _networkVideo = null;
      _showMessage('Unable to play that network video: $error');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<void> _applyNetworkTracks(Player player, StreamerVideo video) async {
    await _waitForSubtitleTracks(player);
    if (video.speechLanguage != null && video.speechLanguage!.trim().isNotEmpty) {
      final language = video.speechLanguage!.trim().toLowerCase();
      for (final track in player.state.tracks.audio.where(_isSelectableTrack)) {
        if ((track.language ?? '').trim().toLowerCase() == language) {
          await player.setAudioTrack(track);
          break;
        }
      }
    }
    if (video.captionOff) {
      await player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }
    if ((video.captionLanguage == null || video.captionLanguage!.trim().isEmpty) &&
        (video.captionTitle == null || video.captionTitle!.trim().isEmpty)) {
      await _applySavedCaptions(player);
      return;
    }
    final preference = CaptionPreference(
      off: false,
      language: video.captionLanguage,
      title: video.captionTitle,
    );
    final tracks = player.state.tracks.subtitle
        .where(_isSelectableTrack)
        .map(
          (track) => CaptionTrackChoice(
            id: track.id,
            language: track.language,
            title: track.title,
          ),
        )
        .toList();
    final match = matchCaptionTrack(preference, tracks);
    if (match == null) {
      return;
    }
    final selected = player.state.tracks.subtitle.firstWhere(
      (track) => track.id == match.id,
    );
    await player.setSubtitleTrack(selected);
  }

  Future<void> _pickAndOpen() async {
    if (_busy) {
      return;
    }
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await _saveProgress();
      final picked = await _files.pickVideo();
      if (picked == null) {
        return;
      }
      var video = picked;
      if (!video.canWriteProgress) {
        video = await _ensureFolderAccess(video) ?? video;
      }
      await _remember(video);
      await _openVideo(video, resumePaused: true);
    } on PlatformException catch (error) {
      _showMessage(error.message ?? 'Unable to open that file.');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  Future<OpenedVideo?> _ensureFolderAccess(OpenedVideo video) async {
    if (!mounted) {
      return video;
    }
    final allow = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Save progress on this drive'),
          content: const Text(
            'iPad needs access to the folder that contains this video so playback position can be stored next to the file.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Choose folder'),
            ),
          ],
        );
      },
    );
    if (allow != true) {
      return video;
    }
    final folder = await _files.pickFolder(directoryPath: video.directoryPath);
    if (folder == null) {
      return video;
    }
    return OpenedVideo(
      path: video.path,
      name: video.name,
      directoryPath: video.directoryPath,
      bookmark: video.bookmark,
      canWriteProgress: folder.canWriteProgress,
      folderBookmark: folder.bookmark,
    );
  }

  Future<void> _remember(OpenedVideo video) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_videoBookmarkKey, video.bookmark);
    await prefs.setString(_videoNameKey, video.name);
    if (video.folderBookmark != null && video.folderBookmark!.isNotEmpty) {
      await prefs.setString(_folderBookmarkKey, video.folderBookmark!);
    }
  }

  Future<void> _openVideo(OpenedVideo video, {required bool resumePaused}) async {
    final player = _ensurePlayer();
    _opened = video;
    _networkServer = null;
    _networkVideo = null;
    _lastPositionMs = 0;
    await _files.setKeepAwake(true);

    var playablePath = video.path;
    try {
      await player.open(Media(playablePath), play: false);
      await _waitUntilReady(player);
    } catch (_) {
      playablePath = await _files.copyToCache();
      await player.open(Media(playablePath), play: false);
      await _waitUntilReady(player);
    }
    if (player.state.duration == Duration.zero) {
      playablePath = await _files.copyToCache();
      await player.open(Media(playablePath), play: false);
      await _waitUntilReady(player);
    }
    final savedMs = parseProgressMs(await _files.readProgress());
    if (savedMs != null && savedMs > 0) {
      await player.seek(Duration(milliseconds: savedMs));
    }
    await _applySavedCaptions(player);
    _resetPlaybackClock(savedMs ?? 0, start: !resumePaused);
    if (resumePaused) {
      await player.pause();
    }
    _startSaveTimer();
    if (mounted) {
      setState(() {
        _hasVideo = true;
        _status = video.canWriteProgress
            ? null
            : 'Playback position cannot be saved next to this file yet.';
      });
    }
  }

  Player _ensurePlayer() {
    final existing = _player;
    if (existing != null) {
      return existing;
    }
    final player = Player();
    _player = player;
    _videoController = VideoController(player);
    _errorSub = player.stream.error.listen((message) {
      if (message.trim().isEmpty) {
        return;
      }
      _showMessage(message);
    });
    _positionSub = player.stream.position.listen((position) {
      final positionMs = position.inMilliseconds;
      if (positionMs > 0) {
        _lastPositionMs = positionMs;
        _resetPlaybackClock(positionMs, start: player.state.playing);
      }
    });
    _playingSub = player.stream.playing.listen((playing) {
      if (playing) {
        if (!_playbackClock.isRunning) {
          _playbackClock.start();
        }
      } else {
        _pausePlaybackClock();
      }
    });
    return player;
  }

  void _resetPlaybackClock(int positionMs, {bool start = true}) {
    _playbackBaseMs = positionMs < 0 ? 0 : positionMs;
    _playbackClock
      ..reset()
      ..stop();
    if (start) {
      _playbackClock.start();
    }
  }

  void _pausePlaybackClock() {
    if (!_playbackClock.isRunning) {
      return;
    }
    _playbackBaseMs += _playbackClock.elapsedMilliseconds;
    _playbackClock
      ..stop()
      ..reset();
  }

  int _clockPositionMs() {
    return _playbackBaseMs +
        (_playbackClock.isRunning ? _playbackClock.elapsedMilliseconds : 0);
  }

  int _currentPositionMs(Player player) {
    final liveMs = player.state.position.inMilliseconds;
    if (liveMs > 0) {
      return liveMs;
    }
    if (_lastPositionMs > 0) {
      return _lastPositionMs;
    }
    return _clockPositionMs();
  }

  Future<int> _resolvePositionMs(Player player) async {
    var positionMs = _currentPositionMs(player);
    final platform = player.platform;
    if (positionMs <= 0 && platform is NativePlayer) {
      try {
        final raw = await platform.getProperty('time-pos');
        final seconds = double.tryParse(raw.replaceAll(',', '.'));
        if (seconds != null && seconds > 0) {
          positionMs = (seconds * 1000).round();
        }
      } catch (_) {}
    }
    final clockMs = _clockPositionMs();
    if (clockMs > positionMs) {
      positionMs = clockMs;
    }
    if (positionMs > 0) {
      _lastPositionMs = positionMs;
    }
    return positionMs;
  }

  Future<void> _waitUntilReady(Player player) async {
    if (player.state.duration > Duration.zero) {
      return;
    }
    await player.stream.duration
        .firstWhere((duration) => duration > Duration.zero)
        .timeout(const Duration(seconds: 45), onTimeout: () => player.state.duration);
  }

  void _startSaveTimer() {
    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(_saveInterval, (_) {
      unawaited(_saveProgress());
    });
  }

  void _syncLibraryCacheProgress() {
    final cache = _libraryCache;
    final video = _networkVideo;
    final player = _player;
    if (cache == null || video == null || player == null) {
      return;
    }
    final positionMs = _currentPositionMs(player);
    if (positionMs <= 0) {
      return;
    }
    _libraryCache = cache.copyWithVideoProgress(video.id, positionMs);
  }

  Future<void> _saveProgress() async {
    final player = _player;
    if (player == null) {
      return;
    }
    final networkServer = _networkServer;
    final networkVideo = _networkVideo;
    if (_opened == null && (networkServer == null || networkVideo == null)) {
      return;
    }
    final positionMs = await _resolvePositionMs(player);
    if (positionMs <= 0) {
      return;
    }
    if (networkServer != null && networkVideo != null) {
      try {
        await _streamer.saveState(
          networkServer,
          networkVideo.id,
          progressMs: positionMs,
        );
      } catch (_) {
        // The streamer or USB drive may be gone; keep playing if possible.
      }
      return;
    }
    try {
      await _files.writeProgress(encodeProgressMs(positionMs));
    } on PlatformException {
      // USB unplugged or folder access missing; keep playing if possible.
    }
  }

  Future<void> _showTrackPicker() async {
    final player = _player;
    if (player == null || !mounted) {
      return;
    }
    final tracks = player.state.tracks;
    final audioTracks = tracks.audio.where(_isSelectableTrack).toList();
    final subtitleTracks = tracks.subtitle.where(_isSelectableTrack).toList();

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        return SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            children: [
              Text('Audio', style: Theme.of(context).textTheme.titleMedium),
              if (audioTracks.isEmpty)
                const ListTile(title: Text('No alternative audio tracks')),
              for (final track in audioTracks)
                ListTile(
                  title: Text(_trackLabel(track.title, track.language, track.id)),
                  trailing: player.state.track.audio.id == track.id
                      ? const Icon(Icons.check)
                      : null,
                  onTap: () async {
                    await player.setAudioTrack(track);
                    await _saveSpeechChoice(track);
                    if (context.mounted) {
                      Navigator.pop(context);
                    }
                  },
                ),
              const SizedBox(height: 12),
              Text('Captions', style: Theme.of(context).textTheme.titleMedium),
              ListTile(
                title: const Text('Off'),
                trailing: player.state.track.subtitle.id == 'no'
                    ? const Icon(Icons.check)
                    : null,
                onTap: () async {
                  await player.setSubtitleTrack(SubtitleTrack.no());
                  await _saveCaptionChoice(SubtitleTrack.no());
                  if (context.mounted) {
                    Navigator.pop(context);
                  }
                },
              ),
              if (subtitleTracks.isEmpty)
                const ListTile(title: Text('No captions in this file')),
              for (final track in subtitleTracks)
                ListTile(
                  title: Text(_trackLabel(track.title, track.language, track.id)),
                  trailing: player.state.track.subtitle.id == track.id
                      ? const Icon(Icons.check)
                      : null,
                  onTap: () async {
                    await player.setSubtitleTrack(track);
                    await _saveCaptionChoice(track);
                    if (context.mounted) {
                      Navigator.pop(context);
                    }
                  },
                ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _saveCaptionChoice(SubtitleTrack track) async {
    final prefs = await SharedPreferences.getInstance();
    if (track.id == 'no') {
      await prefs.setBool(_captionOffKey, true);
    } else {
      await prefs.setBool(_captionOffKey, false);
      await prefs.setString(_captionLanguageKey, track.language ?? '');
      await prefs.setString(_captionTitleKey, track.title ?? '');
    }
    final networkServer = _networkServer;
    final networkVideo = _networkVideo;
    if (networkServer == null || networkVideo == null) {
      return;
    }
    try {
      await _streamer.saveState(
        networkServer,
        networkVideo.id,
        captionOff: track.id == 'no',
        captionLanguage: track.id == 'no' ? '' : (track.language ?? ''),
        captionTitle: track.id == 'no' ? '' : (track.title ?? ''),
      );
    } catch (_) {}
  }

  Future<void> _saveSpeechChoice(AudioTrack track) async {
    final networkServer = _networkServer;
    final networkVideo = _networkVideo;
    if (networkServer == null || networkVideo == null) {
      return;
    }
    try {
      await _streamer.saveState(
        networkServer,
        networkVideo.id,
        speechLanguage: track.language ?? '',
      );
    } catch (_) {}
  }

  Future<void> _applySavedCaptions(Player player) async {
    final prefs = await SharedPreferences.getInstance();
    final preference = CaptionPreference(
      off: prefs.getBool(_captionOffKey) ?? false,
      language: prefs.getString(_captionLanguageKey),
      title: prefs.getString(_captionTitleKey),
    );
    if (preference.isEmpty) {
      return;
    }

    await _waitForSubtitleTracks(player);
    if (preference.off) {
      await player.setSubtitleTrack(SubtitleTrack.no());
      return;
    }

    final tracks = player.state.tracks.subtitle
        .where(_isSelectableTrack)
        .map(
          (track) => CaptionTrackChoice(
            id: track.id,
            language: track.language,
            title: track.title,
          ),
        )
        .toList();
    final match = matchCaptionTrack(preference, tracks);
    if (match == null) {
      return;
    }
    final selected = player.state.tracks.subtitle.firstWhere(
      (track) => track.id == match.id,
    );
    await player.setSubtitleTrack(selected);
  }

  Future<void> _waitForSubtitleTracks(Player player) async {
    bool hasSelectable(Tracks tracks) =>
        tracks.subtitle.any(_isSelectableTrack);
    if (hasSelectable(player.state.tracks)) {
      return;
    }
    try {
      await player.stream.tracks
          .firstWhere(hasSelectable)
          .timeout(const Duration(seconds: 3));
    } on TimeoutException {
      // Some files have no captions; keep the current selection.
    }
  }

  bool _isSelectableTrack(dynamic track) {
    final id = track.id as String;
    return id != 'auto' && id != 'no';
  }

  String _trackLabel(String? title, String? language, String id) {
    final parts = <String>[
      if (title != null && title.trim().isNotEmpty) title.trim(),
      if (language != null && language.trim().isNotEmpty) language.trim(),
    ];
    if (parts.isEmpty) {
      return 'Track $id';
    }
    return parts.join(' · ');
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  MaterialVideoControlsThemeData _controlsTheme(BuildContext context) {
    final safePadding = MediaQuery.paddingOf(context);
    const seekBarContainerHeight = 56.0;
    return MaterialVideoControlsThemeData(
      padding: safePadding,
      seekOnDoubleTap: true,
      seekOnDoubleTapEnabledWhileControlsVisible: true,
      seekOnDoubleTapBackwardDuration: const Duration(seconds: 10),
      seekOnDoubleTapForwardDuration: const Duration(seconds: 10),
      seekOnDoubleTapLayoutTapsRatios: const [1, 0, 1],
      seekOnDoubleTapLayoutWidgetRatios: const [1, 0, 1],
      seekGesture: true,
      visibleOnMount: true,
      controlsHoverDuration: const Duration(seconds: 4),
      seekBarMargin: const EdgeInsets.fromLTRB(20, 0, 20, 10),
      seekBarHeight: 8,
      seekBarContainerHeight: seekBarContainerHeight,
      seekBarThumbSize: 24,
      seekBarAlignment: Alignment.center,
      seekBarPositionColor: const Color(0xFF4FC3F7),
      seekBarThumbColor: const Color(0xFF4FC3F7),
      bottomButtonBarMargin: const EdgeInsets.only(
        left: 16,
        right: 8,
        bottom: seekBarContainerHeight + 8,
      ),
      topButtonBar: [
        MaterialCustomButton(
          onPressed: _pickAndOpen,
          icon: const Icon(Icons.folder_open),
        ),
        MaterialCustomButton(
          onPressed: _openNetworkLibrary,
          icon: const Icon(Icons.wifi_tethering),
        ),
        const Spacer(),
        MaterialCustomButton(
          onPressed: _showTrackPicker,
          icon: const Icon(Icons.subtitles),
        ),
      ],
      bottomButtonBar: const [
        MaterialPositionIndicator(),
        Spacer(),
        MaterialPlayOrPauseButton(),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _videoController;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_hasVideo && controller != null)
            MaterialVideoControlsTheme(
              normal: _controlsTheme(context),
              fullscreen: _controlsTheme(context),
              child: Video(
                controller: controller,
                controls: MaterialVideoControls,
                fill: Colors.black,
              ),
            )
          else
            _EmptyState(
              busy: _busy,
              status: _status,
              onOpen: _pickAndOpen,
              onNetwork: _openNetworkLibrary,
            ),
          if (_busy && _hasVideo)
            const ColoredBox(
              color: Color(0x66000000),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.busy,
    required this.status,
    required this.onOpen,
    required this.onNetwork,
  });

  final bool busy;
  final String? status;
  final VoidCallback onOpen;
  final VoidCallback onNetwork;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.movie_outlined, size: 72, color: Colors.white70),
                const SizedBox(height: 16),
                Text(
                  'videoipad',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 8),
                const Text(
                  'Open an .avi, .mkv, or .mp4 file from Files or a USB drive.',
                  textAlign: TextAlign.center,
                ),
                if (status != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    status!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70),
                  ),
                ],
                const SizedBox(height: 24),
                if (busy)
                  const CircularProgressIndicator()
                else
                  Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    alignment: WrapAlignment.center,
                    children: [
                      FilledButton.icon(
                        onPressed: onOpen,
                        icon: const Icon(Icons.folder_open),
                        label: const Text('Open video'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: onNetwork,
                        icon: const Icon(Icons.wifi_tethering),
                        label: const Text('Network'),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
