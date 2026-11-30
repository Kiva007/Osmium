import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import '../theme/osmium_mac_theme.dart';
import '../widgets/glass_focus.dart';
import '../widgets/osmium_card.dart';

/// Windows device-page header: state pill, name, optional ID, ⋯ menu.
class DeviceHeader extends StatelessWidget {
  const DeviceHeader({
    super.key,
    required this.name,
    required this.online,
    required this.controlled,
    required this.menu,
    this.subtitle,
  });

  final String name;
  final bool online;
  final bool controlled;
  final String? subtitle;
  final List<MacosPulldownMenuEntry> menu;

  @override
  Widget build(BuildContext context) {
    final (label, color) = controlled
        ? ('被控中', OsmiumMacTheme.danger)
        : online
        ? ('在线', OsmiumMacTheme.success)
        : ('离线', OsmiumMacTheme.secondaryText(context));
    return Row(
      spacing: 10,
      children: [
        StatusPill(label: label, color: color),
        Flexible(
          child: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
          ),
        ),
        if (subtitle != null)
          Text(
            subtitle!,
            style: TextStyle(
              fontSize: 14,
              color: OsmiumMacTheme.secondaryText(context),
              fontFeatures: OsmiumMacTheme.tabular,
            ),
          ),
        MacosPulldownButton(icon: CupertinoIcons.ellipsis, items: menu),
      ],
    );
  }
}

class DockAction {
  const DockAction(
    this.icon,
    this.label,
    this.onPressed, {
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool danger;
}

/// Windows hero card: 240pt wallpaper with an optional "being controlled"
/// overlay, over a 50pt dock of evenly split actions and a trailing ⋯ menu.
class DeviceHero extends StatelessWidget {
  const DeviceHero({
    super.key,
    required this.wallpaper,
    required this.actions,
    required this.more,
    this.overlayTitle,
    this.overlaySince,
  });

  final String? wallpaper;
  final String? overlayTitle;
  final DateTime? overlaySince;
  final List<DockAction> actions;
  final List<MacosPulldownMenuEntry> more;

  @override
  Widget build(BuildContext context) {
    final brand = OsmiumMacTheme.brand(context);
    final divider = OsmiumMacTheme.divider(context);
    Widget vline() => Container(
      width: 1,
      margin: const EdgeInsets.symmetric(vertical: 10),
      color: divider,
    );
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: OsmiumMacTheme.cardFill(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: OsmiumMacTheme.cardStroke(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 240,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        brand.withValues(alpha: 0.28),
                        brand.withValues(alpha: 0.06),
                      ],
                    ),
                  ),
                ),
                if (wallpaper != null)
                  Image.file(
                    File(wallpaper!),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                if (overlayTitle != null)
                  ColoredBox(
                    color: const Color(0x59000000),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      spacing: 6,
                      children: [
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Text(
                            overlayTitle!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Color(0xFFFFFFFF),
                              fontSize: 22,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        _Elapsed(since: overlaySince ?? DateTime.now()),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          Container(
            height: 50,
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: divider)),
            ),
            child: Row(
              children: [
                for (final a in actions) ...[
                  Expanded(child: _DockButton(action: a)),
                  vline(),
                ],
                SizedBox(
                  width: 52,
                  child: Center(
                    child: MacosPulldownButton(
                      icon: CupertinoIcons.ellipsis,
                      items: more,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DockButton extends StatefulWidget {
  const _DockButton({required this.action});

  final DockAction action;

  @override
  State<_DockButton> createState() => _DockButtonState();
}

class _DockButtonState extends State<_DockButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    final enabled = a.onPressed != null;
    final color = a.danger
        ? OsmiumMacTheme.danger
        : MacosTheme.of(context).typography.body.color;
    return Semantics(
      button: true,
      enabled: enabled,
      label: a.label,
      child: GlassFocus(
        onActivate: a.onPressed,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: a.onPressed,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              color: enabled && _hover
                  ? OsmiumMacTheme.divider(context)
                  : const Color(0x00000000),
              child: Opacity(
                opacity: enabled ? 1 : 0.4,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 8,
                  children: [
                    MacosIcon(a.icon, size: 18, color: color),
                    Flexible(
                      child: Text(
                        a.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: color),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Elapsed extends StatefulWidget {
  const _Elapsed({required this.since});

  final DateTime since;

  @override
  State<_Elapsed> createState() => _ElapsedState();
}

class _ElapsedState extends State<_Elapsed> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    var d = DateTime.now().difference(widget.since);
    if (d.isNegative) d = Duration.zero;
    String two(int n) => n.toString().padLeft(2, '0');
    final mmss = '${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
    return Text(
      d.inHours >= 1 ? '${two(d.inHours)}:$mmss' : mmss,
      style: const TextStyle(
        color: Color(0xE6FFFFFF),
        fontSize: 15,
        fontWeight: FontWeight.w500,
        fontFeatures: OsmiumMacTheme.tabular,
      ),
    );
  }
}
