import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/future.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:flutter/services.dart';
import 'package:native/native.dart' show NetworkState;

final class IosVpnPaths {
  final bool available;
  final String appGroup;
  final String bundleId;
  final String providerBundleId;
  final String containerPath;
  final String homePath;
  final String socketPath;
  final String sessionPath;
  final String bootPath;

  const IosVpnPaths({
    required this.available,
    required this.appGroup,
    required this.bundleId,
    required this.providerBundleId,
    required this.containerPath,
    required this.homePath,
    required this.socketPath,
    required this.sessionPath,
    required this.bootPath,
  });

  factory IosVpnPaths.fromMap(Map<String, Object?> map) {
    return IosVpnPaths(
      available: map['available'] == true,
      appGroup: map['appGroup'] as String? ?? '',
      bundleId: map['bundleId'] as String? ?? packageName,
      providerBundleId:
          map['providerBundleId'] as String? ?? '$packageName.PacketTunnel',
      containerPath: map['containerPath'] as String? ?? '',
      homePath: map['homePath'] as String? ?? '',
      socketPath: map['socketPath'] as String? ?? '',
      sessionPath: map['sessionPath'] as String? ?? '',
      bootPath: map['bootPath'] as String? ?? '',
    );
  }
}

final class IosVpnSessionInfo {
  final String socketPath;
  final String token;
  final int? startedAt;
  final int? pid;

  const IosVpnSessionInfo({
    required this.socketPath,
    required this.token,
    this.startedAt,
    this.pid,
  });

  bool get isValid => socketPath.isNotEmpty && token.length == 32;

  static IosVpnSessionInfo? tryFromMap(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, Object?>.from(raw);
    final socketPath = map['socketPath'] as String? ?? '';
    final token = map['token'] as String? ?? '';
    if (socketPath.isEmpty || token.isEmpty) return null;
    return IosVpnSessionInfo(
      socketPath: socketPath,
      token: token,
      startedAt: (map['startedAt'] as num?)?.toInt(),
      pid: (map['pid'] as num?)?.toInt(),
    );
  }
}

final class IosVpnStatus {
  final String status;
  final bool connected;
  final int? startedAt;
  final IosVpnSessionInfo? session;

  const IosVpnStatus({
    required this.status,
    required this.connected,
    this.startedAt,
    this.session,
  });

  factory IosVpnStatus.fromMap(Map<String, Object?> map) {
    final session = IosVpnSessionInfo.tryFromMap(map['session']);
    return IosVpnStatus(
      status: map['status'] as String? ?? 'disconnected',
      connected: map['connected'] == true,
      startedAt: (map['startedAt'] as num?)?.toInt() ?? session?.startedAt,
      session: session,
    );
  }

  static const disconnected = IosVpnStatus(
    status: 'disconnected',
    connected: false,
  );
}

final class IosNetworkSnapshot {
  final bool wifi;
  final bool vpn;
  final String? uplink;
  final List<String> dnsServers;

  const IosNetworkSnapshot({
    required this.wifi,
    required this.vpn,
    this.uplink,
    this.dnsServers = const [],
  });

  factory IosNetworkSnapshot.fromMap(Map<String, Object?> map) {
    final rawUplink = map['uplink'] as String?;
    final rawDns = map['dnsServers'];
    final dns = rawDns is List
        ? rawDns.whereType<String>().where((e) => e.isNotEmpty).toList()
        : const <String>[];
    return IosNetworkSnapshot(
      wifi: map['wifi'] == true,
      vpn: map['vpn'] == true,
      uplink: (rawUplink != null && rawUplink.isNotEmpty) ? rawUplink : null,
      dnsServers: dns,
    );
  }

  NetworkState toNetworkState() =>
      NetworkState(wifi: wifi, vpn: vpn, uplink: uplink);
}

class IosVpn {
  IosVpn._();

  static final instance = IosVpn._();

  static const _methodChannel = MethodChannel('$packageName/ios_vpn');
  static const _eventChannel = EventChannel('$packageName/ios_vpn/status');
  static const _networkEventChannel = EventChannel('$packageName/ios_vpn/network');

  late final ResolveOnce<IosVpnPaths> _paths = ResolveOnce(_fetchPaths);
  List<String> _lastDnsServers = const [];

  List<String> get lastDnsServers => _lastDnsServers;

  late final Stream<IosVpnStatus> statusStream = _eventChannel
      .receiveBroadcastStream()
      .map((event) {
        if (event is Map) {
          return IosVpnStatus.fromMap(Map<String, Object?>.from(event));
        }
        return IosVpnStatus.disconnected;
      })
      .asBroadcastStream();

  late final Stream<IosNetworkSnapshot> networkStream = _networkEventChannel
      .receiveBroadcastStream()
      .map((event) {
        if (event is Map) {
          final snap = IosNetworkSnapshot.fromMap(
            Map<String, Object?>.from(event),
          );
          if (snap.dnsServers.isNotEmpty) {
            _lastDnsServers = snap.dnsServers;
          }
          return snap;
        }
        return const IosNetworkSnapshot(wifi: false, vpn: false);
      })
      .asBroadcastStream();

  Stream<NetworkState> get networkChanges =>
      networkStream.map((snapshot) => snapshot.toNetworkState());

  Future<IosVpnPaths> _fetchPaths() async {
    final raw = await _methodChannel.invokeMapMethod<String, Object?>(
      'getPaths',
    );
    if (raw == null) {
      throw StateError('iOS VPN plugin returned null paths');
    }
    return IosVpnPaths.fromMap(raw);
  }

  Future<IosVpnPaths> getPaths() => _paths.value;

  Future<int> getOsMajorVersion() async {
    try {
      return await _methodChannel.invokeMethod<int>('getOsMajorVersion') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  Future<List<String>> getSystemDns() async {
    try {
      final raw = await _methodChannel.invokeListMethod<String>('getSystemDns');
      final list = raw?.where((e) => e.isNotEmpty).toList() ?? const <String>[];
      if (list.isNotEmpty) {
        _lastDnsServers = list;
        return list;
      }
      return _lastDnsServers;
    } catch (_) {
      return _lastDnsServers;
    }
  }

  Future<IosVpnStatus> getStatus() async {
    try {
      final raw = await _methodChannel.invokeMapMethod<String, Object?>(
        'getStatus',
      );
      if (raw == null) return IosVpnStatus.disconnected;
      return IosVpnStatus.fromMap(raw);
    } catch (error) {
      commonPrint.log(
        'iOS VPN getStatus failed: $error',
        logLevel: LogLevel.warning,
      );
      return IosVpnStatus.disconnected;
    }
  }

  Future<IosVpnStatus> startVpn({
    required String token,
    required bool excludeLocalNetworks,
    required String socketPath,
    required String homePath,
    required String bootPath,
  }) async {
    final raw = await _methodChannel.invokeMapMethod<String, Object?>(
      'startVpn',
      {
        'token': token,
        'excludeLocalNetworks': excludeLocalNetworks,
        'socketPath': socketPath,
        'homePath': homePath,
        'bootPath': bootPath,
      },
    );
    if (raw == null) {
      throw StateError('iOS startVpn returned null status');
    }
    return IosVpnStatus.fromMap(raw);
  }

  Future<bool> stopVpn() async {
    return await _methodChannel.invokeMethod<bool>('stopVpn') ?? false;
  }

  Future<void> setMemoryPressure(int level) async {
    try {
      await _methodChannel.invokeMethod<bool>('setMemoryPressure', {
        'level': level,
      });
    } catch (_) {}
  }

  Future<bool> openAppSettings() async {
    try {
      return await _methodChannel.invokeMethod<bool>('openAppSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> writeBootConfig(Map<String, Object?> payload) async {
    final paths = await getPaths();
    final target = File(paths.bootPath);
    await target.parent.create(recursive: true);
    final temp = File('${paths.bootPath}.tmp');
    await temp.writeAsString(json.encode(payload), flush: true);
    await temp.rename(target.path);
  }

  Future<IosVpnSessionInfo?> readSessionFile() async {
    try {
      final paths = await getPaths();
      final file = File(paths.sessionPath);
      if (!await file.exists()) return null;
      final decoded = json.decode(await file.readAsString());
      return IosVpnSessionInfo.tryFromMap(decoded);
    } catch (_) {
      return null;
    }
  }
}

final iosVpn = Platform.isIOS ? IosVpn.instance : null;
