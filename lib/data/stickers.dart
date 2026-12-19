/// Built-in sticker pack — same ids/names as the web app
/// (STICKERS in index.html), so a sticker sent from either
/// client renders on the other. Only the id travels in the
/// message; the art lives in the app. Web draws self-contained
/// SVG; native renders the matching glyph large (no SVG
/// dependency). User-made stickers travel as image data
/// (type:'sticker' with data) and render from that data.
class StickerDef {
  const StickerDef(this.id, this.name, this.glyph);
  final String id;
  final String name;
  final String glyph;
}

abstract final class Stickers {
  static const pack = <StickerDef>[
    StickerDef('smile', 'Smile', '😊'),
    StickerDef('heart', 'Heart', '❤️'),
    StickerDef('star', 'Star', '⭐'),
    StickerDef('cat', 'Cat', '🐱'),
    StickerDef('rocket', 'Rocket', '🚀'),
    StickerDef('coffee', 'Coffee', '☕'),
    StickerDef('sun', 'Sun', '☀️'),
    StickerDef('flower', 'Flower', '🌸'),
  ];

  static StickerDef? byId(String? id) {
    for (final s in pack) {
      if (s.id == id) return s;
    }
    return null;
  }

  static bool isKnownId(String? id) => byId(id) != null;
}
