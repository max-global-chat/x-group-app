import 'package:flutter/services.dart';

/// Voice-guided help content + offline system-TTS seam.
///
/// Scripts ship in English and Hindi (the two full UI
/// translations). For the other supported app languages the
/// Hindi script is used for Marathi/Gujarati/Punjabi/Urdu
/// speakers and English otherwise, while the TTS voice locale
/// still follows the selected language where the phone has
/// that voice installed; if it does not, the UI says so and
/// the text steps remain readable. No network, no cloud voice:
/// Android's on-device TextToSpeech engine only.
class VoiceHelpTopic {
  const VoiceHelpTopic({
    required this.id,
    required this.titleEn,
    required this.titleHi,
    required this.stepsEn,
    required this.stepsHi,
  });
  final String id;
  final String titleEn;
  final String titleHi;
  final List<String> stepsEn;
  final List<String> stepsHi;

  bool _hindiScript(String language) =>
      const {'hi', 'mr', 'gu', 'pa', 'ur'}.contains(language);
  String title(String language) => _hindiScript(language) ? titleHi : titleEn;
  List<String> steps(String language) =>
      _hindiScript(language) ? stepsHi : stepsEn;
}

const voiceHelpTopics = <VoiceHelpTopic>[
  VoiceHelpTopic(
    id: 'reset-password',
    titleEn: 'Reset password (forgot it)',
    titleHi: 'पासवर्ड रीसेट करें (भूल गए हैं)',
    stepsEn: [
      'On the sign-in screen, tap Forgot password below the fields.',
      'Enter your username or email. You will get a reset link or 6-digit code by email, valid for 15 minutes. Check Spam, or tap Resend after 60 seconds.',
      'Set a new password of at least 8 characters.',
      'Important: email reset changes your login password only. To open your encrypted backup and restore your identity, you also need your recovery code. Nobody, including us, can see or show that code here.',
      'Lost both password and recovery code? The old backup cannot be opened. Sign in with Google if you used it, or continue without an account and create a new one.',
    ],
    stepsHi: [
      'साइन-इन स्क्रीन पर, फ़ील्ड के नीचे पासवर्ड भूल गए पर दबाएँ।',
      'अपना यूज़रनेम या ईमेल लिखें। ईमेल पर रीसेट लिंक या 6 अंकों का कोड आएगा, जो 15 मिनट तक चलेगा। स्पैम फ़ोल्डर देखें, या 60 सेकंड बाद फिर भेजें दबाएँ।',
      'कम से कम 8 अक्षरों का नया पासवर्ड बनाएँ।',
      'ध्यान दें: ईमेल रीसेट से सिर्फ लॉगिन पासवर्ड बदलता है। एन्क्रिप्टेड बैकअप खोलने और पहचान वापस पाने के लिए रिकवरी कोड भी चाहिए। वह कोड यहाँ कोई नहीं दिखा सकता, हम भी नहीं।',
      'पासवर्ड और रिकवरी कोड दोनों खो गए? पुराना बैकअप नहीं खुलेगा। अगर Google से साइन इन किया था तो उसी से करें, या बिना खाते के आगे बढ़कर नया खाता बनाएँ।',
    ],
  ),
  VoiceHelpTopic(
    id: 'change-password',
    titleEn: 'Change your password',
    titleHi: 'अपना पासवर्ड बदलें',
    stepsEn: [
      'Open Settings from the home screen.',
      'Tap Account, then Password. If you only see Change password in Settings, tap that.',
      'Type your current password, then your new password of at least 8 characters.',
      'Tap Change. If a new recovery code appears, save it somewhere safe and tap I saved it.',
      'Forgot the current password? Sign out, tap Forgot password, and use your recovery code or email reset. Email reset alone cannot open your encrypted backup.',
    ],
    stepsHi: [
      'होम स्क्रीन से सेटिंग्स खोलें।',
      'खाता पर दबाएँ, फिर पासवर्ड पर दबाएँ। अगर सेटिंग्स में पासवर्ड बदलें दिखे, तो उसी पर दबाएँ।',
      'अपना मौजूदा पासवर्ड लिखें, फिर कम से कम 8 अक्षरों का नया पासवर्ड लिखें।',
      'बदलें पर दबाएँ। अगर नया रिकवरी कोड दिखे, तो उसे सुरक्षित जगह पर रखें और मैंने सहेज लिया पर दबाएँ।',
      'मौजूदा पासवर्ड भूल गए हैं? साइन आउट करें, पासवर्ड भूल गए पर दबाएँ, और रिकवरी कोड या ईमेल रीसेट का उपयोग करें। सिर्फ ईमेल रीसेट से आपका एन्क्रिप्टेड बैकअप नहीं खुलता।',
    ],
  ),
  VoiceHelpTopic(
    id: 'recovery-code',
    titleEn: 'Recovery code',
    titleHi: 'रिकवरी कोड',
    stepsEn: [
      'Your recovery code opens your encrypted backup if you forget your password.',
      'It is shown only once. Save it on paper or in a safe place, never share it with anyone.',
      'To make a new one, open Settings, sign in, and tap New recovery code. The old code stops working.',
      'This is different from the 4-digit settings reset code, which only resets settings.',
    ],
    stepsHi: [
      'अगर आप पासवर्ड भूल जाएँ, तो रिकवरी कोड आपका एन्क्रिप्टेड बैकअप खोलता है।',
      'यह सिर्फ एक बार दिखता है। इसे कागज़ पर या सुरक्षित जगह पर रखें, किसी के साथ साझा न करें।',
      'नया कोड बनाने के लिए सेटिंग्स खोलें, साइन इन करें, और नया रिकवरी कोड पर दबाएँ। पुराना कोड काम करना बंद कर देगा।',
      'यह 4 अंकों वाले सेटिंग्स रीसेट कोड से अलग है, जो सिर्फ सेटिंग्स रीसेट करता है।',
    ],
  ),
  VoiceHelpTopic(
    id: 'notifications-battery',
    titleEn: 'Notifications not arriving',
    titleHi: 'सूचनाएँ नहीं आ रही हैं',
    stepsEn: [
      'Open Settings, then Notifications, and make sure notifications are on.',
      'In phone Settings, open Apps, X Group, Notifications, and allow notifications.',
      'In phone Settings, open Apps, X Group, Battery, and choose Unrestricted, so messages arrive when the app is closed.',
      'Open X Group once, then close it fully and ask a friend to send a test message.',
    ],
    stepsHi: [
      'सेटिंग्स खोलें, फिर सूचनाएँ खोलें, और देखें कि सूचनाएँ चालू हैं।',
      'फ़ोन की सेटिंग्स में ऐप्स, एक्स ग्रुप, सूचनाएँ खोलें और सूचनाओं की अनुमति दें।',
      'फ़ोन की सेटिंग्स में ऐप्स, एक्स ग्रुप, बैटरी खोलें और बिना रोक-टोक चुनें, ताकि ऐप बंद होने पर भी संदेश आएँ।',
      'एक्स ग्रुप एक बार खोलें, फिर पूरी तरह बंद करें और किसी दोस्त से परीक्षण संदेश भेजने को कहें।',
    ],
  ),
  VoiceHelpTopic(
    id: 'username',
    titleEn: 'Username',
    titleHi: 'यूज़रनेम',
    stepsEn: [
      'Open Settings and tap your profile at the top.',
      'Type a username with small letters, numbers or underscore, 3 to 20 characters.',
      'If it is taken, pick one of the suggestions. Your username saves on this phone immediately.',
      'Friends can find you by searching your exact username, with no phone number.',
    ],
    stepsHi: [
      'सेटिंग्स खोलें और ऊपर अपनी प्रोफ़ाइल पर दबाएँ।',
      'छोटे अक्षर, नंबर या अंडरस्कोर वाला यूज़रनेम लिखें, 3 से 20 अक्षर।',
      'अगर वह लिया जा चुका है, तो सुझावों में से एक चुनें। आपका यूज़रनेम इस फ़ोन पर तुरंत सहेजा जाता है।',
      'दोस्त बिना फ़ोन नंबर के आपका सही यूज़रनेम खोजकर आपको पा सकते हैं।',
    ],
  ),
  VoiceHelpTopic(
    id: 'group-create-join',
    titleEn: 'Create or join a group',
    titleHi: 'ग्रुप बनाएँ या जुड़ें',
    stepsEn: [
      'On the home screen, tap the plus button.',
      'To create, tap New group, type a name, add people, then tap Create. You are the admin. A group can have up to 5,000 members.',
      'To join, tap Join with invite link and paste the link, or open the invite link and tap Join Now.',
      'Share a group from Group info, Share. Sharing never shows your own ID.',
    ],
    stepsHi: [
      'होम स्क्रीन पर प्लस बटन दबाएँ।',
      'बनाने के लिए नया ग्रुप दबाएँ, नाम लिखें, लोगों को जोड़ें, फिर बनाएँ दबाएँ। आप एडमिन हैं। एक ग्रुप में 5,000 तक सदस्य हो सकते हैं।',
      'जुड़ने के लिए इनवाइट लिंक से जुड़ें दबाकर लिंक चिपकाएँ, या इनवाइट लिंक खोलकर अभी जुड़ें दबाएँ।',
      'ग्रुप जानकारी से साझा करें। साझा करने से आपकी अपनी आईडी कभी नहीं दिखती।',
    ],
  ),
  VoiceHelpTopic(
    id: 'gallery-toggle',
    titleEn: 'Save photos to gallery',
    titleHi: 'फ़ोटो गैलरी में सहेजें',
    stepsEn: [
      'Open Settings, then Storage and data.',
      'Save to Gallery is on by default: photos and videos also appear in your phone gallery, in the X Group album.',
      'Turn it off if you want media kept private inside the app only. You can still open it in the chat.',
      'You can also change this for one chat in that chat or group info.',
    ],
    stepsHi: [
      'सेटिंग्स खोलें, फिर स्टोरेज और डेटा खोलें।',
      'गैलरी में सहेजें पहले से चालू है: फ़ोटो और वीडियो आपके फ़ोन की गैलरी में एक्स ग्रुप एल्बम में भी दिखते हैं।',
      'अगर मीडिया सिर्फ ऐप के अंदर निजी रखना है, तो इसे बंद कर दें। चैट में आप उसे फिर भी खोल सकते हैं।',
      'किसी एक चैट के लिए यह उसकी चैट या ग्रुप जानकारी में भी बदला जा सकता है।',
    ],
  ),
  VoiceHelpTopic(
    id: 'app-lock',
    titleEn: 'App lock',
    titleHi: 'ऐप लॉक',
    stepsEn: [
      'Open Settings, then Privacy, then App lock.',
      'Set a PIN of 4 to 6 digits, then turn App lock on.',
      'Turn on fingerprint or face unlock if your phone supports it.',
      'Choose how quickly the app locks again after you leave it. Your PIN is stored only on this phone.',
    ],
    stepsHi: [
      'सेटिंग्स खोलें, फिर गोपनीयता, फिर ऐप लॉक खोलें।',
      '4 से 6 अंकों का पिन बनाएँ, फिर ऐप लॉक चालू करें।',
      'अगर आपका फ़ोन समर्थन करता है, तो फ़िंगरप्रिंट या चेहरा अनलॉक चालू करें।',
      'चुनें कि ऐप छोड़ने के बाद वह कितनी जल्दी फिर लॉक हो। आपका पिन सिर्फ इस फ़ोन पर रहता है।',
    ],
  ),
  VoiceHelpTopic(
    id: 'settings-reset-code',
    titleEn: '4-digit settings reset code',
    titleHi: '4 अंकों का सेटिंग्स रीसेट कोड',
    stepsEn: [
      'Open Settings, then Settings reset code.',
      'Set any 4 digits you will remember. You can view or change it later after confirming your fingerprint, app PIN or password.',
      'Entering the code resets settings like theme, language, notifications and gallery saving back to defaults.',
      'It never deletes your chats, identity, account or encryption keys.',
    ],
    stepsHi: [
      'सेटिंग्स खोलें, फिर सेटिंग्स रीसेट कोड खोलें।',
      'कोई भी 4 अंक चुनें जो आपको याद रहें। बाद में फ़िंगरप्रिंट, ऐप पिन या पासवर्ड से पुष्टि करके आप इसे देख या बदल सकते हैं।',
      'कोड डालने से थीम, भाषा, सूचनाएँ और गैलरी में सहेजना जैसी सेटिंग्स पहले जैसी हो जाती हैं।',
      'इससे आपकी चैट, पहचान, खाता या एन्क्रिप्शन कुंजियाँ कभी नहीं मिटतीं।',
    ],
  ),
];

/// TTS locale (BCP-47-ish) for each supported app language.
String ttsLocaleFor(String language) => switch (language) {
  'hi' => 'hi-IN',
  'mr' => 'mr-IN',
  'gu' => 'gu-IN',
  'ta' => 'ta-IN',
  'bn' => 'bn-IN',
  'te' => 'te-IN',
  'kn' => 'kn-IN',
  'ml' => 'ml-IN',
  'pa' => 'pa-IN',
  'ur' => 'ur-PK',
  _ => 'en-IN',
};

abstract interface class VoiceHelpTts {
  /// True when the phone has a voice for [locale].
  Future<bool> languageAvailable(String locale);

  /// Speak one step; completes when it finishes (or is stopped).
  /// Returns false when no voice is available for the locale.
  Future<bool> speak(String text, String locale);
  Future<void> stop();
}

/// Android system TextToSpeech via MainActivity channel.
/// Offline: uses voices already on the phone, downloads nothing.
class SystemVoiceHelpTts implements VoiceHelpTts {
  static const _channel = MethodChannel('dev.xgroup.app/tts');

  @override
  Future<bool> languageAvailable(String locale) async {
    try {
      return await _channel.invokeMethod<bool>('languageAvailable', {
            'locale': locale,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> speak(String text, String locale) async {
    try {
      return await _channel.invokeMethod<bool>('speak', {
            'text': text,
            'locale': locale,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}

class FakeVoiceHelpTts implements VoiceHelpTts {
  FakeVoiceHelpTts({this.available = true});
  bool available;
  final spoken = <(String, String)>[];
  int stops = 0;
  @override
  Future<bool> languageAvailable(String locale) async => available;
  @override
  Future<bool> speak(String text, String locale) async {
    if (!available) return false;
    spoken.add((text, locale));
    return true;
  }

  @override
  Future<void> stop() async => stops++;
}
