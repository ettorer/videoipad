import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dlna_discovery.dart';

const streamerPort = 8765;
const streamerServiceName = 'videoipad-streamer';

class StreamerServer {
  const StreamerServer({
    required this.baseUrl,
    required this.name,
    required this.mounted,
    this.volumeName,
    this.videoCount = 0,
    this.uuid,
    this.device,
    this.hostname,
  });

  final String baseUrl;
  final String name;
  final bool mounted;
  final String? volumeName;
  final int videoCount;
  final String? uuid;
  final String? device;
  final String? hostname;

  String get displayName {
    final hostName = hostname?.trim();
    if (hostName != null && hostName.isNotEmpty) {
      return '$name · $hostName';
    }
    return name;
  }

  String get choiceLabel {
    final host = Uri.tryParse(baseUrl)?.host ?? baseUrl;
    final volume = volumeName?.trim();
    if (mounted && volume != null && volume.isNotEmpty) {
      return '$displayName · $host · $volume';
    }
    return '$displayName · $host';
  }

  factory StreamerServer.fromStatus(String baseUrl, Map<String, dynamic> json) {
    return StreamerServer(
      baseUrl: (json['baseUrl'] as String?)?.trim().isNotEmpty == true
          ? json['baseUrl'] as String
          : baseUrl,
      name: json['name'] as String? ?? 'videoipad streamer',
      mounted: json['mounted'] as bool? ?? false,
      volumeName: json['volumeName'] as String?,
      videoCount: json['videoCount'] as int? ?? 0,
      uuid: json['uuid'] as String?,
      device: json['device'] as String?,
      hostname: json['hostname'] as String?,
    );
  }
}

class StreamerVideo {
  const StreamerVideo({
    required this.id,
    required this.name,
    required this.path,
    required this.format,
    required this.url,
    required this.progressMs,
    required this.captionOff,
    this.lengthMs,
    this.captionLanguage,
    this.captionTitle,
    this.speechLanguage,
    this.speechLanguages = const [],
    this.captionLanguages = const [],
  });

  final String id;
  final String name;
  final String path;
  final String format;
  final String url;
  final int progressMs;
  final bool captionOff;
  final int? lengthMs;
  final String? captionLanguage;
  final String? captionTitle;
  final String? speechLanguage;
  final List<String> speechLanguages;
  final List<String> captionLanguages;

  StreamerVideo copyWith({
    int? progressMs,
    bool? captionOff,
    String? captionLanguage,
    String? captionTitle,
    String? speechLanguage,
  }) {
    return StreamerVideo(
      id: id,
      name: name,
      path: path,
      format: format,
      url: url,
      progressMs: progressMs ?? this.progressMs,
      captionOff: captionOff ?? this.captionOff,
      lengthMs: lengthMs,
      captionLanguage: captionLanguage ?? this.captionLanguage,
      captionTitle: captionTitle ?? this.captionTitle,
      speechLanguage: speechLanguage ?? this.speechLanguage,
      speechLanguages: speechLanguages,
      captionLanguages: captionLanguages,
    );
  }

  StreamerVideo applyState(Map<String, dynamic> state) {
    return copyWith(
      progressMs: state['progressMs'] as int? ?? progressMs,
      captionOff: state['captionOff'] as bool? ?? captionOff,
      captionLanguage: state['captionLanguage'] as String? ?? captionLanguage,
      captionTitle: state['captionTitle'] as String? ?? captionTitle,
      speechLanguage: state['speechLanguage'] as String? ?? speechLanguage,
    );
  }

  factory StreamerVideo.fromJson(Map<String, dynamic> json) {
    return StreamerVideo(
      id: json['id'] as String,
      name: json['name'] as String? ?? '',
      path: ((json['path'] as String?)?.trim().isNotEmpty == true
              ? json['path'] as String
              : (json['name'] as String? ?? ''))
          .replaceAll('\\', '/'),
      format: json['format'] as String? ?? '',
      url: json['url'] as String? ?? '',
      progressMs: json['progressMs'] as int? ?? 0,
      captionOff: json['captionOff'] as bool? ?? false,
      lengthMs: json['lengthMs'] as int?,
      captionLanguage: json['captionLanguage'] as String?,
      captionTitle: json['captionTitle'] as String?,
      speechLanguage: json['speechLanguage'] as String?,
      speechLanguages: _stringList(json['speechLanguages']),
      captionLanguages: _stringList(json['captionLanguages']),
    );
  }
}

class LibraryChoice {
  const LibraryChoice({
    required this.server,
    required this.video,
    required this.startOver,
  });

  final StreamerServer server;
  final StreamerVideo video;
  final bool startOver;
}

List<String> _stringList(dynamic value) {
  if (value is! List) {
    return const [];
  }
  return value.whereType<String>().toList();
}

class LibraryListing {
  const LibraryListing({
    required this.folders,
    required this.videos,
  });

  final List<String> folders;
  final List<StreamerVideo> videos;
}

String parentFolder(String folder) {
  final index = folder.lastIndexOf('/');
  if (index < 0) {
    return '';
  }
  return folder.substring(0, index);
}

String folderTitle(String folder) {
  if (folder.isEmpty) {
    return 'Network library';
  }
  final index = folder.lastIndexOf('/');
  return index < 0 ? folder : folder.substring(index + 1);
}

LibraryListing listingForFolder(List<StreamerVideo> videos, String folder) {
  final prefix = folder.isEmpty ? '' : '$folder/';
  final folders = <String>{};
  final items = <StreamerVideo>[];
  for (final video in videos) {
    final path = video.path;
    if (folder.isEmpty) {
      final slash = path.indexOf('/');
      if (slash < 0) {
        items.add(video);
      } else {
        folders.add(path.substring(0, slash));
      }
      continue;
    }
    if (!path.startsWith(prefix)) {
      continue;
    }
    final rest = path.substring(prefix.length);
    if (rest.isEmpty) {
      continue;
    }
    final slash = rest.indexOf('/');
    if (slash < 0) {
      items.add(video);
    } else {
      folders.add(rest.substring(0, slash));
    }
  }
  final folderList = folders.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  items.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return LibraryListing(folders: folderList, videos: items);
}

String formatLengthMs(int? lengthMs) {
  if (lengthMs == null || lengthMs <= 0) {
    return 'Unknown length';
  }
  final totalSeconds = lengthMs ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  if (hours > 0) {
    return '${hours}h ${minutes.toString().padLeft(2, '0')}m';
  }
  return '${minutes}m';
}

String formatProgressMs(int progressMs) {
  if (progressMs <= 0) {
    return 'Not started';
  }
  final totalSeconds = progressMs ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return 'Resume at ${hours}h ${minutes.toString().padLeft(2, '0')}m';
  }
  return 'Resume at ${minutes}m ${seconds.toString().padLeft(2, '0')}s';
}

class StreamerClient {
  StreamerClient({HttpClient? httpClient}) : _http = httpClient ?? HttpClient();

  final HttpClient _http;

  Future<StreamerServer?> probe(String baseUrl) async {
    try {
      final json = await _getJson(Uri.parse('$baseUrl/api/status'));
      if (json['service'] != streamerServiceName) {
        return null;
      }
      return StreamerServer.fromStatus(baseUrl, json);
    } catch (_) {
      return null;
    }
  }

  Future<StreamerServer> status(StreamerServer server) async {
    final json = await _getJson(Uri.parse('${server.baseUrl}/api/status'));
    return StreamerServer.fromStatus(server.baseUrl, json);
  }

  Future<List<StreamerVideo>> listVideos(StreamerServer server) async {
    final json = await _getJson(
      Uri.parse('${server.baseUrl}/api/videos'),
      timeout: const Duration(seconds: 15),
    );
    final videos = json['videos'];
    if (videos is! List) {
      return const [];
    }
    return videos
        .whereType<Map>()
        .map((item) => StreamerVideo.fromJson(Map<String, dynamic>.from(item)))
        .toList();
  }

  Future<Map<String, dynamic>> getState(StreamerServer server, String videoId) {
    return _getJson(Uri.parse('${server.baseUrl}/api/videos/$videoId/state'));
  }

  Future<void> saveState(
    StreamerServer server,
    String videoId, {
    int? progressMs,
    bool? captionOff,
    String? captionLanguage,
    String? captionTitle,
    String? speechLanguage,
  }) async {
    final payload = <String, dynamic>{};
    if (progressMs != null) {
      payload['progressMs'] = progressMs;
    }
    if (captionOff != null) {
      payload['captionOff'] = captionOff;
    }
    if (captionLanguage != null) {
      payload['captionLanguage'] = captionLanguage;
    }
    if (captionTitle != null) {
      payload['captionTitle'] = captionTitle;
    }
    if (speechLanguage != null) {
      payload['speechLanguage'] = speechLanguage;
    }
    await _sendJson(
      'PUT',
      Uri.parse('${server.baseUrl}/api/videos/$videoId/state'),
      payload,
    );
  }

  Future<void> unmount(StreamerServer server) async {
    await _sendJson(
      'POST',
      Uri.parse('${server.baseUrl}/api/unmount'),
      const {},
      timeout: const Duration(seconds: 20),
    );
  }

  Future<StreamerServer?> discover({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final servers = await discoverAll(timeout: timeout);
    return servers.isEmpty ? null : servers.first;
  }

  Future<List<StreamerServer>> discoverAll({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final found = <String, StreamerServer>{};
    for (final server in await _discoverBySsdp(timeout)) {
      found[_serverKey(server)] = server;
    }
    if (found.isEmpty) {
      for (final server in await _discoverByLanScan()) {
        found[_serverKey(server)] = server;
      }
    }
    final servers = found.values.toList()
      ..sort((a, b) => a.baseUrl.compareTo(b.baseUrl));
    return servers;
  }

  String _serverKey(StreamerServer server) {
    final uuid = server.uuid?.trim();
    if (uuid != null && uuid.isNotEmpty) {
      return uuid;
    }
    return server.baseUrl;
  }

  Future<List<StreamerServer>> _discoverBySsdp(Duration timeout) async {
    final result = await DlnaDiscovery().discover(timeout: timeout);
    final urls = <String>{};
    for (final hit in result.hits) {
      final location = hit.location;
      if (location.isEmpty) {
        continue;
      }
      final uri = Uri.tryParse(location);
      if (uri == null || uri.host.isEmpty) {
        continue;
      }
      urls.add('http://${uri.host}:$streamerPort');
      if (uri.hasPort) {
        urls.add('http://${uri.host}:${uri.port}');
      }
    }
    for (final device in result.devices) {
      final uri = Uri.tryParse(device.location);
      if (uri != null && uri.host.isNotEmpty) {
        urls.add('http://${uri.host}:$streamerPort');
      }
      if (device.friendlyName.toLowerCase().contains('videoipad') &&
          uri != null) {
        urls.add('http://${uri.host}:${uri.hasPort ? uri.port : streamerPort}');
      }
    }
    final servers = <StreamerServer>[];
    for (final url in urls) {
      final server = await probe(url);
      if (server != null) {
        servers.add(server);
      }
    }
    return servers;
  }

  Future<List<StreamerServer>> _discoverByLanScan() async {
    final prefixes = <String>{};
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          final parts = address.address.split('.');
          if (parts.length == 4) {
            prefixes.add('${parts[0]}.${parts[1]}.${parts[2]}');
          }
        }
      }
    } catch (_) {
      return const [];
    }

    final servers = <StreamerServer>[];
    for (final prefix in prefixes) {
      for (var start = 1; start <= 254; start += 32) {
        final probes = <Future<StreamerServer?>>[];
        for (var host = start; host < start + 32 && host <= 254; host++) {
          probes.add(
            probe('http://$prefix.$host:$streamerPort').timeout(
              const Duration(milliseconds: 350),
              onTimeout: () => null,
            ),
          );
        }
        final results = await Future.wait(probes);
        for (final server in results) {
          if (server != null) {
            servers.add(server);
          }
        }
      }
    }
    return servers;
  }

  Future<Map<String, dynamic>> _getJson(
    Uri uri, {
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final request = await _http.getUrl(uri).timeout(const Duration(seconds: 3));
    final response = await request.close().timeout(timeout);
    final body = await utf8.decodeStream(response);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException('HTTP ${response.statusCode}', uri: uri);
    }
    final decoded = json.decode(body);
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, dynamic>.from(decoded);
    }
    throw const FormatException('Expected a JSON object');
  }

  Future<Map<String, dynamic>> _sendJson(
    String method,
    Uri uri,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final request = await _http.openUrl(method, uri);
    final bytes = utf8.encode(json.encode(payload));
    request.headers.contentType = ContentType.json;
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close().timeout(timeout);
    final body = await utf8.decodeStream(response);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException(
        body.isEmpty ? 'HTTP ${response.statusCode}' : body,
        uri: uri,
      );
    }
    if (body.trim().isEmpty) {
      return {};
    }
    final decoded = json.decode(body);
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, dynamic>.from(decoded);
    }
    return {};
  }
}
