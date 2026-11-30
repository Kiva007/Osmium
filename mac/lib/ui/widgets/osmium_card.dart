import 'package:flutter/cupertino.dart' show CupertinoIcons, CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:macos_glass/macos_glass.dart';
import 'package:macos_ui/macos_ui.dart';

import '../theme/osmium_mac_theme.dart';
import 'glass_focus.dart';

class OsmiumButton extends StatelessWidget {
  const OsmiumButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.controlSize = ControlSize.regular,
    this.secondary = false,
  });

  final VoidCallback? onPressed;
  final Widget child;
  final ControlSize controlSize;
  final bool secondary;

  @override
  Widget build(BuildContext context) => GlassFocus(
    onActivate: onPressed,
    child: GlassButton(
      onPressed: onPressed,
      style: secondary ? GlassButtonStyle.bezel : GlassButtonStyle.primary,
      size: controlSize == ControlSize.large
          ? GlassControlSize.large
          : controlSize == ControlSize.small || controlSize == ControlSize.mini
          ? GlassControlSize.small
          : GlassControlSize.regular,
      child: child,
    ),
  );
}

/// Shared control height so fields and buttons in one row line up (Windows
/// uses 36–38 for inputs and their action buttons).
const double kOsmiumControlHeight = 34;

/// Single-line text field at [kOsmiumControlHeight], with an optional
/// show/hide toggle for secrets.
class OsmiumField extends StatefulWidget {
  const OsmiumField({
    super.key,
    this.controller,
    this.placeholder,
    this.onSubmitted,
    this.onChanged,
    this.inputFormatters,
    this.secret = false,
    this.enabled = true,
    this.autofocus = false,
  });

  final TextEditingController? controller;
  final String? placeholder;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;
  final List<TextInputFormatter>? inputFormatters;
  final bool secret;
  final bool enabled;
  final bool autofocus;

  @override
  State<OsmiumField> createState() => _OsmiumFieldState();
}

class _OsmiumFieldState extends State<OsmiumField> {
  final _focus = FocusNode();
  late bool _obscure = widget.secret;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GlassTheme.of(context);
    final focused = _focus.hasFocus;
    return SizedBox(
      height: kOsmiumControlHeight,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: t.fieldFill,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: focused ? t.accent : t.fieldBorder,
            width: focused ? 1.5 : 0.8,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: CupertinoTextField(
                controller: widget.controller,
                focusNode: _focus,
                autofocus: widget.autofocus,
                enabled: widget.enabled,
                placeholder: widget.placeholder,
                onSubmitted: widget.onSubmitted,
                onChanged: widget.onChanged,
                inputFormatters: widget.inputFormatters,
                obscureText: _obscure,
                cursorColor: t.accent,
                cursorWidth: 1.5,
                style: widget.enabled
                    ? t.body
                    : t.body.copyWith(color: t.tertiaryLabel),
                placeholderStyle: t.body.copyWith(color: t.tertiaryLabel),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                // Empty (non-null) decoration: a null one paints a grey band when disabled.
                decoration: const BoxDecoration(),
              ),
            ),
            if (widget.secret)
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _obscure = !_obscure),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  child: Icon(
                    _obscure ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                    size: 15,
                    color: t.secondaryLabel,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Rounded translucent card used for every grouped surface.
class OsmiumCard extends StatelessWidget {
  const OsmiumCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final card = DecoratedBox(
      decoration: BoxDecoration(
        color: OsmiumMacTheme.cardFill(context),
        borderRadius: BorderRadius.circular(OsmiumMacTheme.cardRadius),
        border: Border.all(color: OsmiumMacTheme.cardStroke(context)),
      ),
      child: Padding(padding: padding, child: child),
    );
    if (onTap == null) return card;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(onTap: onTap, child: card),
    );
  }
}

/// A card of [SettingsRow]s separated by hairlines, like a grouped
/// NSTableView / the Windows SettingsRowCard stack.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, this.title, required this.children});

  final String? title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final list = children;
    final card = DecoratedBox(
      decoration: BoxDecoration(
        color: OsmiumMacTheme.cardFill(context),
        borderRadius: BorderRadius.circular(
          list.length > 1 ? OsmiumMacTheme.cardRadius : 8,
        ),
        border: Border.all(color: OsmiumMacTheme.cardStroke(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < list.length; i++) ...[
            if (i > 0)
              Container(height: 1, color: OsmiumMacTheme.divider(context)),
            list[i],
          ],
        ],
      ),
    );
    if (title == null) return card;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Text(
            title!,
            style: MacosTheme.of(context).typography.headline.copyWith(
              fontWeight: FontWeight.w600,
              color: OsmiumMacTheme.secondaryText(context),
            ),
          ),
        ),
        card,
      ],
    );
  }
}

/// Icon, title, optional one-line caption, trailing control.
class SettingsRow extends StatelessWidget {
  const SettingsRow({
    super.key,
    required this.title,
    this.icon,
    this.caption,
    this.trailing,
    this.onTap,
    this.enabled = true,
  });

  final String title;
  final IconData? icon;
  final String? caption;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 64),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        child: Row(
          children: [
            if (icon != null) ...[
              SizedBox(width: 28, child: MacosIcon(icon, size: 20)),
              const SizedBox(width: 14),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.typography.body.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (caption != null && caption!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        caption!,
                        style: theme.typography.footnote.copyWith(
                          color: OsmiumMacTheme.secondaryText(context),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 12), trailing!],
          ],
        ),
      ),
    );
    final body = Opacity(opacity: enabled ? 1 : 0.45, child: row);
    if (onTap == null || !enabled) return body;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: body,
      ),
    );
  }
}

/// A keyboard-accessible macOS toggle.
class SwitchRow extends StatelessWidget {
  const SwitchRow({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.icon,
    this.caption,
  });

  final String title;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final IconData? icon;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    return SettingsRow(
      title: title,
      icon: icon,
      caption: caption,
      enabled: onChanged != null,
      trailing: GlassFocus(
        onActivate: onChanged == null ? null : () => onChanged!(!value),
        child: Semantics(
          label: title,
          child: GlassSwitch(value: value, onChanged: onChanged),
        ),
      ),
    );
  }
}

/// [SettingsRow] with a [MacosPopupButton] over [options].
class PopupRow<T> extends StatelessWidget {
  const PopupRow({
    super.key,
    required this.title,
    required this.value,
    required this.options,
    required this.onChanged,
    this.icon,
    this.caption,
  });

  final String title;
  final T value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;
  final IconData? icon;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    return SettingsRow(
      title: title,
      icon: icon,
      caption: caption,
      enabled: onChanged != null,
      trailing: MacosPopupButton<T>(
        value: options.containsKey(value) ? value : null,
        onChanged: onChanged == null
            ? null
            : (v) {
                if (v != null) onChanged!(v);
              },
        items: [
          for (final e in options.entries)
            MacosPopupMenuItem<T>(value: e.key, child: Text(e.value)),
        ],
      ),
    );
  }
}

/// Coloured capsule for online / controlled / offline states.
class StatusPill extends StatelessWidget {
  const StatusPill({super.key, required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: MacosTheme.of(context).typography.caption1
                .copyWith(color: color, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

/// Centered icon + title (+ optional action) for empty and signed-out states.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.message,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MacosIcon(
            icon,
            size: 40,
            color: OsmiumMacTheme.tertiaryText(context),
          ),
          const SizedBox(height: 14),
          Text(title, style: theme.typography.title3),
          if (message != null) ...[
            const SizedBox(height: 6),
            Text(
              message!,
              textAlign: TextAlign.center,
              style: theme.typography.body.copyWith(
                color: OsmiumMacTheme.secondaryText(context),
              ),
            ),
          ],
          if (action != null) ...[const SizedBox(height: 18), action!],
        ],
      ),
    );
  }
}
