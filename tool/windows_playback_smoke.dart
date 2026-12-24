import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  final target = const String.fromEnvironment('PLAYBACK_TARGET', defaultValue: 'mp4');
  runApp(PlaybackSmokeApp(target: target));
}

class PlaybackSmokeApp extends StatefulWidget {
  const PlaybackSmokeApp({super.key, required this.target});
  final String target;
  @override
  State<PlaybackSmokeApp> createState() => _PlaybackSmokeAppState();
}

class _PlaybackSmokeAppState extends State<PlaybackSmokeApp> {
  late final Player _player;
  late final VideoController _videoController;
  bool _advanced = false, _firstFrame = false, _finished = false;

  @override
  void initState() {
    super.initState();
    _player = Player();
    _videoController = VideoController(_player);
    WidgetsBinding.instance.addPostFrameCallback((_) => _runPlayback());
  }

  Future<void> _runPlayback() async {
    final isHls = widget.target.toLowerCase() == 'hls';
    final source = isHls
        ? 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8'
        : File('assets/videos/demo.mp4').absolute.path;
    stdout.writeln('[SMOKE] Visible app window; target=\${widget.target}');
    stdout.writeln('[SMOKE] Opening $source');

    _player.stream.position.listen((position) {
      if (position >= const Duration(seconds: 2) && !_advanced) {
        _advanced = true;
        stdout.writeln('[SMOKE] Position advanced: $position');
        _finishIfReady();
      }
    });
    _videoController.waitUntilFirstFrameRendered.then((_) {
      _firstFrame = true;
      stdout.writeln('[SMOKE] First video frame rendered');
      _finishIfReady();
    }).catchError((Object error) {
      stderr.writeln('[SMOKE] First-frame error: $error');
    });

    try {
      await _player.open(
        Media(source, httpHeaders: isHls
            ? const {'User-Agent': 'Vyro-Windows-Playback-Smoke/1.0'}
            : const {}),
        play: true,
      ).timeout(const Duration(seconds: 60));
      stdout.writeln('[SMOKE] Open request completed');
    } catch (error, stack) {
      stderr.writeln('[SMOKE] Open failed: $error');
      stderr.writeln(stack);
      await _shutdown(2);
      return;
    }

    Future<void>.delayed(const Duration(seconds: 45), () async {
      if (!_finished) {
        stderr.writeln('[SMOKE] Timed out: position=\$_advanced firstFrame=\$_firstFrame');
        await _shutdown(3);
      }
    });
  }

  void _finishIfReady() {
    if (!_finished && _advanced && _firstFrame) {
      _finished = true;
      stdout.writeln('[SMOKE] PASS');
      unawaited(_shutdown(0));
    }
  }

  Future<void> _shutdown(int code) async {
    try { await _player.dispose(); } catch (error) {
      stderr.writeln('[SMOKE] Dispose error: $error');
    }
    exit(code);
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Vyro Windows Playback Smoke',
        home: Scaffold(
          backgroundColor: Colors.black,
          body: Center(
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Video(controller: _videoController),
            ),
          ),
        ),
      );
}
