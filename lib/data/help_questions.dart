import 'auth/auth_models.dart';
import 'voice_help.dart';

/// One localized Help question. The Help screen is language-first:
/// Hindi or English is chosen before any question is shown, then
/// tapping a question expands the written answer and speaks it in
/// that same language.
class HelpQuestion {
  const HelpQuestion({
    required this.id,
    required this.questionEn,
    required this.questionHi,
    required this.answerEn,
    required this.answerHi,
    this.keywords = '',
  });

  final String id;
  final String questionEn;
  final String questionHi;
  final String answerEn;
  final String answerHi;
  final String keywords;

  String question(String language) =>
      language == 'hi' ? questionHi : questionEn;
  String answer(String language) => language == 'hi' ? answerHi : answerEn;

  bool matches(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return true;
    final hay = '$questionEn $questionHi $answerEn $answerHi $keywords'
        .toLowerCase();
    return q.split(RegExp(r'\s+')).every(hay.contains);
  }
}

/// Hindi for every FAQ entry, keyed by the English question so a
/// new FAQ entry without a translation fails the coverage test
/// instead of silently showing English in Hindi mode.
const _faqHindi = <String, (String, String)>{
  'Do I need a phone number?': (
    'क्या मुझे फ़ोन नंबर चाहिए?',
    'नहीं। एक्स ग्रुप कभी फ़ोन नंबर नहीं माँगता। Google से, या यूज़रनेम/ईमेल और पासवर्ड से साइन इन करें। आपकी चैट आपके फ़ोन पर रहती है।',
  ),
  'How do I sign in?': (
    'मैं साइन इन कैसे करूँ?',
    'Google से जारी रखें दबाएँ और अपना Google खाता चुनें — आप सीधे अपनी चैट में जाएँगे, नाम और @यूज़रनेम अपने आप बनेंगे (बाद में बदल सकते हैं)। या अपने ईमेल और पासवर्ड से साइन इन करें। फ़ोन नंबर कभी नहीं माँगा जाता।',
  ),
  'I forgot my password': (
    'मैं अपना पासवर्ड भूल गया',
    'पासवर्ड भूल गए का उपयोग करें: हम ईमेल पर लिंक और 6 अंकों का कोड भेजते हैं, जो 15 मिनट तक चलता है। ऐप फिर से लगाने के बाद पहचान वापस पाने के लिए उसी Google खाते से साइन इन करें जो पहले इस्तेमाल किया था — Google साइन-इन के बाद Google बैकअप पहले से चालू रहता है।',
  ),
  'I forgot my username': (
    'मैं अपना यूज़रनेम भूल गया',
    'यूज़रनेम भूल गए का उपयोग करें और अपना ईमेल लिखें। अगर कोई खाता उस ईमेल का उपयोग करता है, तो हम यूज़रनेम ईमेल कर देते हैं। गोपनीयता के लिए हम दोनों हालत में एक ही संदेश दिखाते हैं।',
  ),
  'Why verify my email?': (
    'मेरा ईमेल सत्यापित क्यों करें?',
    'ताकि पासवर्ड रीसेट और सुरक्षा सूचनाएँ आप तक पहुँचें। हम लिंक और 6 अंकों का कोड भेजते हैं; अगर एक मिनट में न आए तो स्पैम या प्रमोशन फ़ोल्डर देखें।',
  ),
  'Can X Group read my messages or backup?': (
    'क्या एक्स ग्रुप मेरे संदेश या बैकअप पढ़ सकता है?',
    'नहीं। संदेश एंड-टू-एंड एन्क्रिप्टेड हैं और आपकी पहचान का बैकअप अपलोड से पहले आपके फ़ोन पर एन्क्रिप्ट होता है। सर्वर सिर्फ एन्क्रिप्टेड रूप रखता है। एक अपवाद है: Google बैकअप, जिसमें Google साइन-इन के बाद सर्वर बैकअप खोलने में मदद करता है — यह Google साइन-इन के बाद पहले से चालू रहता है ताकि ऐप फिर से लगाने पर पहचान वापस मिले, आप इसे सेटिंग्स, खाता में बंद कर सकते हैं, और ऐप वहाँ इसका समझौता समझाता है।',
  ),
  'How do I see or sign out other devices?': (
    'दूसरे डिवाइस कैसे देखूँ या साइन आउट करूँ?',
    'सेटिंग्स, खाता, सक्रिय डिवाइस में हर साइन-इन डिवाइस दिखता है। वहाँ से आप दूसरों को साइन आउट कर सकते हैं; पासवर्ड बदलने से भी दूसरे डिवाइस साइन आउट हो जाते हैं।',
  ),
  'How do I deactivate or delete my account?': (
    'मैं अपना खाता बंद या हटाऊँ कैसे?',
    'सेटिंग्स, खाता में जाएँ। खाता बंद करने से आपकी प्रोफ़ाइल छिप जाती है और वापस आने तक साइन-इन रुक जाता है। हटाने पर 7 दिन की मोहलत शुरू होती है — 7 दिन के अंदर साइन इन करके रद्द कर सकते हैं; उसके बाद खाता और एन्क्रिप्टेड बैकअप हट जाते हैं। आपके फ़ोन पर पहले से मौजूद चैट आपकी ही रहती है।',
  ),
  'How do I invite someone?': (
    'मैं किसी को आमंत्रित कैसे करूँ?',
    'अपनी प्रोफ़ाइल से अपना इनवाइट लिंक या उसका क्यूआर कोड साझा करें। उसमें सिर्फ आपका यूज़रनेम होता है।',
  ),
  'I signed in with Google only — what should I set up?': (
    'मैंने सिर्फ Google से साइन इन किया है — क्या तैयार करूँ?',
    'कुछ ज़रूरी नहीं है: आपका नाम और @यूज़रनेम अपने आप बने हैं, और Google बैकअप पहले से चालू है, इसलिए ऐप फिर से लगाने के बाद उसी Google खाते से साइन इन करने पर आपकी पहचान वापस मिलेगी। सेटिंग्स, खाता में आप पासवर्ड भी बना सकते हैं और ईमेल सत्यापित कर सकते हैं, ताकि ईमेल से भी साइन इन कर सकें।',
  ),
  'Can I change my username?': (
    'क्या मैं अपना यूज़रनेम बदल सकता हूँ?',
    'हाँ, सेटिंग्स, खाता में। आपका पुराना नाम 30 दिन तक उपनाम के रूप में काम करता रहेगा, फिर कोई भी उसे ले सकता है। आप हर 14 दिन में एक बार बदल सकते हैं। चैट और एन्क्रिप्शन नहीं बदलते।',
  ),
  'Can I use a passkey?': (
    'क्या मैं पासकी का उपयोग कर सकता हूँ?',
    'सेटिंग्स, खाता बताता है कि आपका फ़ोन पासकी का समर्थन करता है या नहीं। सर्वर समर्थन अभी चालू नहीं है, इसलिए आज कुछ दर्ज करने को नहीं है — Google साइन-इन और ईमेल व पासवर्ड काम करते रहते हैं, और एसएमएस की कभी ज़रूरत नहीं पड़ती।',
  ),
  'What are security notifications and scam alerts?': (
    'सुरक्षा सूचनाएँ और धोखाधड़ी चेतावनी क्या हैं?',
    'सेटिंग्स, खाता में मिलती हैं। सुरक्षा सूचनाएँ नए साइन-इन, जुड़े डिवाइस और पासवर्ड, ईमेल या यूज़रनेम बदलाव की जानकारी देती हैं। धोखाधड़ी चेतावनी पहली बार आए लिंक, बदली हुई सुरक्षा कुंजी, और कोड, पासवर्ड या पैसे माँगने पर चेताती है। एक्स ग्रुप के कर्मचारी कभी आपका कोड नहीं माँगते।',
  ),
  'Business or creator profile?': (
    'व्यवसाय या क्रिएटर प्रोफ़ाइल?',
    'सेटिंग्स, खाता से आप अपनी प्रोफ़ाइल को व्यक्तिगत की जगह व्यवसाय या क्रिएटर बता सकते हैं। इससे सिर्फ नाम-पट्ट बदलता है — चैट, एन्क्रिप्शन और आपका यूज़रनेम वैसे ही रहते हैं।',
  ),
  'How do I get a copy of my account info?': (
    'मुझे अपने खाते की जानकारी की प्रति कैसे मिलेगी?',
    'सेटिंग्स, खाता, खाते की जानकारी माँगें से सर्वर पर रखी प्रति ईमेल से माँगी जा सकती है, और इस फ़ोन से जानकारी साझा करें आपकी प्रोफ़ाइल, खाता, सुरक्षा सेटिंग्स और चैट सूची वाली फ़ाइल साझा करता है। संदेशों की सामग्री एंड-टू-एंड एन्क्रिप्टेड है और किसी भी फ़ाइल में नहीं होती।',
  ),
  'How do business / creator tools work?': (
    'व्यवसाय या क्रिएटर उपकरण कैसे काम करते हैं?',
    'सेटिंग्स, व्यवसाय और क्रिएटर उपकरण: समय, पता, लिंक और सोशल वाली व्यवसाय प्रोफ़ाइल, साझा करने योग्य कैटलॉग, अभिवादन और अनुपस्थिति संदेश, त्वरित उत्तर और ग्राहक सूचियाँ। सब कुछ सिर्फ आपके फ़ोन पर सहेजा जाता है और सिर्फ तब साझा होता है जब आप साझा करें।',
  ),
  'Can customers pay me inside X Group?': (
    'क्या ग्राहक एक्स ग्रुप के अंदर मुझे भुगतान कर सकते हैं?',
    'नहीं। एक्स ग्रुप का कोई भुगतान गेटवे नहीं है और वह पैसे नहीं भेजता। आप अपना यूपीआई क्यूआर सिर्फ दिखा सकते हैं ताकि ग्राहक अपने यूपीआई ऐप से आपको भुगतान करे, और व्यवसाय उपकरणों में ऑर्डर व भुगतान हाथ से नोट कर सकते हैं। यूपीआई ऐप में नाम और रकम हमेशा जाँचें।',
  ),
  'How do I report a channel, group or user?': (
    'मैं चैनल, ग्रुप या उपयोगकर्ता की रिपोर्ट कैसे करूँ?',
    'सेटिंग्स, सहायता, चैनल, ग्रुप या उपयोगकर्ता की रिपोर्ट करें। सिर्फ वही भेजा जाता है जो आप फ़ॉर्म में लिखते हैं; पहुँचने पर आपको टिकट नंबर मिलता है।',
  ),
  'How do I report a bug?': (
    'मैं त्रुटि की रिपोर्ट कैसे करूँ?',
    'सेटिंग्स, सहायता, त्रुटि की रिपोर्ट करें। हो सके तो स्क्रीनशॉट जोड़ें — आपको बताने के लिए टिकट नंबर मिलेगा।',
  ),
};

String _numbered(List<String> steps) =>
    [for (var i = 0; i < steps.length; i++) '${i + 1}. ${steps[i]}'].join('\n');

/// Every Help question: all FAQ entries plus the voice-help
/// topics that are not already FAQ entries (notifications,
/// group, gallery, app lock, codes…), each in English + Hindi.
final helpQuestions = <HelpQuestion>[
  for (final entry in Faq.entries)
    HelpQuestion(
      id: 'faq-${entry.question.hashCode.abs()}',
      questionEn: entry.question,
      questionHi: _faqHindi[entry.question]?.$1 ?? entry.question,
      answerEn: entry.answer,
      answerHi: _faqHindi[entry.question]?.$2 ?? entry.answer,
      keywords: entry.keywords,
    ),
  for (final topic in voiceHelpTopics)
    if (!const {'reset-password'}.contains(topic.id))
      HelpQuestion(
        id: topic.id,
        questionEn: topic.titleEn,
        questionHi: topic.titleHi,
        answerEn: _numbered(topic.stepsEn),
        answerHi: _numbered(topic.stepsHi),
      ),
];

/// FAQ entries still missing a Hindi translation (must be empty).
List<String> get faqMissingHindi => [
  for (final entry in Faq.entries)
    if (!_faqHindi.containsKey(entry.question)) entry.question,
];
