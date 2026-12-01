import 'dart:math' as math;

import 'gamepad_mapping.dart';

import '../constants/osmium_constants.dart';
import '../input/hid_key_map.dart';

export '../input/hid_key_map.dart' show CommandKeyMapping;

enum OsdLevel { off, compact, standard, detailed }

enum ThemePreference { system, light, dark }

/// How the session window opens.
enum SessionWindowMode { windowed, fullScreen }

enum VideoCodecPref { auto, h264, hevc, av1 }

/// Windows `HardwarePreference` for the host encoder.
enum HostEncoderMode { auto, hardware, software }

/// Windows `AccessCodeRefreshPolicy`; indices match the Windows values.
enum AccessCodeRefreshPolicy { manualOnly, afterEachSession, onAppStartup }

// The order is also used by the auxiliary transfer protocol.
enum FileTransferDirection { bidirectional, controllerToHost, hostToController }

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
    this.muteOnFocusLoss = false,
    this.muteHostSpeakers = false,
    this.stunPortOverride = 0,
    this.udpVideoMtu = 0,
    this.bypassLocalProxy = true,
    this.requireApprovalDialog = false,
    this.useFixedAccessCode = false,
    this.hostCaptureAudio = true,
    this.hostCaptureCursor = true,
    this.hostAllowInputControl = true,
    this.hostAllowFileTransfer = true,
    this.hostAllowClipboard = false,
    this.hostAllowQuickLaunch = false,
    this.hostAllowRemotePower = false,
    this.osdLevel = OsdLevel.compact,
    this.themePreference = ThemePreference.system,
    this.sharedClipboardEnabled = true,
    this.fileTransferEnabled = true,
    this.fileTransferDirection = FileTransferDirection.bidirectional,
    this.sessionWindowMode = SessionWindowMode.windowed,
    this.commandKeyMapping = CommandKeyMapping.ctrl,
    this.captureSystemKeys = false,
    this.absoluteMouse = true,
    this.swapMouseButtons = false,
    this.reverseScroll = false,
    this.multiController = false,
    this.gamepadMouse = false,
    this.swapFaceButtons = false,
    this.backgroundGamepad = false,
    this.gamepadBindings = const {},
    this.gamepadProfiles = const {},
    this.keepAwake = true,
    this.connectionWarnings = true,
    this.showSidebarDevices = true,
    this.hiddenSidebarDeviceIds = const [],
    this.unlockBitrate = false,
    this.hostDisplayIndex = 0,
    this.hostMaxWidth = 0,
    this.hostMaxHeight = 0,
    this.hostLimitVideoRates = false,
    this.hostMaxFps = 120,
    this.hostMaxBitrateKbps = 60000,
    this.hostCodec = VideoCodecPref.auto,
    this.hostEncoderMode = HostEncoderMode.auto,
    this.accessCodeRefreshPolicy = AccessCodeRefreshPolicy.afterEachSession,
    this.hostAllowPrivacyScreen = true,
    this.hostUsePrivacyWallpaper = false,
    this.hostNotifyOnConnect = true,
    this.hostFlashDockOnConnect = true,
    this.hostLockWindowDuringRemote = false,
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
  final bool muteOnFocusLoss;
  final bool muteHostSpeakers;
  final int stunPortOverride;
  final int udpVideoMtu;
  final bool bypassLocalProxy;

  /// Ask on this Mac before a code-verified, non-same-account peer connects.
  final bool requireApprovalDialog;

  /// Also accept the Keychain-stored fixed code (Windows UseFixedAccessCode).
  final bool useFixedAccessCode;
  final bool hostCaptureAudio;
  final bool hostCaptureCursor;
  final bool hostAllowInputControl;
  final bool hostAllowFileTransfer;
  final bool hostAllowClipboard;
  final bool hostAllowQuickLaunch;
  final bool hostAllowRemotePower;
  final OsdLevel osdLevel;
  final ThemePreference themePreference;
  final bool sharedClipboardEnabled;
  final bool fileTransferEnabled;
  final FileTransferDirection fileTransferDirection;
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
  final bool gamepadMouse;
  final bool swapFaceButtons;
  final bool backgroundGamepad;
  final Map<String, String> gamepadBindings;
  final Map<String, Map<String, String>> gamepadProfiles;

  Map<String, String> bindingsForGamepad(String profile) =>
      gamepadProfiles[profile] ?? gamepadBindings;

  final bool keepAwake;
  final bool connectionWarnings;
  final bool showSidebarDevices;
  final List<String> hiddenSidebarDeviceIds;

  /// Raises the manual bitrate slider ceiling from 150 to 500 Mbps.
  final bool unlockBitrate;

  /// Shared display, in the host's order (primary first, then left to right).
  final int hostDisplayIndex;

  /// 0×0 keeps the display's native resolution.
  final int hostMaxWidth;
  final int hostMaxHeight;

  /// [hostMaxFps] and [hostMaxBitrateKbps] apply only while this is on.
  final bool hostLimitVideoRates;
  final int hostMaxFps;
  final int hostMaxBitrateKbps;

  /// Used when the controller leaves the codec on auto (Windows HostCodec).
  final VideoCodecPref hostCodec;
  final HostEncoderMode hostEncoderMode;
  final AccessCodeRefreshPolicy accessCodeRefreshPolicy;

  /// Lets the controller black out this Mac's screens while input is allowed.
  final bool hostAllowPrivacyScreen;

  /// Show the imported picture instead of black on the privacy screen.
  final bool hostUsePrivacyWallpaper;
  final bool hostNotifyOnConnect;

  /// Windows HostFlashTaskbarOnConnect: badge and bounce the Dock icon.
  final bool hostFlashDockOnConnect;
  final bool hostLockWindowDuringRemote;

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
    bool? muteOnFocusLoss,
    bool? muteHostSpeakers,
    int? stunPortOverride,
    int? udpVideoMtu,
    bool? bypassLocalProxy,
    bool? requireApprovalDialog,
    bool? useFixedAccessCode,
    bool? hostCaptureAudio,
    bool? hostCaptureCursor,
    bool? hostAllowInputControl,
    bool? hostAllowFileTransfer,
    bool? hostAllowClipboard,
    bool? hostAllowQuickLaunch,
    bool? hostAllowRemotePower,
    OsdLevel? osdLevel,
    ThemePreference? themePreference,
    bool? sharedClipboardEnabled,
    bool? fileTransferEnabled,
    FileTransferDirection? fileTransferDirection,
    SessionWindowMode? sessionWindowMode,
    CommandKeyMapping? commandKeyMapping,
    bool? captureSystemKeys,
    bool? absoluteMouse,
    bool? swapMouseButtons,
    bool? reverseScroll,
    bool? multiController,
    bool? gamepadMouse,
    bool? swapFaceButtons,
    bool? backgroundGamepad,
    Map<String, String>? gamepadBindings,
    Map<String, Map<String, String>>? gamepadProfiles,
    bool? keepAwake,
    bool? connectionWarnings,
    bool? showSidebarDevices,
    List<String>? hiddenSidebarDeviceIds,
    bool? unlockBitrate,
    int? hostDisplayIndex,
    int? hostMaxWidth,
    int? hostMaxHeight,
    bool? hostLimitVideoRates,
    int? hostMaxFps,
    int? hostMaxBitrateKbps,
    VideoCodecPref? hostCodec,
    HostEncoderMode? hostEncoderMode,
    AccessCodeRefreshPolicy? accessCodeRefreshPolicy,
    bool? hostAllowPrivacyScreen,
    bool? hostUsePrivacyWallpaper,
    bool? hostNotifyOnConnect,
    bool? hostFlashDockOnConnect,
    bool? hostLockWindowDuringRemote,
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
      muteOnFocusLoss: muteOnFocusLoss ?? this.muteOnFocusLoss,
      muteHostSpeakers: muteHostSpeakers ?? this.muteHostSpeakers,
      stunPortOverride: stunPortOverride ?? this.stunPortOverride,
      udpVideoMtu: udpVideoMtu ?? this.udpVideoMtu,
      bypassLocalProxy: bypassLocalProxy ?? this.bypassLocalProxy,
      requireApprovalDialog:
          requireApprovalDialog ?? this.requireApprovalDialog,
      useFixedAccessCode: useFixedAccessCode ?? this.useFixedAccessCode,
      hostCaptureAudio: hostCaptureAudio ?? this.hostCaptureAudio,
      hostCaptureCursor: hostCaptureCursor ?? this.hostCaptureCursor,
      hostAllowInputControl:
          hostAllowInputControl ?? this.hostAllowInputControl,
      hostAllowFileTransfer:
          hostAllowFileTransfer ?? this.hostAllowFileTransfer,
      hostAllowClipboard: hostAllowClipboard ?? this.hostAllowClipboard,
      hostAllowQuickLaunch: hostAllowQuickLaunch ?? this.hostAllowQuickLaunch,
      hostAllowRemotePower: hostAllowRemotePower ?? this.hostAllowRemotePower,
      osdLevel: osdLevel ?? this.osdLevel,
      themePreference: themePreference ?? this.themePreference,
      sharedClipboardEnabled:
          sharedClipboardEnabled ?? this.sharedClipboardEnabled,
      fileTransferEnabled: fileTransferEnabled ?? this.fileTransferEnabled,
      fileTransferDirection:
          fileTransferDirection ?? this.fileTransferDirection,
      sessionWindowMode: sessionWindowMode ?? this.sessionWindowMode,
      commandKeyMapping: commandKeyMapping ?? this.commandKeyMapping,
      captureSystemKeys: captureSystemKeys ?? this.captureSystemKeys,
      absoluteMouse: absoluteMouse ?? this.absoluteMouse,
      swapMouseButtons: swapMouseButtons ?? this.swapMouseButtons,
      reverseScroll: reverseScroll ?? this.reverseScroll,
      multiController: multiController ?? this.multiController,
      gamepadMouse: gamepadMouse ?? this.gamepadMouse,
      swapFaceButtons: swapFaceButtons ?? this.swapFaceButtons,
      backgroundGamepad: backgroundGamepad ?? this.backgroundGamepad,
      gamepadBindings: gamepadBindings ?? this.gamepadBindings,
      gamepadProfiles: gamepadProfiles ?? this.gamepadProfiles,
      keepAwake: keepAwake ?? this.keepAwake,
      connectionWarnings: connectionWarnings ?? this.connectionWarnings,
      showSidebarDevices: showSidebarDevices ?? this.showSidebarDevices,
      hiddenSidebarDeviceIds:
          hiddenSidebarDeviceIds ?? this.hiddenSidebarDeviceIds,
      unlockBitrate: unlockBitrate ?? this.unlockBitrate,
      hostDisplayIndex: hostDisplayIndex ?? this.hostDisplayIndex,
      hostMaxWidth: hostMaxWidth ?? this.hostMaxWidth,
      hostMaxHeight: hostMaxHeight ?? this.hostMaxHeight,
      hostLimitVideoRates: hostLimitVideoRates ?? this.hostLimitVideoRates,
      hostMaxFps: hostMaxFps ?? this.hostMaxFps,
      hostMaxBitrateKbps: hostMaxBitrateKbps ?? this.hostMaxBitrateKbps,
      hostCodec: hostCodec ?? this.hostCodec,
      hostEncoderMode: hostEncoderMode ?? this.hostEncoderMode,
      accessCodeRefreshPolicy:
          accessCodeRefreshPolicy ?? this.accessCodeRefreshPolicy,
      hostAllowPrivacyScreen:
          hostAllowPrivacyScreen ?? this.hostAllowPrivacyScreen,
      hostUsePrivacyWallpaper:
          hostUsePrivacyWallpaper ?? this.hostUsePrivacyWallpaper,
      hostNotifyOnConnect: hostNotifyOnConnect ?? this.hostNotifyOnConnect,
      hostFlashDockOnConnect:
          hostFlashDockOnConnect ?? this.hostFlashDockOnConnect,
      hostLockWindowDuringRemote:
          hostLockWindowDuringRemote ?? this.hostLockWindowDuringRemote,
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
    'muteOnFocusLoss': muteOnFocusLoss,
    'muteHostSpeakers': muteHostSpeakers,
    'stunPortOverride': stunPortOverride,
    'udpVideoMtu': udpVideoMtu,
    'bypassLocalProxy': bypassLocalProxy,
    'requireApprovalDialog': requireApprovalDialog,
    'useFixedAccessCode': useFixedAccessCode,
    'hostCaptureAudio': hostCaptureAudio,
    'hostCaptureCursor': hostCaptureCursor,
    'hostAllowInputControl': hostAllowInputControl,
    'hostAllowFileTransfer': hostAllowFileTransfer,
    'hostAllowClipboard': hostAllowClipboard,
    'hostAllowQuickLaunch': hostAllowQuickLaunch,
    'hostAllowRemotePower': hostAllowRemotePower,
    'osdLevel': osdLevel.index,
    'themePreference': themePreference.index,
    'sharedClipboardEnabled': sharedClipboardEnabled,
    'fileTransferEnabled': fileTransferEnabled,
    'fileTransferDirection': fileTransferDirection.index,
    'sessionWindowMode': sessionWindowMode.index,
    'commandKeyMapping': commandKeyMapping.index,
    'captureSystemKeys': captureSystemKeys,
    'absoluteMouse': absoluteMouse,
    'swapMouseButtons': swapMouseButtons,
    'reverseScroll': reverseScroll,
    'multiController': multiController,
    'gamepadMouse': gamepadMouse,
    'swapFaceButtons': swapFaceButtons,
    'backgroundGamepad': backgroundGamepad,
    'gamepadBindings': gamepadBindings,
    'gamepadProfiles': gamepadProfiles,
    'keepAwake': keepAwake,
    'connectionWarnings': connectionWarnings,
    'showSidebarDevices': showSidebarDevices,
    'hiddenSidebarDeviceIds': hiddenSidebarDeviceIds,
    'unlockBitrate': unlockBitrate,
    'hostDisplayIndex': hostDisplayIndex,
    'hostMaxWidth': hostMaxWidth,
    'hostMaxHeight': hostMaxHeight,
    'hostLimitVideoRates': hostLimitVideoRates,
    'hostMaxFps': hostMaxFps,
    'hostMaxBitrateKbps': hostMaxBitrateKbps,
    'hostCodec': hostCodec.index,
    'hostEncoderMode': hostEncoderMode.index,
    'accessCodeRefreshPolicy': accessCodeRefreshPolicy.index,
    'hostAllowPrivacyScreen': hostAllowPrivacyScreen,
    'hostUsePrivacyWallpaper': hostUsePrivacyWallpaper,
    'hostNotifyOnConnect': hostNotifyOnConnect,
    'hostFlashDockOnConnect': hostFlashDockOnConnect,
    'hostLockWindowDuringRemote': hostLockWindowDuringRemote,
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
      udpVideoMtu: (json['udpVideoMtu'] as num?)?.toInt() ?? 0,
      muteOnFocusLoss: json['muteOnFocusLoss'] == true,
      muteHostSpeakers: json['muteHostSpeakers'] == true,
      stunPortOverride:
          (json['stunPortOverride'] as num?)?.toInt().clamp(0, 65535) ?? 0,
      bypassLocalProxy: json['bypassLocalProxy'] != false,
      requireApprovalDialog: json['requireApprovalDialog'] == true,
      useFixedAccessCode: json['useFixedAccessCode'] == true,
      hostCaptureAudio: json['hostCaptureAudio'] != false,
      hostCaptureCursor: json['hostCaptureCursor'] != false,
      hostAllowInputControl: json['hostAllowInputControl'] != false,
      hostAllowFileTransfer: json['hostAllowFileTransfer'] != false,
      hostAllowClipboard: json['hostAllowClipboard'] == true,
      hostAllowQuickLaunch: json['hostAllowQuickLaunch'] == true,
      hostAllowRemotePower: json['hostAllowRemotePower'] == true,
      osdLevel: enumAt(OsdLevel.values, json['osdLevel'], OsdLevel.compact),
      themePreference: enumAt(
        ThemePreference.values,
        json['themePreference'],
        ThemePreference.system,
      ),
      sharedClipboardEnabled: json['sharedClipboardEnabled'] != false,
      fileTransferEnabled: json['fileTransferEnabled'] != false,
      fileTransferDirection: enumAt(
        FileTransferDirection.values,
        json['fileTransferDirection'],
        FileTransferDirection.bidirectional,
      ),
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
      gamepadMouse: json['gamepadMouse'] == true,
      swapFaceButtons: json['swapFaceButtons'] == true,
      backgroundGamepad: json['backgroundGamepad'] == true,
      gamepadBindings: GamepadMapping.decode(json['gamepadBindings']),
      gamepadProfiles: {
        if (json['gamepadProfiles'] case final Map profiles)
          for (final entry in profiles.entries)
            if (entry.key case final String key
                when key.isNotEmpty && entry.value is Map)
              key: GamepadMapping.decode(entry.value),
      },
      keepAwake: json['keepAwake'] != false,
      connectionWarnings: json['connectionWarnings'] != false,
      showSidebarDevices: json['showSidebarDevices'] != false,
      hiddenSidebarDeviceIds:
          (json['hiddenSidebarDeviceIds'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toList(),
      unlockBitrate: json['unlockBitrate'] == true,
      hostDisplayIndex: math.max(
        0,
        (json['hostDisplayIndex'] as num?)?.toInt() ?? 0,
      ),
      hostMaxWidth: math.max(0, (json['hostMaxWidth'] as num?)?.toInt() ?? 0),
      hostMaxHeight: math.max(0, (json['hostMaxHeight'] as num?)?.toInt() ?? 0),
      hostLimitVideoRates: json['hostLimitVideoRates'] == true,
      hostMaxFps: ((json['hostMaxFps'] as num?)?.toInt() ?? 120).clamp(
        OsmiumConstants.minStreamFps,
        OsmiumConstants.maxStreamFps,
      ),
      hostMaxBitrateKbps:
          ((json['hostMaxBitrateKbps'] as num?)?.toInt() ?? 60000).clamp(
            2000,
            500000,
          ),
      hostCodec: enumAt(
        VideoCodecPref.values,
        json['hostCodec'],
        VideoCodecPref.auto,
      ),
      hostEncoderMode: enumAt(
        HostEncoderMode.values,
        json['hostEncoderMode'],
        HostEncoderMode.auto,
      ),
      accessCodeRefreshPolicy: enumAt(
        AccessCodeRefreshPolicy.values,
        json['accessCodeRefreshPolicy'],
        AccessCodeRefreshPolicy.afterEachSession,
      ),
      hostAllowPrivacyScreen: json['hostAllowPrivacyScreen'] != false,
      hostUsePrivacyWallpaper: json['hostUsePrivacyWallpaper'] == true,
      hostNotifyOnConnect: json['hostNotifyOnConnect'] != false,
      hostFlashDockOnConnect: json['hostFlashDockOnConnect'] != false,
      hostLockWindowDuringRemote: json['hostLockWindowDuringRemote'] == true,
    );
  }
}
