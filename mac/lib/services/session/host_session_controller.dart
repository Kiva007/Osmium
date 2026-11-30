import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../core/constants/osmium_constants.dart';
import '../../core/models/device_identity.dart';
import '../../core/models/osmium_settings.dart';
import '../engine/osmium_engine.dart';
import '../engine/platform_bridge.dart';
import '../signaling/signaling_client.dart';
import 'aux_channel.dart';
import 'host_capture_config.dart';
import 'relay_packets.dart';
import 'session_clipboard.dart';

class HostSessionController extends ChangeNotifier {
  HostSessionController(
    this._signaling,
    this._engine,
    this._platform,
    this._settings, {
    Future<void> Function(String)? persistCode,
    // ignore: prefer_initializing_formals
  }) : _persistCode = persistCode {
    _incoming = _signaling.incomingConnectStream.listen(_connect);
    _ended = _signaling.sessionEndedStream.listen((event) {
      if (_attempt?.request.sessionId == event.$1.toUpperCase()) {
        _end(notifyPeer: false);
      }
    });
  }

  final SignalingClient _signaling;
  final OsmiumEngine _engine;
  final PlatformBridge _platform;
  final OsmiumSettings Function() _settings;
  late final StreamSubscription<IncomingConnectEvent> _incoming;
  late final StreamSubscription<(String, String)> _ended;
  _HostAttempt? _attempt;
  bool _enabled = false, _changing = false, _disposed = false;
  bool _controllerOpen = false;
  String _code = '';
  String? _error;

  final Future<void> Function(String)? _persistCode;
  Future<void> _codeWrite = Future.value();

  void initializeTemporaryCode(String saved) {
    if (_enabled || _code.isNotEmpty) return;
    if (_settings().accessCodeRefreshPolicy !=
            AccessCodeRefreshPolicy.onAppStartup &&
        RegExp(r'^[A-Z0-9]{6}$').hasMatch(saved)) {
      _code = saved;
    } else {
      _rotateCode();
    }
  }

  void _rotateCode() {
    final code = _code = DeviceIdentity.generateAccessCode();
    final persist = _persistCode;
    if (persist != null) {
      _codeWrite = _codeWrite
          .then((_) => persist(code))
          .catchError((Object _) {});
    }
  }

  bool get enabled => _enabled;
  bool get canAcceptConnection =>
      _enabled && !_controllerOpen && _attempt == null;
  bool get changing => _changing;
  String get code => _enabled ? _code : '';
  String? get error => _error;
  String? get controllerName => _attempt?.request.clientName;
  IncomingConnectEvent? get controllerRequest => _attempt?.request;

  /// Keychain-backed fixed code; used only with
  /// [OsmiumSettings.useFixedAccessCode].
  String fixedAccessCode = '';

  /// Shown on this Mac before a code-verified peer connects when
  /// [OsmiumSettings.requireApprovalDialog] is on; resolves true to allow.
  Future<bool> Function(IncomingConnectEvent request)? confirmIncoming;
  String? get sessionId => _attempt?.request.sessionId;
  bool get streaming => _attempt?.streaming == true;
  bool get windowLocked => _attempt?.lockWindow == true;
  DateTime? get streamingSince => _attempt?.streamingSince;
  bool get canSendClipboard =>
      streaming && _attempt?.aux?.canSendClipboard == true;
  bool get canSendFile => streaming && _attempt?.aux?.canSendFile == true;
  AuxTransferProgressEvent? get transfer => _attempt?.transfer;

  Future<void> sendClipboard() async {
    if (canSendClipboard) await _attempt?.clipboard?.push();
  }

  Future<void> sendFiles(List<String> paths) async {
    if (canSendFile) await _attempt?.aux?.sendFiles(paths);
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> setEnabled(bool enabled) async {
    if (_changing || enabled == _enabled || _disposed) return;
    _error = null;
    if (!enabled) {
      _enabled = false;
      _end();
      _signaling.setAllowRemote(false);
      _changed();
      return;
    }
    _changing = true;
    _changed();
    final permission = await _platform.hostPermissions(request: true);
    if (_disposed) return;
    _changing = false;
    _error = switch (permission) {
      'ready' when _engine.isAvailable => null,
      'screen' => '请在系统设置中允许 Osmium 屏幕录制，再开启远程控制。',
      'input' => '请在系统设置中允许 Osmium 使用辅助功能，再开启远程控制。',
      'unsupported' => '受控需要 macOS 12.3 或更新版本。',
      _ => '受控引擎不可用。',
    };
    if (_error == null) {
      _enabled = true;
      if (_code.isEmpty) _rotateCode();
      _signaling.setAllowRemote(!_controllerOpen);
    }
    _changed();
  }

  void refreshCode() {
    if (_enabled && _attempt == null) {
      _rotateCode();
      _changed();
    }
  }

  void disconnect() => _end();

  bool beginControllerSession() {
    if (_attempt != null) return false;
    _controllerOpen = true;
    if (_enabled) _signaling.setAllowRemote(false);
    return true;
  }

  void endControllerSession() {
    _controllerOpen = false;
    if (!_disposed && _enabled) _signaling.setAllowRemote(true);
  }

  void _end({bool notifyPeer = true}) {
    final attempt = _attempt;
    if (attempt == null || attempt.cancelled.isCompleted) return;
    attempt.cancelled.complete();
    final transport = attempt.transport;
    if (transport != null) _engine.cancelHostTransport(transport);
    if (notifyPeer) _signalEnd(attempt.request);
  }

  void _signalEnd(IncomingConnectEvent request, {bool failed = false}) {
    _signaling.sendSessionEnd(
      sessionId: request.sessionId,
      targetDeviceId: request.clientId,
      reason: failed ? 'Mac host session failed' : 'Host stopped session',
      role: 'host',
      failed: failed,
    );
  }

  void _reject(IncomingConnectEvent request, String code, String reason) {
    _signaling.sendJson({
      'type': 'connect_reject',
      'sessionId': request.sessionId,
      'targetClientDeviceId': request.clientId,
      'code': code,
      'reason': reason,
    });
  }

  Future<void> _connect(IncomingConnectEvent request) async {
    final sid = request.sessionId;
    if (!_sessionId.hasMatch(sid) || request.clientId.isEmpty) return;
    if (!_enabled || _controllerOpen) {
      return _reject(
        request,
        'REMOTE_DISABLED',
        'Mac host disabled remote control',
      );
    }
    if (_attempt != null) {
      if (_attempt!.request.sessionId != sid) {
        _reject(request, 'HOST_BUSY', 'Mac host is busy');
      }
      return;
    }
    final settings = _settings();
    final viewOnly = request.viewOnly || !settings.hostAllowInputControl;
    if (request.encrypted != settings.enableEncryption) {
      return _reject(
        request,
        'ENCRYPTION_MISMATCH',
        'Encryption setting mismatch',
      );
    }
    if (request.webRtc) {
      return _reject(
        request,
        'TRANSPORT_ERROR',
        'Mac host does not support WebRTC',
      );
    }
    final attempt = _HostAttempt(request);
    _attempt = attempt;
    _error = null;
    _changed();
    final token = Uint8List.fromList(
      List.generate(
        16,
        (i) => int.parse(sid.substring(i * 2, i * 2 + 2), radix: 16),
      ),
    );
    Pointer<Void>? host;
    DerivedSessionMaterial? material;
    Timer? retry;
    StreamSubscription<RelayFallbackEvent>? relaySub;
    Future<bool>? audioSetup;
    var authenticated = false;
    var tunnelReady = false;
    try {
      final confirm = confirmIncoming;
      if (!request.sameAccountVerified &&
          settings.requireApprovalDialog &&
          confirm != null) {
        final allowed = await confirm(request);
        if (!attempt.active) return;
        if (!allowed) {
          return _reject(
            request,
            'USER_DECLINED',
            'Host user declined connection',
          );
        }
        if (!_enabled) {
          return _reject(
            request,
            'REMOTE_DISABLED',
            'Host disabled remote control',
          );
        }
      }
      if (await _platform.hostPermissions() != 'ready') {
        if (!attempt.active) return;
        _enabled = false;
        _signaling.setAllowRemote(false);
        _error = '受控权限已失效，请检查系统设置。';
        return _reject(
          request,
          'REMOTE_DISABLED',
          'Mac host permissions are missing',
        );
      }
      if (!attempt.active) return;
      final random = Random.secure();
      final nonce = Uint8List.fromList(
        List.generate(16, (_) => random.nextInt(256)),
      );
      if (request.clientPublicKey.length > 256) throw const FormatException();
      final peerKey = base64Decode(request.clientPublicKey);
      final key = _engine.generateKeyPair();
      if (key == null) throw StateError('Key generation failed');
      Uint8List? fixedTag;
      try {
        final secret = request.sameAccountSecret;
        material = _engine.deriveSessionMaterial(
          keyHandle: key.handle,
          peerPubSpkiDer: peerKey,
          sessionToken16: token,
          challengeNonce: nonce,
          accessCode: secret != null && secret.isNotEmpty ? secret : _code,
          localIsHost: true,
        );
        // Windows accepts the fixed code alongside the temporary one; the
        // AES key comes from ECDH alone, so only the auth tag differs.
        final fixed = settings.useFixedAccessCode ? fixedAccessCode.trim() : '';
        if (fixed.isNotEmpty) {
          final alt = _engine.deriveSessionMaterial(
            keyHandle: key.handle,
            peerPubSpkiDer: peerKey,
            sessionToken16: token,
            challengeNonce: nonce,
            accessCode: fixed,
            localIsHost: true,
          );
          alt?.aesKey32.fillRange(0, 32, 0);
          fixedTag = alt?.authTag32;
        }
      } finally {
        _engine.destroyKeyPair(key.handle);
      }
      if (material == null) throw const FormatException();
      final auth = attempt.waitFor(
        _signaling.hostAuthStream,
        (e) => e.$1 == sid && e.$2 == request.clientId,
        const Duration(seconds: 15),
      );
      if (!_signaling.sendJson({
        'type': 'connect_challenge',
        'sessionId': sid,
        'targetClientDeviceId': request.clientId,
        'hostPublicKey': key.publicKeyBase64,
        'hostChallengeNonce': base64Encode(nonce),
        'enableEncryption': request.encrypted,
        'webrtcSupported': false,
      })) {
        return;
      }
      final proof = await auth;
      if (!attempt.active || proof == null) return;
      if (!_validTag(proof.$3, material.authTag32) &&
          (fixedTag == null || !_validTag(proof.$3, fixedTag))) {
        return _reject(
          request,
          'INVALID_ACCESS_CODE',
          'Invalid remote access code',
        );
      }
      authenticated = true;
      final version = attempt.waitFor(
        _signaling.versionResultStream,
        (e) => e.sessionId.toUpperCase() == sid,
        const Duration(seconds: 15),
      );
      if (!_signaling.sendJson({
        'type': 'connect_auth_verified',
        'sessionId': sid,
        'targetClientDeviceId': request.clientId,
        'hostVersion': OsmiumConstants.protocolVersion,
      })) {
        return;
      }
      final compatible = await version;
      if (!attempt.active ||
          compatible == null ||
          !compatible.compatible ||
          !OsmiumConstants.isVersionSupported(compatible.clientVersion) ||
          !OsmiumConstants.isVersionSupported(compatible.hostVersion)) {
        return;
      }

      final (stunHost, stunPort) = _signaling.stunEndpoint(
        relayOnly: settings.relayOnly,
        portOverride: settings.stunPortOverride,
      );
      final created = await _createTransport(stunHost, stunPort);
      if (created == null) throw StateError('Transport unavailable');
      final (address, candidates) = created;
      final transport = Pointer<Void>.fromAddress(address);
      attempt.transport = transport;
      if (!attempt.active) return;
      _engine.setHostRole(transport);
      _engine.configureTransportCrypto(
        transport: transport,
        aesKey32: material.aesKey32,
        enabled: request.encrypted,
      );
      String audioCandidates = '[]';
      if (settings.hostCaptureAudio &&
          await _platform.supportsHostAudio() &&
          attempt.active) {
        final audioKey = _engine.deriveAudioKey(material.aesKey32);
        if (audioKey != null) {
          try {
            final audio = await _createTransport(stunHost, stunPort);
            if (audio != null) {
              final pointer = Pointer<Void>.fromAddress(audio.$1);
              attempt.audioTransport = pointer;
              audioCandidates = audio.$2;
              _engine.setHostRole(pointer);
              _engine.configureTransportCrypto(
                transport: pointer,
                aesKey32: audioKey,
                enabled: request.encrypted,
              );
            }
          } catch (_) {
            _engine.destroyTransport(attempt.audioTransport);
            attempt.audioTransport = null;
          } finally {
            audioKey.fillRange(0, audioKey.length, 0);
          }
        }
      }
      material.aesKey32.fillRange(0, 32, 0);
      if (!attempt.active) return;

      final fallback = Completer<RelayFallbackEvent>();
      final audioFallback = Completer<RelayFallbackEvent>();
      relaySub = _signaling.relayFallbackStream.listen((event) {
        if (event.sessionId.toUpperCase() != sid) return;
        final pending = event.channel == 'audio' ? audioFallback : fallback;
        if (!pending.isCompleted) pending.complete(event);
      });
      final bridge = attempt.waitFor(
        _signaling.bridgeReadyStream,
        (e) =>
            e.sessionId.toUpperCase() == sid &&
            (e.peerDeviceId.isEmpty ||
                DeviceIdentity.normalizeDeviceId(e.peerDeviceId) ==
                    request.clientId),
        const Duration(seconds: 18),
      );
      void publishCandidates() => _signaling.sendBridgeCandidates(
        sessionId: sid,
        candidatesJson: candidates,
        audioCandidatesJson: audioCandidates,
        independentAudio: attempt.audioTransport != null,
      );
      publishCandidates();
      retry = Timer.periodic(const Duration(seconds: 4), (_) {
        if (attempt.active) publishCandidates();
      });
      final route = await bridge;
      retry.cancel();
      if (!attempt.active || route == null) return;
      final audioTransport = attempt.audioTransport;
      if (audioTransport != null) {
        final audioToken = Uint8List.fromList(token);
        audioToken[15] ^= 0xA5;
        audioSetup = _connectAudio(
          attempt,
          audioTransport,
          audioToken,
          route,
          settings.relayOnly,
          audioFallback,
        );
      }
      final direct =
          !settings.relayOnly &&
          route.candidatesJson != '[]' &&
          route.candidatesJson.isNotEmpty;
      var punched = false;
      for (var i = 0; direct && attempt.active && i < 2; i++) {
        if (i != 0) publishCandidates();
        punched = await _punch(address, token, route.candidatesJson);
        if (punched || fallback.isCompleted) break;
      }
      if (!attempt.active) return;
      Future<bool> switchToRelay() async {
        var relayToken = route.relayToken;
        var path = route.relayPath;
        if (direct || relayToken.isEmpty) {
          _signaling.sendRelayFallback(sessionId: sid);
        }
        if (relayToken.isEmpty) {
          final result = await attempt.race(
            fallback.future,
            const Duration(seconds: 5),
          );
          relayToken = result?.relayToken ?? '';
          path = result?.relayPath ?? path;
        }
        if (!attempt.active || relayToken.isEmpty) return false;
        attempt.relay = _HostRelay(
          _engine,
          transport,
          _signaling.connectSocket,
        );
        return attempt.relay!.open(
          buildRelayUri(
            _signaling.serverUrl,
            path,
            sid,
            relayToken,
            role: 'host',
          ),
          token,
          attempt,
        );
      }

      if (!punched && !await switchToRelay()) {
        if (attempt.active) throw StateError('Relay unavailable');
        return;
      }
      if (!attempt.active) return;
      _engine.setTransportKcpEnabled(
        transport: transport,
        enabled: punched && route.kcpEnabled,
      );
      final tag = material.authTag32;
      final capture = HostCaptureConfig.fromSettings(
        settings,
        viewOnly: viewOnly,
        privacyWallpaperPath:
            settings.hostAllowPrivacyScreen &&
                settings.hostUsePrivacyWallpaper &&
                !viewOnly
            ? await _platform.privacyWallpaperPath()
            : null,
      );
      if (!attempt.active) return;
      var (result, hostAddress) = await _startHost(
        address,
        tag,
        viewOnly,
        settings.hostCaptureCursor,
        audioTransport != null,
        punched ? 5500 : 12000,
        capture,
      );
      if (result == 0 &&
          punched &&
          attempt.active &&
          await switchToRelay() &&
          attempt.active) {
        (result, hostAddress) = await _startHost(
          address,
          tag,
          viewOnly,
          settings.hostCaptureCursor,
          audioTransport != null,
          12000,
          capture,
        );
      }
      if (hostAddress != 0) host = Pointer<Void>.fromAddress(hostAddress);
      if (!attempt.active) return;
      if (host == null || result != 1) {
        if (result == -1) {
          return _reject(
            request,
            'INVALID_ACCESS_CODE',
            'Tunnel authentication failed',
          );
        }
        throw StateError('Host engine unavailable');
      }
      tunnelReady = true;
      final handle = host;
      if (audioSetup != null && audioTransport != null) {
        audioSetup = audioSetup.then((connected) {
          if (connected && attempt.active) {
            _engine.attachHostAudio(handle, audioTransport);
          }
          return connected;
        });
      }
      if (!viewOnly) {
        final aux = attempt.aux = AuxTransferChannel(
          isHost: true,
          sendRaw: (bytes) =>
              attempt.active && _engine.sendHostAux(handle, bytes),
          reliableUnderlyingTransport:
              attempt.relay != null || route.kcpEnabled,
        );
        aux.sendFeatureConfig(
          sharedClipboard: settings.hostAllowClipboard,
          fileTransfer: settings.hostAllowFileTransfer,
        );
        bool canShareClipboard() =>
            attempt.active &&
            attempt.streaming &&
            _settings().hostAllowClipboard;
        attempt.clipboard = SessionClipboard(
          platform: _platform,
          channel: aux,
          canShare: canShareClipboard,
          canWatch: () => _settings().hostAllowFileTransfer,
          host: true,
        );
        aux.clipboardTextStream.listen((text) {
          if (attempt.active && _settings().hostAllowClipboard) {
            unawaited(_platform.writeSessionClipboard(text));
          }
        });
        aux.clipboardImageStream.listen((bmp) {
          if (attempt.active && _settings().hostAllowClipboard) {
            unawaited(_platform.writeSessionClipboard(bmp));
          }
        });
        aux.filesReceivedStream.listen((paths) {
          if (attempt.active && _settings().hostAllowFileTransfer) {
            unawaited(_platform.writeSessionClipboard(paths));
          }
        });
        aux.progressStream.listen((progress) {
          if (!attempt.active) return;
          attempt.transfer = progress;
          _changed();
        });
        attempt.auxPoll = Timer.periodic(const Duration(milliseconds: 20), (_) {
          if (!attempt.active) return;
          final current = _settings();
          final old = (aux.canSendClipboard, aux.canSendFile);
          aux.sendFeatureConfig(
            sharedClipboard: current.hostAllowClipboard,
            fileTransfer: current.hostAllowFileTransfer,
          );
          _engine.pollHostAux(handle, aux.handleIncomingPacket);
          final reports = _engine.pollHostGamepads(handle);
          if (reports.isNotEmpty) {
            unawaited(_platform.setHostGamepadReports(reports));
          }
          if (old != (aux.canSendClipboard, aux.canSendFile)) _changed();
        });
      }
      final clock = Stopwatch()..start();
      var lastConfirm = -2000;
      while (attempt.active) {
        final status = _engine.hostStatus(host);
        if (status < 0) {
          if (status == -2) _error = '无法共享屏幕，请检查录制与辅助功能权限。';
          break;
        }
        if (!attempt.streaming && status == 1) {
          attempt.streaming = true;
          attempt.streamingSince = DateTime.now();
          final current = _settings();
          attempt.lockWindow = current.hostLockWindowDuringRemote;
          unawaited(
            _platform.hostSessionStarted(
              controllerName: request.clientName.trim().isEmpty
                  ? request.clientId
                  : request.clientName,
              notify: current.hostNotifyOnConnect,
              dockAttention: current.hostFlashDockOnConnect,
              lockWindow: attempt.lockWindow,
            ),
          );
          _changed();
        }
        if (attempt.streaming &&
            clock.elapsedMilliseconds - lastConfirm >= 2000 &&
            clock.elapsedMilliseconds <= 15000) {
          _signaling.sendSessionConfirm(sessionId: sid);
          lastConfirm = clock.elapsedMilliseconds;
        }
        if (!attempt.streaming && clock.elapsedMilliseconds >= 15000) {
          _error = '屏幕采集超时。';
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    } on FormatException {
      if (attempt.active) {
        _reject(request, 'BAD_TOKEN', 'Invalid connection request');
      }
    } catch (_) {
      if (attempt.active) {
        _error = '无法建立远程控制连接。';
        if (!tunnelReady) {
          _reject(request, 'TRANSPORT_ERROR', 'Cannot start Mac host session');
        }
      }
    } finally {
      if (attempt.active) {
        if (authenticated) _signalEnd(request, failed: !attempt.streaming);
        attempt.cancelled.complete();
      }
      retry?.cancel();
      attempt.auxPoll?.cancel();
      attempt.clipboard?.dispose();
      if (attempt.aux != null) await _platform.setHostGamepadReports(const []);
      attempt.aux?.dispose();
      await relaySub?.cancel();
      attempt.relay?.close();
      attempt.audioRelay?.close();
      if (host != null) await _stopHost(host.address);
      if (attempt.streaming) {
        await _platform.hostSessionEnded();
        attempt.lockWindow = false;
        _changed();
      }
      await audioSetup;
      _engine.destroyTransport(attempt.audioTransport);
      final transport = attempt.transport;
      attempt.transport = null;
      _engine.destroyTransport(transport);
      material?.aesKey32.fillRange(0, 32, 0);
      material?.authTag32.fillRange(0, 32, 0);
      _attempt = null;
      if (tunnelReady &&
          refreshesCodeAfterSession(
            _settings().accessCodeRefreshPolicy,
            sameAccount: request.sameAccountVerified,
          )) {
        _rotateCode();
      }
      _changed();
    }
  }

  Future<bool> _connectAudio(
    _HostAttempt attempt,
    Pointer<Void> transport,
    Uint8List token,
    BridgeReadyEvent route,
    bool relayOnly,
    Completer<RelayFallbackEvent> fallback,
  ) async {
    final sid = attempt.request.sessionId;
    try {
      final candidates = route.audioCandidatesJson.trim();
      final direct = !relayOnly && candidates.isNotEmpty && candidates != '[]';
      for (var i = 0; direct && attempt.active && i < 2; i++) {
        if (await _punch(transport.address, token, candidates)) {
          return attempt.active;
        }
        if (fallback.isCompleted) break;
      }
      if (!attempt.active) return false;
      var relayToken = route.audioRelayToken;
      var path = route.audioRelayPath;
      if (direct || relayToken.isEmpty) {
        _signaling.sendRelayFallback(sessionId: sid, channel: 'audio');
      }
      if (relayToken.isEmpty) {
        final event = await attempt.race(
          fallback.future,
          const Duration(seconds: 5),
        );
        relayToken = event?.audioRelayToken ?? '';
        path = event?.audioRelayPath ?? path;
      }
      if (!attempt.active || relayToken.isEmpty) return false;
      final relay = attempt.audioRelay = _HostRelay(
        _engine,
        transport,
        _signaling.connectSocket,
      );
      final connected = await relay.open(
        buildRelayUri(
          _signaling.serverUrl,
          path,
          sid,
          relayToken,
          role: 'host',
        ),
        token,
        attempt,
      );
      if (!connected) relay.close();
      return connected;
    } catch (_) {
      attempt.audioRelay?.close();
      return false;
    }
  }

  static final _sessionId = RegExp(r'^[0-9A-F]{32}$');

  static bool _validTag(String encoded, Uint8List expected) {
    if (encoded.length != 44) return false;
    try {
      final actual = base64Decode(encoded);
      if (actual.length != 32) return false;
      var diff = 0;
      for (var i = 0; i < 32; i++) {
        diff |= actual[i] ^ expected[i];
      }
      return diff == 0;
    } on FormatException {
      return false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _enabled = false;
    _signaling.setAllowRemote(false);
    _end();
    unawaited(_incoming.cancel());
    unawaited(_ended.cancel());
    super.dispose();
  }
}

class _HostAttempt {
  _HostAttempt(this.request);
  final IncomingConnectEvent request;
  final cancelled = Completer<void>();
  bool get active => !cancelled.isCompleted;
  bool streaming = false;
  bool lockWindow = false;
  DateTime? streamingSince;
  Pointer<Void>? transport;
  _HostRelay? relay;
  Pointer<Void>? audioTransport;
  _HostRelay? audioRelay;
  AuxTransferChannel? aux;
  Timer? auxPoll;
  SessionClipboard? clipboard;
  AuxTransferProgressEvent? transfer;

  Future<T?> race<T>(Future<T> future, Duration timeout) =>
      Future.any<T?>([future, cancelled.future.then((_) => null)])
          .timeout(timeout, onTimeout: () => null);

  Future<T?> waitFor<T>(
    Stream<T> stream,
    bool Function(T) match,
    Duration timeout,
  ) async {
    final result = Completer<T>();
    final sub = stream.listen((event) {
      if (!result.isCompleted && match(event)) result.complete(event);
    });
    try {
      return await race(result.future, timeout);
    } finally {
      await sub.cancel();
    }
  }
}

// Keep isolate closures outside the controller so they copy only FFI arguments.
Future<(int, String)?> _createTransport(String? stun, int port) =>
    Isolate.run(() {
      final created = OsmiumEngine().createTransport(
        stunHost: stun,
        stunPort: port,
      );
      return created == null
          ? null
          : (created.handle.address, created.candidatesJson);
    });

Future<bool> _punch(int address, Uint8List token, String candidates) =>
    Isolate.run(
      () => OsmiumEngine()
          .connectPeerP2P(
            transport: Pointer<Void>.fromAddress(address),
            sessionToken16: token,
            peerCandidatesJson: candidates,
            timeoutMs: 1400,
          )
          .success,
    );

Future<(int, int)> _startHost(
  int address,
  Uint8List tag,
  bool view,
  bool showCursor,
  bool captureAudio,
  int timeout,
  HostCaptureConfig capture,
) => Isolate.run(
  () => OsmiumEngine().startHost(
    Pointer<Void>.fromAddress(address),
    tag,
    view,
    timeout,
    showCursor: showCursor,
    captureAudio: captureAudio,
    capture: capture,
  ),
);

Future<void> _stopHost(int address) => Isolate.run(
  () => OsmiumEngine().stopHost(Pointer<Void>.fromAddress(address)),
);

class _HostRelay {
  _HostRelay(this.engine, this.transport, this.connectSocket);
  final Future<WebSocket> Function(Uri) connectSocket;
  final OsmiumEngine engine;
  final Pointer<Void> transport;
  WebSocket? _ws;
  Timer? _pump;

  Future<bool> open(Uri uri, Uint8List token, _HostAttempt attempt) async {
    try {
      final ws = await attempt.race(
        connectSocket(uri).then((ws) async {
          if (!attempt.active || _closed) {
            await ws.close();
            return null;
          }
          return _ws = ws;
        }),
        const Duration(seconds: 8),
      );
      if (ws == null ||
          !attempt.active ||
          !engine.enableRelay(transport: transport, sessionToken16: token)) {
        return false;
      }
      final ready = Completer<bool>();
      var flow = false, sent = 0, acked = 0, received = 0;
      void ended() {
        if (!ready.isCompleted) ready.complete(false);
      }

      ws.listen(
        (dynamic raw) {
          if (!attempt.active || _closed) return;
          if (raw is String) {
            try {
              final message = jsonDecode(raw) as Map<String, dynamic>;
              if (message['type'] == 'relay_peer_ready') {
                flow = message['flowControl'] == true;
                if (!ready.isCompleted) ready.complete(true);
              } else if (message['type'] == 'relay_ack') {
                final value = message['bytes'];
                if (value is int && value > acked && value <= sent) {
                  acked = value;
                }
              }
            } catch (_) {}
          } else if (raw is List<int>) {
            if (!ready.isCompleted && raw.length >= 10) ready.complete(true);
            engine.pushRelayBatch(
              transport,
              raw is Uint8List ? raw : Uint8List.fromList(raw),
            );
            received += raw.length;
            if (flow && ws.readyState == WebSocket.open) {
              ws.add('{"type":"relay_ack","bytes":$received}');
            }
          }
        },
        onDone: ended,
        onError: (Object _) => ended(),
        cancelOnError: true,
      );
      _pump = Timer.periodic(const Duration(milliseconds: 2), (_) {
        // Keep at most one extra batch beyond the acknowledgement window.
        if (!attempt.active ||
            ws.readyState != WebSocket.open ||
            (flow && sent - acked >= 256 * 1024)) {
          return;
        }
        final batch = pollRelayBatch(engine, transport);
        if (batch == null) return;
        try {
          ws.add(batch);
          sent += batch.length;
        } catch (_) {}
      });
      return await attempt.race(ready.future, const Duration(seconds: 12)) ??
          false;
    } catch (_) {
      return false;
    }
  }

  bool _closed = false;
  void close() {
    _closed = true;
    _pump?.cancel();
    unawaited(_ws?.close());
  }
}
