import 'package:intl/intl.dart';

part 'core_translations.dart';

class LanguageOption {
  const LanguageOption(this.code, this.englishName, this.nativeName);
  final String code;
  final String englishName;
  final String nativeName;
}

const appLanguages = <LanguageOption>[
  LanguageOption('en', 'English', 'English'),
  LanguageOption('hi', 'Hindi', 'हिन्दी'),
  LanguageOption('mr', 'Marathi', 'मराठी'),
  LanguageOption('gu', 'Gujarati', 'ગુજરાતી'),
  LanguageOption('ta', 'Tamil', 'தமிழ்'),
  LanguageOption('bn', 'Bangla', 'বাংলা'),
  LanguageOption('te', 'Telugu', 'తెలుగు'),
  LanguageOption('kn', 'Kannada', 'ಕನ್ನಡ'),
  LanguageOption('ml', 'Malayalam', 'മലയാളം'),
  LanguageOption('pa', 'Punjabi', 'ਪੰਜਾਬੀ'),
  LanguageOption('ur', 'Urdu', 'اردو'),
];
const supportedLanguageCodes = {
  'en',
  'hi',
  'mr',
  'gu',
  'ta',
  'bn',
  'te',
  'kn',
  'ml',
  'pa',
  'ur',
};

/// App strings, English + Hindi (slice 8). Key UI surfaces are
/// localized; long-tail copy falls back to English until
/// translated — never machine-mangled. Language choice persists
/// on-device (Settings > Appearance > Language) and also drives
/// MaterialApp locale, so system widgets localize too.
class AppStrings {
  const AppStrings(this.language);
  final String language; // 'en' | 'hi'

  bool get hindi => language == 'hi';
  String core(String key, String fallback) =>
      coreTranslations[language]?[key] ?? fallback;

  String get settings => core('settings', hindi ? 'सेटिंग्स' : 'Settings');
  String get findPeople => hindi ? 'लोग खोजें' : 'Find people';
  String get newGroup => hindi ? 'नया ग्रुप' : 'New group';
  String get joinWithLink =>
      hindi ? 'इनवाइट लिंक से जुड़ें' : 'Join with invite link';
  String get newGroupOrJoin => hindi
      ? 'नया ग्रुप या इनवाइट लिंक से जुड़ें'
      : 'New group or join with invite link';
  String get groupName => hindi ? 'ग्रुप का नाम' : 'Group name';
  String get cancel => core('cancel', hindi ? 'रद्द करें' : 'Cancel');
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
  String get languageLabel => core('language', hindi ? 'भाषा' : 'Language');
  String get english => 'English';
  String get hindiName => 'हिन्दी';
  String get tools => core('tools', 'Tools');
  String get notifications =>
      core('notifications', hindi ? 'सूचनाएँ' : 'Notifications');
  String get showPreview => hindi
      ? 'सूचनाओं में संदेश का पूर्वावलोकन दिखाएँ'
      : 'Show message preview in notifications';
  String get sound => hindi ? 'ध्वनि' : 'Sound';
  String get vibrate => hindi ? 'कंपन' : 'Vibrate';
  String get privacy => core('privacy', hindi ? 'गोपनीयता' : 'Privacy');
  String get accountRecovery =>
      hindi ? 'खाता और पुनर्प्राप्ति' : 'Account & recovery';
  String get encryption => hindi ? 'एन्क्रिप्शन' : 'Encryption';
  String get helpFeedback => core(
    'help_feedback',
    hindi ? 'सहायता और प्रतिक्रिया' : 'Help & feedback',
  );
  String get about =>
      core('about', hindi ? 'X Group के बारे में' : 'About X Group');
  String get enterIsSend => core(
    'enter_is_send',
    hindi ? 'Enter दबाने से संदेश भेजें' : 'Enter is send',
  );
  String get systemDefault => hindi ? 'सिस्टम डिफ़ॉल्ट' : 'System default';
  String get light => hindi ? 'हल्का' : 'Light';
  String get dark => hindi ? 'गहरा' : 'Dark';
  String get textSize => hindi ? 'अक्षर आकार' : 'Text size';
  String get textSizeHint => hindi
      ? 'फ़ोन की सेटिंग के साथ मिलकर काम करता है'
      : 'Works together with your phone setting';

  // Chat UI (composer / attach sheet / wallpaper).
  String get message => core('message', hindi ? 'संदेश' : 'Message');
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
  String get members => core('members', hindi ? 'सदस्य' : 'Members');
  String get media => core('media', hindi ? 'मीडिया' : 'Media');

  // ---- Main flows (nav / chips / menus / banners / actions).
  // Hindi covers these surfaces end to end; long-tail copy
  // (admin, diagnostics, help articles) still falls back.
  String get chats => core('chats', hindi ? 'चैट' : 'Chats');
  String get status => core('status', hindi ? 'स्टेटस' : 'Status');
  String get all => hindi ? 'सभी' : 'All';
  String get unread => hindi ? 'अपठित' : 'Unread';
  String get groups => core('groups', hindi ? 'ग्रुप' : 'Groups');
  String get dms => hindi ? 'सीधे संदेश' : 'DMs';
  String get favorites => hindi ? 'पसंदीदा' : 'Favorites';
  String get archived => hindi ? 'संग्रहित' : 'Archived';
  String get pinChat => hindi ? 'चैट पिन करें' : 'Pin chat';
  String get unpinChat => hindi ? 'पिन हटाएँ' : 'Unpin chat';
  String get archive => hindi ? 'संग्रहित करें' : 'Archive';
  String get unarchive => hindi ? 'संग्रह से निकालें' : 'Unarchive';
  String get addToFolder => hindi ? 'फ़ोल्डर में जोड़ें' : 'Add to folder';
  String folderNamed(String name) => hindi ? 'फ़ोल्डर: $name' : 'Folder: $name';
  String get favorite => hindi ? 'पसंदीदा बनाएँ' : 'Favorite';
  String get removeFromFavorites =>
      hindi ? 'पसंदीदा से हटाएँ' : 'Remove from favorites';
  String get mute => hindi ? 'म्यूट करें' : 'Mute';
  String get unmute => hindi ? 'म्यूट हटाएँ' : 'Unmute';
  String get lockChat => hindi ? 'चैट लॉक करें' : 'Lock chat';
  String get unlockChat => hindi ? 'चैट अनलॉक करें' : 'Unlock chat';
  String get hiddenBehindPin =>
      hindi ? 'आपके PIN के पीछे छिपी' : 'Hidden behind your PIN';
  String get block => hindi ? 'ब्लॉक करें' : 'Block';
  String get unblock => hindi ? 'अनब्लॉक करें' : 'Unblock';
  String get folder => hindi ? 'फ़ोल्डर' : 'Folder';
  String get removeFromFolder =>
      hindi ? 'फ़ोल्डर से हटाएँ' : 'Remove from folder';
  String get newFolderHint => hindi
      ? 'नए फ़ोल्डर का नाम (जैसे परिवार, काम)'
      : 'New folder name (e.g. Family, Work)';
  String get save => core('save', hindi ? 'सहेजें' : 'Save');
  String get close => hindi ? 'बंद करें' : 'Close';
  String get done => hindi ? 'हो गया' : 'Done';
  String get retry => hindi ? 'फिर कोशिश करें' : 'Retry';
  String get dismiss => hindi ? 'खारिज करें' : 'Dismiss';
  String get view => hindi ? 'देखें' : 'View';
  String get viewAll => hindi ? 'सभी देखें' : 'View all';
  String get lockedChats => hindi ? 'लॉक की गई चैट' : 'Locked chats';
  String get noLockedChats =>
      hindi ? 'कोई लॉक की गई चैट नहीं।' : 'No locked chats.';
  String get statusSubtitle => hindi
      ? '24 घंटे के अपडेट, सिर्फ़ आपके दर्शक'
      : '24-hour updates, your audience only';
  String noChatsInFolder(String name) => hindi
      ? '$name में अभी कोई चैट नहीं। चैट को देर तक दबाकर रखें।'
      : 'No chats in $name yet. Long-press a chat to file it.';
  String get noArchivedChats =>
      hindi ? 'कोई संग्रहित चैट नहीं।' : 'No archived chats.';
  String get nothingHereYet =>
      hindi ? 'यहाँ अभी कुछ नहीं है।' : 'Nothing here yet.';
  String get online => hindi ? 'ऑनलाइन' : 'online';
  String onlineCount(int n) => hindi ? '$n ऑनलाइन' : '$n online';
  String get groupFull => hindi
      ? 'यह ग्रुप भर गया है (5,000 सदस्य)'
      : 'This group is full (5,000 members)';

  // Status
  String get myStatus => hindi ? 'मेरा स्टेटस' : 'My status';
  String get tapToAddStatus => hindi
      ? 'जोड़ने के लिए दबाएँ · 24 घंटे दिखेगा · एन्क्रिप्टेड'
      : 'Tap to add · visible 24 hours · encrypted';
  String statusUpdatesCount(int n) =>
      hindi ? '$n अपडेट' : '$n update${n == 1 ? '' : 's'}';
  String get viewMyStatus => hindi ? 'मेरा स्टेटस देखें' : 'View my status';
  String get seeWhoViewed => hindi ? 'देखें किसने देखा' : 'See who viewed it';
  String get recentUpdates => hindi ? 'हाल के अपडेट' : 'Recent updates';
  String get viewedUpdates => hindi ? 'देखे गए अपडेट' : 'Viewed updates';
  String get noStatusYet => hindi
      ? 'अभी कोई स्टेटस अपडेट नहीं। आपके संपर्कों और ग्रुप के '
            'अपडेट यहाँ 24 घंटे दिखते हैं।'
      : 'No status updates yet. Updates from your contacts and '
            'groups appear here for 24 hours.';
  String get textStatus => hindi ? 'टेक्स्ट स्टेटस' : 'Text status';
  String get photoStatus => hindi ? 'फ़ोटो स्टेटस' : 'Photo status';
  // Updates tab (Phase 6): status row + channels + events.
  String get updates => core('updates', hindi ? 'अपडेट' : 'Updates');
  String get channels => hindi ? 'चैनल' : 'Channels';
  String get events => hindi ? 'इवेंट' : 'Events';
  String get statusPrivacy => hindi ? 'स्टेटस गोपनीयता' : 'Status privacy';
  String get createChannel => hindi ? 'चैनल बनाएँ' : 'Create channel';
  String get followChannel => hindi ? 'चैनल फ़ॉलो करें' : 'Follow channel';
  String get following => hindi ? 'फ़ॉलो कर रहे हैं' : 'Following';
  String get follow => hindi ? 'फ़ॉलो करें' : 'Follow';
  String get unfollow => hindi ? 'अनफ़ॉलो करें' : 'Unfollow';
  String get newEvent => hindi ? 'नया इवेंट' : 'New event';
  String get upcoming => hindi ? 'आगामी' : 'Upcoming';
  String get notResponded => hindi ? 'जवाब नहीं दिया' : 'Not responded';
  String get going => hindi ? 'आ रहे हैं' : 'Going';
  String get maybe => hindi ? 'शायद' : 'Maybe';
  String get notGoing => hindi ? 'नहीं आ रहे' : 'Not going';
  String get justNow => hindi ? 'अभी-अभी' : 'just now';
  String minutesAgo(int n) => hindi ? '$n मिनट पहले' : '${n}m ago';
  String hoursAgo(int n) => hindi ? '$n घंटे पहले' : '${n}h ago';

  // Search
  String get search => core('search', hindi ? 'खोजें' : 'Search');
  String get people => hindi ? 'लोग' : 'People';
  String get messages => hindi ? 'संदेश' : 'Messages';
  String get links => hindi ? 'लिंक' : 'Links';
  String get docs => hindi ? 'दस्तावेज़' : 'Docs';
  String get searchHint => hindi
      ? 'लोग, या संदेश: from:sahil has:media is:pinned'
      : 'People, or messages: from:sahil has:media is:pinned';
  String get mediaAndFiles => hindi ? 'मीडिया और फ़ाइलें' : 'Media & files';
  String get starred => hindi ? 'स्टार किए गए' : 'Starred';
  String get searchPeopleHint => hindi
      ? 'नाम, @यूज़रनेम या 4-अक्षर कोड से खोजें।'
      : 'Search by name, @username or 4-char code.';
  String noPeopleFound(String q) => hindi
      ? '“$q” के लिए कोई नहीं मिला। नाम या @यूज़रनेम जाँचें।'
      : 'No one found for “$q”. Check the name or @username.';
  String get typeToSearchMessages =>
      hindi ? 'संदेश खोजने के लिए लिखें।' : 'Type to search messages.';
  String get noMessagesFound =>
      hindi ? 'कोई संदेश नहीं मिला।' : 'No messages found.';
  String get noMediaYet => hindi ? 'अभी कोई मीडिया नहीं।' : 'No media yet.';
  String get noDocumentsYet =>
      hindi ? 'अभी कोई दस्तावेज़ नहीं।' : 'No documents yet.';
  String get noLinksYet => hindi ? 'अभी कोई लिंक नहीं।' : 'No links yet.';
  String get copyLink => hindi ? 'लिंक कॉपी करें' : 'Copy link';
  String get linkCopied => hindi ? 'लिंक कॉपी हो गया।' : 'Link copied.';
  String get openLink => hindi ? 'लिंक खोलें' : 'Open link';
  String get jumpToMessage => hindi ? 'संदेश पर जाएँ' : 'Jump to message';
  String get couldNotOpenLink =>
      hindi ? 'यह लिंक नहीं खुल सका।' : 'Could not open this link.';

  // Chat banners / actions
  String get send => hindi ? 'भेजें' : 'Send';
  String get recordVoiceNote =>
      hindi ? 'वॉइस नोट रिकॉर्ड करें' : 'Record voice note';
  String get voiceNote => hindi ? 'वॉइस नोट' : 'Voice note';
  String get checklist => hindi ? 'चेकलिस्ट' : 'Checklist';
  String get schedule => hindi ? 'शेड्यूल करें' : 'Schedule';
  String get viewOnce => hindi ? 'एक बार देखें' : 'View once';
  String get viewOnceHint => hindi
      ? 'फ़ोटो/वीडियो एक बार खुल सकता है, फिर गायब हो जाता है'
      : 'Photo/video can be opened once, then it disappears';
  String reactWith(String emoji) =>
      hindi ? '$emoji से प्रतिक्रिया दें' : 'React with $emoji';
  String get reply => hindi ? 'जवाब दें' : 'Reply';
  String get edit => hindi ? 'बदलें' : 'Edit';
  String get star => hindi ? 'स्टार करें' : 'Star';
  String get unstar => hindi ? 'स्टार हटाएँ' : 'Unstar';
  String get forward => hindi ? 'फ़ॉरवर्ड करें' : 'Forward';
  String get pin => hindi ? 'पिन करें' : 'Pin';
  String get unpin => hindi ? 'पिन हटाएँ' : 'Unpin';
  String get translateOnDevice =>
      hindi ? 'अनुवाद करें (फ़ोन पर ही)' : 'Translate (on-device)';
  String get remindMe => hindi ? 'मुझे याद दिलाएँ' : 'Remind me';
  String get select => hindi ? 'चुनें' : 'Select';
  String get deleteForEveryone =>
      hindi ? 'सभी के लिए हटाएँ' : 'Delete for everyone';
  String get deleteForMe => hindi ? 'मेरे लिए हटाएँ' : 'Delete for me';
  String get report => hindi ? 'रिपोर्ट करें' : 'Report';
  String get addStickerToFavorites =>
      hindi ? 'स्टिकर पसंदीदा में जोड़ें' : 'Add sticker to favourites';
  String get e2eePill => hindi
      ? 'संदेश एंड-टू-एंड एन्क्रिप्टेड हैं। लॉक संदेश भेजने वाले '
            'की कुंजी का इंतज़ार कर रहे हैं।'
      : "Messages are end-to-end encrypted. Locked messages are "
            "waiting for the sender's key.";
  String get noMessagesYet => hindi
      ? 'अभी कोई संदेश नहीं। नमस्ते कहें!'
      : 'No messages yet. Say hello!';
  String get loadingMessages =>
      hindi ? 'संदेश लोड हो रहे हैं…' : 'Loading messages…';
  String get couldNotLoadMessages =>
      hindi ? 'संदेश लोड नहीं हो सके।' : 'Could not load messages.';
  String get loadOlder =>
      hindi ? 'पुराने संदेश लोड करें' : 'Load older messages';
  String get loading => hindi ? 'लोड हो रहा है…' : 'Loading…';
  String pendingToSend(int n) => hindi
      ? '$n संदेश भेजे जाने की प्रतीक्षा में हैं। ये अपने आप फिर '
            'कोशिश करते हैं — यह बना रहे तो कनेक्शन जाँचें।'
      : '$n message${n == 1 ? '' : 's'} waiting to send. They '
            'retry automatically — check your connection if this stays.';
  String get retryNow => hindi ? 'अभी फिर कोशिश करें' : 'Retry now';
  String get blockedBanner => hindi
      ? 'आपने इस व्यक्ति को ब्लॉक किया है। वे आपको संदेश नहीं '
            'भेज सकते और उन्हें बताया नहीं जाता।'
      : 'You blocked this person. They cannot message you and '
            'are not told.';
  String get leftBanner => hindi
      ? 'आपने यह ग्रुप छोड़ दिया। आपको नए संदेश नहीं मिलेंगे। '
            'इसे इस फ़ोन से हटाने के लिए ग्रुप जानकारी से हटाएँ।'
      : 'You left this group. You will not receive new messages. '
            'Delete it from group info to remove it from this phone.';
  String get fullBanner => hindi
      ? 'यह ग्रुप 5,000 सदस्यों पर भर गया है। किसी के जाने तक नए '
            'सदस्य नहीं जुड़ सकते। मौजूदा सदस्यों की पहुँच बनी रहती है।'
      : 'This group is full at 5,000 members. New members cannot '
            'join until someone leaves. Existing members keep full access.';
  String get waitingBanner => hindi
      ? 'एडमिन की मंज़ूरी का इंतज़ार है। मंज़ूरी के बाद आप संदेश '
            'पढ़ और भेज सकेंगे।'
      : 'Waiting for an admin to approve you. You can read and '
            'send messages once approved.';
  String get declinedBanner => hindi
      ? 'एडमिन ने आपका जुड़ने का अनुरोध ठुकरा दिया। 24 घंटे बाद '
            'फिर पूछ सकते हैं।'
      : 'An admin declined your request to join. You can ask '
            'again after 24 hours.';
  String get removedBanner => hindi
      ? 'आपको इस ग्रुप से हटाया गया। फिर भाग लेने के लिए इनवाइट '
            'लिंक से फिर जुड़ें।'
      : 'You were removed from this group. Rejoin with the '
            'invite link to take part again.';
  String get checkingBanner => hindi
      ? 'इस ग्रुप की जाँच हो रही है… ग्रुप के पुष्टि करने पर '
            'संदेश खुलेंगे।'
      : 'Checking this group… messaging unlocks once the '
            'group confirms you.';
  String get bannedBanner => hindi
      ? 'आपको इस ग्रुप से बैन किया गया।'
      : 'You were banned from this group.';
  String pinnedLabel(String snippet) =>
      hindi ? 'पिन किया: $snippet' : 'Pinned: $snippet';
  String pinnedCountLabel(int n, String snippet) =>
      hindi ? '$n पिन किए · $snippet' : '$n pinned · $snippet';
  String mediaDownloadsFailed(int n) => hindi
      ? '$n मीडिया डाउनलोड इस चैट में विफल हुए।'
      : '$n media download(s) failed in this chat.';
  String scheduledLabel(String when, String body) => hindi
      ? 'शेड्यूल किया — अगला $when: $body'
      : 'scheduled — next $when: $body';
  String selectedCount(int n) => hindi ? '$n चुने गए' : '$n selected';
  String get forwardSelected =>
      hindi ? 'चुने गए फ़ॉरवर्ड करें' : 'Forward selected';
  String get clearSelection => hindi ? 'चयन साफ़ करें' : 'Clear selection';
  String replyTo(String sender) =>
      hindi ? '$sender को जवाब' : 'Reply to $sender';
  String get cancelReply => hindi ? 'जवाब रद्द करें' : 'Cancel reply';
  String get groupInfo => hindi ? 'ग्रुप जानकारी' : 'Group info';
  String get chatInfo => hindi ? 'चैट जानकारी' : 'Chat info';
  String get catchUp => hindi ? 'छूटा हुआ देखें' : 'Catch up';
  String get mediaInChat => hindi ? 'इस चैट का मीडिया' : 'Media in this chat';
  String get moreOptions => hindi ? 'और विकल्प' : 'More options';
  String typingLabel(String names) =>
      hindi ? '$names लिख रहे हैं…' : '$names typing…';
  String get onlyYouSeeThese =>
      hindi ? 'यह सिर्फ़ आप देख सकते हैं' : 'Only you can see these';
  String memberCountLabel(int n) => hindi ? '$n सदस्य' : '$n members';
  String get wallpaperAllChats =>
      hindi ? 'सभी चैट पर लागू होता है' : 'Applies to all chats';
  String get messageDeleted =>
      hindi ? '🚫 यह संदेश हटा दिया गया' : '🚫 This message was deleted';
  String messageDeletedBy(String who) => hindi
      ? '🚫 यह संदेश $who ने हटाया'
      : '🚫 This message was deleted by $who';
  String get edited => hindi ? 'बदला गया ' : 'Edited ';
  String get spoilerHidden => hindi
      ? '▓▓▓ स्पॉइलर — दिखाने के लिए दबाएँ'
      : '▓▓▓ spoiler — tap to reveal';
  String tasksLabel(int done, int total) =>
      hindi ? '☑ कार्य $done/$total' : '☑ Tasks $done/$total';

  // Group info / gallery
  String get share => hindi ? 'साझा करें' : 'Share';
  String get addToList => hindi ? 'सूची में जोड़ें' : 'Add to list';
  String get addMembers => hindi ? 'सदस्य जोड़ें' : 'Add members';
  String get editGroupName => hindi ? 'ग्रुप का नाम बदलें' : 'Edit group name';
  String get editGroupDescription =>
      hindi ? 'ग्रुप विवरण बदलें' : 'Edit group description';
  String get createSimilarGroup =>
      hindi ? 'ऐसा ही ग्रुप बनाएँ' : 'Create similar group';
  String get exportChat => hindi ? 'चैट निर्यात करें' : 'Export chat';
  String get mediaVisibility =>
      hindi ? 'मीडिया गैलरी में दिखाएँ' : 'Media visibility';
  String get chatLock => hindi ? 'चैट लॉक' : 'Chat lock';
  String get restrictedChat => hindi ? 'प्रतिबंधित चैट' : 'Restricted chat';
  String get translateMessages =>
      hindi ? 'संदेशों का अनुवाद करें' : 'Translate messages';
  String get addToFavorites =>
      hindi ? 'पसंदीदा में जोड़ें' : 'Add to Favorites';
  String get clearChat => hindi ? 'चैट साफ़ करें' : 'Clear chat';
  String get leaveGroup => hindi ? 'ग्रुप छोड़ें' : 'Leave group';
  String get reportGroup => hindi ? 'ग्रुप की रिपोर्ट करें' : 'Report group';
  String memberCapLabel(int n) => hindi ? '$n/5,000 सदस्य' : '$n/5,000 members';
  String get groupInfoLoadError => hindi
      ? 'ग्रुप जानकारी लोड नहीं हो सकी। यह ग्रुप इस फ़ोन से हटाया '
            'गया हो सकता है।'
      : 'Could not load group info. The group may have been '
            'removed from this phone.';
  String get photos => hindi ? 'फ़ोटो' : 'Photos';
  String get videos => hindi ? 'वीडियो' : 'Videos';
  String get files => hindi ? 'फ़ाइलें' : 'Files';
  String get voice => hindi ? 'वॉइस' : 'Voice';
  String noGalleryItems(String filter) => switch (filter) {
    'photos' =>
      hindi ? 'इस चैट में अभी कोई फ़ोटो नहीं।' : 'No photos in this chat yet.',
    'videos' =>
      hindi ? 'इस चैट में अभी कोई वीडियो नहीं।' : 'No videos in this chat yet.',
    'files' =>
      hindi ? 'इस चैट में अभी कोई फ़ाइल नहीं।' : 'No files in this chat yet.',
    'voice' =>
      hindi
          ? 'इस चैट में अभी कोई वॉइस नोट नहीं।'
          : 'No voice notes in this chat yet.',
    _ =>
      hindi ? 'इस चैट में अभी कोई मीडिया नहीं।' : 'No media in this chat yet.',
  };

  /// Locale-aware time (intl). Hindi uses पूर्वाह्न/अपराह्न via
  /// the hi date symbols loaded by flutter_localizations.
  /// Falls back to a manual label if symbols are not loaded yet
  /// (first frame / tests without localization delegates) —
  /// DateFormat throws LocaleDataException in that state.
  String timeLabel(DateTime t) {
    try {
      return DateFormat.jm(hindi ? 'hi' : 'en').format(t);
    } on Exception {
      // LocaleDataException (not exported by intl)
      final hh = t.hour % 12 == 0 ? 12 : t.hour % 12;
      final mm = t.minute.toString().padLeft(2, '0');
      final ampm = hindi
          ? (t.hour < 12 ? 'पूर्वाह्न' : 'अपराह्न')
          : (t.hour < 12 ? 'am' : 'pm');
      return '$hh:$mm $ampm';
    }
  }

  /// Locale-aware day label for chat pills / home rows.
  String dayLabel(DateTime t, {DateTime? now}) {
    final n = now ?? DateTime.now();
    final day = DateTime(t.year, t.month, t.day);
    final today = DateTime(n.year, n.month, n.day);
    if (day == today) return this.today;
    if (day == today.subtract(const Duration(days: 1))) return yesterday;
    try {
      return DateFormat.yMMMd(hindi ? 'hi' : 'en').format(t);
    } on Exception {
      // LocaleDataException (not exported by intl)
      return shortDate(t);
    }
  }

  String shortDate(DateTime t) {
    try {
      return DateFormat.yMd(hindi ? 'hi' : 'en').format(t);
    } on Exception {
      // LocaleDataException (not exported by intl)
      return '${t.day}/${t.month}/${t.year}';
    }
  }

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
      ? 'फ़ोन नंबर कभी नहीं माँगा जाता। ईमेल OTP कोड से पासवर्ड रीसेट '
            'हो सकता है, पर एन्क्रिप्टेड बैकअप सिर्फ़ रिकवरी कोड '
            '(या चालू हो तो Google रिकवरी) से खुलता है।'
      : 'No phone number is ever asked. An email OTP code can reset your '
            'password, but the encrypted backup opens only with '
            'your recovery code (or Google recovery if you turned '
            'it on). Keep the code safe.';
  String get createSteps => hindi
      ? '1) यूज़रनेम चुनें  2) पासवर्ड बनाएँ (8+ अक्षर)  '
            '3) रिकवरी कोड सुरक्षित रखें'
      : '1) Pick a username  2) Make a password (8+ characters)  '
            '3) Save the recovery code';
  String get forgotGuidance => hindi
      ? 'यूज़रनेम, रिकवरी कोड और नया पासवर्ड डालें। OTP नहीं आएगा। '
            'पासवर्ड और कोड दोनों खो जाएँ तो बैकअप नहीं खुलेगा — '
            'फिर नया खाता/पहचान बनानी होगी।'
      : 'Reset by email OTP code/link, or with your recovery code. '
            'Email reset alone cannot open the encrypted backup.';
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
