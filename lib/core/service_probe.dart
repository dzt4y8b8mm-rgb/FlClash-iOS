import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/foundation.dart';

import 'api/model_api.dart';
import 'controller.dart';

const directOutbound = 'DIRECT';
const routedOutbound = '';

/// The Core's name for a probe that ran out of time.
const probeErrorTimeout = 'timeout';

/// [id] must match the Core's name for the checker.
enum ServiceTarget {
  google('google', 'Google', 'google'),
  github('github', 'GitHub', 'github'),
  youtube('youtube', 'YouTube', 'youtube'),
  chatgpt('chatgpt', 'ChatGPT', 'openai'),
  claude('claude', 'Claude', 'claude'),
  gemini('gemini', 'Gemini', 'gemini'),
  netflix('netflix', 'Netflix', 'netflix'),
  disneyPlus('disney-plus', 'Disney+', 'disneyplus'),
  primeVideo('prime-video', 'Prime Video', 'primevideo'),
  spotify('spotify', 'Spotify', 'spotify'),
  tiktok('tiktok', 'TikTok', 'tiktok'),
  discord('discord', 'Discord', 'discord'),
  bilibili('bilibili', 'Bilibili', 'bilibili');

  const ServiceTarget(this.id, this.label, this.icon);

  final String id;
  final String label;
  final String icon;

  static ServiceTarget? byId(String id) {
    for (final target in values) {
      if (target.id == id) return target;
    }
    return null;
  }
}

enum ServiceProbeStatus {
  available('available'),
  unavailable('unavailable'),
  restricted('restricted'),
  disallowedIsp('disallowed-isp'),
  blocked('blocked'),
  unsupportedRegion('unsupported-region'),
  originalsOnly('originals-only'),
  comingSoon('coming-soon'),
  timeout('timeout'),
  failed('failed');

  const ServiceProbeStatus(this.id);

  final String id;

  static ServiceProbeStatus byId(String id) {
    for (final status in values) {
      if (status.id == id) return status;
    }
    return ServiceProbeStatus.failed;
  }
}

List<ServiceTarget> orderServiceTargets(List<String> order) {
  return {
    for (final id in order) ?ServiceTarget.byId(id),
    ...ServiceTarget.values,
  }.toList();
}

class ServiceCheck {
  const ServiceCheck(
    this.status, {
    this.delay,
    this.chains = const [],
    this.region,
    this.ip,
    this.checkedAt,
    this.coreEpoch = 0,
    this.routeVersion = 0,
  });

  factory ServiceCheck.of(ServiceCheckItem item) {
    return ServiceCheck(
      ServiceProbeStatus.byId(item.status),
      delay: item.delay > 0 ? item.delay : null,
      chains: item.chains,
      region: item.region.isEmpty ? null : item.region,
      ip: item.ip.isEmpty ? null : item.ip,
      checkedAt: item.checkedAt > 0
          ? DateTime.fromMillisecondsSinceEpoch(item.checkedAt)
          : null,
      coreEpoch: item.coreEpoch,
      routeVersion: item.routeVersion,
    );
  }

  final ServiceProbeStatus status;
  final int? delay;
  final List<String> chains;
  final String? region;

  /// The address the service itself saw, which a node that routes the
  /// service out another way does not share with its other traffic.
  final String? ip;
  final DateTime? checkedAt;
  final int coreEpoch;
  final int routeVersion;

  String? get node => chains.firstOrNull;

  @override
  bool operator ==(Object other) =>
      other is ServiceCheck &&
      other.status == status &&
      other.delay == delay &&
      listEquals(other.chains, chains) &&
      other.region == region &&
      other.ip == ip &&
      other.checkedAt == checkedAt &&
      other.coreEpoch == coreEpoch &&
      other.routeVersion == routeVersion;

  @override
  int get hashCode => Object.hash(
    status,
    delay,
    Object.hashAll(chains),
    region,
    ip,
    checkedAt,
    coreEpoch,
    routeVersion,
  );

  @override
  String toString() =>
      'ServiceCheck(${status.id}, delay: $delay, node: $node, region: $region, '
      'ip: $ip)';
}

/// An empty [proxyName] lets the Core route by its rules; an empty [targets]
/// checks every service.
Future<Map<ServiceTarget, ServiceCheck>> checkServices(
  CoreController core, {
  String proxyName = '',
  List<ServiceTarget> targets = const [],
  Duration timeout = probeTimeoutDuration,
}) async {
  final items = await core.api.probeServices(
    ServiceCheckParams(
      proxyName: proxyName,
      names: targets.map((target) => target.id).toList(),
      timeout: timeout.inMilliseconds,
    ),
  );
  return {
    for (final item in items)
      ?ServiceTarget.byId(item.name): ServiceCheck.of(item),
  };
}

IpInfo Function(String) _json(IpInfo Function(Map<String, dynamic>) parse) {
  return (body) => parse(jsonDecode(body) as Map<String, dynamic>);
}

final Map<String, IpInfo Function(String)> ipInfoSources = {
  'https://www.cloudflare.com/cdn-cgi/trace': IpInfo.fromCloudflareTrace,
  'https://api.ip.sb/geoip': _json(IpInfo.fromIpSbJson),
  'https://ipinfo.io/json': _json(IpInfo.fromIpInfoIoJson),
  'https://ipwho.is': _json(IpInfo.fromIpWhoIsJson),
  'https://get.geojs.io/v1/ip/geo.json': _json(IpInfo.fromGeoJsJson),
  'https://api.country.is': _json(IpInfo.fromCountryIsJson),
  'https://api.ipquery.io/?format=json': _json(IpInfo.fromIpQueryJson),
  'https://ident.me/json': _json(IpInfo.fromIdentMeJson),
};

IpInfo parseRealIpJson(Map<String, dynamic> json) {
  return switch (json) {
    {'ip': final String ip, 'iso_code': final String countryCode}
        when ip.isNotEmpty =>
      IpInfo(ip: ip, countryCode: countryCode),
    {'ip': final String ip} when ip.isNotEmpty => IpInfo(
      ip: ip,
      countryCode: '',
    ),
    _ => throw const FormatException('invalid realip json'),
  };
}

IpInfo parseIpipNetJson(Map<String, dynamic> json) {
  if (json case {
    'ret': 'ok',
    'data': {'ip': final String ip, 'location': final List<dynamic> loc},
  } when ip.isNotEmpty) {
    final first = loc.isNotEmpty ? '${loc[0]}' : '';
    final second = loc.length > 1 ? '${loc[1]}' : '';
    return IpInfo(
      ip: ip,
      countryCode: _countryCodeFromChineseName(first, second),
    );
  }
  throw const FormatException('invalid ipip.net json');
}

String _countryCodeFromChineseName(String country, String region) {
  if (country == '中国') {
    return switch (region) {
      '香港' => 'HK',
      '澳门' => 'MO',
      '台湾' => 'TW',
      _ => 'CN',
    };
  }
  return switch (country) {
    '香港' => 'HK',
    '澳门' => 'MO',
    '台湾' => 'TW',
    '美国' => 'US',
    '日本' => 'JP',
    '新加坡' => 'SG',
    '韩国' => 'KR',
    '英国' => 'GB',
    '德国' => 'DE',
    '法国' => 'FR',
    '加拿大' => 'CA',
    '澳大利亚' => 'AU',
    '俄罗斯' => 'RU',
    '荷兰' => 'NL',
    '印度' => 'IN',
    '马来西亚' => 'MY',
    '泰国' => 'TH',
    '越南' => 'VN',
    '土耳其' => 'TR',
    _ => '',
  };
}

final Map<String, IpInfo Function(String)> directIpHttpSources = {
  'https://myip.ipip.net/json': _json(parseIpipNetJson),
  'https://realip.cc/json': _json(parseRealIpJson),
  'https://www.cloudflare.com/cdn-cgi/trace': IpInfo.fromCloudflareTrace,
  'https://api.ip.sb/geoip': _json(IpInfo.fromIpSbJson),
  'https://ipinfo.io/json': _json(IpInfo.fromIpInfoIoJson),
};

/// Direct OS-DNS HTTP fallback used only when VPN is off and the in-process
/// Core could not resolve or reach any overseas IP endpoint.
Future<IpInfo?> lookupDirectIpViaHttp({
  Duration timeout = outboundIpTimeoutDuration,
}) async {
  final dio = Dio(
    BaseOptions(
      headers: const {'User-Agent': browserUa},
      connectTimeout: timeout,
      receiveTimeout: timeout,
      sendTimeout: timeout,
      responseType: ResponseType.plain,
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
  );
  final cancelToken = CancelToken();
  final winner = Completer<IpInfo?>();
  var remaining = directIpHttpSources.length;

  void finishOne(IpInfo? info) {
    if (winner.isCompleted) return;
    if (info != null && info.ip.isNotEmpty) {
      winner.complete(info);
      cancelToken.cancel('resolved');
      return;
    }
    remaining--;
    if (remaining <= 0) {
      winner.complete(null);
    }
  }

  for (final entry in directIpHttpSources.entries) {
    unawaited(
      dio
          .get<String>(entry.key, cancelToken: cancelToken)
          .timeout(timeout)
          .then((response) {
            if (response.statusCode != HttpStatus.ok) {
              finishOne(null);
              return;
            }
            final body = response.data ?? '';
            if (body.isEmpty) {
              finishOne(null);
              return;
            }
            try {
              finishOne(entry.value(body));
            } catch (_) {
              finishOne(null);
            }
          })
          .catchError((Object _) {
            finishOne(null);
          }),
    );
  }

  try {
    return await winner.future.timeout(timeout, onTimeout: () => null);
  } finally {
    if (!cancelToken.isCancelled) {
      cancelToken.cancel('done');
    }
    dio.close(force: true);
  }
}

/// Raw so the route stamp survives; [parseOutboundIp] reads the address.
Future<OutboundIpResult> lookupOutboundIp(
  CoreController core,
  String proxyName, {
  String? reuse,
  Duration timeout = outboundIpTimeoutDuration,
}) {
  return core.api.probeOutboundIp(
    OutboundIpParams(
      proxyName: proxyName,
      urls: ipInfoSources.keys.toList(),
      reuse: reuse,
      timeout: timeout.inMilliseconds,
    ),
  );
}

IpInfo? parseOutboundIp(OutboundIpResult result) {
  if (result.error != null || result.body.isEmpty) {
    return null;
  }
  final parse = ipInfoSources[result.url];
  if (parse == null) return null;
  try {
    return parse(result.body);
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  }
}
