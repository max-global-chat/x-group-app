import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import 'dart:async';

import '../../app/app_state.dart';
import '../../data/account_service.dart';
import '../../data/auth/profile_photo.dart';
import '../../data/voice_help.dart';
import '../privacy/discoverability_disclaimer.dart';
import 'handle_card.dart';
import '../group/group_avatar.dart' show cachedDataUrlBytes;
import 'sign_in_screen.dart';
import 'voice_guidance.dart';

/// Voice-guide steps for first-open ID setup, in field order.
const setupIdGuideSteps = <VoiceGuideStep>[
  VoiceGuideStep(
    id: 'name',
    titleEn: 'Your name',
    titleHi: 'आपका नाम',
    bodyEn:
        'Type the name friends will see. People can always '
        'find you by searching this name or your username.',
    bodyHi:
        'वह नाम लिखें जो दोस्त देखेंगे। लोग इस नाम या आपके '
        'यूज़रनेम को खोजकर आपको हमेशा पा सकेंगे।',
  ),
  VoiceGuideStep(
    id: 'username',
    titleEn: 'Choose a username',
    titleHi: 'यूज़रनेम चुनें',
    bodyEn:
        'Pick a unique username, 3 to 20 characters: small '
        'letters, numbers, dots or underscores. It saves on '
        'this phone immediately.',
    bodyHi:
        'एक अनोखा यूज़रनेम चुनें, 3 से 20 अक्षर: छोटे अक्षर, '
        'नंबर, बिंदु या अंडरस्कोर। यह इस फ़ोन पर तुरंत '
        'सहेजा जाता है।',
  ),
  VoiceGuideStep(
    id: 'code',
    titleEn: 'Your code',
    titleHi: 'आपका कोड',
    bodyEn:
        'This is your 4-character code. Share it so friends '
        'can find you. Your name, username and code always '
        'stay visible when someone searches for you.',
    bodyHi:
        'यह आपका 4 अक्षरों का कोड है। दोस्तों को दें ताकि वे '
        'आपको पा सकें। कोई आपको खोजे तो आपका नाम, यूज़रनेम '
        'और कोड हमेशा दिखते हैं।',
  ),
  VoiceGuideStep(
    id: 'disclaimer',
    titleEn: 'Please understand first',
    titleHi: 'शुरू करने से पहले समझें',
    bodyEn: disclaimerEn,
    bodyHi: disclaimerHi,
  ),
];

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
                  : MemoryImage(cachedDataUrlBytes(photo) ?? Uint8List(0)),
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
  const SetupIdScreen({
    super.key,
    required this.state,
    required this.onDone,
    this.tts,
  });
  final AppState state;
  final VoidCallback onDone;

  /// Injectable for tests; defaults to offline system TTS.
  final VoiceHelpTts? tts;
  @override
  State<SetupIdScreen> createState() => _SetupIdScreenState();
}

class _SetupIdScreenState extends State<SetupIdScreen> {
  final _name = TextEditingController();
  final _username = TextEditingController();
  Timer? _debounce;
  bool _busy = false;
  bool? _available;

  /// Voice guidance; language is chosen before any field.
  late final VoiceGuideController _guide = VoiceGuideController(
    steps: setupIdGuideSteps,
    tts: widget.tts,
  );
  final _nameFocus = FocusNode();
  final _usernameFocus = FocusNode();

  /// Disclaimer acknowledgement, required to create the ID.
  /// Skipping creates nothing and needs no acknowledgement.
  bool _disclaimerAck = false;

  String get _guideLanguage =>
      _guide.language ?? (widget.state.language == 'hi' ? 'hi' : 'en');
  String? _error;
  String? _code;

  @override
  void initState() {
    super.initState();
    final profile = widget.state.profile;
    if (profile.displayName != 'You') _name.text = profile.displayName;
    _username.text = widget.state.effectiveUsername ?? '';
    _disclaimerAck = widget.state.discoverabilityDisclaimerAcked;
    _nameFocus.addListener(() => _guideField('name', _nameFocus));
    _usernameFocus.addListener(() => _guideField('username', _usernameFocus));
    unawaited(
      widget.state.ensureProfileCode().then((code) {
        if (mounted) setState(() => _code = code);
      }),
    );
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _guide.dispose();
    _nameFocus.dispose();
    _usernameFocus.dispose();
    _name.dispose();
    _username.dispose();
    super.dispose();
  }

  void _guideField(String stepId, FocusNode node) {
    if (!node.hasFocus || _guide.language == null) return;
    unawaited(_guide.goTo(stepId));
  }

  Future<void> _chooseGuideLanguage(String language) async {
    try {
      await widget.state.setLanguage(language);
    } catch (_) {
      // Guidance language still applies on this screen.
    }
    if (!mounted) return;
    // Rebuild so fields replace the language cards; the
    // controller alone only rebuilds the guidance panel.
    setState(() {});
    await _guide.chooseLanguage(language);
    if (mounted) setState(() {});
  }

  void _onDisclaimerAck(bool value) {
    setState(() => _disclaimerAck = value);
    if (_guide.language != null) unawaited(_guide.goTo('disclaimer'));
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
    if (_busy || !_disclaimerAck) return;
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
      // Always discoverable by name/@username (21 Dec rule):
      // no hide-completely opt-out. The disclaimer above says
      // so before the ID is created.
      await widget.state.acknowledgeDiscoverabilityDisclaimer();
      await widget.state.setPrivacy(findable: true);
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
    if (!_disclaimerAck) return;
    await widget.state.acknowledgeDiscoverabilityDisclaimer();
    await widget.state.markIdentitySetupDone();
    if (mounted) widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    // Language first: no fields until Hindi/English is chosen.
    final needsLanguage = _guide.language == null;
    return Scaffold(
      bottomNavigationBar: needsLanguage
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: VoiceGuidancePanel(
                  controller: _guide,
                  keyPrefix: 'setupid',
                ),
              ),
            ),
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
              'you by name, @username or your code.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            if (needsLanguage)
              VoiceLanguageCards(
                keyPrefix: 'setupid',
                onChoose: (language) =>
                    unawaited(_chooseGuideLanguage(language)),
              )
            else ...[
              TextField(
                key: const Key('setupid-name'),
                controller: _name,
                focusNode: _nameFocus,
                maxLength: 30,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(labelText: 'Your name'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('setupid-username'),
                controller: _username,
                focusNode: _usernameFocus,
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
                subtitle: const Text(
                  'Share it so friends can find you. Your name, '
                  '@username and code always stay visible when '
                  'someone searches for you — you can restrict '
                  'your profile photo, not your ID.',
                ),
                onTap: () => unawaited(_guide.goTo('code')),
              ),
              const SizedBox(height: 12),
              DisclaimerAck(
                language: _guideLanguage,
                value: _disclaimerAck,
                onChanged: _onDisclaimerAck,
                checkboxKey: const Key('setupid-disclaimer-ack'),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              const SizedBox(height: 20),
              if (_available == false ||
                  widget.state.usernameStatus == 'taken') ...[
                Text(
                  _guideLanguage == 'hi'
                      ? 'अगर यह यूज़रनेम आपका है, तो नई ID न बनाएँ — साइन इन करके अपनी पुरानी ID वापस लाएँ।'
                      : 'If this username is yours, do not create a new ID — sign in to restore your existing ID.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
              ],
              OutlinedButton(
                key: const Key('setupid-restore'),
                onPressed: _busy
                    ? null
                    : () async {
                        final restored = await Navigator.of(context).push<bool>(
                          MaterialPageRoute<bool>(
                            builder: (_) => SignInScreen(state: widget.state),
                          ),
                        );
                        if (restored == true && mounted) widget.onDone();
                      },
                child: Text(
                  _guideLanguage == 'hi'
                      ? 'मेरा अकाउंट पहले से है — ID वापस लाएँ'
                      : 'I already have an account — restore my ID',
                ),
              ),
              const SizedBox(height: 12),
              FilledButton(
                key: const Key('setupid-create'),
                onPressed: _busy || !_disclaimerAck ? null : _create,
                child: Text(_busy ? 'Creating…' : 'Create my ID'),
              ),
            ],
            TextButton(
              onPressed: _busy || !_disclaimerAck ? null : _skip,
              child: const Text('Skip for now'),
            ),
          ],
        ),
      ),
    );
  }
}
