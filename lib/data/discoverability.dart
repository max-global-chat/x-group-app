/// Mandatory discoverability: every X Group identity is listed
/// in people search. There is no opt-out — the only choice the
/// UI offers is acknowledging the disclaimer below (once, on
/// setup for new users and as a one-time notice for existing
/// users who predate the rule).
///
/// The copy lives here as EN/HI constants so onboarding, the
/// existing-user notice and Privacy all say exactly the same
/// thing. Other UI languages fall back to English for this
/// notice (never a guessed translation of a legal-style text).
abstract final class DiscoverabilityDisclaimer {
  /// Persisted acknowledgement flag ('1' once acknowledged).
  /// Settings reset and backup/restore preserve it: the notice
  /// is one-time per identity, not per settings state.
  static const ackSettingKey = 'discoverability_disclaimer_ack_v1';

  /// Legacy opt-out setting. Kept only so migration can force
  /// it to '1'; nothing may write '0' any more.
  static const findableSettingKey = 'directory_findable';
  static const publishStateSettingKey = 'directory_publish_state';

  static const titleEn = 'Everyone can find you on X Group';
  static const titleHi = 'X Group पर हर कोई आपको खोज सकता है';

  static const bodyEn =
      'Your name, @username and code are always listed in '
      'people search, so anyone on X Group can find you and '
      'start a chat. This is always on and cannot be turned '
      'off. Your phone number is never shown, and your chats '
      'stay end-to-end encrypted. You can block or report '
      'anyone who messages you.';

  static const bodyHi =
      'आपका नाम, @username और कोड हमेशा लोगों की खोज में '
      'दिखेंगे, इसलिए X Group पर कोई भी आपको खोजकर चैट '
      'शुरू कर सकता है। यह हमेशा चालू रहता है और इसे बंद '
      'नहीं किया जा सकता। आपका फ़ोन नंबर कभी नहीं दिखता, '
      'और आपकी चैट एंड-टू-एंड एन्क्रिप्टेड रहती हैं। जो भी '
      'आपको संदेश भेजे, आप उसे ब्लॉक या रिपोर्ट कर सकते हैं।';

  static const ackLabelEn =
      'I understand that everyone on X Group can find me '
      'by my name, @username or code.';
  static const ackLabelHi =
      'मैं समझता/समझती हूँ कि X Group पर हर कोई मुझे मेरे '
      'नाम, @username या कोड से खोज सकता है।';

  static const alwaysOnEn =
      'Always on — everyone on X Group can find you by name, '
      '@username or code. This cannot be turned off.';
  static const alwaysOnHi =
      'हमेशा चालू — X Group पर हर कोई आपको नाम, @username '
      'या कोड से खोज सकता है। इसे बंद नहीं किया जा सकता।';

  static const continueEn = 'Continue';
  static const continueHi = 'जारी रखें';

  static bool _isHindi(String? language) => language == 'hi';

  static String title(String? language) =>
      _isHindi(language) ? titleHi : titleEn;
  static String body(String? language) => _isHindi(language) ? bodyHi : bodyEn;
  static String ackLabel(String? language) =>
      _isHindi(language) ? ackLabelHi : ackLabelEn;
  static String alwaysOn(String? language) =>
      _isHindi(language) ? alwaysOnHi : alwaysOnEn;
  static String continueLabel(String? language) =>
      _isHindi(language) ? continueHi : continueEn;

  /// One-time notice rule for existing users: anyone who
  /// already has an identity on this phone (setup done, a
  /// confirmed @username/account, or existing chats) and has
  /// not yet acknowledged sees the notice once, at that gate
  /// on open. A username draft being typed is not an existing
  /// identity and must never trigger it mid-entry. Brand-new
  /// users acknowledge inside ID setup instead, so they are
  /// not gated twice; if they skip setup, they become
  /// "existing" and the notice applies.
  static bool needsOneTimeNotice({
    required bool acknowledged,
    required bool hasExistingIdentity,
  }) => !acknowledged && hasExistingIdentity;
}
