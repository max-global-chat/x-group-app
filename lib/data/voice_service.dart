import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

/// Voice notes: record (mic permission requested by caller at
/// first use only), live waveform peaks (40 values 4..100, PWA
/// shape), duration; playback with position/progress.
/// Audio is AAC/m4a — plays on Android/iOS and in the PWA.
class VoiceRecorder {
  // Lazy: opening a chat must not init audio platform channels;
  // the recorder is created on first record.
  AudioRecorder? _recorderInstance;
  AudioRecorder get _recorder => _recorderInstance ??= AudioRecorder();
  final List<double> _amps = [];
  StreamSubscription<Amplitude>? _ampSub;
  DateTime? _startedAt;
  String? _path;
  bool recording = false;

  Duration get elapsed => _startedAt == null
      ? Duration.zero
      : DateTime.now().difference(_startedAt!);

  /// Live peaks for the recording UI (normalized 4..100).
  List<int> get livePeaks => normalizePeaks(_amps);

  static List<int> normalizePeaks(List<double> ampsDb, {int count = 40}) {
    if (ampsDb.isEmpty) return const [];
    // dBFS (-60..0) -> linear-ish 0..1, bucketed to [count].
    final linear = ampsDb
        .map((db) => pow(10, db.clamp(-60, 0) / 40).toDouble())
        .toList();
    final maxV = linear.reduce(max);
    if (maxV <= 0) return List.filled(count, 4);
    final peaks = <int>[];
    for (var i = 0; i < count; i++) {
      final start = (i * linear.length / count).floor();
      final end = max(start + 1, ((i + 1) * linear.length / count).ceil());
      var bucket = 0.0;
      for (var j = start; j < end && j < linear.length; j++) {
        bucket = max(bucket, linear[j]);
      }
      peaks.add(max(4, (bucket / maxV * 100).round()));
    }
    return peaks;
  }

  Future<bool> start() async {
    if (recording) return true;
    if (!await _recorder.hasPermission()) return false;
    final dir = await getTemporaryDirectory();
    _path = p.join(
      dir.path,
      'voice-${DateTime.now().millisecondsSinceEpoch}.m4a',
    );
    _amps.clear();
    await _recorder.start(
      const RecordConfig(
        encoder: AudioEncoder.aacLc,
        bitRate: 64000,
        sampleRate: 44100,
        numChannels: 1,
      ),
      path: _path!,
    );
    recording = true;
    _startedAt = DateTime.now();
    _ampSub = _recorder
        .onAmplitudeChanged(const Duration(milliseconds: 100))
        .listen((a) => _amps.add(a.current));
    return true;
  }

  /// Returns (path, durationMs, peaks) or null if too short/failed.
  Future<({String path, int durationMs, List<int> peaks})?> stop() async {
    if (!recording) return null;
    final durationMs = elapsed.inMilliseconds;
    await _ampSub?.cancel();
    final path = await _recorderInstance?.stop() ?? _path;
    recording = false;
    _startedAt = null;
    if (path == null || durationMs < 500) {
      if (path != null) {
        try {
          await File(path).delete();
        } catch (_) {}
      }
      return null;
    }
    return (path: path, durationMs: durationMs, peaks: normalizePeaks(_amps));
  }

  Future<void> cancel() async {
    await _ampSub?.cancel();
    try {
      await _recorderInstance?.cancel();
    } catch (_) {}
    recording = false;
    _startedAt = null;
    final path = _path;
    if (path != null) {
      try {
        await File(path).delete();
      } catch (_) {}
    }
  }

  Future<void> dispose() async {
    await _ampSub?.cancel();
    await _recorderInstance?.dispose();
  }
}

/// Single shared player: one voice note at a time (WhatsApp rule).
class VoicePlayer {
  // Lazy for the same reason as VoiceRecorder: created (and its
  // streams subscribed) on first play, not on chat open.
  AudioPlayer? _playerInstance;
  AudioPlayer get _player {
    final existing = _playerInstance;
    if (existing != null) return existing;
    final player = AudioPlayer();
    _playerInstance = player;
    _posSub = player.onPositionChanged.listen((d) {
      position = d;
      onChanged?.call();
    });
    _durSub = player.onDurationChanged.listen((d) {
      duration = d;
      onChanged?.call();
    });
    _doneSub = player.onPlayerComplete.listen((_) {
      isPlaying = false;
      position = Duration.zero;
      playingId = null;
      onChanged?.call();
    });
    return player;
  }

  String? playingId;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool isPlaying = false;
  void Function()? onChanged;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<void>? _doneSub;

  Future<void> toggle(String messageId, String path) async {
    if (playingId == messageId && isPlaying) {
      await _player.pause();
      isPlaying = false;
    } else if (playingId == messageId) {
      await _player.resume();
      isPlaying = true;
    } else {
      await _player.stop();
      playingId = messageId;
      position = Duration.zero;
      await _player.play(DeviceFileSource(path));
      isPlaying = true;
    }
    onChanged?.call();
  }

  Future<void> dispose() async {
    await _posSub?.cancel();
    await _durSub?.cancel();
    await _doneSub?.cancel();
    await _playerInstance?.dispose();
  }
}
