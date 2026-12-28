import 'package:flutter/services.dart';

class OpenedVideo {
  const OpenedVideo({
    required this.path,
    required this.name,
    required this.directoryPath,
    required this.bookmark,
    required this.canWriteProgress,
    this.folderBookmark,
  });

  final String path;
  final String name;
  final String directoryPath;
  final String bookmark;
  final bool canWriteProgress;
  final String? folderBookmark;

  factory OpenedVideo.fromMap(Map<dynamic, dynamic> map) {
    return OpenedVideo(
      path: map['path'] as String,
      name: map['name'] as String,
      directoryPath: map['directoryPath'] as String? ?? '',
      bookmark: map['bookmark'] as String,
      canWriteProgress: map['canWriteProgress'] as bool? ?? false,
      folderBookmark: map['folderBookmark'] as String?,
    );
  }
}

class FolderAccess {
  const FolderAccess({
    required this.path,
    required this.bookmark,
    required this.canWriteProgress,
  });

  final String path;
  final String bookmark;
  final bool canWriteProgress;

  factory FolderAccess.fromMap(Map<dynamic, dynamic> map) {
    return FolderAccess(
      path: map['path'] as String,
      bookmark: map['bookmark'] as String,
      canWriteProgress: map['canWriteProgress'] as bool? ?? false,
    );
  }
}

class FileAccess {
  static const _channel = MethodChannel('videoipad/documents');
  static const _incoming = EventChannel('videoipad/incoming');

  Stream<OpenedVideo> incomingVideos() {
    return _incoming.receiveBroadcastStream().expand((event) {
      if (event is Map && event['path'] is String) {
        return [OpenedVideo.fromMap(event)];
      }
      return const <OpenedVideo>[];
    });
  }

  Future<OpenedVideo?> takeIncomingVideo() async {
    final result = await _channel.invokeMethod<dynamic>('takeIncomingVideo');
    if (result is Map && result['path'] is String) {
      return OpenedVideo.fromMap(result);
    }
    if (result is Map && result['error'] is String) {
      throw PlatformException(
        code: 'unsupported',
        message: result['error'] as String,
      );
    }
    return null;
  }

  Future<OpenedVideo?> pickVideo() async {
    final result = await _channel.invokeMethod<dynamic>('pickVideo');
    if (result is Map) {
      return OpenedVideo.fromMap(result);
    }
    return null;
  }

  Future<FolderAccess?> pickFolder({String? directoryPath}) async {
    final result = await _channel.invokeMethod<dynamic>('pickFolder', {
      'directoryPath': directoryPath,
    });
    if (result is Map) {
      return FolderAccess.fromMap(result);
    }
    return null;
  }

  Future<OpenedVideo?> restore({
    required String videoBookmark,
    String? folderBookmark,
  }) async {
    final result = await _channel.invokeMethod<dynamic>('restore', {
      'videoBookmark': videoBookmark,
      'folderBookmark': folderBookmark,
    });
    if (result is Map) {
      return OpenedVideo.fromMap(result);
    }
    return null;
  }

  Future<bool> canWriteProgress() async {
    return await _channel.invokeMethod<bool>('canWriteProgress') ?? false;
  }

  Future<String?> readProgress() {
    return _channel.invokeMethod<String>('readProgress');
  }

  Future<void> writeProgress(String contents) {
    return _channel.invokeMethod<void>('writeProgress', {'contents': contents});
  }

  Future<String> copyToCache() async {
    final path = await _channel.invokeMethod<String>('copyToCache');
    if (path == null || path.isEmpty) {
      throw StateError('Unable to copy the video into app storage.');
    }
    return path;
  }

  Future<void> release() {
    return _channel.invokeMethod<void>('release');
  }

  Future<void> setKeepAwake(bool enabled) {
    return _channel.invokeMethod<void>('setKeepAwake', {'enabled': enabled});
  }
}
