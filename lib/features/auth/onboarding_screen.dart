import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import 'dart:async';

import '../../app/app_state.dart';
import '../../data/account_service.dart';
import '../../data/auth/profile_photo.dart';
import '../privacy/discoverability_disclaimer.dart';
import 'handle_card.dart';

/// Post-signup onboarding: photo or avatar, bio, invite link/QR.
/// Everything is skippable; nothing here asks for a phone number
/// or contacts. The invite link contains only the username.
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key, required this.state});
  final AppState state;

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final _bio = TextEditingController();
  int _avatarColor = 0;
  bool _disclaimerAcked = false;
  static const _colors = [
    Colors.deepOrange,
    Colors.teal,
    Colors.indigo,
    Colors.pink,
    Colors.green,
    Colors.brown,
  ];

  @override
  void initState() {
    super.initState();
    _bio.text = widget.state.profile.bio ?? '';
    _avatarColor = widget.state.avatarColorIndex;
    _disclaimerAcked = widget.state.discoverabilityDisclaimerAcked;
    _bio.addListener(() => setState(() {})); // bio preview is live
  }

  @override
  void dispose() {
    _bio.dispose();
    super.dispose();
  }

  String get _initials => initialsFor(
    displayName: widget.state.profile.displayName,
    username: widget.state.effectiveUsername,
  );

  Future<void> _pickPhoto() async {
    final picked = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      maxWidth: 512,
      maxHeight: 512,
    );
    if (picked == null) return;
    final bytes = await picked.readAsBytes();
    try {
      // Square-crop WebP 512, optimistic initials, 5/hour.
      await widget.state.setProfilePhotoBytes(bytes);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$e'.replaceFirst('Bad state: ', ''))),
        );
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _finish() async {
    if (!_disclaimerAcked) return;
    try {
      await widget.state.acknowledgeDiscoverabilityDisclaimer();
      await widget.state.setBio(_bio.text);
      await widget.state.setAvatarColorIndex(_avatarColor);
      await widget.state.markOnboardingDone();
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$e'.replaceFirst('Bad state: ', ''))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final username =
        widget.state.effectiveUsername ?? widget.state.accountUsername;
    final photo = widget.state.profile.photo;
    return Scaffold(
      appBar: AppBar(title: const Text('Make it yours')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            'Add a photo and a short bio so friends recognise you. '
            'No phone number, no contacts upload — your chats stay '
            'on this phone.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          Center(
            child: CircleAvatar(
              radius: 48,
              backgroundColor: _colors[_avatarColor],
              backgroundImage: photo == null
                  ? null
                  : MemoryImage(base64Decode(photo.split(',').last)),
              child: photo == null
                  ? Text(
                      _initials,
                      style: const TextStyle(fontSize: 34, color: Colors.white),
                    )
                  : null,
            ),
          ),
          const SizedBox(height: 10),
          Center(
            child: Wrap(
              spacing: 8,
              children: [
                for (var i = 0; i < _colors.length; i++)
                  GestureDetector(
                    onTap: () {
                      setState(() => _avatarColor = i);
                      unawaited(widget.state.setAvatarColorIndex(i));
                    },
                    child: CircleAvatar(
                      radius: 14,
                      backgroundColor: _colors[i],
                      child: _avatarColor == i
                          ? const Icon(
                              Icons.check,
                              size: 16,
                              color: Colors.white,
                            )
                          : null,
                    ),
                  ),
              ],
            ),
          ),
          TextButton.icon(
            onPressed: _pickPhoto,
            icon: const Icon(Icons.photo_camera_outlined),
            label: const Text('Choose a photo'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _bio,
            maxLength: 160,
            maxLines: 3,
            decoration: const InputDecoration(
              labelText: 'Bio',
              hintText: 'Say hello…',
            ),
          ),
          if (username == null) ...[
            const SizedBox(height: 16),
            const Text(
              'Pick a @username in Settings > Profile to get '
              'your invite link and QR code.',
              textAlign: TextAlign.center,
            ),
          ],
          if (username != null) ...[
            const SizedBox(height: 16),
            HandleCard(
              username: username,
              displayName: widget.state.profile.displayName,
              photoDataUrl: photo,
              bio: _bio.text,
            ),
          ],
          const SizedBox(height: 16),
          DiscoverabilityDisclaimerCard(
            language: widget.state.effectiveLanguage,
            checked: _disclaimerAcked,
            onChanged: widget.state.discoverabilityDisclaimerAcked
                ? null
                : (v) => setState(() => _disclaimerAcked = v),
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: _disclaimerAcked ? _finish : null,
            child: const Text('Done'),
          ),
          TextButton(
            onPressed: _disclaimerAcked
                ? () async {
                    await widget.state.acknowledgeDiscoverabilityDisclaimer();
                    await widget.state.markOnboardingDone();
                    if (context.mounted) Navigator.of(context).pop(false);
                  }
                : null,
            child: const Text('Skip for now'),
          ),
        ],
      ),
    );
  }
}

/// First-open one-tap ID: name + @username (live check) +
/// generated 4-char code. The mandatory-discoverability
/// disclaimer must be acknowledged to create or skip.
/// No account, no phone number.
class SetupIdScreen extends StatefulWidget {
  const SetupIdScreen({super.key, required this.state, required this.onDone});
  final AppState state;
  final VoidCallback onDone;
  @override
  State<SetupIdScreen> createState() => _SetupIdScreenState();
}

class _SetupIdScreenState extends State<SetupIdScreen> {
  final _name = TextEditingController();
  final _username = TextEditingController();
  Timer? _debounce;
  bool _busy = false;
  bool _disclaimerAcked = false;
  bool? _available;
  String? _error;
  String? _code;

  @override
  void initState() {
    super.initState();
    final profile = widget.state.profile;
    if (profile.displayName != 'You') _name.text = profile.displayName;
    _username.text = widget.state.effectiveUsername ?? '';
    _disclaimerAcked = widget.state.discoverabilityDisclaimerAcked;
    unawaited(
      widget.state.ensureProfileCode().then((code) {
        if (mounted) setState(() => _code = code);
      }),
    );
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _name.dispose();
    _username.dispose();
    super.dispose();
  }

  void _onUsernameChanged(String value) {
    _debounce?.cancel();
    final u = Usernames.normalize(value);
    setState(() {
      _available = null;
      _error = null;
    });
    unawaited(widget.state.saveUsernameDraft(value));
    if (Usernames.validate(u) != null) return;
    _debounce = Timer(const Duration(milliseconds: 400), () async {
      final available = await widget.state.api.usernameAvailable(u);
      if (!mounted || Usernames.normalize(_username.text) != u) return;
      setState(() => _available = available);
    });
  }

  String? get _usernameHint {
    final u = Usernames.normalize(_username.text);
    if (u.isEmpty) return '3–20 chars: letters, numbers, dots, underscores.';
    final reason = Usernames.validate(u);
    if (reason != null) {
      return switch (reason) {
        'reserved' => 'That username is reserved.',
        'too_short' => 'At least 3 characters.',
        'too_long' => 'At most 20 characters.',
        _ => 'Use lowercase letters, digits, dots and underscores.',
      };
    }
    return switch (_available) {
      true => 'Available',
      false => 'Taken — pick another.',
      null => 'Checking… (saved on this phone either way)',
    };
  }

  Future<void> _create() async {
    if (_busy) return;
    if (!_disclaimerAcked) {
      setState(
        () => _error =
            'Please acknowledge that everyone on X Group can find you.',
      );
      return;
    }
    final name = _name.text.trim();
    final username = Usernames.normalize(_username.text);
    if (name.isEmpty) {
      setState(() => _error = 'Enter your name.');
      return;
    }
    if (Usernames.validate(username) != null) {
      setState(() => _error = _usernameHint);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.state.setDisplayName(name);
      await widget.state.ensureProfileCode();
      try {
        await widget.state.claimUsername(username);
      } on StateError catch (e) {
        // Pending (offline) still counts as set up; taken does not.
        if (widget.state.usernameStatus == 'taken') rethrow;
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(e.message)));
        }
      }
      await widget.state.acknowledgeDiscoverabilityDisclaimer();
      await widget.state.markIdentitySetupDone();
      if (mounted) widget.onDone();
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = '$e'
              .replaceFirst('Bad state: ', '')
              .replaceFirst('Invalid argument(s): ', ''),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _skip() async {
    if (!_disclaimerAcked) return;
    await widget.state.acknowledgeDiscoverabilityDisclaimer();
    await widget.state.markIdentitySetupDone();
    if (mounted) widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const SizedBox(height: 16),
            Image.asset('assets/logo.png', width: 88, height: 88),
            const SizedBox(height: 16),
            Text(
              'Create your ID',
              style: Theme.of(context).textTheme.headlineSmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            const Text(
              'One tap, no phone number, no account. People find '
              'you by @username or your code.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            TextField(
              controller: _name,
              maxLength: 30,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(labelText: 'Your name'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _username,
              autocorrect: false,
              onChanged: _onUsernameChanged,
              decoration: InputDecoration(
                labelText: '@username (unique)',
                prefixText: '@',
                helperText: _usernameHint,
                suffixIcon: _available == null
                    ? null
                    : Icon(
                        _available! ? Icons.check_circle : Icons.cancel,
                        color: _available! ? Colors.green : Colors.red,
                      ),
              ),
            ),
            const SizedBox(height: 12),
            ListTile(
              leading: const Icon(Icons.pin_outlined),
              title: Text('Your code: ${_code ?? '····'}'),
              subtitle: const Text('Share it so friends can find you.'),
            ),
            DiscoverabilityDisclaimerCard(
              language: widget.state.effectiveLanguage,
              checked: _disclaimerAcked,
              onChanged: widget.state.discoverabilityDisclaimerAcked
                  ? null
                  : (v) => setState(() => _disclaimerAcked = v),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _busy || !_disclaimerAcked ? null : _create,
              child: Text(_busy ? 'Creating…' : 'Create my ID'),
            ),
            TextButton(
              onPressed: _busy || !_disclaimerAcked ? null : _skip,
              child: const Text('Skip for now'),
            ),
          ],
        ),
      ),
    );
  }
}
