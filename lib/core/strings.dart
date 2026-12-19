/// App strings, English + Hindi (slice 8). Key UI surfaces are
/// localized; long-tail copy falls back to English until
/// translated — never machine-mangled. Language choice persists
/// on-device (Settings > Appearance > Language) and also drives
/// MaterialApp locale, so system widgets localize too.
class AppStrings {
  const AppStrings(this.language);
  final String language; // 'en' | 'hi'

  bool get hindi => language == 'hi';

  String get settings => hindi ? 'सेटिंग्स' : 'Settings';
  String get findPeople => hindi ? 'लोग खोजें' : 'Find people';
  String get newGroup => hindi ? 'नया ग्रुप' : 'New group';
  String get joinWithLink =>
      hindi ? 'इनवाइट लिंक से जुड़ें' : 'Join with invite link';
  String get newGroupOrJoin => hindi
      ? 'नया ग्रुप या इनवाइट लिंक से जुड़ें'
      : 'New group or join with invite link';
  String get groupName => hindi ? 'ग्रुप का नाम' : 'Group name';
  String get cancel => hindi ? 'रद्द करें' : 'Cancel';
  String get create => hindi ? 'बनाएँ' : 'Create';
  String get noChats => hindi
      ? 'अभी कोई चैट नहीं — शुरू करने के लिए + दबाएँ।'
      : 'No chats yet — tap + to start.';
  String get youLeftGroup =>
      hindi ? 'आपने यह ग्रुप छोड़ दिया' : 'You left this group';
  String get waitingApproval =>
      hindi ? 'मंज़ूरी का इंतज़ार है' : 'Waiting for approval';
  String get group => hindi ? 'ग्रुप' : 'Group';
  String get directMessage => hindi ? 'सीधा संदेश' : 'Direct message';
  String get savedNotes => hindi ? 'आपके निजी नोट्स' : 'Your private notes';
  String unreadLabel(int count) =>
      hindi ? '$count अपठित संदेश' : '$count unread messages';
  String get appearance => hindi ? 'रूप' : 'Appearance';
  String get languageLabel => hindi ? 'भाषा' : 'Language';
  String get english => 'English';
  String get hindiName => 'हिन्दी';
  String get notifications => hindi ? 'सूचनाएँ' : 'Notifications';
  String get showPreview => hindi
      ? 'सूचनाओं में संदेश का पूर्वावलोकन दिखाएँ'
      : 'Show message preview in notifications';
  String get sound => hindi ? 'ध्वनि' : 'Sound';
  String get vibrate => hindi ? 'कंपन' : 'Vibrate';
  String get privacy => hindi ? 'गोपनीयता' : 'Privacy';
  String get accountRecovery =>
      hindi ? 'खाता और पुनर्प्राप्ति' : 'Account & recovery';
  String get encryption => hindi ? 'एन्क्रिप्शन' : 'Encryption';
  String get helpFeedback =>
      hindi ? 'सहायता और प्रतिक्रिया' : 'Help & feedback';
  String get about => hindi ? 'X Group के बारे में' : 'About X Group';
  String get enterIsSend =>
      hindi ? 'Enter दबाने से संदेश भेजें' : 'Enter is send';
  String get systemDefault => hindi ? 'सिस्टम डिफ़ॉल्ट' : 'System default';
  String get light => hindi ? 'हल्का' : 'Light';
  String get dark => hindi ? 'गहरा' : 'Dark';
  String get textSize => hindi ? 'अक्षर आकार' : 'Text size';
  String get textSizeHint => hindi
      ? 'फ़ोन की सेटिंग के साथ मिलकर काम करता है'
      : 'Works together with your phone setting';

  // Chat UI (composer / attach sheet / wallpaper).
  String get message => hindi ? 'संदेश' : 'Message';
  String get searchChats => hindi ? 'चैट खोजें' : 'Search chats';
  String get attach => hindi ? 'संलग्न करें' : 'Attach';
  String get emoji => hindi ? 'इमोजी' : 'Emoji';
  String get gallery => hindi ? 'गैलरी' : 'Gallery';
  String get camera => hindi ? 'कैमरा' : 'Camera';
  String get location => hindi ? 'स्थान' : 'Location';
  String get contact => hindi ? 'संपर्क' : 'Contact';
  String get document => hindi ? 'दस्तावेज़' : 'Document';
  String get poll => hindi ? 'पोल' : 'Poll';
  String get event => hindi ? 'इवेंट' : 'Event';
  String get stickers => hindi ? 'स्टिकर' : 'Stickers';
  String get recentMedia => hindi ? 'हाल का मीडिया' : 'Recent media';
  String get wallpaper => hindi ? 'वॉलपेपर' : 'Wallpaper';
  String get wallpaperDoodle => hindi ? 'डूडल' : 'Doodle';
  String get wallpaperPlain => hindi ? 'सादा' : 'Plain';
  String get wallpaperMarigold => hindi ? 'गेंदा' : 'Marigold';
  String get today => hindi ? 'आज' : 'Today';
  String get yesterday => hindi ? 'कल' : 'Yesterday';
  String get members => hindi ? 'सदस्य' : 'Members';
  String get media => hindi ? 'मीडिया' : 'Media';
  String attachPlaceholderBody(String label) =>
      hindi ? '$label यहीं खुलेगा।' : '$label will open here.';

  // Account / password clarity (19 Dec user confusion: OTP?).
  String get accountOptional => hindi
      ? 'खाता वैकल्पिक है। बिना खाते के भी X Group चलता है।'
      : 'An account is optional. X Group works without one.';
  String get passwordExplains => hindi
      ? 'पासवर्ड आपके एन्क्रिप्टेड बैकअप को खोलता है, ताकि ऐप '
            'डिलीट करने या नया फ़ोन लेने पर आपकी पहचान वापस मिले। '
            'सर्वर आपका बैकअप पढ़ नहीं सकता।'
      : 'Your password opens your encrypted backup, so your '
            'identity comes back if you delete the app or change '
            'phones. The server cannot read the backup.';
  String get noOtp => hindi
      ? 'कोई OTP या ईमेल नहीं आता। पासवर्ड भूल जाएँ तो सिर्फ़ '
            'रिकवरी कोड काम करता है — वह खाता बनाते समय एक बार '
            'दिखाया जाता है। उसे सुरक्षित रखें।'
      : 'No OTP or email is sent. If you forget your password, '
            'only your recovery code works — it is shown once when '
            'you create the account. Keep it safe.';
  String get createSteps => hindi
      ? '1) यूज़रनेम चुनें  2) पासवर्ड बनाएँ (8+ अक्षर)  '
            '3) रिकवरी कोड सुरक्षित रखें'
      : '1) Pick a username  2) Make a password (8+ characters)  '
            '3) Save the recovery code';
  String get forgotGuidance => hindi
      ? 'यूज़रनेम, रिकवरी कोड और नया पासवर्ड डालें। OTP नहीं आएगा। '
            'पासवर्ड और कोड दोनों खो जाएँ तो बैकअप नहीं खुलेगा — '
            'फिर नया खाता/पहचान बनानी होगी।'
      : 'Enter your username, recovery code and a new password. '
            'No OTP will arrive. If you lose both password and '
            'code, the backup cannot be opened — you would start '
            'with a new account/identity.';
  String usernameSaved(String u) =>
      hindi ? '@$u सुरक्षित हो गया है।' : '@$u is saved.';
  String usernamePending(String u) => hindi
      ? '@$u इस फ़ोन पर सुरक्षित है; ऑनलाइन होते ही दावा किया जाएगा।'
      : '@$u is saved on this phone; it will be claimed when '
            'you are back online.';
  String usernameTaken(String u) => hindi
      ? '@$u पहले से लिया हुआ है। दूसरा नाम चुनें — यह नाम इस '
            'फ़ोन पर दिखता रहेगा ताकि आप बदल सकें।'
      : '@$u is already taken. Pick another — this name stays '
            'filled in here so you can change it.';
}
