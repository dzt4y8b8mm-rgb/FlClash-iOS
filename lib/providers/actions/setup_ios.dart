part of '../action.dart';

String _generateIosToken() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

extension SetupIosAction on SetupAction {
  Future<int?> _restoreIosService() async {
    if (system.isIOS && iosVpn != null) {
      final status = await iosVpn!.getStatus();
      if (status.connected) {
        return status.startedAt ?? clock.now().millisecondsSinceEpoch;
      }
    }
    return null;
  }

  Future<void> syncIosTunnelBootConfig() async {
    if (!system.isIOS || iosVpn == null) return;
    final vpnOptions = await ref.read(vpnOptionsProvider.future);
    final patchConfig = ref.read(patchClashConfigProvider);
    final networkSetting = ref.read(networkSettingProvider);
    final developerBuild = ref.read(isDeveloperBuildProvider);
    final hostCredential = ref.read(hostCredentialProvider);
    final homePath = await appPath.homeDirPath;

    final hostSettings = hostSettingsOf(
      patchConfig,
      credential: hostCredential,
      developerBuild: developerBuild,
    );
    final platform = <String, Object?>{
      if (hostSettings.externalController.isNotEmpty &&
          patchConfig.secret.isNotEmpty)
        'secret': patchConfig.secret,
      if (hostCredential.isNotEmpty) 'hostCredential': hostCredential,
      'externalController': hostSettings.externalController,
      'externalControllerCors': {
        'allowOrigins': patchConfig.externalControllerCors ? ['*'] : <String>[],
        'allowPrivateNetwork': patchConfig.externalControllerCors,
      },
    };

    final systemDns = await iosVpn!.getSystemDns();
    await iosVpn!.writeBootConfig({
      'home': homePath,
      'vpnOptions': vpnOptions.toJson(),
      'customRouteAddress': patchConfig.tun.routeAddress,
      'excludedRoutes': patchConfig.tun.routeExcludeAddress,
      'bypassPrivateRoute': networkSetting.bypassPrivateRoute,
      'platform': platform,
      'systemDns': systemDns,
    });
  }

  Future<void> _setIosListening(bool on) async {
    final vpn = iosVpn!;
    final ios = coreIos!;
    final vpnOptions = await ref.read(vpnOptionsProvider.future);
    if (!vpnOptions.enable) {
      if (on) {
        await _core.api.startEngine();
      } else {
        await _core.api.stopEngine();
      }
      return;
    }

    if (on) {
      if (ios.isRunningInExtension) {
        return;
      }
      await syncIosTunnelBootConfig();
      // Release any local mixed-port listener before PacketTunnel binds it.
      try {
        await _core.api.stopEngine();
      } catch (_) {}

      final paths = await vpn.getPaths();
      final token = _generateIosToken();
      final status = await vpn.startVpn(
        token: token,
        excludeLocalNetworks: ref
            .read(networkSettingProvider)
            .bypassPrivateRoute,
        socketPath: paths.socketPath,
        homePath: paths.homePath,
        bootPath: paths.bootPath,
      );
      final session = status.session ?? await vpn.readSessionFile();
      await ios.attachToExtension(
        socketPath: session?.socketPath ?? paths.socketPath,
        token: session?.token ?? token,
      );
      await ref.read(coreActionProvider.notifier).reattachIosTransport();
      await ref.read(proxiesActionProvider.notifier).reloadGroups();
      return;
    }

    if (ios.isRunningInExtension) {
      if (ref.read(coreStatusProvider) == CoreStatus.connected &&
          ref.read(appSettingProvider).trafficStatistics) {
        await ref.read(usageActionProvider.notifier).collectLast();
      }
      await vpn.stopVpn();
      await ios.attachToLocal();
      await ref.read(coreActionProvider.notifier).reattachIosTransport();
      await applyProfile(force: true, silence: true);
      return;
    }
    await _core.api.stopEngine();
  }

  Future<void> onIosTunnelStoppedExternally() async {
    if (!system.isIOS || coreIos == null) return;
    await _runs.listener.run(() async {
      final ios = coreIos!;
      final needsLocalAttach =
          ios.isRunningInExtension ||
          !ios.isLocalConnected ||
          ref.read(coreStatusProvider) != CoreStatus.connected;
      final needsRunClear =
          ref.read(isStartProvider) || _confirmedStart != null;
      if (!needsLocalAttach && !needsRunClear) return;

      if (needsLocalAttach) {
        await ios.attachToLocal();
        await ref.read(coreActionProvider.notifier).reattachIosTransport();
        await applyProfile(force: true, silence: true);
      }
      if (needsRunClear) {
        _runs.latest = RunRequest(phase: DispatchPhase.stopped);
        _confirm(null);
        _clock.restoreStartTime(null);
        _setLocalRunning(false);
        _resetTraffic();
      }
    });
  }

  Future<void> onIosTunnelStartedExternally(IosVpnStatus status) async {
    if (!system.isIOS || iosVpn == null || coreIos == null) return;
    await _runs.listener.run(() async {
      final ios = coreIos!;
      final alreadyHealthy =
          ios.isRunningInExtension &&
          ref.read(coreStatusProvider) == CoreStatus.connected &&
          ref.read(isStartProvider);
      if (alreadyHealthy) return;

      final session = status.session ?? await iosVpn!.readSessionFile();
      if (session == null || !session.isValid) return;
      if (ios.isLocalConnected) {
        try {
          await _core.api.stopEngine();
        } catch (_) {}
      }
      await ios.attachToExtension(
        socketPath: session.socketPath,
        token: session.token,
      );
      await ref.read(coreActionProvider.notifier).reattachIosTransport();
      await ref.read(proxiesActionProvider.notifier).reloadGroups();
      final startedAt = status.startedAt != null
          ? DateTime.fromMillisecondsSinceEpoch(status.startedAt!)
          : clock.now();
      _runs.latest = RunRequest(phase: DispatchPhase.sent);
      _confirm(startedAt);
    });
  }

  /// Adopts a `PacketTunnel` that survived app swipe-away without pushing a
  /// redundant `config.apply` reload into the 50 MB Network Extension.
  Future<bool> _adoptRunningIosExtension(Preparation task) async {
    var ok = true;
    try {
      await _runs.listener.run(() async {
        if (_runs.preparing == task) _runs.preparing = null;
        final target = task.target;
        if (target != null && _runs.isCurrent(target) && target.running) {
          target.phase = DispatchPhase.sent;
        }
      });
      await ref.read(proxiesActionProvider.notifier).reloadGroups();
      await loadConfigWarnings();
      if (ref.read(currentProfileProvider) != null &&
          ref.read(groupsProvider).isEmpty) {
        ok = await applyProfile(force: true, silence: true);
      }
    } catch (error) {
      ok = false;
      _reportStartFailure(task.target, error);
    }
    return _endStart(task, ok);
  }
}
