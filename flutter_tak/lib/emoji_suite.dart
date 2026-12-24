import 'package:flutter/material.dart';
import 'theme_engine.dart';

class EmojiCategory {
  final String label;
  final String icon;
  final List<String> emojis;

  const EmojiCategory({
    required this.label,
    required this.icon,
    required this.emojis,
  });
}

/// Full categorized Emoji Suite widget backed by Google's bundled NotoColorEmoji fallback font.
class EmojiSuitePicker extends StatefulWidget {
  final void Function(String emoji) onEmojiSelected;
  final VoidCallback? onBackspace;

  static final RegExp _emojiRunRegex = RegExp(
    r'(?:[#*0-9]\uFE0F?\u20E3'
    r'|[\u{1F1E6}-\u{1F1FF}]{2}'
    r'|(?:[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{2300}-\u{23FF}\u{2B00}-\u{2BFF}\u{203C}\u{2049}\u{2122}\u{2139}\u{2194}-\u{21AA}\u{24C2}\u{25AA}-\u{25FE}\u{2934}-\u{2935}\u{3030}\u{303D}\u{3297}\u{3299}][\uFE0E\uFE0F]?)'
    r'(?:\u200D(?:[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{200D}\uFE0E\uFE0F\u{E0020}-\u{E007F}]+))*)+',
    unicode: true,
  );

  static bool hasEmoji(String text) => _emojiRunRegex.hasMatch(text);

  /// Splits [text] so standard letters, digits, and punctuation keep [baseStyle]
  /// untouched while only emoji runs use Google's bundled NotoColorEmoji font.
  static TextSpan buildMixedTextSpan(String text, TextStyle baseStyle) {
    final matches = _emojiRunRegex.allMatches(text).toList();
    if (matches.isEmpty) {
      return TextSpan(text: text, style: baseStyle);
    }
    final emojiStyle = baseStyle.copyWith(
      fontFamily: ThemeEngine.emojiFontFamily,
      fontFamilyFallback: ThemeEngine.emojiFontFallback,
    );
    final spans = <InlineSpan>[];
    int cursor = 0;
    for (final m in matches) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start), style: baseStyle));
      }
      spans.add(TextSpan(text: m.group(0), style: emojiStyle));
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor), style: baseStyle));
    }
    return TextSpan(children: spans, style: baseStyle);
  }

  const EmojiSuitePicker({
    super.key,
    required this.onEmojiSelected,
    this.onBackspace,
  });

  static const List<EmojiCategory> categories = [
    EmojiCategory(
      label: 'Smileys',
      icon: '😊',
      emojis: [
        '😀', '😃', '😄', '😁', '😆', '😅', '🤣', '😂',
        '🙂', '🙃', '😉', '😊', '😇', '🥰', '😍', '🤩',
        '😘', '😗', '😚', '😙', '🥲', '😋', '😛', '😜',
        '🤪', '😝', '🤑', '🤗', '🤭', '🤫', '🤔', '🤐',
        '🤨', '😐', '😑', '😶', '😏', '😒', '🙄', '😬',
        '😌', '😔', '😪', '🤤', '😴', '😷', '🤒', '🤕',
        '🤢', '🤮', '🤧', '🥵', '🥶', '🥴', '😵', '🤯',
        '🤠', '🥳', '🥸', '😎', '🤓', '🧐', '😕', '😟',
        '🙁', '😮', '😯', '😲', '😳', '🥺', '😦', '😧',
        '😨', '😰', '😥', '😢', '😭', '😱', '😖', '😣',
        '😞', '😓', '😩', '😫', '🥱', '😤', '😡', '😠',
        '🤬', '😈', '👿', '💀', '☠️', '💩', '🤡', '👻',
        '👽', '🤖', '🙈', '🙉', '🙊',
      ],
    ),
    EmojiCategory(
      label: 'Gestures',
      icon: '👍',
      emojis: [
        '👋', '🤚', '🖐️', '✋', '🖖', '👌', '🤌', '🤏',
        '✌️', '🤞', '🤟', '🤘', '🤙', '👈', '👉', '👆',
        '👇', '☝️', '👍', '👎', '✊', '👊', '🤛', '🤜',
        '👏', '🙌', '👐', '🤲', '🤝', '🙏', '✍️', '💪',
        '🦾', '👀', '👁️', '🧠', '🫂', '🫡', '🫶', '🫵',
      ],
    ),
    EmojiCategory(
      label: 'Hearts',
      icon: '❤️',
      emojis: [
        '❤️', '🧡', '💛', '💚', '💙', '💜', '🖤', '🤍',
        '🤎', '💔', '❣️', '💕', '💞', '💓', '💗', '💖',
        '💘', '💝', '💟', '💌', '💋', '💯', '💢', '💥',
        '💫', '💦', '💨', '🔥', '✨', '🌟', '⭐', '🎉',
        '🎊', '🎈', '🏆', '🥇', '🎯', '✅', '❌', '❓',
      ],
    ),
    EmojiCategory(
      label: 'Nature',
      icon: '🌿',
      emojis: [
        '🐶', '🐱', '🐭', '🐹', '🐰', '🦊', '🐻', '🐼',
        '🐨', '🐯', '🦁', '🐮', '🐷', '🐸', '🐵', '🐔',
        '🐧', '🐦', '🦉', '🦅', '🐝', '🦋', '🐢', '🐍',
        '🦈', '🐳', '🐬', '🌸', '🌺', '🌻', '🌹', '🌱',
        '🌲', '🌳', '🌴', '🌵', '🍁', '🍂', '☀️', '🌙',
        '⭐', '⚡', '☁️', '🌧️', '⛈️', '❄️', '🌈', '🌊',
      ],
    ),
    EmojiCategory(
      label: 'Food',
      icon: '🍕',
      emojis: [
        '🍎', '🍐', '🍊', '🍋', '🍌', '🍉', '🍇', '🍓',
        '🫐', '🍒', '🍑', '🥭', '🍍', '🥥', '🥑', '🍅',
        '🍞', '🥐', '🧀', '🥚', '🥓', '🍔', '🍟', '🍕',
        '🌭', '🥪', '🌮', '🌯', '🍜', '🍝', '🍣', '🍤',
        '🍦', '🍩', '🍪', '🎂', '🍰', '🍫', '🍿', '☕',
        '🍵', '🥤', '🍺', '🍻', '🥂', '🍷', '🥃', '🧃',
      ],
    ),
    EmojiCategory(
      label: 'Tech',
      icon: '🚀',
      emojis: [
        '🚀', '🛸', '✈️', '🚗', '🏎️', '🚲', '⛵', '⚓',
        '📱', '💻', '🖥️', '⌨️', '🖱️', '🖨️', '💾', '💿',
        '📡', '🔋', '🔌', '💡', '🔦', '🔒', '🔓', '🔑',
        '🛡️', '🧲', '⚙️', '🔧', '🔨', '🧰', '📦', '📁',
        '📂', '📄', '📎', '📌', '📍', '🔗', '💬', '📢',
        '🎧', '🎤', '🔊', '🎵', '🎶', '📷', '📹', '🎬',
      ],
    ),
    EmojiCategory(
      label: 'Symbols',
      icon: '🌐',
      emojis: [
        '🌐', '🏠', '🏢', '🏥', '🏦', '🗺️', '🧭', '⏰',
        '⏱️', '📅', '🔔', '🔕', '⚠️', '🚫', '⛔', '🔞',
        '♻️', '☑️', '✔️', '➕', '➖', '✖️', '➗', '♾️',
        '💲', '🆗', '🆕', '🆙', '🆘', '🏁', '🚩', '🏴',
        '🏳️', '☀️', '♠️', '♥️', '♦️', '♣️', '♟️', '🎲',
      ],
    ),
  ];

  @override
  State<EmojiSuitePicker> createState() => _EmojiSuitePickerState();
}

class _EmojiSuitePickerState extends State<EmojiSuitePicker> {
  int _selectedCategory = 0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final category = EmojiSuitePicker.categories[_selectedCategory];

    return Container(
      height: 220,
      decoration: BoxDecoration(
        color: theme.cardColor,
        border: Border(top: BorderSide(color: ThemeEngine.accentBorder(context), width: 1)),
      ),
      child: Column(
        children: [
          Container(
            height: 38,
            color: ThemeEngine.nestedSurface(context),
            child: Row(
              children: [
                Expanded(
                  child: ListView.builder(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    itemCount: EmojiSuitePicker.categories.length,
                    itemBuilder: (ctx, idx) {
                      final cat = EmojiSuitePicker.categories[idx];
                      final isSelected = idx == _selectedCategory;
                      return InkWell(
                        onTap: () => setState(() => _selectedCategory = idx),
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
                          decoration: BoxDecoration(
                            color: isSelected
                                ? theme.colorScheme.primary.withAlpha(48)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            border: isSelected
                                ? Border.all(color: theme.colorScheme.primary, width: 1)
                                : null,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                cat.icon,
                                style: TextStyle(
                                  fontSize: 15,
                                  fontFamily: ThemeEngine.emojiFontFamily,
                                  fontFamilyFallback: ThemeEngine.emojiFontFallback,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                cat.label,
                                style: TextStyle(
                                  color: isSelected ? Colors.white : const Color(0xFF90A0B0),
                                  fontSize: 11,
                                  fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
                if (widget.onBackspace != null)
                  IconButton(
                    icon: const Icon(Icons.backspace_outlined, size: 18, color: Color(0xFF90A0B0)),
                    tooltip: 'Backspace',
                    onPressed: widget.onBackspace,
                  ),
              ],
            ),
          ),
          Expanded(
            child: GridView.builder(
              padding: const EdgeInsets.all(8),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 42,
                mainAxisSpacing: 4,
                crossAxisSpacing: 4,
              ),
              itemCount: category.emojis.length,
              itemBuilder: (ctx, idx) {
                final emoji = category.emojis[idx];
                return InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => widget.onEmojiSelected(emoji),
                  child: Center(
                    child: Text(
                      emoji,
                      style: TextStyle(
                        fontSize: 22,
                        fontFamily: ThemeEngine.emojiFontFamily,
                        fontFamilyFallback: ThemeEngine.emojiFontFallback,
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
