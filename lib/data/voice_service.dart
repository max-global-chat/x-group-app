import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

/// HD voice notes: AAC-LC 128 kbps / 48 kHz mono (was 64/44.1 —
/// telephone quality), lock (hands-free) + pause/resume while
/// recording, live waveform peaks (40 values 4..100, PWA shape).
/// Playback: 0.5x-2x speed, waveform scrub/seek, one note at a
/// time (WhatsApp rule). Audio stays AAC/m4a so the PWA plays it.
abstract final class VoiceQuality {
  static const bitRate = 128000;
  static const sampleRate = 48000;
  static const numChannels = 1;

  /// Playback speeds cycled by the speed chip.
  static const speeds = [1.0, 1.5, 2.0, 0.5, 0.75];
  static double nextSpeed(double current) {
    final i = speeds.indexWhere((s) => (s - current).abs() < 0.01);
    return speeds[(i + 1) % speeds.length];
  }

  static String speedLabel(double speed) =>
      speed == speed.roundToDouble() ? '${speed.toInt()}x' : '${speed}x';

  /// Scrub fraction from a tap/drag x within [width]; clamped.
  static double scrubFraction(double dx, double width) =>
      width <= 0 ? 0 : (dx / width).clamp(0.0, 1.0);
}

enum RecorderState { idle, recording, paused }

class VoiceRecorder {
  // Lazy: opening a chat must not init audio platform channels;
  // the recorder is created on first record.
  AudioRecorder? _recorderInstance;
  AudioRecorder get _recorder => _recorderInstance ??= AudioRecorder();
  final List<double> _amps = [];
  StreamSubscription<Amplitude>? _ampSub;
  String? _path;
  RecorderState state = RecorderState.idle;

  /// Hands-free lock: recording continues without holding; the
  /// UI then offers pause/resume/send/cancel explicitly.
  bool locked = false;

  // Active (non-paused) elapsed accounting: pause must not
  // inflate duration or defeat the too-short discard rule.
  int _activeMs = 0;
  DateTime? _segmentStart;

  bool get recording => state != RecorderState.idle;
  bool get paused => state == RecorderState.paused;

  Duration get elapsed {
    var ms = _activeMs;
    final start = _segmentStart;
    if (state == RecorderState.recording && start != null) {
      ms += DateTime.now().difference(start).inMilliseconds;
    }
    return Duration(milliseconds: ms);
  }

  /// Live peaks for the recording UI (normalized 4..100).
  List<int> get livePeaks => normalizePeaks(_amps);

  static List<int> normalizePeaks(List<double> ampsDb, {int count = 40}) {
    if (ampsDb.isEmpty) return const [];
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

  Future<bool> start({bool lock = false}) async {
    if (recording) return true;
    if (!await _recorder.hasPermission()) return false;
    final dir = await getTemporaryDirectory();
    _path = p.join(
      dir.path,
      'voice-${DateTime.now().millisecondsSinceEpoch}.m4a',
    );
    _amps.clear();
    _activeMs = 0;
    locked = lock;
    await _recorder.start(
      const RecordConfig(
        encoder: AudioEncoder.aacLc,
        bitRate: VoiceQuality.bitRate,
        sampleRate: VoiceQuality.sampleRate,
        numChannels: VoiceQuality.numChannels,
        echoCancel: true,
        noiseSuppress: true,
        autoGain: true,
      ),
      path: _path!,
    );
    state = RecorderState.recording;
    _segmentStart = DateTime.now();
    _ampSub = _recorder
        .onAmplitudeChanged(const Duration(milliseconds: 100))
        .listen((a) {
          if (state == RecorderState.recording) _amps.add(a.current);
        });
    return true;
  }

  void lock() => locked = true;

  Future<void> pause() async {
    if (state != RecorderState.recording) return;
    _activeMs = elapsed.inMilliseconds;
    _segmentStart = null;
    state = RecorderState.paused;
    await _recorder.pause();
  }

  Future<void> resume() async {
    if (state != RecorderState.paused) return;
    await _recorder.resume();
    state = RecorderState.recording;
    _segmentStart = DateTime.now();
  }

  /// Returns (path, durationMs, peaks) or null if too short/failed.
  Future<({String path, int durationMs, List<int> peaks})?> stop() async {
    if (!recording) return null;
    final durationMs = elapsed.inMilliseconds;
    await _ampSub?.cancel();
    final path = await _recorder.stop() ?? _path;
    state = RecorderState.idle;
    locked = false;
    _segmentStart = null;
    _activeMs = 0;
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
    state = RecorderState.idle;
    locked = false;
    _segmentStart = null;
    _activeMs = 0;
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

/// Single shared player: one voice note at a time, speed +
/// scrub. [onPlayed] fires once per note when playback first
/// starts (drives the played receipt + audio reactions UI).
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
  double speed = 1.0;
  void Function()? onChanged;
  void Function(String messageId)? onPlayed;
  final Set<String> _playedFired = {};
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<void>? _doneSub;

  VoicePlayer() {
    _posSub = _player.onPositionChanged.listen((d) {
      position = d;
      onChanged?.call();
    });
    _durSub = _player.onDurationChanged.listen((d) {
      duration = d;
      onChanged?.call();
    });
    _doneSub = _player.onPlayerComplete.listen((_) {
      isPlaying = false;
      position = Duration.zero;
      // Keep playingId/duration so the note can be scrubbed and
      // replayed from the waveform without re-tapping play first.
      onChanged?.call();
    });
  }

  double get progress => duration.inMilliseconds == 0
      ? 0
      : (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);

  Future<void> toggle(String messageId, String path) async {
    if (playingId == messageId && isPlaying) {
      await _player.pause();
      isPlaying = false;
    } else if (playingId == messageId && position > Duration.zero) {
      await _player.resume();
      isPlaying = true;
    } else {
      await _player.stop();
      playingId = messageId;
      position = Duration.zero;
      duration = Duration.zero;
      await _player.setPlaybackRate(speed);
      await _player.play(DeviceFileSource(path));
      isPlaying = true;
      if (_playedFired.add(messageId)) onPlayed?.call(messageId);
    }
    onChanged?.call();
  }

  /// Cycle 1x -> 1.5x -> 2x -> 0.5x -> 0.75x; applies live.
  Future<double> cycleSpeed() async {
    speed = VoiceQuality.nextSpeed(speed);
    try {
      await _player.setPlaybackRate(speed);
    } catch (_) {}
    onChanged?.call();
    return speed;
  }

  Future<void> setSpeed(double value) async {
    speed = value.clamp(0.5, 2.0);
    try {
      await _player.setPlaybackRate(speed);
    } catch (_) {}
    onChanged?.call();
  }

  /// Waveform scrub: seek to [fraction] of the note. Starts
  /// playback first when this note is not loaded yet.
  Future<void> scrub(
    String messageId,
    String path,
    double fraction, {
    int knownDurationMs = 0,
  }) async {
    final f = fraction.clamp(0.0, 1.0);
    if (playingId != messageId) {
      await toggle(messageId, path);
      // Duration may not be known until the platform reports it;
      // fall back to the message's stored duration.
      if (duration.inMilliseconds == 0 && knownDurationMs > 0) {
        duration = Duration(milliseconds: knownDurationMs);
      }
    }
    final total = duration.inMilliseconds > 0
        ? duration.inMilliseconds
        : knownDurationMs;
    if (total <= 0) return;
    final target = Duration(milliseconds: (total * f).round());
    await _player.seek(target);
    position = target;
    if (!isPlaying) {
      await _player.resume();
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
