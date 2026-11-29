import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'src/launch_stub.dart' if (dart.library.io) 'src/launch_io.dart';
import 'src/playback.dart';
import 'src/shell/demo_audio.dart';
import 'src/shell/workspace.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kDebugMode && const bool.fromEnvironment('SONE_DEMO')) {
    runApp(
      SoneApp(
        demo: true,
        playback: PlaybackController(DemoAudioEngine(), advanceOnEnd: true),
      ),
    );
  } else if (!await launchNativeApp()) {
    runApp(const SoneApp());
  }
}
