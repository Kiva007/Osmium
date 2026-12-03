import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/constants/osmium_constants.dart';

/// 局域网直连的网络常量（与 Windows 端约定一致）.
const int lanSignalingTcpPort = 47800;
const int lanDiscoveryUdpPort = 47801;

/// 局域网内发现到的一台 Windows 被控端.
///
/// 发现报文（UDP 47801 广播）由 Windows 端回：
/// `{"type":"lan_announce","deviceId":"...","deviceName":"...",
///   "version":"1.1.2","port":47800,"allowRemote":true}`.
/// 兼容旧名 `lan_host_announce`（端口字段 `tcpPort`）.
class LanHostInfo {
  LanHostInfo({
    required this.deviceId,
    required this.deviceName,
    required this.host,
    required this.port,
    required this.version,
    this.allowRemote = true,
    DateTime? lastSeen,
  }) : lastSeen = lastSeen ?? _epoch;

  static final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0);

  factory LanHostInfo.fromJson(
    Map<String, dynamic> json,
    InternetAddress sender,
  ) {
    return LanHostInfo(
      deviceId: (json['deviceId'] ?? '').toString(),
      deviceName: (json['deviceName'] ?? sender.address).toString(),
      host: sender.address,
      port: (json['tcpPort'] as num?)?.toInt() ??
          (json['port'] as num?)?.toInt() ??
          lanSignalingTcpPort,
      version: (json['version'] ?? '').toString(),
      allowRemote: json['allowRemote'] != false,
      lastSeen: DateTime.now(),
    );
  }

  final String deviceId;
  final String deviceName;

  /// 被控端局域网 IPv4 地址（点分十进制）.
  final String host;

  /// 被控端局域网信令 TCP 端口（默认 47800）.
  final int port;

  /// 被控端上报的协议版本（如 "1.1.2"）.
  final String version;

  final bool allowRemote;
  final DateTime lastSeen;

  String get endpoint => '$host:$port';

  String get displayName =>
      deviceName.isNotEmpty ? deviceName : '局域网主机 ($host)';

  /// 发现列表去重键：同一 IP + 同一设备码视为同一台主机.
  String get dedupKey => '$host|$deviceId';

  bool get versionSupported =>
      OsmiumConstants.isVersionSupported(version);
}

/// 局域网地址校验：只允许私网 IPv4，拒绝公网/回环/主机名.
///
/// 允许：10/8、172.16/12、192.168/16、169.254/16（链路本地）.
/// 拒绝：公网 IP、127/8 回环、IPv6、主机名.
class LanAddress {
  LanAddress._();

  static final RegExp _dottedQuad = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$');

  static List<int>? _parseQuad(String ip) {
    final m = _dottedQuad.firstMatch(ip.trim());
    if (m == null) return null;
    final parts = <int>[];
    for (var i = 1; i <= 4; i++) {
      final v = int.tryParse(m.group(i)!);
      if (v == null || v > 255) return null;
      parts.add(v);
    }
    return parts;
  }

  static bool _isPrivateBytes(List<int> b) {
    if (b[0] == 10) return true;
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
    if (b[0] == 192 && b[1] == 168) return true;
    if (b[0] == 169 && b[1] == 254) return true;
    return false;
  }

  static bool isPrivateIpv4String(String ip) {
    final b = _parseQuad(ip);
    return b != null && _isPrivateBytes(b);
  }

  static bool isPrivateIpv4(InternetAddress addr) {
    final b = addr.rawAddress;
    return b.length == 4 && _isPrivateBytes(b);
  }

  /// 解析用户输入的 `IP` 或 `IP:端口`，默认端口 47800.
  /// 只接受点分十进制 IPv4；返回 null 表示格式不对.
  static ({String host, int port})? tryParseEndpoint(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final parts = text.split(':');
    if (parts.length > 2) return null;
    final host = parts[0].trim();
    if (_parseQuad(host) == null) return null;
    var port = lanSignalingTcpPort;
    if (parts.length == 2) {
      final parsed = int.tryParse(parts[1].trim());
      if (parsed == null || parsed < 1 || parsed > 65535) return null;
      port = parsed;
    }
    return (host: host, port: port);
  }

  /// 校验一条待连接的端点；返回 null 表示通过，否则返回给用户看的原因.
  static String? validateEndpoint(String host, int port) {
    if (_parseQuad(host) == null) {
      return '请输入局域网 IPv4 地址，如 192.168.1.10';
    }
    if (port < 1 || port > 65535) return '端口无效（1-65535）';
    if (!isPrivateIpv4String(host)) {
      return '局域网模式仅支持私网地址（10/8、172.16/12、192.168/16、169.254/16）';
    }
    return null;
  }
}

/// UDP 47801 广播发现：向 255.255.255.255 发 `lan_discover`，收集回包.
///
/// v1 只用受限广播（dart:io 不暴露接口掩码，算不出定向广播地址），
/// 因此只能发现同一子网内的主机；跨子网请手动输入 IP.
/// 发现不依赖任何账号与云端；回包发送方不是私网地址时直接丢弃.
class LanDiscovery {
  RawDatagramSocket? _socket;
  bool _scanning = false;
  List<LanHostInfo> _lastResults = const [];

  bool get isScanning => _scanning;
  List<LanHostInfo> get lastResults => _lastResults;

  Future<List<LanHostInfo>> scan({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (_scanning) return _lastResults;
    _scanning = true;
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      _socket = socket;
      socket.broadcastEnabled = true;

      final found = <String, LanHostInfo>{};
      final localIps = <String>{
        for (final iface in await NetworkInterface.list())
          for (final addr in iface.addresses) addr.address,
      };

      final sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? datagram;
        while ((datagram = socket.receive()) != null) {
          final d = datagram!;
          if (!LanAddress.isPrivateIpv4(d.address)) continue;
          if (localIps.contains(d.address.address)) continue;
          Map<String, dynamic> json;
          try {
            json = jsonDecode(utf8.decode(d.data)) as Map<String, dynamic>;
          } catch (_) {
            continue;
          }
          if (json['type'] != 'lan_host_announce' &&
              json['type'] != 'lan_announce') {
            continue;
          }
          final info = LanHostInfo.fromJson(json, d.address);
          if (!info.allowRemote) continue;
          if (info.port < 1 || info.port > 65535) continue;
          found[info.dedupKey] = info;
        }
      });

      final payload = utf8.encode(
        jsonEncode({
          'type': 'lan_discover',
          'client': 'Osmium-Mobile',
          'version': OsmiumConstants.protocolVersion,
          'tcpPort': lanSignalingTcpPort,
        }),
      );
      try {
        socket.send(
          payload,
          InternetAddress('255.255.255.255'),
          lanDiscoveryUdpPort,
        );
      } catch (_) {
        // 无网络时广播发送失败：直接返回空结果，不抛错.
      }

      await Future.delayed(timeout);
      await sub.cancel();
      _socket = null;
      try {
        socket.close();
      } catch (_) {}

      final results = found.values.toList()
        ..sort((a, b) => a.displayName.compareTo(b.displayName));
      _lastResults = results;
      return results;
    } catch (_) {
      return _lastResults;
    } finally {
      _scanning = false;
      _socket = null;
    }
  }

  void dispose() {
    try {
      _socket?.close();
    } catch (_) {}
    _socket = null;
  }
}
