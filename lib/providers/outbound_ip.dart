import 'package:fl_clash/core/api/model_api.dart';
import 'package:fl_clash/core/service_probe.dart';
import 'package:fl_clash/models/models.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'core.dart';
import 'route_state.dart';
import 'routed_probe.dart';

part 'generated/outbound_ip.g.dart';

/// Keyed by the outbound a lookup pins: a node name, `DIRECT`, or
/// [routedOutbound] for whatever the rules pick right now.
@Riverpod(keepAlive: true)
class OutboundIpProbe extends _$OutboundIpProbe
    with RoutedProbe<String, IpInfo> {
  @override
  RoutedProbeState<String, IpInfo> build() => buildProbe();

  @override
  Future<Map<String, ProbeAnswer<IpInfo>>> probe(
    String target,
    RouteState route,
  ) async {
    final proxyName = target == routedOutbound && !route.proxied
        ? directOutbound
        : target;
    final kept = state.entryOf(target).kept;
    final canFallbackDirect = target == routedOutbound && !route.proxied;
    OutboundIpResult? result;
    try {
      result = await lookupOutboundIp(
        ref.read(coreHandlerProvider),
        proxyName,
        reuse: kept?.route,
      );
    } catch (_) {
      if (!canFallbackDirect) rethrow;
    }
    if (result != null && result.reused && kept != null) {
      return {
        target: ProbeAnswer(
          value: kept.value,
          route: kept.route,
          coreEpoch: result.coreEpoch,
          routeVersion: result.routeVersion,
        ),
      };
    }
    final coreValue = result == null ? null : parseOutboundIp(result);
    final value = coreValue ??
        (canFallbackDirect ? await lookupDirectIpViaHttp() : null);
    final exit = result?.chains.firstOrNull;
    return {
      target: ProbeAnswer(
        value: value,
        route: coreValue != null ? result?.route : null,
        coreEpoch: result?.coreEpoch ?? route.coreEpoch,
        routeVersion: result?.routeVersion ?? route.routeVersion,
        timedOut: value == null && result?.error == probeErrorTimeout,
      ),
      // A node leaves through the same address whatever it is asked for.
      if (value != null && exit != null && exit != target)
        exit: ProbeAnswer(
          value: value,
          coreEpoch: result?.coreEpoch ?? route.coreEpoch,
          routeVersion: result?.routeVersion ?? route.routeVersion,
        ),
    };
  }
}
