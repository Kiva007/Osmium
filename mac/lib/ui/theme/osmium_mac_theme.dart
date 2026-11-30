import 'package:flutter/widgets.dart';
import 'package:macos_ui/macos_ui.dart';

/// Osmium brand tokens on top of the macos_ui theme. Shared by every page so
/// cards, pills and live numbers look the same everywhere.
class OsmiumMacTheme {
  OsmiumMacTheme._();

  static const brandLight = Color(0xFF0067C0);
  static const brandDark = Color(0xFF60CDFF);
  static const success = Color(0xFF2EA043);
  static const warning = Color(0xFFD29922);
  static const danger = Color(0xFFC42B1C);

  /// Page content padding, matching the Windows content frame (24,16,24,20).
  static const pagePadding = EdgeInsets.fromLTRB(24, 16, 24, 20);
  static const double pageMaxWidth = 960;
  static const double cardRadius = 10;
  static const double rowMinHeight = 52;

  static MacosThemeData light() => MacosThemeData.light().copyWith(
    primaryColor: brandLight,
    accentColor: AccentColor.blue,
  );

  static MacosThemeData dark() => MacosThemeData.dark().copyWith(
    primaryColor: brandDark,
    accentColor: AccentColor.blue,
  );

  static bool isDark(BuildContext context) =>
      MacosTheme.brightnessOf(context) == Brightness.dark;

  static Color brand(BuildContext context) =>
      isDark(context) ? brandDark : brandLight;

  static Color cardFill(BuildContext context) =>
      isDark(context) ? const Color(0x0DFFFFFF) : const Color(0xB3FFFFFF);

  static Color cardStroke(BuildContext context) =>
      isDark(context) ? const Color(0x1AFFFFFF) : const Color(0x14000000);

  static Color divider(BuildContext context) =>
      isDark(context) ? const Color(0x14FFFFFF) : const Color(0x0F000000);

  // Follow the in-app appearance, not the system one.
  static Color secondaryText(BuildContext context) => isDark(context)
      ? MacosColors.secondaryLabelColor.darkColor
      : MacosColors.secondaryLabelColor.color;

  static Color tertiaryText(BuildContext context) => isDark(context)
      ? MacosColors.tertiaryLabelColor.darkColor
      : MacosColors.tertiaryLabelColor.color;

  /// Live numbers (RTT, FPS, bitrate, device IDs) must not jitter in width.
  static const tabular = [FontFeature.tabularFigures()];
}
