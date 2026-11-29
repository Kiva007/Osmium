import 'dart:math' as math;

import '../constants/osmium_constants.dart';
import '../input/hid_key_map.dart';

export '../input/hid_key_map.dart' show CommandKeyMapping;

enum OsdLevel { off, compact, standard, detailed }

enum ThemePreference { system, light, dark }

/// How the session window opens.
enum SessionWindowMode { windowed, fullScreen }

enum VideoCodecPref { auto, h264, hevc, av1 }

class ConnectionHistoryEntry {
  const ConnectionHistoryEntry({
    required this.deviceId,
    required this.deviceName,
    this.savedAccessCode = '',
    required this.lastConnectedAtMs,
    this.sameAccount = false,
  });

  final String deviceId;
  final String deviceName;
  final String savedAccessCode;
  final int lastConnectedAtMs;
  final bool sameAccount;

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'deviceName': deviceName,
    'savedAccessCode': savedAccessCode,
    'lastConnectedAtMs': lastConnectedAtMs,
    'sameAccount': sameAccount,
  };

  factory ConnectionHistoryEntry.fromJson(Map<String, dynamic> json) {
    return ConnectionHistoryEntry(
      deviceId: (json['deviceId'] ?? '').toString(),
      deviceName: (json['deviceName'] ?? '').toString(),
      savedAccessCode: (json['savedAccessCode'] ?? '').toString(),
      lastConnectedAtMs: (json['lastConnectedAtMs'] as num?)?.toInt() ?? 0,
      sameAccount: json['sameAccount'] == true,
    );
  }
}

class OsmiumSettings {
  const OsmiumSettings({
    this.desiredWidth = 1920,
    this.desiredHeight = 1080,
    this.desiredFps = 60,
    this.desiredBitrateKbps = 12000,
    this.autoBitrate = true,
    this.codecPref = VideoCodecPref.auto,
    this.enableHdr = false,
    this.enableYuv444 = false,
    this.enableAudio = true,
    this.enableEncryption = true,
    this.relayOnly = false,
    this.osdLevel = OsdLevel.compact,
    this.themePreference = ThemePreference.system,
    this.sharedClipboardEnabled = true,
    this.fileTransferEnabled = true,
    this.sessionWindowMode = SessionWindowMode.windowed,
    this.commandKeyMapping = CommandKeyMapping.ctrl,
    this.captureSystemKeys = false,
    this.absoluteMouse = true,
    this.swapMouseButtons = false,
    this.reverseScroll = false,
    this.multiController = false,
    this.swapFaceButtons = false,
    this.backgroundGamepad = false,
    this.keepAwake = true,
    this.connectionWarnings = true,
    this.showSidebarDevices = true,
    this.hiddenSidebarDeviceIds = const [],
    this.unlockBitrate = false,
  });

  final int desiredWidth;
  final int desiredHeight;
  final int desiredFps;
  final int desiredBitrateKbps;
  final bool autoBitrate;
  final VideoCodecPref codecPref;

  /// Bitrate ceiling sent to the host. In auto mode it follows resolution and
  /// frame rate (same table as the desktop client); the host's congestion
  /// control then adapts below it to what the link carries.
  int get streamBitrateKbps => autoBitrate
      ? recommendedBitrateKbps(
          desiredWidth,
          desiredHeight,
          desiredFps,
          yuv444: enableYuv444,
        )
      : desiredBitrateKbps;

  static int recommendedBitrateKbps(
    int width,
    int height,
    int fps, {
    bool yuv444 = false,
  }) {
    final effW = width > 0 ? width : 1920;
    final effH = height > 0 ? height : 1080;
    final fpsFactor = (fps <= 60 ? fps : math.sqrt(fps / 60.0) * 60.0) / 30.0;
    final pixels = effW * effH;
    const table = <(int, double)>[
      (640 * 360, 1.0),
      (854 * 480, 2.0),
      (1280 * 720, 5.0),
      (1920 * 1080, 10.0),
      (2560 * 1440, 20.0),
      (3840 * 2160, 40.0),
      (5120 * 2880, 65.0),
      (7680 * 4320, 120.0),
    ];
    var resFactor = table.last.$2;
    for (var i = 0; i < table.length; i++) {
      if (pixels <= table[i].$1) {
        if (i == 0 || pixels == table[i].$1) {
          resFactor = table[i].$2;
        } else {
          final t =
              (pixels - table[i - 1].$1) / (table[i].$1 - table[i - 1].$1);
          resFactor = table[i - 1].$2 + t * (table[i].$2 - table[i - 1].$2);
        }
        break;
      }
    }
    if (yuv444) resFactor *= 2.0;
    return ((resFactor * fpsFactor).round() * 1000).clamp(1000, 500000);
  }

  final bool enableHdr;
  final bool enableYuv444;
  final bool enableAudio;
  final bool enableEncryption;
  final bool relayOnly;
  final OsdLevel osdLevel;
  final ThemePreference themePreference;
  final bool sharedClipboardEnabled;
  final bool fileTransferEnabled;
  final SessionWindowMode sessionWindowMode;
  final CommandKeyMapping commandKeyMapping;

  /// Swallow Cmd+Tab and other system shortcuts while streaming
  /// (needs the Accessibility permission).
  final bool captureSystemKeys;

  /// Absolute pointer by default; pointer lock switches to relative.
  final bool absoluteMouse;
  final bool swapMouseButtons;
  final bool reverseScroll;
  final bool multiController;
  final bool swapFaceButtons;
  final bool backgroundGamepad;
  final bool keepAwake;
  final bool connectionWarnings;
  final bool showSidebarDevices;
  final List<String> hiddenSidebarDeviceIds;

  /// Raises the manual bitrate slider ceiling from 150 to 500 Mbps.
  final bool unlockBitrate;

  OsmiumSettings copyWith({
    int? desiredWidth,
    int? desiredHeight,
    int? desiredFps,
    int? desiredBitrateKbps,
    bool? autoBitrate,
    VideoCodecPref? codecPref,
    bool? enableHdr,
    bool? enableYuv444,
    bool? enableAudio,
    bool? enableEncryption,
    bool? relayOnly,
    OsdLevel? osdLevel,
    ThemePreference? themePreference,
    bool? sharedClipboardEnabled,
    bool? fileTransferEnabled,
    SessionWindowMode? sessionWindowMode,
    CommandKeyMapping? commandKeyMapping,
    bool? captureSystemKeys,
    bool? absoluteMouse,
    bool? swapMouseButtons,
    bool? reverseScroll,
    bool? multiController,
    bool? swapFaceButtons,
    bool? backgroundGamepad,
    bool? keepAwake,
    bool? connectionWarnings,
    bool? showSidebarDevices,
    List<String>? hiddenSidebarDeviceIds,
    bool? unlockBitrate,
  }) {
    return OsmiumSettings(
      desiredWidth: desiredWidth ?? this.desiredWidth,
      desiredHeight: desiredHeight ?? this.desiredHeight,
      desiredFps: desiredFps ?? this.desiredFps,
      desiredBitrateKbps: desiredBitrateKbps ?? this.desiredBitrateKbps,
      autoBitrate: autoBitrate ?? this.autoBitrate,
      codecPref: codecPref ?? this.codecPref,
      enableHdr: enableHdr ?? this.enableHdr,
      enableYuv444: enableYuv444 ?? this.enableYuv444,
      enableAudio: enableAudio ?? this.enableAudio,
      enableEncryption: enableEncryption ?? this.enableEncryption,
      relayOnly: relayOnly ?? this.relayOnly,
      osdLevel: osdLevel ?? this.osdLevel,
      themePreference: themePreference ?? this.themePreference,
      sharedClipboardEnabled:
          sharedClipboardEnabled ?? this.sharedClipboardEnabled,
      fileTransferEnabled: fileTransferEnabled ?? this.fileTransferEnabled,
      sessionWindowMode: sessionWindowMode ?? this.sessionWindowMode,
      commandKeyMapping: commandKeyMapping ?? this.commandKeyMapping,
      captureSystemKeys: captureSystemKeys ?? this.captureSystemKeys,
      absoluteMouse: absoluteMouse ?? this.absoluteMouse,
      swapMouseButtons: swapMouseButtons ?? this.swapMouseButtons,
      reverseScroll: reverseScroll ?? this.reverseScroll,
      multiController: multiController ?? this.multiController,
      swapFaceButtons: swapFaceButtons ?? this.swapFaceButtons,
      backgroundGamepad: backgroundGamepad ?? this.backgroundGamepad,
      keepAwake: keepAwake ?? this.keepAwake,
      connectionWarnings: connectionWarnings ?? this.connectionWarnings,
      showSidebarDevices: showSidebarDevices ?? this.showSidebarDevices,
      hiddenSidebarDeviceIds:
          hiddenSidebarDeviceIds ?? this.hiddenSidebarDeviceIds,
      unlockBitrate: unlockBitrate ?? this.unlockBitrate,
    );
  }

  Map<String, dynamic> toJson() => {
    'desiredWidth': desiredWidth,
    'desiredHeight': desiredHeight,
    'desiredFps': desiredFps,
    'desiredBitrateKbps': desiredBitrateKbps,
    'autoBitrate': autoBitrate,
    'codecPref': codecPref.index,
    'enableHdr': enableHdr,
    'enableYuv444': enableYuv444,
    'enableAudio': enableAudio,
    'enableEncryption': enableEncryption,
    'relayOnly': relayOnly,
    'osdLevel': osdLevel.index,
    'themePreference': themePreference.index,
    'sharedClipboardEnabled': sharedClipboardEnabled,
    'fileTransferEnabled': fileTransferEnabled,
    'sessionWindowMode': sessionWindowMode.index,
    'commandKeyMapping': commandKeyMapping.index,
    'captureSystemKeys': captureSystemKeys,
    'absoluteMouse': absoluteMouse,
    'swapMouseButtons': swapMouseButtons,
    'reverseScroll': reverseScroll,
    'multiController': multiController,
    'swapFaceButtons': swapFaceButtons,
    'backgroundGamepad': backgroundGamepad,
    'keepAwake': keepAwake,
    'connectionWarnings': connectionWarnings,
    'showSidebarDevices': showSidebarDevices,
    'hiddenSidebarDeviceIds': hiddenSidebarDeviceIds,
    'unlockBitrate': unlockBitrate,
  };

  factory OsmiumSettings.fromJson(Map<String, dynamic> json) {
    T enumAt<T>(List<T> values, dynamic idx, T fallback) {
      final i = (idx as num?)?.toInt();
      if (i == null || i < 0 || i >= values.length) return fallback;
      return values[i];
    }

    return OsmiumSettings(
      desiredWidth: (json['desiredWidth'] as num?)?.toInt() ?? 1920,
      desiredHeight: (json['desiredHeight'] as num?)?.toInt() ?? 1080,
      desiredFps: ((json['desiredFps'] as num?)?.toInt() ?? 60).clamp(
        OsmiumConstants.minStreamFps,
        OsmiumConstants.maxStreamFps,
      ),
      desiredBitrateKbps:
          (json['desiredBitrateKbps'] as num?)?.toInt() ?? 12000,
      autoBitrate: json['autoBitrate'] != false,
      codecPref: enumAt(
        VideoCodecPref.values,
        json['codecPref'],
        VideoCodecPref.auto,
      ),
      enableHdr: json['enableHdr'] == true,
      enableYuv444: json['enableYuv444'] == true,
      enableAudio: json['enableAudio'] != false,
      enableEncryption: json['enableEncryption'] != false,
      relayOnly: json['relayOnly'] == true,
      osdLevel: enumAt(OsdLevel.values, json['osdLevel'], OsdLevel.compact),
      themePreference: enumAt(
        ThemePreference.values,
        json['themePreference'],
        ThemePreference.system,
      ),
      sharedClipboardEnabled: json['sharedClipboardEnabled'] != false,
      fileTransferEnabled: json['fileTransferEnabled'] != false,
      sessionWindowMode: enumAt(
        SessionWindowMode.values,
        json['sessionWindowMode'],
        SessionWindowMode.windowed,
      ),
      commandKeyMapping: enumAt(
        CommandKeyMapping.values,
        json['commandKeyMapping'],
        CommandKeyMapping.ctrl,
      ),
      captureSystemKeys: json['captureSystemKeys'] == true,
      absoluteMouse: json['absoluteMouse'] != false,
      swapMouseButtons: json['swapMouseButtons'] == true,
      reverseScroll: json['reverseScroll'] == true,
      multiController: json['multiController'] == true,
      swapFaceButtons: json['swapFaceButtons'] == true,
      backgroundGamepad: json['backgroundGamepad'] == true,
      keepAwake: json['keepAwake'] != false,
      connectionWarnings: json['connectionWarnings'] != false,
      showSidebarDevices: json['showSidebarDevices'] != false,
      hiddenSidebarDeviceIds:
          (json['hiddenSidebarDeviceIds'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toList(),
      unlockBitrate: json['unlockBitrate'] == true,
    );
  }
}
