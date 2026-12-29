import 'dart:io';

import 'package:flutter/foundation.dart';

typedef NetworkInterfaceLister =
    Future<List<NetworkInterface>> Function({bool includeLoopback});

@visibleForTesting
NetworkInterfaceLister listNetworkInterfaces =
    ({bool includeLoopback = false}) =>
        NetworkInterface.list(includeLoopback: includeLoopback);

Uri? httpUri(String text) {
  final uri = Uri.tryParse(text);
  return uri != null &&
          (uri.isScheme('http') || uri.isScheme('https')) &&
          uri.host.isNotEmpty
      ? uri
      : null;
}

extension NetworkInterfaceExt on NetworkInterface {
  bool get isWifi {
    final nameLowCase = name.toLowerCase();
    if (nameLowCase.contains('wlan') ||
        nameLowCase.contains('wi-fi') ||
        nameLowCase == 'en0' ||
        nameLowCase == 'eth0') {
      return true;
    }

    return false;
  }

  bool get isAppleLinkOnlyVirtual {
    final lower = name.toLowerCase();
    return lower.startsWith('awdl') ||
        lower.startsWith('llw') ||
        lower.startsWith('anpi');
  }

  bool get includesIPv4 {
    return addresses.any((addr) => addr.isIPv4);
  }
}

extension InternetAddressExt on InternetAddress {
  bool get isIPv4 {
    return type == InternetAddressType.IPv4;
  }

  bool get isUsableLocalIp {
    final lower = address.toLowerCase();
    if (lower.isEmpty) return false;
    // Exclude IPv4/IPv6 link-local and Clash TUN synthetic addresses.
    if (lower.startsWith('169.254.') ||
        lower.startsWith('fe80:') ||
        lower.startsWith('198.18.') ||
        lower.startsWith('fdfe:dcba:9876:')) {
      return false;
    }
    return true;
  }
}

Future<String?> getLocalIpAddress() async {
  final rawInterfaces = await listNetworkInterfaces(includeLoopback: false);
  final candidates = <({NetworkInterface iface, List<InternetAddress> addrs})>[
    for (final iface in rawInterfaces)
      if (!iface.isAppleLinkOnlyVirtual)
        if (iface.addresses.where((a) => a.isUsableLocalIp).toList()
            case final usable when usable.isNotEmpty)
          (iface: iface, addrs: usable),
  ]..sort((a, b) {
      if (a.iface.isWifi && !b.iface.isWifi) return -1;
      if (!a.iface.isWifi && b.iface.isWifi) return 1;
      final aV4 = a.addrs.any((addr) => addr.isIPv4);
      final bV4 = b.addrs.any((addr) => addr.isIPv4);
      if (aV4 && !bV4) return -1;
      if (!aV4 && bV4) return 1;
      return 0;
    });
  for (final candidate in candidates) {
    final addresses = candidate.addrs
      ..sort((a, b) {
        if (a.isIPv4 && !b.isIPv4) return -1;
        if (!a.isIPv4 && b.isIPv4) return 1;
        return 0;
      });
    return addresses.first.address;
  }
  return '';
}
