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
                                style: const TextStyle(
                                  fontSize: 15,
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
                      style: const TextStyle(
                        fontSize: 22,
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
