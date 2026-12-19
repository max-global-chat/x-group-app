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
}
