import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/ios_vpn.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class IosManager extends ConsumerStatefulWidget {
  final Widget child;

  const IosManager({super.key, required this.child});

  @override
  ConsumerState<IosManager> createState() => _IosManagerState();
}

class _IosManagerState extends ConsumerState<IosManager>
    with WidgetsBindingObserver {
  StreamSubscription<IosVpnStatus>? _statusSub;
  StreamSubscription<void>? _transportLostSub;
  bool _syncingBoot = false;
  bool _reconciling = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _statusSub = iosVpn?.statusStream.listen(_handleVpnStatus);
    _transportLostSub = coreIos?.transportLost.listen((_) {
      unawaited(_reconcileStatus());
    });

    ref.listenManual(initProvider, (prev, next) {
      if (prev != true && next == true) {
        unawaited(_reconcileStatus());
      }
    });

    ref.listenManual(vpnOptionsProvider, (_, next) {
      if (next.hasValue) {
        _scheduleBootSync();
      }
    }, fireImmediately: true);

    ref.listenManual(
      networkSettingProvider.select((s) => s.bypassPrivateRoute),
      (_, _) => _scheduleBootSync(),
    );

    ref.listenManual(
      patchClashConfigProvider.select(
        (s) => (
          s.tun.routeAddress,
          s.tun.routeExcludeAddress,
          s.externalController,
          s.externalControllerCors,
          s.secret,
        ),
      ),
      (_, _) => _scheduleBootSync(),
    );
  }

  void _scheduleBootSync() {
    debouncer.call(FunctionTag.saveSharedFile, () async {
      if (!mounted || _syncingBoot) return;
      _syncingBoot = true;
      try {
        await ref
            .read(setupActionProvider.notifier)
            .syncIosTunnelBootConfig();
      } catch (error) {
        commonPrint.log(
          'iOS tunnel_boot sync failed: $error',
          logLevel: LogLevel.warning,
        );
      } finally {
        _syncingBoot = false;
      }
    }, duration: const Duration(milliseconds: 500));
  }

  void _handleVpnStatus(IosVpnStatus status) {
    if (!mounted || !ref.read(initProvider)) return;
    final ios = coreIos;
    if (ios == null) return;
    final setup = ref.read(setupActionProvider.notifier);
    final coreStatus = ref.read(coreStatusProvider);
    final isRunning = ref.read(isStartProvider);

    if (!status.connected &&
        (status.status == 'disconnected' || status.status == 'invalid')) {
      if (ios.isRunningInExtension ||
          !ios.isLocalConnected ||
          coreStatus != CoreStatus.connected ||
          isRunning) {
        unawaited(
          setup.onIosTunnelStoppedExternally().catchError((Object error) {
            commonPrint.log(
              'iOS external VPN stop sync failed: $error',
              logLevel: LogLevel.warning,
            );
          }),
        );
      }
    } else if (status.connected) {
      if (!ios.isRunningInExtension ||
          coreStatus != CoreStatus.connected ||
          !isRunning) {
        unawaited(
          setup.onIosTunnelStartedExternally(status).catchError((Object error) {
            commonPrint.log(
              'iOS external VPN attach failed: $error',
              logLevel: LogLevel.warning,
            );
          }),
        );
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ref.read(systemActionProvider.notifier).updateLocalIp());
      unawaited(_reconcileStatus());
    }
  }

  Future<void> _reconcileStatus() async {
    if (!mounted || !ref.read(initProvider) || _reconciling) return;
    _reconciling = true;
    try {
      final status = await iosVpn?.getStatus();
      if (status != null && mounted) {
        _handleVpnStatus(status);
      }
    } finally {
      _reconciling = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_statusSub?.cancel());
    unawaited(_transportLostSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
