import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:videoipad/caption_preference.dart';
import 'package:videoipad/library_screen.dart';
import 'package:videoipad/main.dart';
import 'package:videoipad/progress_store.dart';
import 'package:videoipad/streamer_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('progress files store milliseconds as plain text', () {
    expect(parseProgressMs('12345\n'), 12345);
    expect(encodeProgressMs(9000), '9000\n');
    expect(parseProgressMs(''), isNull);
  });

  test('saved caption language matches the same language on the next file', () {
    const preference = CaptionPreference(off: false, language: 'ita', title: 'Italiano');
    final match = matchCaptionTrack(preference, const [
      CaptionTrackChoice(id: '1', language: 'eng', title: 'English'),
      CaptionTrackChoice(id: '2', language: 'ita', title: 'Italiano'),
    ]);
    expect(match?.id, '2');
  });

  test('streamer video json keeps progress and track choices', () {
    final video = StreamerVideo.fromJson({
      'id': 'abc',
      'name': 'Sicario (2015).mkv',
      'path': 'Steven Soderbergh/Sicario (2015).mkv',
      'format': 'mkv',
      'lengthMs': 7033280,
      'progressMs': 12000,
      'captionOff': false,
      'captionLanguage': 'ita',
      'speechLanguage': 'eng',
      'url': 'http://192.168.1.146:8765/media/abc',
    });
    expect(video.progressMs, 12000);
    expect(video.captionLanguage, 'ita');
    expect(video.speechLanguage, 'eng');
    expect(video.path, 'Steven Soderbergh/Sicario (2015).mkv');
    expect(formatLengthMs(video.lengthMs), '1h 57m');
  });

  test('streamer display name includes the hostname', () {
    const server = StreamerServer(
      baseUrl: 'http://192.168.1.204:8765',
      name: 'videoipad streamer',
      mounted: false,
      hostname: 'PI58',
    );
    expect(server.displayName, 'videoipad streamer · PI58');
  });

  test('library listing groups videos by USB folder path', () {
    StreamerVideo video(String path) {
      final name = path.split('/').last;
      return StreamerVideo.fromJson({
        'id': path,
        'name': name,
        'path': path,
        'format': 'mkv',
        'url': 'http://example/$name',
        'progressMs': 0,
        'captionOff': false,
      });
    }

    final videos = [
      video('Perfect.Days.2023.mkv'),
      video('The Expanse/Serie1/01.mkv'),
      video('The Expanse/Serie1/02.mkv'),
      video('Julia Roberts/Erin Brockovich.mkv'),
    ];
    final root = listingForFolder(videos, '');
    expect(root.folders, ['Julia Roberts', 'The Expanse']);
    expect(root.videos.single.name, 'Perfect.Days.2023.mkv');

    final expanse = listingForFolder(videos, 'The Expanse');
    expect(expanse.folders, ['Serie1']);
    expect(expanse.videos, isEmpty);

    final season = listingForFolder(videos, 'The Expanse/Serie1');
    expect(season.folders, isEmpty);
    expect(season.videos.map((item) => item.name), ['01.mkv', '02.mkv']);
  });

  test('cached library can update progress for the video just watched', () {
    const server = StreamerServer(
      baseUrl: 'http://192.168.1.204:8765',
      name: 'videoipad streamer',
      mounted: true,
      hostname: 'PI58',
    );
    final video = StreamerVideo.fromJson({
      'id': 'expanse-1',
      'name': '01.mkv',
      'path': 'The Expanse/Serie1/01.mkv',
      'format': 'mkv',
      'url': 'http://192.168.1.204:8765/media/expanse-1',
      'progressMs': 1000,
      'captionOff': false,
    });
    final cache = LibraryCache(
      server: server,
      videos: [video],
      folder: 'The Expanse/Serie1',
    );
    final updated = cache.copyWithVideoProgress('expanse-1', 45000);
    expect(updated.folder, 'The Expanse/Serie1');
    expect(updated.videos.single.progressMs, 45000);
  });

  testWidgets('home screen offers opening a video', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const VideoIpadApp());
    await tester.pump();
    expect(find.text('Open video'), findsOneWidget);
    expect(find.text('Network'), findsOneWidget);
  });
}
