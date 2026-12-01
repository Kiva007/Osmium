import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:osmium_mac/core/models/osmium_settings.dart';
import 'package:osmium_mac/core/models/remote_session_profile.dart';

void main() {
  test('profile keeps only session changes and round-trips', () {
    const base = OsmiumSettings();
    final changed = RemoteSessionProfile.diff(
      base,
      base.copyWith(desiredFps: 120, enableHdr: true),
    );
    expect(changed, {'desiredFps': 120, 'enableHdr': true});

    final profile = RemoteSessionProfile(settings: changed)
      ..displayIndex = 1
      ..privacyScreen = true;
    final restored = RemoteSessionProfile.fromJson(
      jsonDecode(jsonEncode(profile.toJson())) as Map<String, dynamic>,
    );
    expect(restored.displayIndex, 1);
    expect(restored.privacyScreen, true);
    expect(restored.micEnabled, isNull);

    final applied = restored.apply(base.copyWith(desiredWidth: 2560));
    expect(applied.desiredFps, 120);
    expect(applied.enableHdr, true);
    expect(applied.desiredWidth, 2560);
  });
}
