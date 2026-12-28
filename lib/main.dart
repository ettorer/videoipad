import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'player_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  runApp(const VideoIpadApp());
}

class VideoIpadApp extends StatelessWidget {
  const VideoIpadApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'videoipad',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF4FC3F7),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const PlayerScreen(),
    );
  }
}
