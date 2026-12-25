import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import 'tv_focus.dart';

class _TvKeyboardDismissIntent extends Intent {
  const _TvKeyboardDismissIntent();
}

/// A D-pad-driven on-screen keyboard drawn inside the Flutter tree.
///
/// On Android TV the platform IME lives in a separate window, but the remote's
/// D-pad keeps being delivered to the app: the framework's direction bindings
/// (see [tvShortcuts]) walk the page's focus ring while the IME's own keys
/// never get a press — the field highlights and types nothing. Handing the
/// D-pad to the IME is not something the framework exposes, so the keyboard is
/// rendered here instead: every key is an ordinary focus stop, so the same
/// D-pad that walks the rest of the 10-foot UI walks the keys, and OK types.
class TvKeyboard extends StatefulWidget {
  const TvKeyboard({
    super.key,
    required this.text,
    required this.onCharacter,
    required this.onBackspace,
    required this.onClear,
    required this.onSubmit,
    required this.onDismiss,
    this.submitLabel = 'Search',
  });

  /// What has been typed so far, echoed in the header so the query stays
  /// readable even when the field above has scrolled away.
  final String text;

  /// A printable character the user picked.
  final ValueChanged<String> onCharacter;

  final VoidCallback onBackspace;
  final VoidCallback onClear;

  /// Label for the commit key (Search in search fields, Done in forms).
  final String submitLabel;

  /// Commit and close.
  final VoidCallback onSubmit;

  /// Remote Back / Escape: close without committing.
  final VoidCallback onDismiss;

  @override
  State<TvKeyboard> createState() => _TvKeyboardState();
}

class _TvKeyboardState extends State<TvKeyboard> {
  /// Lowercase only: TMDb search ignores case, and a shift key is a lot of
  /// D-pad travel for nothing.
  static const List<String> _digits = [
    '1',
    '2',
    '3',
    '4',
    '5',
    '6',
    '7',
    '8',
    '9',
    '0',
  ];
  static const List<List<String>> _letterRows = [
    ['q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p'],
    ['a', 's', 'd', 'f', 'g', 'h', 'j', 'k', 'l'],
    ['z', 'x', 'c', 'v', 'b', 'n', 'm'],
  ];

  static const double _keyHeight = 32;
  static const double _keyGap = 4;
  static const double _keyRadius = 8;

  /// Keeps the D-pad inside the keyboard. Rising to the tab scope would let one
  /// Left press on the first key land on the side rail: the page behind is
  /// excluded from traversal while this is open, but the rail is not.
  final FocusScopeNode _scope = FocusScopeNode(
    debugLabel: 'TvKeyboard',
    directionalTraversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
  );

  /// Where the ring lands when the keyboard opens, so typing needs no hunt.
  final FocusNode _firstKeyNode = FocusNode(debugLabel: 'key 1');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _firstKeyNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _scope.dispose();
    _firstKeyNode.dispose();
    super.dispose();
  }

  /// Handles Back and, for a TV box with a real keyboard attached, printable
  /// keys — the keys themselves only claim the D-pad's OK press.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.goBack ||
        event.logicalKey == LogicalKeyboardKey.browserBack) {
      widget.onDismiss();
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent) {
      final char = event.character;
      if (char != null &&
          char.length == 1 &&
          char.codeUnitAt(0) >= 0x20 &&
          char.codeUnitAt(0) != 0x7f) {
        widget.onCharacter(char);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      // Override the app-level route-dismiss shortcut while this keyboard is
      // visible. Some TV remotes report Back as browserBack rather than Escape.
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.escape):
            _TvKeyboardDismissIntent(),
        SingleActivator(LogicalKeyboardKey.goBack):
            _TvKeyboardDismissIntent(),
        SingleActivator(LogicalKeyboardKey.browserBack):
            _TvKeyboardDismissIntent(),
      },
      child: Actions(
        actions: {
          _TvKeyboardDismissIntent:
              CallbackAction<_TvKeyboardDismissIntent>(
            onInvoke: (_) {
              widget.onDismiss();
              return null;
            },
          ),
        },
        child: FocusScope(
          node: _scope,
          child: Focus(
            canRequestFocus: false,
            onKeyEvent: _onKey,
            child: FocusTraversalGroup(
          // Widget order sorts the ring; directional movement stays geometric,
          // so Up/Down hop between rows and Left/Right stay on one.
          policy: WidgetOrderTraversalPolicy(),
          child: Container(
            decoration: const BoxDecoration(
              color: AppColors.surfaceContainerHigh,
              border: Border(
                top: BorderSide(color: AppColors.outlineVariant, width: 1),
              ),
              boxShadow: [
                BoxShadow(
                  color: Color(0x99000000),
                  blurRadius: 24,
                  offset: Offset(0, -8),
                ),
              ],
            ),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final keyWidth = (constraints.maxWidth -
                            _keyGap * (_digits.length - 1)) /
                        _digits.length;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildHeader(),
                        const SizedBox(height: 6),
                        _buildLetterRow(_digits, keyWidth, opensWithRing: true),
                        const SizedBox(height: _keyGap),
                        for (final row in _letterRows) ...[
                          _buildLetterRow(row, keyWidth),
                          const SizedBox(height: _keyGap),
                        ],
                        _buildActionRow(),
                      ],
                    );
                  },
                ),
              ),
            ),
            ),
          ),
        ),
      ),
    ),
  );
  }

  Widget _buildHeader() {
    final text = widget.text;
    final empty = text.isEmpty;
    return Row(
      children: [
        const Icon(Icons.search_rounded,
            size: 18, color: AppColors.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            empty ? 'Search movies, shows, genres…' : text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTheme.cardTitle.copyWith(
              fontSize: 14,
              color: empty ? AppColors.onSurfaceVariant : AppColors.white,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Text(
          'OK types · Back closes',
          style: AppTheme.metadata.copyWith(
            fontSize: 10,
            color: AppColors.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _buildLetterRow(
    List<String> keys,
    double keyWidth, {
    bool opensWithRing = false,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < keys.length; i++) ...[
          if (i > 0) const SizedBox(width: _keyGap),
          _key(
            label: keys[i],
            width: keyWidth,
            focusNode: opensWithRing && i == 0 ? _firstKeyNode : null,
            onSelect: () => widget.onCharacter(keys[i]),
          ),
        ],
      ],
    );
  }

  Widget _buildActionRow() {
    return Row(
      children: [
        Expanded(
          flex: 2,
          child: _key(
            label: '⌫',
            width: double.infinity,
            semanticLabel: 'Backspace',
            onSelect: widget.onBackspace,
          ),
        ),
        const SizedBox(width: _keyGap),
        Expanded(
          flex: 4,
          child: _key(
            label: 'Space',
            width: double.infinity,
            semanticLabel: 'Space',
            onSelect: () => widget.onCharacter(' '),
          ),
        ),
        const SizedBox(width: _keyGap),
        Expanded(
          flex: 2,
          child: _key(
            label: 'Clear',
            width: double.infinity,
            semanticLabel: 'Clear search',
            onSelect: widget.onClear,
          ),
        ),
        const SizedBox(width: _keyGap),
        Expanded(
          flex: 3,
          child: _key(
            label: widget.submitLabel,
            width: double.infinity,
            semanticLabel: widget.submitLabel,
            primary: true,
            onSelect: widget.onSubmit,
          ),
        ),
      ],
    );
  }

  Widget _key({
    required String label,
    required double width,
    required VoidCallback onSelect,
    FocusNode? focusNode,
    String? semanticLabel,
    bool primary = false,
  }) {
    return SizedBox(
      width: width,
      height: _keyHeight,
      child: TvFocusable(
        focusNode: focusNode,
        onSelect: onSelect,
        semanticLabel: semanticLabel ?? label,
        borderRadius: _keyRadius,
        scale: 1.08,
        child: Container(
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: primary ? AppColors.primary : AppColors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(_keyRadius),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.clip,
            style: AppTheme.cardTitle.copyWith(
              fontSize: primary ? 12 : 13,
              color: AppColors.white,
            ),
          ),
        ),
      ),
    );
  }
}
