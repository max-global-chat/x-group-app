import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_state.dart';
import '../../data/settings_reset_code.dart';

/// Settings > Settings reset code.
///
/// A user-chosen 4-digit code that resets SETTINGS ONLY to
/// defaults (theme, language, notifications, privacy toggles,
/// gallery/auto-download…). It never touches identity,
/// account, chats, groups, media or encryption keys — that is
/// stated on every dialog here, because users must not confuse
/// it with the account recovery code. Viewing/changing the
/// code requires biometric, app-lock PIN or account password
/// confirmation first.
class SettingsResetSection extends StatelessWidget {
  const SettingsResetSection({super.key, required this.state});
  final AppState state;

  bool get _hindi => state.effectiveLanguage == 'hi';

  @override
  Widget build(BuildContext context) {
    final set = state.settingsResetCodeSet;
    return ListTile(
      key: const Key('settings-reset-code-tile'),
      leading: const Icon(Icons.restart_alt),
      title: Text(
        _hindi
            ? 'सेटिंग्स रीसेट कोड (4 अंक)'
            : 'Settings reset code (4 digits)',
      ),
      subtitle: Text(
        set
            ? (_hindi
                  ? 'कोड बना है। सेटिंग्स पहले जैसी करने, कोड देखने '
                        'या बदलने के लिए दबाएँ। चैट/खाता नहीं मिटता।'
                  : 'Code is set. Tap to reset settings, view or '
                        'change the code. Chats/account are never deleted.')
            : (_hindi
                  ? '4 अंकों का कोड बनाएँ जिससे सेटिंग्स पहले जैसी हो '
                        'जाएँ। चैट/खाता नहीं मिटता।'
                  : 'Set a 4-digit code to reset settings to '
                        'defaults. Chats/account are never deleted.'),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _open(context),
    );
  }

  void _snack(BuildContext context, String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _open(BuildContext context) async {
    if (!state.settingsResetCodeSet) {
      await _setCode(context, firstTime: true);
      return;
    }
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.restart_alt),
              title: Text(
                _hindi
                    ? 'सेटिंग्स पहले जैसी करें'
                    : 'Reset settings to defaults',
              ),
              subtitle: Text(
                _hindi
                    ? 'अपना 4 अंकों का कोड डालें'
                    : 'Enter your 4-digit code',
              ),
              onTap: () => Navigator.pop(context, 'reset'),
            ),
            ListTile(
              leading: const Icon(Icons.visibility_outlined),
              title: Text(_hindi ? 'मेरा कोड देखें' : 'View my code'),
              subtitle: Text(
                _hindi
                    ? 'पहले फ़िंगरप्रिंट / ऐप पिन / पासवर्ड से पुष्टि'
                    : 'Confirm with fingerprint, app PIN or password first',
              ),
              onTap: () => Navigator.pop(context, 'view'),
            ),
            ListTile(
              leading: const Icon(Icons.pin_outlined),
              title: Text(_hindi ? 'कोड बदलें' : 'Change code'),
              onTap: () => Navigator.pop(context, 'change'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !context.mounted) return;
    switch (action) {
      case 'reset':
        await _reset(context);
      case 'view':
        await _view(context);
      case 'change':
        if (await _confirmIdentity(context) && context.mounted) {
          await _setCode(context, firstTime: false);
        }
    }
  }

  /// Biometric (if enabled+available) → app-lock PIN →
  /// account password. If none is available, guide the user to
  /// set an app PIN first instead of showing the code freely.
  Future<bool> _confirmIdentity(BuildContext context) async {
    final lock = state.appLock;
    if (lock.biometricEnabled && await lock.biometrics.available) {
      if (await lock.authenticateOnce()) return true;
      if (!context.mounted) return false;
    }
    if (lock.hasPin) {
      if (!context.mounted) return false;
      final pin = await _askSecret(
        context,
        title: _hindi ? 'ऐप पिन डालें' : 'Enter app PIN',
        label: _hindi ? 'ऐप लॉक पिन' : 'App-lock PIN',
        numeric: true,
      );
      if (pin == null) return false;
      final ok = await lock.verifyPin(pin);
      if (!ok && context.mounted) {
        final left = await lock.lockoutSecondsLeft();
        if (!context.mounted) return ok;
        _snack(
          context,
          left > 0
              ? 'Too many tries. Wait $left seconds.'
              : (_hindi ? 'गलत पिन।' : 'Wrong PIN.'),
        );
      }
      return ok;
    }
    if (state.accountUsername != null) {
      if (!context.mounted) return false;
      final password = await _askSecret(
        context,
        title: _hindi ? 'पासवर्ड डालें' : 'Enter account password',
        label: _hindi ? 'पासवर्ड' : 'Password',
      );
      if (password == null) return false;
      final ok = state.confirmAccountPassword(password);
      if (!ok && context.mounted) {
        _snack(
          context,
          _hindi
              ? 'पासवर्ड मेल नहीं खाया। फिर साइन इन करें या ऐप पिन बनाएँ।'
              : 'Password did not match. Sign in again, or set '
                    'an app PIN in Privacy.',
        );
      }
      return ok;
    }
    if (context.mounted) {
      _snack(
        context,
        _hindi
            ? 'पहले गोपनीयता में ऐप पिन बनाएँ, फिर कोड देख सकेंगे।'
            : 'Set an app PIN in Privacy first, then you can '
                  'view your code.',
      );
    }
    return false;
  }

  Future<String?> _askSecret(
    BuildContext context, {
    required String title,
    required String label,
    bool numeric = false,
  }) async {
    final controller = TextEditingController();
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          obscureText: true,
          autofocus: true,
          keyboardType: numeric ? TextInputType.number : null,
          decoration: InputDecoration(labelText: label),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_hindi ? 'रद्द करें' : 'Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(_hindi ? 'पुष्टि करें' : 'Confirm'),
          ),
        ],
      ),
    );
    controller.clear();
    return value;
  }

  Future<void> _setCode(BuildContext context, {required bool firstTime}) async {
    final first = TextEditingController();
    final second = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          firstTime
              ? (_hindi ? '4 अंकों का कोड बनाएँ' : 'Set your 4-digit code')
              : (_hindi ? 'नया 4 अंकों का कोड' : 'New 4-digit code'),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _hindi
                  ? 'यह कोड सिर्फ सेटिंग्स पहले जैसी करता है। आपकी '
                        'चैट, पहचान, खाता और एन्क्रिप्शन कभी नहीं मिटते।'
                  : 'This code resets settings only. Your chats, '
                        'identity, account and encryption are never deleted.',
            ),
            TextField(
              key: const Key('reset-code-new'),
              controller: first,
              obscureText: true,
              autofocus: true,
              keyboardType: TextInputType.number,
              maxLength: 4,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: _hindi ? '4 अंक' : '4 digits',
                counterText: '',
              ),
            ),
            TextField(
              key: const Key('reset-code-confirm'),
              controller: second,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 4,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: _hindi ? 'फिर से वही 4 अंक' : 'Same 4 digits again',
                counterText: '',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(_hindi ? 'रद्द करें' : 'Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(_hindi ? 'सहेजें' : 'Save'),
          ),
        ],
      ),
    );
    final code = first.text;
    final again = second.text;
    first.clear();
    second.clear();
    if (ok != true || !context.mounted) return;
    if (!SettingsResetCodeService.isValidCode(code) || code != again) {
      _snack(
        context,
        _hindi
            ? 'दोनों बार एक ही 4 अंक डालें।'
            : 'Enter the same 4 digits twice.',
      );
      return;
    }
    await state.setSettingsResetCode(code);
    if (context.mounted) {
      _snack(
        context,
        _hindi
            ? 'कोड सहेजा गया। सेटिंग्स में कभी भी देख/बदल सकते हैं।'
            : 'Code saved. View or change it any time in Settings.',
      );
    }
  }

  Future<void> _view(BuildContext context) async {
    if (!await _confirmIdentity(context) || !context.mounted) return;
    final code = await state.settingsResetCode.viewCode();
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          _hindi ? 'आपका सेटिंग्स रीसेट कोड' : 'Your settings reset code',
        ),
        content: Text(
          code == null
              ? (_hindi
                    ? 'कोड पढ़ा नहीं जा सका। नया कोड बनाएँ।'
                    : 'The code could not be read. Set a new code.')
              : '$code\n\n${_hindi ? 'यह सिर्फ सेटिंग्स रीसेट करता है। किसी के साथ साझा न करें।' : 'It resets settings only. Do not share it.'}',
          style: const TextStyle(fontSize: 20, letterSpacing: 2),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_hindi ? 'ठीक है' : 'OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _reset(BuildContext context) async {
    final left = await state.settingsResetCode.lockoutSecondsLeft();
    if (left > 0) {
      if (context.mounted) {
        _snack(context, 'Too many tries. Wait $left seconds.');
      }
      return;
    }
    if (!context.mounted) return;
    final controller = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_hindi ? 'सेटिंग्स पहले जैसी करें?' : 'Reset settings?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _hindi
                  ? 'थीम, भाषा, सूचनाएँ, गोपनीयता और गैलरी सेटिंग्स '
                        'पहले जैसी हो जाएँगी। चैट, पहचान, खाता और '
                        'एन्क्रिप्शन बिल्कुल नहीं बदलेंगे।'
                  : 'Theme, language, notifications, privacy and '
                        'gallery settings return to defaults. Chats, '
                        'identity, account and encryption do not change.',
            ),
            TextField(
              key: const Key('reset-code-enter'),
              controller: controller,
              obscureText: true,
              autofocus: true,
              keyboardType: TextInputType.number,
              maxLength: 4,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                labelText: _hindi ? 'आपका 4 अंकों का कोड' : 'Your 4-digit code',
                counterText: '',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(_hindi ? 'रद्द करें' : 'Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(_hindi ? 'रीसेट करें' : 'Reset'),
          ),
        ],
      ),
    );
    final code = controller.text;
    controller.clear();
    if (ok != true || !context.mounted) return;
    if (!await state.settingsResetCode.verify(code)) {
      if (context.mounted) {
        final wait = await state.settingsResetCode.lockoutSecondsLeft();
        if (!context.mounted) return;
        _snack(
          context,
          wait > 0
              ? 'Wrong code. Too many tries — wait $wait seconds.'
              : (_hindi
                    ? 'गलत कोड। कुछ नहीं बदला।'
                    : 'Wrong code. Nothing changed.'),
        );
      }
      return;
    }
    await state.resetSettingsToDefaults();
    if (context.mounted) {
      _snack(
        context,
        _hindi
            ? 'सेटिंग्स पहले जैसी हो गईं। चैट और खाता सुरक्षित हैं।'
            : 'Settings reset. Your chats and account are untouched.',
      );
    }
  }
}
