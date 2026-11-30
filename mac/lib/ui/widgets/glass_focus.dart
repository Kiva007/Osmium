import 'package:flutter/widgets.dart';
import 'package:macos_glass/macos_glass.dart';

/// Adds keyboard activation to macos_glass controls, which only handle pointer taps.
class GlassFocus extends StatefulWidget {
  const GlassFocus({super.key, required this.onActivate, required this.child});

  final VoidCallback? onActivate;
  final Widget child;

  @override
  State<GlassFocus> createState() => _GlassFocusState();
}

class _GlassFocusState extends State<GlassFocus> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final action = widget.onActivate;
    return FocusableActionDetector(
      enabled: action != null,
      onShowFocusHighlight: (focused) => setState(() => _focused = focused),
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) => action?.call(),
        ),
      },
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: _focused
              ? Border.all(color: GlassTheme.of(context).accent, width: 2)
              : null,
        ),
        child: widget.child,
      ),
    );
  }
}
