import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/voice_help.dart';

/// Voice-guided help: pick a topic, hear step-by-step guidance
/// in the selected app language (Hindi/English scripts; other
/// languages use the phone's voice for that language where
/// installed). Text steps always shown. Offline system TTS.
class VoiceHelpScreen extends StatefulWidget {
  const VoiceHelpScreen({super.key, required this.state, this.tts});
  final AppState state;
  final VoiceHelpTts? tts;

  @override
  State<VoiceHelpScreen> createState() => _VoiceHelpScreenState();
}

class _VoiceHelpScreenState extends State<VoiceHelpScreen> {
  late final VoiceHelpTts _tts = widget.tts ?? SystemVoiceHelpTts();
  VoiceHelpTopic? _topic;
  int _step = 0;
  bool _playing = false;
  bool _paused = false;
  bool? _voiceAvailable;
  int _runId = 0;

  String get _language => widget.state.effectiveLanguage;
  bool get _hindi => _language == 'hi';
  String get _locale => ttsLocaleFor(_language);

  @override
  void dispose() {
    _runId++;
    unawaited(_tts.stop());
    super.dispose();
  }

  Future<void> _select(VoiceHelpTopic topic) async {
    _runId++;
    await _tts.stop();
    final available = await _tts.languageAvailable(_locale);
    if (!mounted) return;
    setState(() {
      _topic = topic;
      _step = 0;
      _playing = false;
      _paused = false;
      _voiceAvailable = available;
    });
  }

  Future<void> _playFrom(int startStep) async {
    final topic = _topic;
    if (topic == null) return;
    final steps = topic.steps(_language);
    final run = ++_runId;
    setState(() {
      _playing = true;
      _paused = false;
      _step = startStep;
    });
    for (var i = startStep; i < steps.length; i++) {
      if (!mounted || run != _runId) return;
      setState(() => _step = i);
      final ok = await _tts.speak(steps[i], _locale);
      if (!mounted || run != _runId) return;
      if (!ok) {
        setState(() {
          _playing = false;
          _voiceAvailable = false;
        });
        return;
      }
    }
    if (mounted && run == _runId) {
      setState(() {
        _playing = false;
        _paused = false;
      });
    }
  }

  Future<void> _pause() async {
    // System TTS has no true pause: stop now, resume replays
    // the current step from its start (stated in the UI).
    _runId++;
    await _tts.stop();
    if (!mounted) return;
    setState(() {
      _playing = false;
      _paused = true;
    });
  }

  Future<void> _stop() async {
    _runId++;
    await _tts.stop();
    if (!mounted) return;
    setState(() {
      _playing = false;
      _paused = false;
      _step = 0;
    });
  }

  @override
  Widget build(BuildContext context) {
    final topic = _topic;
    return Scaffold(
      appBar: AppBar(
        title: Text(_hindi ? 'आवाज़ से सहायता' : 'Voice-guided help'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            _hindi
                ? 'विषय चुनें, फिर सुनें दबाएँ। आवाज़ आपके फ़ोन की '
                      'अपनी आवाज़ है — इंटरनेट नहीं चाहिए।'
                : 'Pick a topic, then tap Listen. The voice is your '
                      "phone's own voice — no internet needed.",
          ),
          const SizedBox(height: 12),
          for (final t in voiceHelpTopics)
            ListTile(
              key: Key('voice-help-${t.id}'),
              leading: const Icon(Icons.record_voice_over_outlined),
              title: Text(t.title(_language)),
              selected: topic?.id == t.id,
              onTap: () => _select(t),
            ),
          if (topic != null) ...[
            const Divider(height: 32),
            Text(
              topic.title(_language),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            if (_voiceAvailable == false)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _hindi
                      ? 'इस फ़ोन पर इस भाषा की आवाज़ नहीं है। नीचे '
                            'लिखे कदम पढ़ें, या फ़ोन सेटिंग्स में आवाज़ जोड़ें।'
                      : 'This phone has no voice for this language. '
                            'Read the steps below, or add a voice in '
                            'phone Settings.',
                ),
              ),
            const SizedBox(height: 12),
            Row(
              children: [
                FilledButton.icon(
                  key: const Key('voice-help-play'),
                  onPressed: _playing
                      ? null
                      : () => _playFrom(_paused ? _step : 0),
                  icon: const Icon(Icons.play_arrow),
                  label: Text(
                    _paused
                        ? (_hindi ? 'फिर सुनें' : 'Resume')
                        : (_hindi ? 'सुनें' : 'Listen'),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  key: const Key('voice-help-pause'),
                  onPressed: _playing ? _pause : null,
                  icon: const Icon(Icons.pause),
                  label: Text(_hindi ? 'रोकें' : 'Pause'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  key: const Key('voice-help-stop'),
                  onPressed: (_playing || _paused) ? _stop : null,
                  icon: const Icon(Icons.stop),
                  label: Text(_hindi ? 'बंद करें' : 'Stop'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            for (var i = 0; i < topic.steps(_language).length; i++)
              ListTile(
                key: Key('voice-help-step-$i'),
                leading: CircleAvatar(child: Text('${i + 1}')),
                title: Text(topic.steps(_language)[i]),
                selected: (_playing || _paused) && _step == i,
                onTap: () => _playFrom(i),
              ),
          ],
        ],
      ),
    );
  }
}
