import 'package:flutter/material.dart' show Material, MaterialType, ThemeMode;
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:macos_glass/macos_glass.dart';
import 'package:macos_ui/macos_ui.dart';

import 'core/models/osmium_settings.dart';
import 'state/app_controller.dart';
import 'ui/shell/mac_shell.dart';
import 'ui/theme/osmium_mac_theme.dart';

class OsmiumMacApp extends ConsumerWidget {
  const OsmiumMacApp({super.key, this.disableWallpaperTinting = false});

  final bool disableWallpaperTinting;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pref = ref.watch(
      appControllerProvider.select((c) => c.settings.themePreference),
    );
    return MacosApp(
      title: 'Osmium',
      debugShowCheckedModeBanner: false,
      theme: OsmiumMacTheme.light(),
      darkTheme: OsmiumMacTheme.dark(),
      themeMode: switch (pref) {
        ThemePreference.light => ThemeMode.light,
        ThemePreference.dark => ThemeMode.dark,
        ThemePreference.system => ThemeMode.system,
      },
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ],
      // Material ancestor so the few material primitives (selection areas,
      // tooltips) render without a Scaffold.
      builder: (context, child) => GlassTheme(
        data: switch (pref) {
          ThemePreference.dark => GlassThemeData.dark(),
          ThemePreference.light => GlassThemeData.light(),
          ThemePreference.system =>
            MediaQuery.platformBrightnessOf(context) == Brightness.dark
                ? GlassThemeData.dark()
                : GlassThemeData.light(),
        },
        child: Material(
          type: MaterialType.transparency,
          // Without this, Material applies the fallback light theme's text color.
          textStyle: MacosTheme.of(context).typography.body,
          child: child ?? const SizedBox.shrink(),
        ),
      ),
      home: MacShell(disableWallpaperTinting: disableWallpaperTinting),
    );
  }
}
