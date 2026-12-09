import 'package:video_player/video_player.dart';

String normalizeLocalFilePath(String path) => path;

bool isLocalMediaReadable(String path) => false;

VideoPlayerController? createLocalFilePlayerController(String path) {
  return null;
}

