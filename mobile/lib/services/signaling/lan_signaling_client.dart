import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../core/constants/osmium_constants.dart';
import 'lan_discovery.dart';
import 'signaling_client.dart';

/// 局域网信令客户端（Android 控制端，v1）.
///
/// 直连 Windows 被控端 `IP:47800`（TCP），帧格式为换行分隔的 JSON
///（每行一条 JSON，UTF-8），消息名与字段与云端信令相同，只去掉账号与
/// 路由相关的字段（`ltoken` / `sameAccountConnect` / `targetDeviceId`）.
/// 握手顺序与云端一致：
///
/// `connect_request` → `connect_challenge` → `connect_auth` →
/// `connect_auth_verified` → `session_version_report` →
/// `version_check_result` → `bridge_candidates` → `bridge_ready` →
/// `session_confirm`（首帧后）/ `session_end`.
///
/// 验码与会话密钥不由本文件实现：握手拿到 challenge 后，
/// [RemoteSessionController] 复用原生引擎
/// `OsmiumEngine.deriveSessionMaterial`（ECDH P-256 + HKDF-SHA256，
/// info "OSM1-SESSION-KEY-V1"；authTag =
/// HMAC-SHA256(SHA256(UTF8(UPPER(TRIM(访问码)))),
/// sessionToken16 || challengeNonce || clientPub || hostPub)，
/// 见 mobile/android/app/src/main/cpp/MobileCrypto.cpp），与云端路径
/// 完全同一套算法、同一套原生调用.
///
/// 本类继承 [SignalingClient] 只是为了复用 [RemoteSessionController]
///（它以 [SignalingClient] 类型持有信令层并订阅同一组事件流），
/// 内部不走 WebSocket、不走云端：所有云端专属入口都被覆写为 no-op，
/// 账号相关流永远不触发.云端 [SignalingClient] 本体一个字符都没改.
///
/// 版本检查：本端不替被控端算兼容性；被控端回 `version_check_result`
/// 后，控制器再用现有的 `OsmiumConstants.isVersionSupported`
/// 对 clientVersion / hostVersion 各做一次本地校验（最低 1.1.1），
/// 任一不通过即拒绝.
///
/// STUN / 中继：局域网模式不用.本类把 `advertisedStunHost/Port` 置空，
/// 控制器因此用 `createTransport('', 0)` 建传输层：原生层仍会绑定
/// UDP 套接字并枚举本机 LAN 候选（`lan4`，tier 1），见
/// MobileTransport::InitializeAndProbeStun；但该函数目前总会顺带向
/// 内置公网 STUN 服各发一轮探测（单次建传输最多约 950ms），
/// 只是用来补 srflx 候选，媒体本身不走 STUN/中继.
/// 如需彻底跳过这轮探测，需原生层加一个 lanOnly 建传输入口（v1 范围外，
/// 未做）；局域网候选优先、KCP 直连优先由控制器按 `bridge_ready` 的
/// `kcpEnabled` 与候选 tier 处理.
///
/// 安全：
/// - 只连私网地址（见 [LanAddress]），`connect()` 前校验；
/// - 认证只用固定码/临时码（控制器传来的访问码），绝不发 ltoken、
///   同账号 secret 或任何账号字段；访问码不写入任何日志；
/// - 认证失败限速：连续 3 次 `INVALID_ACCESS_CODE` 后进入冷却
///   （30s/60s/120s/300s 递增，上限 300s），冷却期内拒绝建连；
///   被控端回的 `remainingMs` 冷却也会被采纳.
/// - 无自动重连、无定时重试：TCP 断开即报断开，由用户/控制器决定重连.
///
/// 注意：截至 1.1.2（master 9a80da0），Windows 端尚未实现局域网信令
/// 服务（TCP 47800 监听、UDP 47801 发现回包、同一 JSON 握手、
/// `bridge_ready` 里给局域网 ICE 候选）；本文件是按约定实现的控制端，
/// 需 Windows 端按同一约定实现后才能端到端联调.
class LanSignalingClient extends SignalingClient {
  LanSignalingClient({
    required this.host,
    this.port = lanSignalingTcpPort,
    this.clientName = 'Osmium Mobile',
    this.clientDeviceId = '',
  }) {
    // 局域网模式不用 STUN：控制器据此以 ('', 0) 建传输层，只取本机
    // LAN 候选（见本文件头注释里关于原生 STUN 探测的说明）.
    advertisedStunHost = '';
    advertisedStunPort = 0;
  }

  /// 被控端局域网 IPv4 地址（点分十进制）.
  final String host;

  /// 被控端局域网信令 TCP 端口（默认 47800）.
  final int port;

  /// connect_request 里带的本机名（不含任何账号信息）.
  String clientName;

  /// connect_request 里带的本机 9 位设备 ID（Windows 被控端用它标识控制端）.
  final String clientDeviceId;

  Socket? _socket;
  StreamSubscription<Uint8List>? _socketSub;
  final List<int> _rxBuffer = <int>[];
  bool _connecting = false;
  bool _disposed = false;
  String _lastSessionId = '';

  SignalingConnectionState _lanState =
      SignalingConnectionState.disconnected;

  // 认证失败限速.
  int _failedAuthAttempts = 0;
  DateTime _authCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);

  bool get inAuthCooldown =>
      DateTime.now().isBefore(_authCooldownUntil);

  int get authCooldownRemainingSeconds =>
      max(0, _authCooldownUntil.difference(DateTime.now()).inSeconds);

  final _lanStateCtrl =
      StreamController<SignalingConnectionState>.broadcast();
  final _lanChallengeCtrl = StreamController<ConnectChallengeEvent>.broadcast();
  final _lanAuthVerifiedCtrl = StreamController<String>.broadcast();
  final _lanVersionResultCtrl =
      StreamController<VersionCheckResultEvent>.broadcast();
  final _lanBridgeReadyCtrl = StreamController<BridgeReadyEvent>.broadcast();
  final _lanRelayFallbackCtrl = StreamController<RelayFallbackEvent>.broadcast();
  final _lanRejectCtrl = StreamController<ConnectRejectEvent>.broadcast();
  final _lanSessionEndedCtrl =
      StreamController<(String, String)>.broadcast();
  final _lanSessionEstablishedCtrl = StreamController<String>.broadcast();
  final _lanCooldownCtrl = StreamController<int>.broadcast();

  @override
  SignalingConnectionState get state => _lanState;

  @override
  String get serverUrl => 'lan://$host:$port';

  @override
  Stream<SignalingConnectionState> get stateStream => _lanStateCtrl.stream;

  @override
  Stream<ConnectChallengeEvent> get challengeStream =>
      _lanChallengeCtrl.stream;

  @override
  Stream<String> get authVerifiedStream => _lanAuthVerifiedCtrl.stream;

  @override
  Stream<VersionCheckResultEvent> get versionResultStream =>
      _lanVersionResultCtrl.stream;

  @override
  Stream<BridgeReadyEvent> get bridgeReadyStream => _lanBridgeReadyCtrl.stream;

  @override
  Stream<RelayFallbackEvent> get relayFallbackStream =>
      _lanRelayFallbackCtrl.stream;

  @override
  Stream<ConnectRejectEvent> get rejectStream => _lanRejectCtrl.stream;

  @override
  Stream<(String, String)> get sessionEndedStream =>
      _lanSessionEndedCtrl.stream;

  @override
  Stream<String> get sessionEstablishedStream =>
      _lanSessionEstablishedCtrl.stream;

  @override
  Stream<int> get cooldownStream => _lanCooldownCtrl.stream;

  void _setState(SignalingConnectionState next) {
    if (_lanState != next) {
      _lanState = next;
      if (!_lanStateCtrl.isClosed) _lanStateCtrl.add(next);
    }
  }

  void _noteAuthFailure({int cooldownMs = 0}) {
    _failedAuthAttempts++;
    var ms = cooldownMs;
    if (_failedAuthAttempts >= 3) {
      // 3 次起冷却：30s、60s、120s、300s（封顶）.
      const steps = [30000, 60000, 120000, 300000];
      final step = steps[min(_failedAuthAttempts - 3, steps.length - 1)];
      ms = max(ms, step);
    }
    if (ms > 0) {
      _authCooldownUntil = DateTime.now().add(Duration(milliseconds: ms));
      if (!_lanCooldownCtrl.isClosed) _lanCooldownCtrl.add(ms);
    }
  }

  void _noteAuthSuccess() {
    _failedAuthAttempts = 0;
    _authCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);
  }

  /// 建立到被控端 `host:port` 的 TCP 连接（单次尝试，不自动重试）.
  /// 返回的 message 是给用户看的失败原因；成功时为空字符串.
  Future<({bool ok, String message})> connect({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_disposed) return (ok: false, message: '局域网客户端已释放');
    if (_lanState == SignalingConnectionState.connected && _socket != null) {
      return (ok: true, message: '');
    }
    if (_connecting) return (ok: false, message: '正在连接局域网主机');
    if (inAuthCooldown) {
      return (
        ok: false,
        message: '局域网认证失败次数过多，请等待$authCooldownRemainingSeconds秒后再试',
      );
    }
    final invalid = LanAddress.validateEndpoint(host, port);
    if (invalid != null) return (ok: false, message: invalid);

    _connecting = true;
    _setState(SignalingConnectionState.connecting);
    try {
      final socket = await Socket.connect(host, port, timeout: timeout);
      if (_disposed) {
        socket.destroy();
        return (ok: false, message: '局域网客户端已释放');
      }
      socket.setOption(SocketOption.tcpNoDelay, true);
      _socket = socket;
      _rxBuffer.clear();
      _socketSub = socket.listen(
        _onSocketData,
        onError: (_) => _handleSocketLost(),
        onDone: _handleSocketLost,
        cancelOnError: true,
      );
      _setState(SignalingConnectionState.connected);
      return (ok: true, message: '');
    } catch (e) {
      _setState(SignalingConnectionState.disconnected);
      final detail = e is SocketException && e.message.isNotEmpty
          ? '（${e.message}）'
          : '';
      return (ok: false, message: '无法连接到 $host:$port$detail');
    } finally {
      _connecting = false;
    }
  }

  /// 控制器在握手前调用：TCP 已通直接返回 true，否则现拨一次.
  /// 局域网模式不需要等云端信令 connected.
  @override
  Future<bool> ensureConnectedAndResponsive({
    Duration timeout = const Duration(seconds: 7),
  }) async {
    if (_disposed) return false;
    if (_lanState == SignalingConnectionState.connected && _socket != null) {
      return true;
    }
    final res = await connect(
      timeout: timeout < const Duration(seconds: 5)
          ? timeout
          : const Duration(seconds: 5),
    );
    return res.ok;
  }

  void _handleSocketLost() {
    if (_disposed) return;
    final hadSession = _lastSessionId.isNotEmpty;
    final sid = _lastSessionId;
    _detachSocket();
    _setState(SignalingConnectionState.disconnected);
    // 媒体走 UDP 直连，TCP 断不断都不应直接掐断正在播的流：
    // 按云端 peerOffline 的处理，控制器收到该原因时会忽略
    //（无中继时），只在流未开始时起作用.
    if (hadSession && !_lanSessionEndedCtrl.isClosed) {
      _lanSessionEndedCtrl.add((sid, SignalingClient.peerOfflineReason));
    }
  }

  void _detachSocket() {
    _socketSub?.cancel();
    _socketSub = null;
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      try {
        socket.close();
      } catch (_) {}
    }
  }

  void _onSocketData(Uint8List data) {
    _rxBuffer.addAll(data);
    // 帧过大且迟迟没有换行：疑似协议错误，丢弃缓冲防内存膨胀.
    if (_rxBuffer.length > 1024 * 1024) {
      _rxBuffer.clear();
      return;
    }
    while (true) {
      final nl = _rxBuffer.indexOf(0x0A);
      if (nl < 0) return;
      final lineBytes = _rxBuffer.sublist(0, nl);
      _rxBuffer.removeRange(0, nl + 1);
      if (lineBytes.isEmpty) continue;
      String line;
      try {
        line = utf8.decode(lineBytes);
      } catch (_) {
        continue;
      }
      if (line.trim().isEmpty) continue;
      Map<String, dynamic> root;
      try {
        root = jsonDecode(line) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      _onMessage(root);
    }
  }

  void _onMessage(Map<String, dynamic> root) {
    final sid = (root['sessionId'] ?? '').toString();
    if (sid.isNotEmpty) _lastSessionId = sid;
    final type = (root['type'] ?? '').toString();
    switch (type) {
      case 'connect_challenge':
        _lanChallengeCtrl.add(
          ConnectChallengeEvent(
            sessionId: sid,
            hostDeviceId: (root['hostDeviceId'] ?? '').toString(),
            hostName: (root['hostName'] ?? 'Osmium Host').toString(),
            hostPublicKeyBase64: (root['hostPublicKey'] ?? '').toString(),
            hostChallengeNonceBase64:
                (root['hostChallengeNonce'] ?? '').toString(),
            enableEncryption: root['enableEncryption'] != false,
            // 局域网没有同账号免密：永远不带 sameAccountAuthSecret.
            sameAccountAuthSecret: null,
            // 局域网不用 STUN：无论被控端发什么都强制置空，
            // 避免控制器误触 STUN 重采候选.
            stunHost: '',
            stunPort: 0,
          ),
        );
        break;

      case 'connect_auth_verified':
        _noteAuthSuccess();
        _lanAuthVerifiedCtrl.add(sid);
        break;

      case 'version_check_result':
        _lanVersionResultCtrl.add(
          VersionCheckResultEvent(
            sessionId: sid,
            compatible: root['compatible'] == true,
            code: (root['code'] ?? '').toString(),
            clientVersion: (root['clientVersion'] ?? '').toString(),
            hostVersion: (root['hostVersion'] ?? '').toString(),
            reason: (root['reason'] ?? '').toString(),
          ),
        );
        break;

      case 'bridge_ready':
        final cands = root['candidates'];
        final audioCands = root['audioCandidates'];
        _lanBridgeReadyCtrl.add(
          BridgeReadyEvent(
            sessionId: sid,
            peerDeviceId: (root['peerDeviceId'] ?? '').toString(),
            candidatesJson: cands != null ? jsonEncode(cands) : '[]',
            audioCandidatesJson: audioCands != null
                ? jsonEncode(audioCands)
                : '[]',
            // 局域网不用 STUN/中继：强制置空，控制器只用直连候选.
            stunHost: '',
            stunPort: 0,
            relayToken: '',
            relayPath: '/relay',
            audioRelayToken: '',
            audioRelayPath: '/relay-audio',
            kcpEnabled: root['kcpEnabled'] == true,
          ),
        );
        break;

      case 'connect_reject':
        final code = (root['code'] ?? '').toString();
        final cooldownMs =
            (root['remainingMs'] as num?)?.toInt() ??
            (root['cooldownMs'] as num?)?.toInt() ??
            0;
        if (code.toUpperCase() == 'INVALID_ACCESS_CODE') {
          _noteAuthFailure(cooldownMs: cooldownMs);
        } else if (cooldownMs > 0) {
          _authCooldownUntil = DateTime.now().add(
            Duration(milliseconds: cooldownMs),
          );
          if (!_lanCooldownCtrl.isClosed) {
            _lanCooldownCtrl.add(cooldownMs);
          }
        }
        _lanRejectCtrl.add(
          ConnectRejectEvent(
            sessionId: sid,
            code: code,
            reason: (root['reason'] ?? '').toString(),
            cooldownMs: cooldownMs,
          ),
        );
        break;

      case 'connect_cooldown':
        final ms =
            (root['remainingMs'] as num?)?.toInt() ??
            (root['cooldownMs'] as num?)?.toInt() ??
            0;
        if (ms > 0) {
          _authCooldownUntil = DateTime.now().add(
            Duration(milliseconds: ms),
          );
        }
        if (!_lanCooldownCtrl.isClosed) _lanCooldownCtrl.add(ms);
        break;

      case 'error':
        // 与云端一致：带 sessionId 的 error 直接走拒绝路径，
        // 让握手中的等待立刻结束.
        if (sid.isNotEmpty) {
          _lanRejectCtrl.add(
            ConnectRejectEvent(
              sessionId: sid,
              code: (root['code'] ?? 'INTERNAL_ERROR').toString(),
              reason: (root['message'] ?? root['reason'] ?? '').toString(),
            ),
          );
        }
        break;

      case 'session_end':
        _lanSessionEndedCtrl.add((
          sid,
          (root['reason'] ?? '会话已结束').toString(),
        ));
        break;

      case 'session_established':
        _lanSessionEstablishedCtrl.add(sid);
        break;

      // 'relay_fallback'：局域网协议里没有中继，收到也忽略.
      // 'pong'：局域网 TCP 不做心跳，忽略.
    }
  }

  @override
  bool sendJson(Map<String, dynamic> payload) {
    final socket = _socket;
    if (socket == null ||
        _lanState != SignalingConnectionState.connected) {
      return false;
    }
    try {
      socket.add(utf8.encode('${jsonEncode(payload)}\n'));
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  bool sendConnectRequest({
    required String sessionId,
    required String targetDeviceId,
    required String clientPublicKeyBase64,
    required bool enableEncryption,
    required String ltoken,
    required bool sameAccountConnect,
    required bool viewOnly,
  }) {
    // 局域网是点对点 TCP，不需要 targetDeviceId 做路由；
    // 绝不发 ltoken / sameAccountConnect：认证只用访问码.
    return sendJson({
      'type': 'connect_request',
      'sessionId': sessionId,
      'clientDeviceId': clientDeviceId,
      'clientName': clientName,
      'clientPublicKey': clientPublicKeyBase64,
      'enableEncryption': enableEncryption,
      'viewOnly': viewOnly,
      'clientVersion': OsmiumConstants.protocolVersion,
      'candidates': const <dynamic>[],
    });
  }

  @override
  bool sendConnectAuth({
    required String sessionId,
    required String targetDeviceId,
    required String authTagBase64,
  }) {
    return sendJson({
      'type': 'connect_auth',
      'sessionId': sessionId,
      'authTag': authTagBase64,
    });
  }

  @override
  bool sendVersionReport({required String sessionId}) {
    return sendJson({
      'type': 'session_version_report',
      'sessionId': sessionId,
      'version': OsmiumConstants.protocolVersion,
    });
  }

  @override
  void sendBridgeCandidates({
    required String sessionId,
    required String candidatesJson,
    String audioCandidatesJson = '[]',
  }) {
    dynamic parsed = const <dynamic>[];
    try {
      parsed = jsonDecode(candidatesJson);
    } catch (_) {}
    dynamic parsedAudio = const <dynamic>[];
    try {
      parsedAudio = jsonDecode(audioCandidatesJson);
    } catch (_) {}
    sendJson({
      'type': 'bridge_candidates',
      'sessionId': sessionId,
      'candidates': parsed,
      'audioCandidates': parsedAudio,
      'transportCaps': const ['kcp-v1', 'audio-sep-v2'],
    });
  }

  @override
  void sendRelayFallback({
    required String sessionId,
    String channel = 'video',
  }) {
    // 局域网没有中继：直接丢弃，不向被控端发 relay_fallback.
  }

  @override
  void sendSessionConfirm({required String sessionId}) {
    if (sessionId.isEmpty) return;
    sendJson({'type': 'session_confirm', 'sessionId': sessionId});
  }

  @override
  void sendSessionEnd({
    required String sessionId,
    required String targetDeviceId,
    required String reason,
    bool failed = false,
  }) {
    sendJson({
      'type': 'session_end',
      'sessionId': sessionId,
      'reason': reason,
      'role': 'client',
      'failed': failed,
    });
  }

  // ---- 云端专属入口：局域网模式下一律 no-op，绝不能触云端 ----

  @override
  void start({
    String serverUrl = OsmiumConstants.defaultSignalingUrl,
    required String deviceId,
    required String deviceName,
    String deviceSecret = '',
    String? ltoken,
  }) {
    // 故意空实现：基类 start() 会连云端 WebSocket，局域网绝不走.
  }

  @override
  void updateDeviceIdentity({
    required String deviceId,
    String? deviceSecret,
  }) {}

  @override
  void retryNow() {}

  @override
  void ensureAlive({bool forceProbe = false}) {}

  @override
  void updateAuthToken(String? ltoken) {}

  @override
  void updateDeviceName(String deviceName) {
    clientName = deviceName;
  }

  @override
  void sendForceDisconnect(String targetHostDeviceId) {}

  @override
  void sendBlacklistUser(String targetHostDeviceId) {}

  @override
  bool sendQuickLaunchStart({
    required String requestId,
    required String targetDeviceId,
    required String appId,
    required String exePath,
    required String appName,
  }) {
    return false;
  }

  @override
  bool sendQuickLaunchCancel({
    required String requestId,
    required String targetDeviceId,
  }) {
    return false;
  }

  @override
  void stop() {
    // dispose() 后再次调用直接返回：基类 stop() 会向已关闭的
    // 基类事件流写状态，抛 StateError.
    if (_disposed) return;
    _detachSocket();
    _rxBuffer.clear();
    _setState(SignalingConnectionState.disconnected);
    super.stop();
  }

  @override
  void dispose() {
    if (_disposed) return;
    stop();
    _disposed = true;
    _lanStateCtrl.close();
    _lanChallengeCtrl.close();
    _lanAuthVerifiedCtrl.close();
    _lanVersionResultCtrl.close();
    _lanBridgeReadyCtrl.close();
    _lanRelayFallbackCtrl.close();
    _lanRejectCtrl.close();
    _lanSessionEndedCtrl.close();
    _lanSessionEstablishedCtrl.close();
    _lanCooldownCtrl.close();
    super.dispose();
  }
}
