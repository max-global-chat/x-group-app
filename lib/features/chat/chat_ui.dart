import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/strings.dart';
import '../../core/theme.dart';
import '../../data/models.dart';

/// Attach-sheet actions, in the on-screen order. Every action is
enum AttachAction {
  gallery,
  camera,
  location,
  contact,
  document,
  poll,
  event,
  stickers,
  voice,
  checklist,
  schedule,
  gif,
}

extension AttachActionLabel on AttachAction {
  String label(AppStrings s) => switch (this) {
    AttachAction.gallery => s.gallery,
    AttachAction.camera => s.camera,
    AttachAction.location => s.location,
    AttachAction.contact => s.contact,
    AttachAction.document => s.document,
    AttachAction.poll => s.poll,
    AttachAction.event => s.event,
    AttachAction.stickers => s.stickers,
    AttachAction.voice => s.voiceNote,
    AttachAction.checklist => s.checklist,
    AttachAction.schedule => s.schedule,
    AttachAction.gif => 'GIF',
  };

  IconData get icon => switch (this) {
    AttachAction.gallery => Icons.photo_library,
    AttachAction.camera => Icons.photo_camera,
    AttachAction.location => Icons.location_on,
    AttachAction.contact => Icons.person,
    AttachAction.document => Icons.description,
    AttachAction.poll => Icons.poll,
    AttachAction.event => Icons.calendar_month,
    AttachAction.stickers => Icons.emoji_emotions,
    AttachAction.voice => Icons.mic,
    AttachAction.checklist => Icons.checklist,
    AttachAction.schedule => Icons.schedule_send,
    AttachAction.gif => Icons.gif_box,
  };

  Color get color => switch (this) {
    AttachAction.gallery => const Color(0xFF007BFC),
    AttachAction.camera => const Color(0xFFFF2E74),
    AttachAction.location => const Color(0xFF00C853),
    AttachAction.contact => const Color(0xFF009DE2),
    AttachAction.document => const Color(0xFF7F66FF),
    AttachAction.poll => const Color(0xFFFFB020),
    AttachAction.event => const Color(0xFFFF2E74),
    AttachAction.stickers => XColors.burntOrange,
    AttachAction.voice => const Color(0xFF00A884),
    AttachAction.checklist => const Color(0xFF009DE2),
    AttachAction.schedule => const Color(0xFF7F66FF),
    AttachAction.gif => const Color(0xFF00A884),
  };
}

/// Four-column attach sheet with an optional recent-media strip
/// (photos already on this phone from this chat; tapping one
/// re-sends it through the normal attachment path).
class AttachSheet extends StatelessWidget {
  const AttachSheet({
    super.key,
    required this.strings,
    required this.onAction,
    this.recentMediaPaths = const [],
    this.onRecentMedia,
    this.viewOnce = false,
    this.onViewOnceChanged,
  });

  final AppStrings strings;
  final ValueChanged<AttachAction> onAction;
  final List<String> recentMediaPaths;
  final ValueChanged<String>? onRecentMedia;

  /// View-once toggle for the next photo/video (privacy).
  final bool viewOnce;
  final ValueChanged<bool>? onViewOnceChanged;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: dark ? XColors.mutedDark : const Color(0xFFD1D7DB),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              if (onViewOnceChanged != null)
                SwitchListTile(
                  secondary: const Icon(Icons.timer_outlined),
                  title: Text(strings.viewOnce),
                  subtitle: Text(strings.viewOnceHint),
                  value: viewOnce,
                  onChanged: onViewOnceChanged,
                ),
              const SizedBox(height: 18),
              GridView(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  mainAxisSpacing: 18,
                  crossAxisSpacing: 8,
                  // Grow with text so labels never clip at 2x.
                  mainAxisExtent: 92 + (textScale - 1).clamp(0, 1) * 36,
                ),
                children: [
                  for (final action in AttachAction.values)
                    Semantics(
                      button: true,
                      label: action.label(strings),
                      excludeSemantics: true,
                      onTap: () => onAction(action),
                      child: InkWell(
                        key: ValueKey('attach-${action.name}'),
                        borderRadius: BorderRadius.circular(16),
                        onTap: () => onAction(action),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 66,
                              height: 46,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(23),
                                border: Border.all(
                                  color: dark
                                      ? const Color(0xFF2A3942)
                                      : const Color(0xFFE9EDEF),
                                ),
                              ),
                              child: Icon(
                                action.icon,
                                color: action.color,
                                size: 28,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              action.label(strings),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                color: dark
                                    ? const Color(0xFFD1D7DB)
                                    : const Color(0xFF3B4A54),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
              if (recentMediaPaths.isNotEmpty) ...[
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    strings.recentMedia,
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 76,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: recentMediaPaths.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 4),
                    itemBuilder: (context, i) {
                      final path = recentMediaPaths[i];
                      return Semantics(
                        button: true,
                        label: strings.recentMedia,
                        excludeSemantics: true,
                        onTap: onRecentMedia == null
                            ? null
                            : () => onRecentMedia!(path),
                        child: InkWell(
                          key: ValueKey('attach-recent-$i'),
                          onTap: onRecentMedia == null
                              ? null
                              : () => onRecentMedia!(path),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: Image.file(
                              File(path),
                              width: 76,
                              height: 76,
                              fit: BoxFit.cover,
                              cacheWidth: 228,
                              errorBuilder: (_, _, _) => Container(
                                width: 76,
                                height: 76,
                                color: dark
                                    ? XColors.composerDark
                                    : const Color(0xFFF0F2F5),
                                child: const Icon(Icons.photo),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class ChatComposer extends StatelessWidget {
  const ChatComposer({
    super.key,
    required this.controller,
    required this.empty,
    required this.strings,
    required this.onEmoji,
    required this.onAttach,
    required this.onCamera,
    required this.onMic,
    required this.onSend,
    this.onSendLongPress,
    this.onMicLongPress,
    this.enterIsSend = true,
    this.enabled = true,
    this.disabledHint,
  });

  final TextEditingController controller;
  final bool empty;
  final AppStrings strings;
  final VoidCallback onEmoji;
  final VoidCallback onAttach;
  final VoidCallback onCamera;
  final VoidCallback onMic;
  final VoidCallback onSend;

  /// Long-press send = schedule message; long-press mic = lock
  /// recording hands-free.
  final VoidCallback? onSendLongPress;
  final VoidCallback? onMicLongPress;
  final bool enterIsSend;

  /// False while the user cannot send (join checking /
  /// waiting / full / banned / left / blocked): the field
  /// and every button disable and the hint says why,
  /// instead of the composer silently vanishing.
  final bool enabled;
  final String? disabledHint;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? XColors.mutedDark : XColors.mutedLight;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(6, 4, 6, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: dark ? XColors.composerDark : Colors.white,
                  borderRadius: BorderRadius.circular(28),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: dark ? 0.25 : 0.08),
                      blurRadius: 4,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    IconButton(
                      key: const ValueKey('composer-emoji'),
                      onPressed: enabled ? onEmoji : null,
                      icon: const Icon(Icons.emoji_emotions_outlined),
                      color: muted,
                      tooltip: strings.emoji,
                    ),
                    Expanded(
                      child: Focus(
                        onKeyEvent: (node, event) {
                          if (!enterIsSend || !enabled) {
                            return KeyEventResult.ignored;
                          }
                          final isEnter =
                              event.logicalKey == LogicalKeyboardKey.enter ||
                              event.logicalKey ==
                                  LogicalKeyboardKey.numpadEnter;
                          if (isEnter &&
                              event is KeyDownEvent &&
                              !HardwareKeyboard.instance.isShiftPressed) {
                            onSend();
                            return KeyEventResult.handled;
                          }
                          return KeyEventResult.ignored;
                        },
                        child: TextField(
                          key: const ValueKey('composer-field'),
                          controller: controller,
                          enabled: enabled,
                          minLines: 1,
                          maxLines: 5,
                          textInputAction: enterIsSend
                              ? TextInputAction.send
                              : TextInputAction.newline,
                          onSubmitted: enterIsSend ? (_) => onSend() : null,
                          decoration: InputDecoration(
                            hintText: enabled
                                ? strings.message
                                : (disabledHint ?? strings.message),
                            hintMaxLines: 1,
                            filled: false,
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 14,
                            ),
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('composer-attach'),
                      onPressed: enabled ? onAttach : null,
                      icon: Transform.rotate(
                        angle: -0.6,
                        child: const Icon(Icons.attach_file),
                      ),
                      color: muted,
                      tooltip: strings.attach,
                    ),
                    if (empty)
                      IconButton(
                        key: const ValueKey('composer-camera'),
                        onPressed: enabled ? onCamera : null,
                        icon: const Icon(Icons.photo_camera_outlined),
                        color: muted,
                        tooltip: strings.camera,
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            Material(
              color: enabled ? XColors.sendGreen : muted,
              shape: const CircleBorder(),
              elevation: 2,
              child: InkWell(
                key: ValueKey(empty ? 'composer-mic' : 'composer-send'),
                customBorder: const CircleBorder(),
                onTap: enabled ? (empty ? onMic : onSend) : null,
                onLongPress: enabled
                    ? (empty ? onMicLongPress : onSendLongPress)
                    : null,
                child: SizedBox(
                  width: 52,
                  height: 52,
                  child: Icon(
                    empty ? Icons.mic : Icons.send,
                    color: const Color(0xFF111B21),
                    semanticLabel: empty
                        ? strings.recordVoiceNote
                        : strings.send,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Emoji grid sheet; tapping inserts into the composer.
class EmojiPickerSheet extends StatelessWidget {
  const EmojiPickerSheet({super.key, required this.onEmoji});
  final ValueChanged<String> onEmoji;

  static const emojis = [
    '😀',
    '😂',
    '🥰',
    '😍',
    '😘',
    '😎',
    '🤔',
    '😴',
    '❤️',
    '🙏',
    '👍',
    '👏',
    '🔥',
    '🎉',
    '🌸',
    '☀️',
    '😢',
    '😮',
    '😡',
    '🥳',
    '🤝',
    '💪',
    '✨',
    '🌙',
  ];

  @override
  Widget build(BuildContext context) {
    // At least 48dp per cell (320dp wide -> 6 columns, not 8).
    final width = MediaQuery.sizeOf(context).width - 24;
    final columns = (width / 48).floor().clamp(4, 8);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 16),
        child: GridView.count(
          crossAxisCount: columns,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          children: [
            for (final emoji in emojis)
              Semantics(
                button: true,
                label: emoji,
                excludeSemantics: true,
                onTap: () => onEmoji(emoji),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => onEmoji(emoji),
                  child: Center(
                    child: Text(emoji, style: const TextStyle(fontSize: 26)),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Delivery ticks: clock pending/sending, one tick sent, double
/// grey delivered, double blue read, red error if failed.
class MessageTicks extends StatelessWidget {
  const MessageTicks({super.key, required this.status, this.size = 16});
  final MessageStatus status;
  final double size;

  @override
  Widget build(BuildContext context) {
    final grey = Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFFB7C5CD)
        : XColors.mutedLight;
    return switch (status) {
      MessageStatus.sent => Icon(
        Icons.done,
        key: const ValueKey('ticks-sent'),
        size: size,
        color: grey,
        semanticLabel: 'sent',
      ),
      MessageStatus.delivered => Icon(
        Icons.done_all,
        key: const ValueKey('ticks-delivered'),
        size: size,
        color: grey,
        semanticLabel: 'delivered',
      ),
      MessageStatus.read => Icon(
        Icons.done_all,
        key: const ValueKey('ticks-read'),
        size: size,
        color: Theme.of(context).brightness == Brightness.dark
            ? XColors.tickBlue
            : XColors.tickBlueLight,
        semanticLabel: 'read',
      ),
      MessageStatus.failed => Icon(
        Icons.error_outline,
        key: const ValueKey('ticks-failed'),
        size: size,
        color: Colors.redAccent,
        semanticLabel: 'failed',
      ),
      _ => Icon(
        Icons.schedule,
        key: const ValueKey('ticks-pending'),
        size: size - 2,
        color: grey,
        semanticLabel: status.name,
      ),
    };
  }
}

/// Centered date / notice pill over the wallpaper.
class ChatPill extends StatelessWidget {
  const ChatPill({super.key, required this.label, this.icon});
  final String label;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 8, horizontal: 24),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: dark ? XColors.composerDark : Colors.white,
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.08),
              blurRadius: 3,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13, color: XColors.marigold),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Semantics(
                label: label,
                excludeSemantics: true,
                child: Text(
                  label,
                  // Cap at large text so the pill cannot eat the
                  // whole chat; full text stays in semantics.
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: dark
                        ? const Color(0xFFD1D7DB)
                        : const Color(0xFF54656F),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Chat background: flat, marigold-tinted, or the original doodle
/// pattern drawn in code below (no third-party artwork).
class ChatWallpaperBackground extends StatelessWidget {
  const ChatWallpaperBackground({
    super.key,
    required this.wallpaper,
    required this.child,
  });

  final ChatWallpaper wallpaper;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final base = switch (wallpaper) {
      ChatWallpaper.marigold =>
        dark ? const Color(0xFF1D1408) : const Color(0xFFFFF3D6),
      _ => dark ? XColors.chatBgDark : XColors.chatBg,
    };
    return ColoredBox(
      color: base,
      child: Stack(
        children: [
          if (wallpaper != ChatWallpaper.plain)
            Positioned.fill(
              child: CustomPaint(
                painter: _DoodlePainter(
                  color: wallpaper == ChatWallpaper.marigold
                      ? XColors.marigold.withValues(alpha: dark ? 0.10 : 0.16)
                      : (dark ? Colors.white : const Color(0xFF8A7A63))
                            .withValues(alpha: dark ? 0.055 : 0.10),
                ),
              ),
            ),
          child,
        ],
      ),
    );
  }
}

/// Original line motifs: speech bubble, star, flower, sun, moon,
/// music note, heart, circled X. Deterministic grid so the pattern
/// is stable across rebuilds and cheap to repaint.
class _DoodlePainter extends CustomPainter {
  const _DoodlePainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    const step = 96.0;
    var row = 0;
    for (var y = step / 2; y < size.height + step; y += step, row++) {
      var col = 0;
      for (
        var x = (row.isOdd ? step : step / 2);
        x < size.width + step;
        x += step, col++
      ) {
        canvas.save();
        canvas.translate(x, y);
        canvas.rotate(((row * 7 + col * 3) % 5 - 2) * 0.09);
        _motif(canvas, paint, (row * 3 + col) % 8);
        canvas.restore();
      }
    }
  }

  void _motif(Canvas canvas, Paint paint, int kind) {
    switch (kind) {
      case 0: // speech bubble
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            const Rect.fromLTWH(-16, -12, 32, 24),
            const Radius.circular(9),
          ),
          paint,
        );
        canvas.drawLine(const Offset(-6, 12), const Offset(-10, 19), paint);
        canvas.drawLine(const Offset(-10, 19), const Offset(2, 12), paint);
        for (final dx in [-8.0, 0.0, 8.0]) {
          canvas.drawCircle(Offset(dx, 0), 1.6, paint);
        }
      case 1: // star
        final path = Path();
        for (var i = 0; i < 10; i++) {
          final r = i.isEven ? 15.0 : 6.5;
          final a = -math.pi / 2 + i * math.pi / 5;
          final p = Offset(r * math.cos(a), r * math.sin(a));
          i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
        }
        canvas.drawPath(path..close(), paint);
      case 2: // flower
        for (var i = 0; i < 6; i++) {
          final a = i * math.pi / 3;
          canvas.drawCircle(
            Offset(10 * math.cos(a), 10 * math.sin(a)),
            7,
            paint,
          );
        }
        canvas.drawCircle(Offset.zero, 4, paint);
      case 3: // sun
        canvas.drawCircle(Offset.zero, 9, paint);
        for (var i = 0; i < 8; i++) {
          final a = i * math.pi / 4;
          canvas.drawLine(
            Offset(13 * math.cos(a), 13 * math.sin(a)),
            Offset(18 * math.cos(a), 18 * math.sin(a)),
            paint,
          );
        }
      case 4: // moon
        canvas.drawArc(
          const Rect.fromLTWH(-14, -14, 28, 28),
          math.pi * 0.35,
          math.pi * 1.3,
          false,
          paint,
        );
        canvas.drawArc(
          const Rect.fromLTWH(-6, -12, 24, 24),
          math.pi * 0.45,
          math.pi * 1.1,
          false,
          paint,
        );
      case 5: // music note
        canvas.drawCircle(const Offset(-7, 10), 6, paint);
        canvas.drawCircle(const Offset(11, 7), 6, paint);
        canvas.drawLine(const Offset(-1, 10), const Offset(-1, -13), paint);
        canvas.drawLine(const Offset(17, 7), const Offset(17, -16), paint);
        canvas.drawLine(const Offset(-1, -13), const Offset(17, -16), paint);
      case 6: // heart
        final path = Path()
          ..moveTo(0, 13)
          ..cubicTo(-18, 0, -13, -14, -5, -14)
          ..cubicTo(-1, -14, 0, -10, 0, -8)
          ..cubicTo(0, -10, 1, -14, 5, -14)
          ..cubicTo(13, -14, 18, 0, 0, 13);
        canvas.drawPath(path, paint);
      default: // circled X (X Group mark motif, drawn not copied)
        canvas.drawCircle(Offset.zero, 15, paint);
        canvas.drawLine(const Offset(-6, -6), const Offset(6, 6), paint);
        canvas.drawLine(const Offset(6, -6), const Offset(-6, 6), paint);
    }
  }

  @override
  bool shouldRepaint(_DoodlePainter old) => old.color != color;
}
