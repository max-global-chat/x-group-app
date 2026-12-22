import 'voice_help.dart';

/// Chat-style help: keyword matching (English, Hindi and
/// Hinglish) from free text to a help topic. Pure and offline.
/// Codes are never shown in help chat. There is no
/// recovery-code UI; "recovery" questions land on the
/// reset-password topic (sign in with the same Google/email).
/// The 4-digit settings code is viewable only behind its
/// gate in Settings.
const helpChatKeywords = <String, List<String>>{
  'reset-password': [
    'reset password',
    'forgot password',
    'password reset',
    'password bhool',
    'password bhul',
    'पासवर्ड भूल',
    'पासवर्ड रीसेट',
    'new password',
    'naya password',
    'recovery code',
    'recovery',
    'रिकवरी कोड',
    'रिकवरी',
    'backup code',
    'code kho',
    'code gum',
  ],
  'change-password': [
    'change password',
    'password change',
    'password badal',
    'पासवर्ड बदल',
    'पासवर्ड',
    'password',
  ],
  'settings-reset-code': [
    '4 digit',
    '4-digit',
    'settings code',
    'settings reset',
    'reset code',
    '4 अंक',
    'सेटिंग्स कोड',
    'सेटिंग्स रीसेट',
  ],
  'notifications-battery': [
    'notification',
    'notifications',
    'सूचना',
    'सूचनाएँ',
    'message nahi aa',
    'messages not coming',
    'battery',
    'alert nahi',
    'नोटिफिकेशन',
  ],
  'username': [
    'username',
    'user name',
    'यूज़रनेम',
    'यूजरनेम',
    '@',
    'naam badal',
    'name change',
  ],
  'group-create-join': [
    'group',
    'ग्रुप',
    'join',
    'invite link',
    'जुड़ना',
    'जुड़ें',
  ],
  'gallery-toggle': [
    'gallery',
    'गैलरी',
    'photo save',
    'photos save',
    'media save',
    'फोटो सेव',
    'फ़ोटो सहेज',
  ],
  'app-lock': [
    'app lock',
    'ऐप लॉक',
    'pin',
    'पिन',
    'fingerprint',
    'फिंगरप्रिंट',
    'lock',
  ],
};

/// Best topic id for free text, or null (= "other").
/// Longer keyword wins, so "reset password" beats "password"
/// and "settings reset code" beats "reset code" phrases.
String? matchHelpTopic(String text) {
  final t = text.toLowerCase().trim();
  if (t.isEmpty) return null;
  String? best;
  var bestLen = 0;
  for (final entry in helpChatKeywords.entries) {
    for (final kw in entry.value) {
      if (t.contains(kw) && kw.length > bestLen) {
        best = entry.key;
        bestLen = kw.length;
      }
    }
  }
  return best;
}

VoiceHelpTopic? helpTopicById(String id) {
  for (final t in voiceHelpTopics) {
    if (t.id == id) return t;
  }
  return null;
}
