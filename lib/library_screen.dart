import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'streamer_client.dart';

class LibraryCache {
  const LibraryCache({
    required this.server,
    required this.videos,
    this.folder = '',
  });

  final StreamerServer server;
  final List<StreamerVideo> videos;
  final String folder;

  LibraryCache copyWithVideoProgress(String videoId, int progressMs) {
    return LibraryCache(
      server: server,
      folder: folder,
      videos: [
        for (final video in videos)
          video.id == videoId ? video.copyWith(progressMs: progressMs) : video,
      ],
    );
  }
}

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({
    super.key,
    this.cache,
    this.onCacheChanged,
  });

  final LibraryCache? cache;
  final ValueChanged<LibraryCache>? onCacheChanged;

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final StreamerClient _client = StreamerClient();
  bool _loading = true;
  String? _error;
  StreamerServer? _server;
  List<StreamerVideo> _videos = const [];
  String _folder = '';

  @override
  void initState() {
    super.initState();
    final cache = widget.cache;
    if (cache != null) {
      _server = cache.server;
      _videos = cache.videos;
      _folder = cache.folder;
      _loading = false;
      return;
    }
    unawaited(_refresh(discover: true));
  }

  void _publishCache() {
    final server = _server;
    if (server == null) {
      return;
    }
    widget.onCacheChanged?.call(
      LibraryCache(server: server, videos: _videos, folder: _folder),
    );
  }

  Future<void> _refresh({required bool discover}) async {
    final keepVisible = !_loading && _server != null && !discover;
    setState(() {
      if (!keepVisible) {
        _loading = true;
      }
      _error = null;
    });
    try {
      var server = _server;
      if (discover || server == null) {
        server = await _chooseServer();
      } else {
        server = await _client.status(server);
      }
      if (server == null) {
        if (!mounted) {
          return;
        }
        setState(() {
          _server = null;
          _videos = const [];
          _loading = false;
          _error =
              'No videoipad streamer found. Start the Python service on the computer or Raspberry Pi, then scan again.';
        });
        return;
      }
      final videos = server.mounted ? await _client.listVideos(server) : <StreamerVideo>[];
      if (!mounted) {
        return;
      }
      setState(() {
        _server = server;
        _videos = videos;
        _loading = false;
        if (_folder.isNotEmpty &&
            listingForFolder(videos, _folder).folders.isEmpty &&
            listingForFolder(videos, _folder).videos.isEmpty) {
          _folder = '';
        }
      });
      _publishCache();
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error.toString();
      });
    }
  }

  Future<StreamerServer?> _chooseServer() async {
    final servers = await _client.discoverAll();
    if (servers.isEmpty) {
      return null;
    }
    if (servers.length == 1) {
      return servers.first;
    }
    if (!mounted) {
      return servers.first;
    }
    return showDialog<StreamerServer>(
      context: context,
      builder: (context) {
        return SimpleDialog(
          title: const Text('Choose a streamer'),
          children: [
            for (final server in servers)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, server),
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.dns),
                  title: Text(server.choiceLabel),
                  subtitle: Text(
                    server.mounted
                        ? '${server.videoCount} video(s)'
                        : 'Waiting for the video USB drive',
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Future<void> _unmount() async {
    final server = _server;
    if (server == null) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Unmount USB drive'),
          content: Text(
            'Eject ${server.volumeName ?? 'the USB drive'} so it can be removed or swapped.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Unmount'),
            ),
          ],
        );
      },
    );
    if (confirmed != true) {
      return;
    }
    try {
      try {
        await _client.unmount(server);
      } catch (error) {
        final latest = await _client.status(server);
        if (latest.mounted) {
          rethrow;
        }
      }
      await _refresh(discover: false);
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Unmount failed: $error')),
      );
    }
  }

  Future<void> _choose(StreamerVideo video) async {
    final server = _server;
    if (server == null) {
      return;
    }
    try {
      video = video.applyState(await _client.getState(server, video.id));
    } catch (_) {
      // Keep the cached progress if the streamer cannot refresh this file.
    }
    if (!mounted) {
      return;
    }
    var startOver = video.progressMs <= 0;
    if (video.progressMs > 0) {
      final choice = await showDialog<String>(
        context: context,
        builder: (context) {
          return AlertDialog(
            title: Text(video.name),
            content: Text(
              'This video was stopped at ${formatProgressMs(video.progressMs).replaceFirst('Resume at ', '')}. Continue from there, or start over?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, 'cancel'),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, 'startOver'),
                child: const Text('Start over'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, 'continue'),
                child: const Text('Continue'),
              ),
            ],
          );
        },
      );
      if (choice == null || choice == 'cancel') {
        return;
      }
      startOver = choice == 'startOver';
    }
    if (!mounted) {
      return;
    }
    Navigator.pop(
      context,
      LibraryChoice(server: server, video: video, startOver: startOver),
    );
  }

  void _openFolder(String name) {
    setState(() {
      _folder = _folder.isEmpty ? name : '$_folder/$name';
    });
    _publishCache();
  }

  void _goUp() {
    if (_folder.isEmpty) {
      return;
    }
    setState(() {
      _folder = parentFolder(_folder);
    });
    _publishCache();
  }

  @override
  Widget build(BuildContext context) {
    final server = _server;
    final listing = listingForFolder(_videos, _folder);
    return PopScope(
      canPop: _folder.isEmpty,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          _goUp();
        }
      },
      child: Scaffold(
      appBar: AppBar(
        leading: _folder.isEmpty
            ? null
            : IconButton(
                onPressed: _goUp,
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back',
              ),
        title: Text(folderTitle(_folder)),
        actions: [
          if (server?.mounted == true)
            IconButton(
              onPressed: _loading ? null : _unmount,
              icon: const Icon(Icons.eject),
              tooltip: 'Unmount USB',
            ),
          IconButton(
            onPressed: _loading ? null : () => _refresh(discover: _server == null),
            icon: const Icon(Icons.refresh),
            tooltip: _server == null ? 'Scan again' : 'Refresh library',
          ),
        ],
      ),
      body: _loading
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 16),
                  Text(
                    _server == null
                        ? 'Looking for the video streamer…'
                        : 'Refreshing the library…',
                  ),
                ],
              ),
            )
          : RefreshIndicator(
              onRefresh: () => _refresh(discover: _server == null),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(_error!, style: const TextStyle(color: Colors.redAccent)),
                    ),
                  if (server != null) ...[
                    Text(server.displayName, style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(
                      server.mounted
                          ? 'USB mounted: ${server.volumeName ?? 'drive'} · ${server.baseUrl}'
                          : 'Video USB is unmounted on ${server.displayName}. Plug it in again to remount.',
                    ),
                    if (_folder.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(_folder),
                    ],
                    const SizedBox(height: 16),
                  ],
                  if (server != null && server.mounted && _videos.isEmpty)
                    const Text('The USB drive is mounted, and no video files were found.'),
                  if (server != null &&
                      server.mounted &&
                      _videos.isNotEmpty &&
                      listing.folders.isEmpty &&
                      listing.videos.isEmpty)
                    const Text('This folder has no videos.'),
                  for (final folder in listing.folders)
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.folder, color: Color(0xFFFFC107)),
                        title: Text(folder),
                        subtitle: const Text('Series or compilation'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _openFolder(folder),
                      ),
                    ),
                  for (final video in listing.videos)
                    Card(
                      child: ListTile(
                        leading: const Icon(Icons.movie),
                        title: Text(video.name),
                        subtitle: Text(
                          [
                            video.format.toUpperCase(),
                            formatLengthMs(video.lengthMs),
                            formatProgressMs(video.progressMs),
                            video.captionOff
                                ? 'Captions off'
                                : (video.captionLanguage?.isNotEmpty == true
                                    ? 'Captions ${video.captionLanguage}'
                                    : 'Captions default'),
                            if (video.speechLanguage?.isNotEmpty == true)
                              'Speech ${video.speechLanguage}',
                          ].join(' · '),
                        ),
                        onTap: () => _choose(video),
                      ),
                    ),
                ],
              ),
            ),
    ),
    );
  }
}
