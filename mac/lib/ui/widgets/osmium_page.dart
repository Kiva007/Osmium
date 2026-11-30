import 'package:flutter/widgets.dart';
import 'package:macos_ui/macos_ui.dart';

import '../theme/osmium_mac_theme.dart';

/// Standard sidebar destination: unified toolbar with the page title and
/// actions, then scrollable content capped at a readable width.
///
/// Use [body] for content that manages its own scrolling (lists, tab views);
/// otherwise pass [children] and they are stacked in a scroll view.
class OsmiumPage extends StatelessWidget {
  const OsmiumPage({
    super.key,
    required this.title,
    this.actions = const [],
    this.children = const [],
    this.body,
    this.spacing = 16,
    this.maxWidth = OsmiumMacTheme.pageMaxWidth,
    this.leading,
  });

  final String title;
  final List<ToolbarItem> actions;
  final List<Widget> children;
  final Widget? body;
  final double spacing;
  final double maxWidth;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    return MacosScaffold(
      toolBar: ToolBar(
        title: Text(title),
        titleWidth: 260,
        leading: leading,
        automaticallyImplyLeading: false,
        // Always a list: toggling between null and a list crashes ToolBar.
        actions: actions,
      ),
      children: [
        ContentArea(
          builder: (context, scrollController) {
            if (body != null) return body!;
            return SingleChildScrollView(
              controller: scrollController,
              padding: OsmiumMacTheme.pagePadding,
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxWidth),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < children.length; i++) ...[
                        if (i > 0) SizedBox(height: spacing),
                        children[i],
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// Small grey heading above a group of cards.
class SectionHeader extends StatelessWidget {
  const SectionHeader(this.text, {super.key, this.trailing});

  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: theme.typography.headline.copyWith(
                fontWeight: FontWeight.w600,
                color: OsmiumMacTheme.secondaryText(context),
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}
